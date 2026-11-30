// tinyagent-haxe entry point: flag parsing, the headless modes, and the plain
// line REPL (SPEC §Terminal interaction).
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
            out.endTurn(result.stopReason);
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

// Writes a turn to stdout in the SPEC's transcript format. Color only when
// stdout is a terminal and NO_COLOR is unset or empty; `--prompt` never
// colors.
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

    // `[<agent>] ` opens each assistant text block.
    public function sink(agent:String):AgentSink {
        segmentStart = true;
        return {
            onText: function(t) {
                if (segmentStart) write(paint("36", "[" + agent + "]") + " ");
                segmentStart = false;
                write(t);
                midLine = !StringTools.endsWith(t, "\n");
            },
            onToolCall: function(name, input) line(paint("2", "  ⊙ " + name + "(" + argSummary(name, input) + ")")),
            onToolResult: function(_, tr) line(paint(tr.isError ? "31" : "2", "    → " + resultSummary(tr))),
            onDelegateStart: function(to, brief) {
                var b = StringTools.replace(StringTools.replace(brief, "\r", " "), "\n", " ");
                line(paint("35", "  ∘ delegate(" + to + ", \"" + (b.length > 60 ? b.substr(0, 60) : b) + "\")"));
            },
            onDelegateEnd: function(tr) {
                line(tr.isError ? paint("31", "  ∘ delegate → " + resultSummary(tr))
                    : paint("35", "  ∘ delegate → " + tr.content.length + " chars"));
            },
            onError: function(msg) error(msg),
            forAgent: function(sub) {
                var s = sink(sub);
                segmentStart = true;
                return s;
            }
        };
    }

    // `error: <message>` in the transcript.
    public function error(msg:String):Void {
        line(paint("31", "error: " + msg));
    }

    public function endTurn(stopReason:String):Void {
        newline();
        if (stopReason == "cancelled") write(paint("33", "[cancelled]") + "\n");
        else if (stopReason == "loop_cap") error("stopped after " + AgentLoop.MAX_ROUND_TRIPS + " model round-trips");
    }

    public function newline():Void {
        if (midLine) write("\n");
        midLine = false;
    }

    // A whole line, after any open text; the next text opens a new block.
    function line(s:String):Void {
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
        if (tr.isError) return "error: " + clip(StringTools.trim(tr.content).split("\n")[0], 80);
        return "ok";
    }

    // Newlines become spaces; longer than `n` → `n-1` chars and `…`.
    public static function clip(s:String, n:Int):String {
        s = StringTools.replace(StringTools.replace(s, "\r", ""), "\n", " ");
        return s.length > n ? s.substr(0, n - 1) + "…" : s;
    }
}

// The interactive loop: status line, `> ` prompt, one line per turn.
// Ctrl-D (EOF), `/exit` or `/quit` exits; SIGINT cancels a running turn, and
// at the idle prompt exits like Ctrl-D.
class Repl {
    static final COMMANDS = [
        "/help   list these commands",
        "/exit   exit (same as Ctrl-D)",
        "/quit   exit (same as Ctrl-D)"
    ];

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
        var cancel = Interrupt.shared;
        cancel.trap(function() {
            Sys.stdout().writeString("\n");
            Sys.stdout().flush();
            Posix.quickExit(0);
        });

        // The status line is always the first line printed; a resumed
        // session's replay follows it.
        var used = SessionLog.lastContext(entries, spec.agent);
        var showStatus = true;
        if (entries.length > 0) {
            Sys.stdout().writeString(out.paint("2", statusLine(spec, used)) + "\n");
            replay(out, entries);
            showStatus = false;
        }
        var keysChecked = false;
        var stdin = Sys.stdin();
        while (true) {
            if (showStatus) Sys.stdout().writeString(out.paint("2", statusLine(spec, used)) + "\n");
            showStatus = true;
            Sys.stdout().writeString(out.paint("1", ">") + " ");
            Sys.stdout().flush();
            var line = try stdin.readLine() catch (_:Eof) null;
            if (line == null) {
                Sys.stdout().writeString("\n");
                break;
            }
            line = StringTools.trim(line);
            if (line == "") continue;
            if (StringTools.startsWith(line, "/")) {
                switch (line) {
                    case "/exit" | "/quit": break;
                    case "/help": Sys.stdout().writeString(COMMANDS.join("\n") + "\n");
                    default: Sys.stdout().writeString("unknown command: " + line + "  (try /help)\n");
                }
                continue;
            }

            // First submit: keys before anything is written.
            if (!keysChecked) {
                try Providers.checkKeys() catch (e:MissingKey) return Main.missingKey(e);
                keysChecked = true;
            }
            if (log == null) {
                log = try Main.openSession(spec, null) catch (e:Dynamic) {
                    Sys.stderr().writeString("tinyagent-haxe: session log: " + Std.string(e) + "\n");
                    return 1;
                };
            }
            cancel.begin();
            Main.runTurn(spec, log, line, out);
            cancel.end();
            used = SessionLog.lastContext(log.entries(), spec.agent);
        }
        if (log != null) log.close();
        return 0;
    }

    // `~/code/foo · coder · gpt-6-luna · 12.3k/1M`
    static function statusLine(spec:ModelSpec, used:Int):String {
        var dir = Main.cwd();
        var home = SessionPaths.home();
        if (home != "." && (dir == home || StringTools.startsWith(dir, home + "/"))) dir = "~" + dir.substr(home.length);
        return dir + " · " + spec.agent + " · " + spec.model + " · " + tokens(used) + "/" + tokens(Providers.contextWindow());
    }

    static function tokens(n:Int):String {
        inline function short(v:Float, unit:String) {
            var s = Std.string(Math.round(v * 10) / 10);
            return (StringTools.endsWith(s, ".0") ? s.substr(0, s.length - 2) : s) + unit;
        }
        return n >= 1000000 ? short(n / 1000000, "M") : n >= 1000 ? short(n / 1000, "k") : Std.string(n);
    }

    // Prior turns into scrollback, prefixed `~`.
    static function replay(out:Output, entries:Array<Dynamic>):Void {
        for (e in entries) {
            switch ((e.type : String)) {
                case "message":
                    var blocks:Array<Dynamic> = Std.isOfType(e.content, Array) ? e.content : [];
                    var text = [for (b in blocks) if (b.type == "text" && b.text != null) (b.text : String)].join("");
                    if (text == "") continue;
                    var who = e.role == "user" ? ">" : "[" + e.agent + "]";
                    Sys.stdout().writeString(out.paint("2", "~ " + who + " " + text) + "\n");
                case "tool_use":
                    Sys.stdout().writeString(out.paint("2", "~   ⊙ " + e.name + "(" + Output.argSummary(e.name, e.input) + ")") + "\n");
                case "delegate_start":
                    Sys.stdout().writeString(out.paint("2", "~   ∘ delegate(" + e.to + ", \"" + Output.clip(e.brief, 60) + "\")") + "\n");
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
