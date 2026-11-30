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
import AgentLoop.AgentSink;
import Provider.ModelSpec;
import Provider.Providers;
import Provider.MissingKey;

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
    // The interactive agent's resolved provider + model.
    static var spec:ModelSpec = null;

    static function main():Void {
        Sys.exit(mainImpl());
    }

    static function mainImpl():Int {
        var args = Sys.args();

        // Step 5 headless mode: `--tool-test <name> <json-args>`. A pure
        // tool harness — no provider config involved.
        var tt = findToolTest(args);
        if (tt != null) return ToolTest.run(tt.name, tt.jsonArgs);

        // An unknown provider is a startup error; missing keys are not
        // (they fail at the first request).
        var bad = Providers.validate();
        if (bad != null) {
            Sys.stderr().writeString("tinyagent-haxe: " + bad + "\n");
            return 2;
        }
        var agent = parseFlag(args, "--agent");
        if (agent == null || agent == "") agent = "coder";
        if (Providers.AGENTS.indexOf(agent) < 0) {
            Sys.stderr().writeString("tinyagent-haxe: --agent must be explorer, planner or coder\n");
            return 2;
        }

        var dbg = parseFlag(args, "--debug-prompt");
        if (dbg != null) return runDebugPrompt(dbg);

        var stream = parseFlag(args, "--stream-prompt");
        if (stream != null) return runStreamPrompt(stream, Providers.resolve(agent));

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

        // Step 6 headless turn: full agent loop, optionally appended to a
        // resumed session.
        var prompt = parseFlag(args, "--prompt");
        if (prompt != null) return runPrompt(prompt, Providers.resolve(agent), resumeId);

        spec = Providers.resolve(agent);

        // Open the session log BEFORE the TUI takes over stdout, so any
        // error writing to ~/.tinyagent/sessions is printed plainly.
        try {
            session = new SessionLog(agent, spec.model, resumeId);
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
                session.append(Entries.sessionStart(session.id, cwd, agent, spec.model));
            } catch (e:Dynamic) {
                Sys.stderr().writeString("tinyagent-haxe: session log write: " + Std.string(e) + "\n");
            }
        }

        // Default: interactive TUI (step 1 + streaming on Enter).
        var tui = new Tui();
        tui.agent = agent;
        tui.model = spec.model;
        tui.tokensBudget = Providers.contextWindow();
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

    // ---- Step 2: --debug-prompt ------------------------------------------
    //
    // One non-streaming request (with tools) to the coder's resolved
    // provider/model; raw response JSON to stderr. Exit 0 / 1 (transport or
    // HTTP error) / 2 (missing key).
    static function runDebugPrompt(prompt:String):Int {
        var spec = Providers.resolve("coder");
        var key = try Providers.apiKey(spec.wire) catch (e:MissingKey) return missingKey(e);
        var log = openLog(spec, null, prompt);
        try {
            var tools = AgentLoop.toolsFor("coder");
            var messages:Array<Dynamic> = [{ role: "user", content: [{ type: "text", text: prompt }] }];
            var resp = Provider.complete(spec, key, AgentLoop.Prompts.render("coder", spec.model, tools), messages, tools);
            Sys.stderr().writeString(resp + "\n");
            closeLog(log, resp, "end_turn");
            return 0;
        } catch (e:Dynamic) {
            Sys.stderr().writeString("tinyagent-haxe: provider error: " + Std.string(e) + "\n");
            closeLog(log, "", "error");
            return 1;
        }
    }

    // ---- Step 3: --stream-prompt -----------------------------------------
    //
    // stdout: `[user] <prompt>`, then text deltas as they arrive. stderr:
    // `[usage] input=<n> output=<m>`. No tools, no system prompt.
    static function runStreamPrompt(prompt:String, spec:ModelSpec):Int {
        var key = try Providers.apiKey(spec.wire) catch (e:MissingKey) return missingKey(e);
        var log = openLog(spec, null, prompt);

        Sys.stdout().writeString("[user] " + prompt + "\n");
        Sys.stdout().flush();

        var failed = false;
        var usage:Provider.Usage = { inTok: 0, outTok: 0, cacheRead: 0 };
        var stopReason = "end_turn";
        var text = new StringBuf();
        var messages:Array<Dynamic> = [{ role: "user", content: [{ type: "text", text: prompt }] }];
        Provider.stream(spec, key, null, messages, [], {
            onChunk: function(t) {
                text.add(t);
                Sys.stdout().writeString(t);
                Sys.stdout().flush();
            },
            onToolStart: function(_, _) {},
            onToolStop: function(_, _, _) {},
            onStop: function(sr, u) { stopReason = sr; usage = u; },
            onError: function(msg) {
                failed = true;
                Sys.stderr().writeString("tinyagent-haxe: " + msg + "\n");
            }
        }, new MutableStopFlag(), function(_) {});

        if (failed) {
            closeLog(log, text.toString(), "error");
            return 1;
        }
        Sys.stdout().writeString("\n");
        Sys.stdout().flush();
        Sys.stderr().writeString("[usage] input=" + usage.inTok + " output=" + usage.outTok + "\n");
        if (log != null) {
            try {
                log.append(Entries.assistantMessage(log.id + "-a1", spec.agent, text.toString(),
                    true, usage.inTok, usage.outTok, usage.cacheRead, stopReason));
                log.recordUsage(usage.inTok, usage.outTok, usage.cacheRead);
            } catch (_:Dynamic) {}
            try log.close() catch (_:Dynamic) {}
        }
        return 0;
    }

    // ---- Step 6: --prompt (headless turn) --------------------------------
    //
    // One user turn through the full agent loop. stdout: assistant text;
    // stderr: tool markers, `[usage] …`, and `session: <path>`. Exit 0 on
    // end_turn, 1 otherwise (provider/transport error, cancel, caps), 2 on
    // missing key. With --resume the turn is appended to that session —
    // whichever provider produced it.
    static function runPrompt(prompt:String, spec:ModelSpec, resumeId:Null<String>):Int {
        var log = openLog(spec, resumeId, prompt);
        if (log != null) Sys.stderr().writeString("session: " + log.path + "\n");

        var result:AgentRunResult;
        try {
            result = AgentLoop.run(spec, prompt, log, {
                onText: function(text) {
                    Sys.stdout().writeString(text);
                    Sys.stdout().flush();
                },
                onToolNotice: function(name, input) {
                    Sys.stdout().writeString("\n  ⊙ " + name + "(" + clip(input, 160) + ")\n");
                    Sys.stdout().flush();
                },
                onToolResult: function(name, tr) {
                    Sys.stdout().writeString("  → " + (tr.isError ? "error: " + clip(tr.content, 160) : tr.content.length + " bytes") + "\n");
                    Sys.stdout().flush();
                },
                onTurnStart: function(_) {},
                onTurnEnd: function(_, _) {},
                onError: function(msg) Sys.stderr().writeString("tinyagent-haxe: " + msg + "\n")
            }, new MutableStopFlag(), new ProcessHandle());
        } catch (e:MissingKey) {
            if (log != null) try log.close() catch (_:Dynamic) {}
            return missingKey(e);
        }

        Sys.stdout().writeString("\n");
        Sys.stdout().flush();
        Sys.stderr().writeString("[usage] input=" + result.tokensIn + " output=" + result.tokensOut
            + " turns=" + result.turns + " tool_calls=" + result.toolCalls
            + " stop=" + result.stopReason + "\n");
        if (log != null) try log.close() catch (_:Dynamic) {}
        return result.stopReason == "end_turn" ? 0 : 1;
    }

    // Opens (or resumes) a session and records the user message. Logging is
    // best-effort for the headless modes: null when the log can't be opened.
    static function openLog(spec:ModelSpec, resumeId:Null<String>, prompt:String):Null<SessionLog> {
        var log = try new SessionLog(spec.agent, spec.model, resumeId) catch (_:Dynamic) null;
        if (log == null) return null;
        try {
            if (resumeId == null) {
                var cwd = try Sys.getCwd() catch (_:Dynamic) ".";
                log.append(Entries.sessionStart(log.id, cwd, spec.agent, spec.model));
            }
            log.setLastAgentModel(spec.agent, spec.model);
            log.append(Entries.userMessage(log.id + "-u" + Std.int(Sys.time()), spec.agent, prompt));
        } catch (_:Dynamic) {}
        return log;
    }

    static function closeLog(log:Null<SessionLog>, text:String, stopReason:String):Void {
        if (log == null) return;
        try log.append(Entries.assistantMessage(log.id + "-a1", log.meta.lastAgent, text, false, 0, 0, 0, stopReason)) catch (_:Dynamic) {}
        try log.close() catch (_:Dynamic) {}
    }

    static function missingKey(e:MissingKey):Int {
        Sys.stderr().writeString("tinyagent-haxe: " + e.variable + " not set\n");
        return 2;
    }

    static function clip(s:String, n:Int):String {
        s = StringTools.replace(s, "\n", " ");
        return s.length > n ? s.substr(0, n - 3) + "..." : s;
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
                            session.append(Entries.userMessage(session.id + "-u" + (++userSeq) + "-" + Std.int(Sys.time()), spec.agent, text));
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
        var stopFlag = new MutableStopFlag();
        var handle   = new ProcessHandle();
        activeStream = stopFlag;
        activeHandle = handle;

        Thread.create(function() {
            var result:AgentRunResult = null;
            try {
                result = AgentLoop.run(spec, prompt, session,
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
            } catch (e:MissingKey) {
                tui.emitLine("[error] " + e.variable + " not set");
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
                            id, spec.agent, "", false, 0, 0, 0, "error"));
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
