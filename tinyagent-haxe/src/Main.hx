// tinyagent-haxe entry point — Step 1 "Hello TUI" + Step 2 "Provider client"
// + Step 3 "Streaming" + Step 4 "JSONL session log".
//
// Step 1 scope: TUI + raw-mode stdin + Ctrl-D exit.
// Step 2 scope: `tinyagent --debug-prompt "<text>"` non-streaming dump.
// Step 3 scope:
//   - `tinyagent --stream-prompt "<text>"` headless streaming flag.
//   - TUI Enter → stream, tokens render inline, Esc cancels.
// Step 4 scope:
//   - Every startup (TUI or headless) opens a `SessionLog` and writes a
//     `session_start` entry.
//   - Enter-submit writes a `message` entry (role=user).
//   - Stream complete writes a `message` entry (role=assistant) with
//     accumulated text + usage + stop_reason.
//   - Esc-cancel writes an assistant message with
//     `stop_reason: "cancelled"` and whatever text accumulated.
//   - `--resume <id>|last` reopens the JSONL, replays user+assistant
//     entries into scrollback, then hands off to the TUI which appends
//     to the SAME file.
//   - Clean exit (Ctrl-D) closes the log, rewriting the meta sidecar.
//
// Concurrency (step 3+):
//   main thread      — input loop (reads bytes from stdin, dispatches)
//   reader thread    — spawned per-stream; runs Provider.streamPrompt,
//                      invokes Tui.appendChunk etc. under Tui's lock.
//   (no dedicated render thread — Tui methods are mutex-guarded and
//    called from whichever thread emitted the event. See Tui.hx.)
//   Session log: same mutex-monitor pattern as Tui. Both the input and
//   reader threads call SessionLog.append; its Mutex serializes the
//   write-plus-flush pair.
//
// Cancellation: Esc sets a shared MutableStopFlag the reader polls per line,
// AND kills the curl child process so a pipe-blocked readLine() returns
// immediately. Belt-and-braces — see Provider.streamPrompt comments.

import sys.thread.Thread;
import sys.thread.Mutex;
import sys.io.Process;
import Session.SessionLog;
import Session.Entries;
import Tool.ToolResult;
import Tool.ToolTest;
import AgentLoop.AgentRunResult;

// Shared mutable Bool behind a Mutex. Matches the Provider.MutableStopFlag
// duck-typed shape (`function get():Bool`). We roll our own rather than
// depend on `hx.concurrent.atomic.AtomicBool` — the haxe-concurrent
// class name / API has shifted across releases and a 10-line Mutex
// wrapper is more predictable (see JOURNAL §Step 3 for specifics).
class MutableStopFlag {
    var m:Mutex;
    var v:Bool;
    public function new() { m = new Mutex(); v = false; }
    public function get():Bool { m.acquire(); var r = v; m.release(); return r; }
    public function set(b:Bool):Void { m.acquire(); v = b; m.release(); }
}

// Shared handle to the active curl Process, so the input thread can
// `.kill()` it on Esc without waiting for stopFlag polling to trip. Guarded
// by its own mutex because main + reader both touch it.
class ProcessHandle {
    var m:Mutex;
    var p:Process;
    public function new() { m = new Mutex(); p = null; }
    public function set(np:Process):Void { m.acquire(); p = np; m.release(); }
    public function clear():Void { m.acquire(); p = null; m.release(); }
    public function kill():Void {
        m.acquire();
        var cur = p;
        m.release();
        if (cur != null) {
            try { cur.kill(); } catch (_:Dynamic) {}
        }
    }
}

class Main {
    // The one SessionLog for this process. Created in main() and shared
    // with the input loop + every reader thread via the `session` static
    // below. null on the pre-log error paths (missing HOME, mkdir fail).
    static var session:SessionLog = null;

    static function main():Void {
        Sys.exit(mainImpl());
    }

    static function mainImpl():Int {
        var args = Sys.args();

        // Step 2 headless mode.
        var dbg = parseFlag(args, "--debug-prompt");
        if (dbg != null) return runDebugPrompt(dbg);

        // Step 3 headless mode.
        var stream = parseFlag(args, "--stream-prompt");
        if (stream != null) return runStreamPrompt(stream);

        // Step 6 headless mode: full agent loop with tool dispatch.
        var agentPrompt = parseFlag(args, "--agent-prompt");
        if (agentPrompt != null) return runAgentPrompt(agentPrompt);

        // Step 5 headless mode: `--tool-test <name> <json-args>`.
        // Unlike the other flags, this one takes TWO positional args; we
        // parse it by hand rather than round-tripping through parseFlag.
        var tt = findToolTest(args);
        if (tt != null) return ToolTest.run(tt.name, tt.jsonArgs);

        // Step 4 resume flag. Value is either a ULID or the literal "last".
        var resume = parseFlag(args, "--resume");
        var resumeEntries:Array<Dynamic> = null;
        var resumeId:String = null;
        if (resume != null) {
            var selector = (resume == "") ? "last" : resume;
            resumeId = SessionLog.resolveSessionId(selector);
            if (resumeId == null) {
                Sys.stderr().writeString("tinyagent-haxe: --resume: no session matches '" + selector + "'\n");
                return 2;
            }
            resumeEntries = SessionLog.readAllEntries(resumeId);
        }

        // Open the session log BEFORE the TUI takes over stdout, so any
        // error writing to ~/.tinyagent/sessions is printed plainly.
        try {
            session = new SessionLog("coder", Provider.MODEL, resumeId);
        } catch (e:Dynamic) {
            Sys.stderr().writeString("tinyagent-haxe: session log: " + Std.string(e) + "\n");
            return 1;
        }

        // A fresh session (no --resume) gets a session_start entry. When
        // resuming, we deliberately do NOT write a second session_start —
        // the file already has one from the original run.
        if (resumeId == null) {
            try {
                var cwd = try Sys.getCwd() catch (_:Dynamic) ".";
                session.append(Entries.sessionStart(session.id, cwd, "coder", Provider.MODEL));
            } catch (e:Dynamic) {
                Sys.stderr().writeString("tinyagent-haxe: session log write: " + Std.string(e) + "\n");
            }
        }

        // Default: interactive TUI (step 1 + streaming on Enter).
        var tui = new Tui();
        try {
            tui.enterRawMode();
            tui.welcome();
            // Step 4: replay entries if resuming. Done inside the raw-mode
            // block so the scrollback renders through the same ANSI path
            // the live session uses.
            if (resumeEntries != null) replayInto(tui, resumeEntries);
            tui.drawFooter();
            var exitCode = loop(tui);
            tui.restore();
            try { session.close(); } catch (_:Dynamic) {}
            return exitCode;
        } catch (e:Dynamic) {
            tui.restore();
            try { session.close(); } catch (_:Dynamic) {}
            Sys.stderr().writeString("tinyagent-haxe: fatal: " + Std.string(e) + "\n");
            return 1;
        }
    }

    // Replay previously-recorded entries into scrollback. Only user and
    // assistant messages render; session_start / tool_* are metadata that
    // a human resuming wants context from but not visual noise. When
    // steps 5+ add tool entries we'll likely want a "(tool_use: bash)"
    // marker line; for step 4 we keep it minimal.
    //
    // The brief suggests dim-rendering resumed content as a visual cue;
    // we prefix with `~` and emit plain — easier to spot in scrollback
    // without pulling in an ANSI-color helper.
    static function replayInto(tui:Tui, entries:Array<Dynamic>):Void {
        for (e in entries) {
            var type:String = e.type;
            if (type != "message") continue;
            var role:String = e.role;
            var text = extractText(e.content);
            if (role == "user") {
                tui.emitLine("~ > " + text);
            } else if (role == "assistant") {
                var agent:String = (e.agent != null) ? e.agent : "coder";
                tui.emitLine("~ [" + agent + "] " + text);
            }
        }
    }

    // Pull text out of a content array. SPEC's content is an array of
    // {type, text} blocks; resume-replay only needs the concatenated
    // text. Tool-use blocks (step 5+) are skipped here.
    static function extractText(content:Dynamic):String {
        if (content == null) return "";
        var b = new StringBuf();
        var arr:Array<Dynamic> = cast content;
        if (arr == null) return "";
        for (block in arr) {
            if (block == null) continue;
            var t:String = block.type;
            if (t == "text") {
                var s:String = block.text;
                if (s != null) b.add(s);
            }
        }
        return b.toString();
    }

    // Step 5: --tool-test takes TWO args (name, then raw JSON). We accept
    // both `--tool-test read '{"path":"x"}'` and
    // `--tool-test=read '{"path":"x"}'` forms.
    //
    // Returns null if the flag isn't present. Throws to stderr + returns a
    // sentinel-null *with the main flag stripped* if the usage is wrong, so
    // we fall through to the normal TUI — but in practice the caller just
    // re-inspects for null and treats it as "not a tool-test invocation".
    static function findToolTest(args:Array<String>):Null<{name:String, jsonArgs:String}> {
        var i = 0;
        while (i < args.length) {
            var a = args[i];
            if (a == "--tool-test") {
                if (i + 2 < args.length) {
                    return { name: args[i + 1], jsonArgs: args[i + 2] };
                }
                // Missing trailing args — bail loudly so the user knows.
                Sys.stderr().writeString("tinyagent-haxe: --tool-test requires <name> <json-args>\n");
                Sys.exit(2);
                return null;
            }
            if (StringTools.startsWith(a, "--tool-test=")) {
                var name = a.substr("--tool-test=".length);
                if (i + 1 < args.length) {
                    return { name: name, jsonArgs: args[i + 1] };
                }
                Sys.stderr().writeString("tinyagent-haxe: --tool-test=<name> requires a JSON args argument\n");
                Sys.exit(2);
                return null;
            }
            i++;
        }
        return null;
    }

    // Shared flag parser. Accepts `--foo value` and `--foo=value`. Returns
    // null if absent. Returns the empty string if present with no value.
    static function parseFlag(args:Array<String>, name:String):Null<String> {
        var prefix = name + "=";
        var i = 0;
        while (i < args.length) {
            var a = args[i];
            if (a == name) {
                if (i + 1 < args.length) return args[i + 1];
                return "";
            }
            if (StringTools.startsWith(a, prefix)) {
                return a.substr(prefix.length);
            }
            i++;
        }
        return null;
    }

    // ---- Step 2: debug-prompt (unchanged) ---------------------------------

    static function runDebugPrompt(prompt:String):Int {
        var key = Sys.getEnv("ANTHROPIC_API_KEY");
        if (key == null || key == "") {
            Sys.stderr().writeString("tinyagent-haxe: ANTHROPIC_API_KEY not set\n");
            return 2;
        }
        // Open a session for this one-shot call. `--debug-prompt` is a
        // headless mode, but SPEC still wants the JSONL artefact — it's
        // how you grep across experiments later.
        var log:SessionLog = null;
        try { log = new SessionLog("coder", Provider.MODEL); } catch (_:Dynamic) {}
        if (log != null) {
            var cwd = try Sys.getCwd() catch (_:Dynamic) ".";
            try {
                log.append(Entries.sessionStart(log.id, cwd, "coder", Provider.MODEL));
                log.append(Entries.userMessage(log.id + "-u1", "coder", prompt));
            } catch (_:Dynamic) {}
        }
        try {
            var resp = Provider.debugPrompt(prompt, key);
            Sys.stderr().writeString(resp);
            Sys.stderr().writeString("\n");
            if (log != null) {
                // We don't parse the debug response body here — just record
                // a stub assistant message. Step 5+ will structure this.
                try { log.append(Entries.assistantMessage(log.id + "-a1", "coder", resp, false, 0, 0, 0, "end_turn")); } catch (_:Dynamic) {}
                try { log.close(); } catch (_:Dynamic) {}
            }
            return 0;
        } catch (e:Dynamic) {
            Sys.stderr().writeString("tinyagent-haxe: provider error: " + Std.string(e) + "\n");
            if (log != null) {
                try { log.append(Entries.assistantMessage(log.id + "-a1", "coder", "", false, 0, 0, 0, "error")); } catch (_:Dynamic) {}
                try { log.close(); } catch (_:Dynamic) {}
            }
            return 1;
        }
    }

    // ---- Step 3: stream-prompt (headless streaming) ----------------------
    //
    // Behaviour per task brief:
    //   - stdout: `[user] <prompt>\n`
    //   - stdout: each text_delta, flushed immediately
    //   - on message_stop: stdout `\n`; stderr `[usage] input=<n> output=<m>\n`;
    //     exit 0.
    //   - errors: stderr + exit 1.
    //   - missing key: stderr + exit 2.
    //
    // Single-threaded on this path: the "streaming reader thread" pattern
    // only earns its keep once we also have a TUI input thread polling
    // for Esc. The headless flag runs on the main thread.
    static function runStreamPrompt(prompt:String):Int {
        var key = Sys.getEnv("ANTHROPIC_API_KEY");
        if (key == null || key == "") {
            Sys.stderr().writeString("tinyagent-haxe: ANTHROPIC_API_KEY not set\n");
            return 2;
        }

        // Session log for this one-shot stream. Same shape as the TUI
        // path — session_start, user message, assistant message on stop.
        var log:SessionLog = null;
        try { log = new SessionLog("coder", Provider.MODEL); } catch (_:Dynamic) {}
        if (log != null) {
            var cwd = try Sys.getCwd() catch (_:Dynamic) ".";
            try {
                log.append(Entries.sessionStart(log.id, cwd, "coder", Provider.MODEL));
                log.append(Entries.userMessage(log.id + "-u1", "coder", prompt));
            } catch (_:Dynamic) {}
        }

        Sys.stdout().writeString("[user] " + prompt + "\n");
        Sys.stdout().flush();

        var stopFlag = new MutableStopFlag();
        var handle   = new ProcessHandle();
        var failed   = false;
        var inTok    = 0;
        var outTok   = 0;
        // Accumulate the streamed assistant reply so we can log it as a
        // single message entry on completion.
        var assistantBuf = new StringBuf();

        Provider.streamPrompt(prompt, key, {
            onChunk: function(text:String) {
                assistantBuf.add(text);
                Sys.stdout().writeString(text);
                Sys.stdout().flush();
            },
            onStop: function(iT:Int, oT:Int) {
                inTok = iT; outTok = oT;
            },
            onError: function(msg:String) {
                failed = true;
                Sys.stderr().writeString("tinyagent-haxe: " + msg + "\n");
            }
        }, stopFlag, function(p:Process) { handle.set(p); });

        handle.clear();

        if (failed) {
            if (log != null) {
                try { log.append(Entries.assistantMessage(log.id + "-a1", "coder", assistantBuf.toString(), false, 0, 0, 0, "error")); } catch (_:Dynamic) {}
                try { log.close(); } catch (_:Dynamic) {}
            }
            return 1;
        }

        Sys.stdout().writeString("\n");
        Sys.stdout().flush();
        Sys.stderr().writeString("[usage] input=" + inTok + " output=" + outTok + "\n");

        if (log != null) {
            try {
                log.append(Entries.assistantMessage(
                    log.id + "-a1", "coder", assistantBuf.toString(),
                    true, inTok, outTok, 0, "end_turn"));
                log.recordUsage(inTok, outTok, 0);
            } catch (_:Dynamic) {}
            try { log.close(); } catch (_:Dynamic) {}
        }
        return 0;
    }

    // ---- Step 6: agent-prompt (headless full loop) -----------------------
    //
    // Per task brief:
    //   - stdout: assistant text (each text_delta, flushed immediately);
    //     trailing newline on clean stop.
    //   - stderr: `[tool] <name>` per tool call + final `[usage] input=N
    //     output=M turns=K tool_calls=T`.
    //   - exit 0 on end_turn; 1 on error; 2 on missing ANTHROPIC_API_KEY.
    //
    // Single-threaded on this path — no input thread, no Esc. We still
    // build the MutableStopFlag / ProcessHandle pair so AgentLoop.run's
    // signature matches the TUI path.
    static function runAgentPrompt(prompt:String):Int {
        var key = Sys.getEnv("ANTHROPIC_API_KEY");
        if (key == null || key == "") {
            Sys.stderr().writeString("tinyagent-haxe: ANTHROPIC_API_KEY not set\n");
            return 2;
        }

        // Session log: same shape as stream-prompt but we record the
        // initial user message here (AgentLoop doesn't — it assumes the
        // caller already did so the record survives a mid-stream crash).
        var log:SessionLog = null;
        try { log = new SessionLog("coder", Provider.MODEL); } catch (_:Dynamic) {}
        if (log != null) {
            var cwd = try Sys.getCwd() catch (_:Dynamic) ".";
            try {
                log.append(Entries.sessionStart(log.id, cwd, "coder", Provider.MODEL));
                log.append(Entries.userMessage(log.id + "-u1", "coder", prompt));
            } catch (_:Dynamic) {}
        }

        var stopFlag = new MutableStopFlag();
        var handle   = new ProcessHandle();

        var result = AgentLoop.run(prompt, key, log, "coder",
            {
                onText: function(text:String) {
                    Sys.stdout().writeString(text);
                    Sys.stdout().flush();
                },
                onToolNotice: function(name:String, input:String) {
                    // Summarise long inputs: cap at 160 chars so a 50-
                    // line bash command doesn't spray stderr. The full
                    // input is in the JSONL.
                    var summary = input;
                    if (summary.length > 160) summary = summary.substr(0, 157) + "...";
                    Sys.stderr().writeString("[tool] " + name + " " + summary + "\n");
                },
                onToolResult: function(name:String, tr:ToolResult) {
                    // Tool results aren't echoed to stdout by default —
                    // the assistant's follow-up text is what the user
                    // should see. We write a short marker to stderr so
                    // `2>` logs show success / failure.
                    var tag = tr.isError ? "error" : "ok";
                    Sys.stderr().writeString("[tool] " + name + " -> " + tag + " (" + tr.content.length + " bytes)\n");
                },
                onTurnStart: function(turnIndex:Int) {},
                onTurnEnd:   function(turnIndex:Int, stopReason:String) {},
                onError:     function(msg:String) {
                    Sys.stderr().writeString("tinyagent-haxe: " + msg + "\n");
                }
            },
            stopFlag, handle
        );

        handle.clear();

        Sys.stdout().writeString("\n");
        Sys.stdout().flush();
        Sys.stderr().writeString(
            "[usage] input=" + result.tokensIn +
            " output=" + result.tokensOut +
            " turns=" + result.turns +
            " tool_calls=" + result.toolCalls + "\n"
        );

        if (log != null) {
            try { log.close(); } catch (_:Dynamic) {}
        }

        // Exit code policy: end_turn / max_turns → 0 (max_turns is a
        // soft cap, not a crash); error → 1; cancelled → 0 (user intent).
        switch (result.stopReason) {
            case "error": return 1;
            default: return 0;
        }
    }

    // ---- Interactive loop -------------------------------------------------

    // Shared streaming state between the main thread (input) and the
    // reader thread. null when idle; populated while a stream is live.
    static var activeStream:Null<MutableStopFlag> = null;
    static var activeHandle:Null<ProcessHandle> = null;

    // Monotonic counters for per-entry ids within a session. ULID is
    // unique per session but entries inside a session also need unique
    // ids; we suffix `-uN` / `-aN`. Bumped on each user / assistant
    // message. Lives only inside the interactive loop; the headless
    // paths use `-u1` / `-a1` (single-shot).
    static var userSeq:Int = 0;
    static var asstSeq:Int = 0;

    static function loop(tui:Tui):Int {
        while (true) {
            var b = Tui.readByte();
            if (b < 0) return 0;             // Ctrl-D / EOF

            switch (b) {
                case 0x03: return 130;       // Ctrl-C → SIGINT convention
                case 0x04: return 0;         // Ctrl-D

                case 0x0D | 0x0A:
                    // Enter: if a stream is already running, ignore — Esc
                    // cancels. Otherwise flush the buffer, emit `[user]`
                    // into scrollback, spawn the stream.
                    if (activeStream != null) continue;

                    var text = tui.buffer;
                    tui.clearBuffer();
                    if (text.length == 0) { tui.drawFooter(); continue; }

                    // Step 4: record the user turn BEFORE the stream
                    // starts so a mid-stream crash still leaves a coherent
                    // JSONL (user turn present; assistant turn may be
                    // partial / missing).
                    if (session != null) {
                        try {
                            session.append(Entries.userMessage(session.id + "-u" + (++userSeq), "coder", text));
                        } catch (_:Dynamic) {}
                    }

                    tui.emitLine("> " + text);
                    tui.setActivity("streaming");
                    tui.drawFooter();
                    startStream(tui, text);

                case 0x7F | 0x08:
                    tui.backspace();
                    tui.drawFooter();

                case 0x1B:
                    // Esc: if streaming, cancel. Otherwise no-op (per SPEC).
                    // Note: bare Esc vs. CSI prefix is still unresolved —
                    // if the user pressed an arrow key, bytes `[A` follow.
                    // Step 3 accepts the false-positive: an arrow-key
                    // press during a stream cancels it. Fixing this needs
                    // a non-blocking peek, which hxcpp's Sys.stdin doesn't
                    // expose cleanly. Documented in JOURNAL §Step 3.
                    if (activeStream != null) {
                        activeStream.set(true);
                        if (activeHandle != null) activeHandle.kill();
                        // The reader thread will call tui.endStream /
                        // setActivity("idle") on its way out.
                    }
                    tui.drawFooter();

                default:
                    if (b >= 0x20 && b < 0x7F) {
                        tui.appendChar(String.fromCharCode(b));
                        tui.drawFooter();
                    }
            }
        }
        return 0;
    }

    // Spawn the reader thread. The thread owns the blocking curl read and
    // invokes Tui methods (mutex-guarded) as events arrive.
    //
    // Step 4: the reader also accumulates the assistant text (via a
    // closure-local StringBuf) and writes the final assistant message
    // entry on completion — whether that completion is a clean
    // message_stop, an Esc-cancellation, or an error. Exactly one
    // assistant message is written per user turn.
    //
    // Step 6: the reader thread now runs AgentLoop.run (a multi-turn
    // stream-tools-stream loop) rather than a single streamPrompt call.
    // Esc still cancels — stopFlag is shared across every turn inside
    // the loop, so setting it mid-turn aborts both the in-flight curl
    // and any future turn the loop would have issued.
    //
    // asstSeq bookkeeping: step 4 used it per-assistant-message. The
    // AgentLoop writes its own assistant + tool_* entries with its
    // own counter; the TUI path no longer needs asstSeq to agree, so
    // we only use it for the error-path fallback below.
    static function startStream(tui:Tui, prompt:String):Void {
        var key = Sys.getEnv("ANTHROPIC_API_KEY");
        if (key == null || key == "") {
            tui.emitLine("[error] ANTHROPIC_API_KEY not set");
            tui.setActivity("idle");
            tui.drawFooter();
            return;
        }

        var stopFlag = new MutableStopFlag();
        var handle   = new ProcessHandle();
        activeStream = stopFlag;
        activeHandle = handle;

        Thread.create(function() {
            var result:AgentRunResult = null;
            try {
                result = AgentLoop.run(prompt, key, session, "coder",
                    {
                        onText: function(text:String) {
                            tui.appendChunk(text);
                        },
                        onToolNotice: function(name:String, input:String) {
                            // Close the streaming line so the tool
                            // marker lands on its own row in scrollback.
                            tui.endStream();
                            var summary = input;
                            if (summary.length > 80) summary = summary.substr(0, 77) + "...";
                            tui.emitLine("  [tool] " + name + " " + summary);
                            tui.setActivity(name + "(...)");
                            tui.drawFooter();
                        },
                        onToolResult: function(name:String, tr:ToolResult) {
                            var tag = tr.isError ? "error" : "ok";
                            tui.emitLine("  [tool] " + name + " -> " + tag + " (" + tr.content.length + " bytes)");
                            tui.setActivity("streaming");
                            tui.drawFooter();
                        },
                        onTurnStart: function(turnIndex:Int) {
                            tui.setActivity("streaming");
                            tui.drawFooter();
                        },
                        onTurnEnd: function(turnIndex:Int, stopReason:String) {
                            tui.endStream();
                        },
                        onError: function(msg:String) {
                            tui.endStream();
                            tui.emitLine("[error] " + msg);
                        }
                    },
                    stopFlag, handle
                );
                tui.endStream();
                if (result != null) {
                    tui.addTokens(result.tokensIn + result.tokensOut);
                    tui.emitLine("[usage] input=" + result.tokensIn
                        + " output=" + result.tokensOut
                        + " turns=" + result.turns
                        + " tool_calls=" + result.toolCalls);
                }
            } catch (e:Dynamic) {
                try { tui.endStream(); } catch (_:Dynamic) {}
                try { tui.emitLine("[error] reader thread: " + Std.string(e)); } catch (_:Dynamic) {}
                // Session log fallback — AgentLoop writes its own
                // assistant entry per turn, but if the exception
                // landed outside the loop we'd have nothing. Write a
                // stub error entry so the JSONL stays coherent.
                if (session != null) {
                    try {
                        var id = session.id + "-a" + (++asstSeq) + "e";
                        session.append(Entries.assistantMessage(
                            id, "coder", "", false, 0, 0, 0, "error"));
                    } catch (_:Dynamic) {}
                }
            }

            tui.setActivity("idle");
            tui.drawFooter();
            activeStream = null;
            activeHandle = null;
        });
    }
}
