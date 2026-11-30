// tinyagent-haxe entry point: flag parsing, the headless modes, and the REPL
// (SPEC §Terminal interaction; the prompt line editor is LineEditor.hx).
//
// Everything runs on the main thread: read a line, run the agent turn,
// stream to stdout. The only other threads are the SIGINT watcher
// (Posix.Interrupt) and the bash tool's drain/watchdog threads.

import haxe.Json;
import haxe.io.Eof;
import sys.FileSystem;
import Session.SessionLog;
import Session.Entries;
import Session.SessionPaths;
import Tool.ToolResult;
import Tool.ToolTest;
import Tool.BashTool;
import AgentLoop.AgentRunResult;
import AgentLoop.AgentSink;
import LineEditor.EditResult;
import Provider.ModelSpec;
import Provider.Providers;
import Provider.MissingKey;
import Posix.Interrupt;

class Main {
    static final USAGE = "usage: tinyagent-haxe [--agent explorer|planner|coder] [--resume <id>|last] [--prompt <text>]\n"
        + "       tinyagent-haxe --debug-prompt <text> | --stream-prompt <text> | --tool-test <name> <json>\n";

    static function main():Void {
        Sys.exit(mainImpl());
    }

    static function mainImpl():Int {
        var args = Sys.args();
        // The bash tool's wrapper mode: become `bash -c` in a new process group.
        if (args.length == 2 && args[0] == BashTool.WRAPPER_FLAG) {
            Posix.execBashInOwnGroup(args[1]);
            Sys.stderr().writeString("bash: exec failed\n");
            return 127;
        }
        BashTool.selfPath = try FileSystem.fullPath(Sys.programPath()) catch (_:Dynamic) Sys.programPath();

        var flags = try Flags.parse(args) catch (msg:String) {
            Sys.stderr().writeString("tinyagent-haxe: " + msg + "\n" + USAGE);
            return 2;
        };
        if (flags.help) {
            Sys.stdout().writeString(USAGE);
            return 0;
        }
        if (flags.toolTest != null) return ToolTest.run(flags.toolTest[0], flags.toolTest[1]);

        var bad = Providers.validate();
        if (bad != null) return usageError(bad);
        if (flags.agent != null && Providers.AGENTS.indexOf(flags.agent) < 0) return usageError("--agent must be explorer, planner or coder");
        var agent = flags.agent != null ? flags.agent : "coder";

        if (flags.debugPrompt != null) return runDebugPrompt(flags.debugPrompt);
        if (flags.streamPrompt != null) return runStreamPrompt(flags.streamPrompt, Providers.resolve(agent));

        // A session keeps its agent for life: `--resume` continues with it,
        // and naming a different one is a usage error.
        var resumeId:Null<String> = null;
        if (flags.resume != null) {
            resumeId = SessionLog.resolveSessionId(flags.resume);
            if (resumeId == null) return usageError("--resume: no session matches '" + flags.resume + "'");
            var start = SessionLog.startOf(resumeId);
            var original:String = start != null && start.agent != null ? start.agent : "coder";
            if (flags.agent != null && flags.agent != original)
                return usageError('--agent $agent: session $resumeId belongs to the $original agent (no switching agents in a session)');
            agent = original;
        }
        var spec = Providers.resolve(agent);
        if (flags.prompt != null) return runPrompt(flags.prompt, spec, resumeId);
        return Repl.run(spec, resumeId);
    }

    public static function cwd():String {
        var d = try Sys.getCwd() catch (_:Dynamic) ".";
        return d.length > 1 && StringTools.endsWith(d, "/") ? d.substr(0, d.length - 1) : d;
    }

    // A resumed session continues in the directory recorded in its
    // `session_start`, when that still exists.
    public static function openSession(spec:ModelSpec, resumeId:Null<String>):SessionLog {
        if (resumeId == null) return SessionLog.create(spec.agent, spec.model);
        var log = SessionLog.open(resumeId);
        if (log.cwd != cwd() && FileSystem.isDirectory(log.cwd)) Sys.setCwd(log.cwd);
        return log;
    }

    static function usageError(msg:String):Int {
        Sys.stderr().writeString("tinyagent-haxe: " + msg + "\n");
        return 2;
    }

    public static function missingKey(e:MissingKey):Int {
        Sys.stderr().writeString("tinyagent-haxe: " + e.variable + " not set\n");
        return 2;
    }

    // ---- --debug-prompt: one non-streaming request, no session file ----------

    static function runDebugPrompt(prompt:String):Int {
        var spec = Providers.resolve("coder");
        var key = try Providers.apiKey(spec.wire) catch (e:MissingKey) return missingKey(e);
        try {
            var tools = AgentLoop.toolsFor("coder");
            var messages:Array<Dynamic> = [{ role: "user", content: [{ type: "text", text: prompt }] }];
            var system = AgentLoop.Prompts.render("coder", spec.model, tools, cwd(), Session.Git.currentBranch(), "none");
            var resp = Provider.complete(spec, key, system, messages, tools);
            Sys.stderr().writeString(resp + "\n");
            return 0;
        } catch (e:Dynamic) {
            Sys.stderr().writeString("tinyagent-haxe: provider error: " + Std.string(e) + "\n");
            return 1;
        }
    }

    // ---- --stream-prompt: streaming, no tools, no system prompt, no session --

    static function runStreamPrompt(prompt:String, spec:ModelSpec):Int {
        var key = try Providers.apiKey(spec.wire) catch (e:MissingKey) return missingKey(e);
        var out = Sys.stdout();
        out.writeString("[user] " + prompt + "\n");
        var failed = false;
        var usage:Provider.Usage = { inTok: 0, outTok: 0, cacheRead: 0 };
        var messages:Array<Dynamic> = [{ role: "user", content: [{ type: "text", text: prompt }] }];
        Provider.stream(spec, key, null, messages, [], Provider.MAX_TOKENS, {
            onChunk: function(t) {
                out.writeString(t);
                out.flush();
            },
            onToolStart: function(_, _) {},
            onToolStop: function(_, _, _) {},
            onStop: function(_, u) usage = u,
            onError: function(msg) {
                failed = true;
                Sys.stderr().writeString("tinyagent-haxe: " + msg + "\n");
            }
        }, Interrupt.shared, function(_) {});
        if (failed) return 1;
        out.writeString("\n");
        Sys.stderr().writeString("[usage] input=" + usage.inTok + " output=" + usage.outTok + "\n");
        return 0;
    }

    // ---- --prompt: one headless turn ------------------------------------------

    static function runPrompt(prompt:String, spec:ModelSpec, resumeId:Null<String>):Int {
        // Keys first: a missing key must leave no session file behind.
        try Providers.checkKeys() catch (e:MissingKey) return missingKey(e);
        var log = try openSession(spec, resumeId) catch (e:Dynamic) {
            Sys.stderr().writeString("tinyagent-haxe: session log: " + Std.string(e) + "\n");
            return 1;
        };
        Sys.stderr().writeString("session: " + log.path + "\n");

        var cancel = Interrupt.shared;
        cancel.trap(function() {});
        cancel.begin();
        var result = runTurn(spec, log, prompt, new Output(false));
        cancel.end();
        log.close();
        if (result == null) return 1;
        Sys.stderr().writeString("[usage] input=" + result.tokensIn + " output=" + result.tokensOut
            + " turns=" + result.turns + " tool_calls=" + result.toolCalls
            + " stop=" + result.stopReason + "\n");
        return result.stopReason == "end_turn" ? 0 : 1;
    }

    // Appends the user message and runs the agent loop; null on a log or
    // runtime failure (already reported).
    public static function runTurn(spec:ModelSpec, log:SessionLog, prompt:String, out:Output):Null<AgentRunResult> {
        try {
            log.append(Entries.userMessage(spec.agent, prompt));
            var result = AgentLoop.run(spec, log, out.sink(spec.agent), Interrupt.shared);
            out.endTurn(result);
            return result;
        } catch (e:MissingKey) {
            out.error(e.variable + " not set");
        } catch (e:haxe.Exception) {
            out.error(e.message);
        } catch (e:Dynamic) {
            out.error(Std.string(e));
        }
        return null;
    }
}

// Writes a turn to stdout in the SPEC's transcript format (§Transcript
// format, §Colors). Color only when stdout is a terminal and NO_COLOR is
// unset or empty; `--prompt` never colors. Each styled item is one SGR span
// closed before the line ends; leading indentation stays unstyled.
class Output {
    var color:Bool;
    var midLine = false;
    var segmentStart = true;

    public function new(color:Bool) {
        this.color = color;
    }

    public static function colorWanted():Bool {
        var nc = Sys.getEnv("NO_COLOR");
        return (nc == null || nc == "") && Posix.isTty(1);
    }

    public function paint(code:String, s:String):String
        return color ? "\x1b[" + code + "m" + s + "\x1b[0m" : s;

    public static function agentColor(agent:String):String
        return switch (agent) {
            case "planner": "1;33";
            case "explorer": "1;35";
            default: "1;36";
        };

    // `[<agent>] ` opens each assistant text block.
    public function sink(agent:String):AgentSink {
        segmentStart = true;
        return {
            onText: function(t) {
                if (segmentStart) write(paint(agentColor(agent), "[" + agent + "]") + " ");
                segmentStart = false;
                write(t);
                midLine = !StringTools.endsWith(t, "\n");
            },
            onToolCall: function(name, input) line(toolCallLine(name, input)),
            onToolResult: function(_, tr) line(resultLine(resultSummary(tr))),
            onDelegateStart: function(to, brief) line(delegateStartLine(to, brief)),
            onDelegateEnd: function(tr) {
                var end = if (tr.content == AgentLoop.CANCELLED) "cancelled"
                    else if (tr.isError) "error: " + firstLine(tr.content)
                    else tr.content.length + " chars";
                line("  " + paint("35", "∘ delegate → " + end));
            },
            forAgent: function(sub) {
                var s = sink(sub);
                segmentStart = true;
                return s;
            }
        };
    }

    public function toolCallLine(name:String, input:Dynamic):String
        return "  " + paint("33", "⊙ " + name + "(" + argSummary(name, input) + ")");

    public function resultLine(summary:String):String
        return "    " + paint(StringTools.startsWith(summary, "error:") ? "31" : "90", "→ " + summary);

    public function delegateStartLine(to:String, brief:String):String {
        var b = StringTools.replace(StringTools.replace(brief, "\r", " "), "\n", " ");
        return "  " + paint("35", "∘ delegate(" + to + ", \"" + (b.length > 60 ? b.substr(0, 60) : b) + "\")");
    }

    // `error: <message>` in the transcript, on a fresh line.
    public function error(msg:String):Void {
        line(paint("31", "error: " + msg));
    }

    public function endTurn(result:AgentRunResult):Void {
        newline();
        switch (result.stopReason) {
            case "cancelled": write(paint("33", "[cancelled]") + "\n");
            case "loop_cap": error("stopped after " + AgentLoop.MAX_ROUND_TRIPS + " model round-trips");
            case "error" if (result.error != null): error(result.error);
            default:
        }
    }

    public function newline():Void {
        if (midLine) write("\n");
        midLine = false;
    }

    // A whole line, after any open text; the next text opens a new block.
    public function line(s:String):Void {
        newline();
        write(s + "\n");
        segmentStart = true;
    }

    function write(s:String):Void {
        Sys.stdout().writeString(s);
        Sys.stdout().flush();
    }

    // SPEC §Transcript format → argument summary.
    public static function argSummary(name:String, input:Dynamic):String {
        inline function field(f:String):Dynamic return input == null ? null : Reflect.field(input, f);
        inline function str(f:String):String {
            var v:Dynamic = field(f);
            return v == null ? "" : Std.isOfType(v, String) ? v : Json.stringify(v);
        }
        var s = switch (name) {
            case "bash": str("command");
            case "read" | "write": str("path");
            case "grep": str("pattern") + (field("path") != null ? " in " + str("path") : "");
            case "read_history":
                field("expand_index") != null ? "expand " + str("expand_index")
                    : (field("offset") != null ? str("offset") : "0") + "+" + (field("limit") != null ? str("limit") : "20");
            case "task_create": str("title");
            case "task_update": str("id") + " " + (field("status") != null ? str("status") : "text");
            case "task_list" | "task_get_active": "";
            default: input == null ? "" : Json.stringify(input);
        };
        return clip(s, 80);
    }

    // SPEC §Transcript format → result summary.
    public static function resultSummary(tr:ToolResult):String {
        if (tr.content == AgentLoop.CANCELLED) return "cancelled";
        if (tr.summary != null) return tr.summary;
        if (tr.isError) return "error: " + firstLine(tr.content);
        return "ok";
    }

    // The same summary rebuilt from a logged tool_result (resume replay),
    // where the tool's own summary was not stored.
    public static function loggedSummary(name:String, content:String, isError:Bool):String {
        if (content == AgentLoop.CANCELLED) return "cancelled";
        switch (name) {
            case "bash":
                var cut = content.lastIndexOf("\n", content.length - 2);
                var trailer = StringTools.trim(content.substr(cut + 1));
                var body = content.substr(0, cut + 1);
                if (StringTools.startsWith(trailer, "exit=")) return trailer + " · " + lineCount(body) + " lines";
                if (StringTools.startsWith(trailer, "killed after")) return trailer;
            case _ if (isError):
                return "error: " + firstLine(content);
            case "read": return lineCount(content) + " lines";
            case "write":
                var n:Dynamic = try Json.parse(content).bytes_written catch (_:Dynamic) null;
                if (n != null) return Std.string(n) + " bytes";
            case "grep":
                var k = lineCount(content);
                return k == 0 ? "no matches" : k + " matches";
            case "read_history": return lineCount(content) + " entries";
            default:
        }
        return isError ? "error: " + firstLine(content) : "ok";
    }

    // `\n` count, plus one for a non-empty last line without one.
    public static function lineCount(s:String):Int {
        var n = s.split("\n").length - 1;
        return s.length > 0 && !StringTools.endsWith(s, "\n") ? n + 1 : n;
    }

    static function firstLine(s:String):String
        return clip(StringTools.trim(s).split("\n")[0], 80);

    // Newlines become spaces; longer than `n` → `n-1` chars and `…`.
    public static function clip(s:String, n:Int):String {
        s = StringTools.replace(StringTools.replace(s, "\r", ""), "\n", " ");
        return s.length > n ? s.substr(0, n - 1) + "…" : s;
    }
}

// The interactive loop: status line, `> ` prompt, one line per turn.
// With a terminal on both stdin and stdout the prompt is the LineEditor;
// otherwise plain lines are read (pipes, the smoke test), and SIGINT at the
// idle read exits 0. `/exit`, `/quit` or Ctrl-D (EOF) exits 0.
class Repl {
    static final COMMANDS = ["/help", "/exit", "/quit"];

    public static function run(spec:ModelSpec, resumeId:Null<String>):Int {
        var out = new Output(Output.colorWanted());
        var log:Null<SessionLog> = null;
        var entries:Array<Dynamic> = [];
        if (resumeId != null) {
            log = try Main.openSession(spec, resumeId) catch (e:Dynamic) {
                Sys.stderr().writeString("tinyagent-haxe: session log: " + Std.string(e) + "\n");
                return 1;
            };
            entries = log.entries();
        }
        var used = SessionLog.lastContext(entries, spec.agent);
        var status = () -> statusLine(spec, used);
        var editor = LineEditor.available() ? new LineEditor(out.paint, status) : null;

        var cancel = Interrupt.shared;
        cancel.trap(editor != null ? function() {} : function() {
            Sys.stdout().writeString("\n");
            Sys.stdout().flush();
            Posix.quickExit(0);
        });

        // The status line is always the first line printed; a resumed
        // session's replay follows it.
        Sys.stdout().writeString(out.paint("90", status()) + "\n");
        replay(out, entries, spec.agent);
        var keysChecked = false;
        var code = 0;
        while (true) {
            var line = editor != null ? switch (editor.read()) {
                case Line(text): text;
                case Eof: null;
            } : plainLine(out);
            if (line == null) break;
            line = StringTools.trim(line);
            if (line == "") continue;
            if (StringTools.startsWith(line, "/")) {
                switch (line) {
                    case "/exit" | "/quit": break;
                    case "/help": Sys.stdout().writeString(COMMANDS.join("\n") + "\n");
                    default: Sys.stdout().writeString("unknown command: " + line + "  (try /help)\n");
                }
                Sys.stdout().flush();
                continue;
            }

            // First submit: keys before anything is written.
            if (!keysChecked) {
                try Providers.checkKeys() catch (e:MissingKey) {
                    code = Main.missingKey(e);
                    break;
                }
                keysChecked = true;
            }
            if (log == null) {
                log = try Main.openSession(spec, null) catch (e:Dynamic) {
                    Sys.stderr().writeString("tinyagent-haxe: session log: " + Std.string(e) + "\n");
                    code = 1;
                    break;
                };
            }
            cancel.begin();
            Main.runTurn(spec, log, line, out);
            cancel.end();
            used = SessionLog.lastContext(log.entries(), spec.agent);
            Sys.stdout().writeString(out.paint("90", status()) + "\n");
        }
        Sys.stdout().flush();
        Posix.restoreTerminal();
        if (log != null) log.close();
        return code;
    }

    // Without a terminal: `> `, then a cooked line; null at EOF.
    static function plainLine(out:Output):Null<String> {
        Sys.stdout().writeString(out.paint("1", "> "));
        Sys.stdout().flush();
        var line = try Sys.stdin().readLine() catch (_:Eof) null;
        if (line == null) {
            Sys.stdout().writeString("\n");
            Sys.stdout().flush();
        }
        return line;
    }

    // `~/code/foo · coder · gpt-6-luna · 12.3k/1M`
    static function statusLine(spec:ModelSpec, used:Int):String {
        var dir = Main.cwd();
        var home = SessionPaths.home();
        if (home != "." && (dir == home || StringTools.startsWith(dir, home + "/"))) dir = "~" + dir.substr(home.length);
        return dir + " · " + spec.agent + " · " + spec.model + " · " + tokens(used) + "/" + tokens(Providers.contextWindow());
    }

    // `0`, `999`, `1k`, `1.2k`, `12.3k`, `1M`, `1.5M` (round half up).
    public static function tokens(n:Int):String {
        inline function short(unit:Float, suffix:String):String {
            var tenths = Math.ffloor((n * 10.0 + unit / 2) / unit);
            var whole = Math.ffloor(tenths / 10);
            var frac = Std.int(tenths - whole * 10);
            return Std.string(Std.int(whole)) + (frac == 0 ? "" : "." + frac) + suffix;
        }
        return n >= 1000000 ? short(1000000, "M") : n >= 1000 ? short(1000, "k") : Std.string(n);
    }

    // Prior turns of a resumed session, in the transcript format. Entries
    // inside a delegate span keep the sub-agent's own prefix.
    static function replay(out:Output, entries:Array<Dynamic>, agent:String):Void {
        var calls = new Map<String, String>(); // call_id → tool name
        var midText = false;
        inline function emit(s:String) {
            if (midText) Sys.stdout().writeString("\n");
            midText = false;
            Sys.stdout().writeString(s + "\n");
        }
        for (e in entries) {
            switch ((e.type : String)) {
                case "message":
                    var blocks:Array<Dynamic> = Std.isOfType(e.content, Array) ? e.content : [];
                    var text = [for (b in blocks) if (b.type == "text" && b.text != null) (b.text : String)].join("");
                    if (text == "") continue;
                    if (e.role == "user") {
                        if (e.agent == null || e.agent == agent) emit(out.paint("1", "> ") + text);
                    } else {
                        var who:String = e.agent != null ? e.agent : agent;
                        emit(out.paint(Output.agentColor(who), "[" + who + "]") + " " + (StringTools.endsWith(text, "\n") ? text.substr(0, text.length - 1) : text));
                    }
                case "tool_use":
                    calls.set(e.call_id, e.name);
                    if (e.name != "delegate") emit(out.toolCallLine(e.name, e.input));
                case "tool_result":
                    var name = calls.get(e.call_id);
                    if (name != null && name != "delegate")
                        emit(out.resultLine(Output.loggedSummary(name, Std.string(e.content), e.is_error == true)));
                case "delegate_start":
                    emit(out.delegateStartLine(e.to, e.brief != null ? e.brief : ""));
                case "delegate_end":
                    var summary:String = e.summary != null ? Std.string(e.summary) : "";
                    emit("  " + out.paint("35", "∘ delegate → " + (summary == AgentLoop.CANCELLED ? "cancelled" : summary.length + " chars")));
                default:
            }
        }
    }
}

// Flags: `--name value` or `--name=value`. Anything unknown is a usage error.
class Flags {
    public var help = false;
    public var agent:Null<String> = null;
    public var prompt:Null<String> = null;
    public var resume:Null<String> = null;
    public var debugPrompt:Null<String> = null;
    public var streamPrompt:Null<String> = null;
    public var toolTest:Null<Array<String>> = null;

    function new() {}

    public static function parse(args:Array<String>):Flags {
        var f = new Flags();
        var i = 0;
        while (i < args.length) {
            var a = args[i++];
            var name = a;
            var given:Null<String> = null;
            var eq = a.indexOf("=");
            if (StringTools.startsWith(a, "--") && eq > 0) {
                name = a.substr(0, eq);
                given = a.substr(eq + 1);
            }
            function value():String {
                if (given != null) return given;
                if (i >= args.length) throw name + " needs a value";
                return args[i++];
            }
            switch (name) {
                case "-h" | "--help": f.help = true;
                case "--agent": f.agent = value();
                case "--prompt": f.prompt = value();
                case "--debug-prompt": f.debugPrompt = value();
                case "--stream-prompt": f.streamPrompt = value();
                case "--resume":
                    // A bare `--resume` means `last`.
                    f.resume = given != null ? given
                        : (i < args.length && !StringTools.startsWith(args[i], "--")) ? args[i++] : "last";
                    if (f.resume == "") f.resume = "last";
                case "--tool-test":
                    var tool = value();
                    if (i >= args.length) throw "--tool-test needs <name> <json-args>";
                    f.toolTest = [tool, args[i++]];
                default:
                    throw StringTools.startsWith(a, "-") ? "unknown flag " + name : "unexpected argument '" + a + "'";
            }
        }
        return f;
    }
}
