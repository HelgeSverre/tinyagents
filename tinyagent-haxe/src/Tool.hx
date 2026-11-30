// Tool catalog (SPEC §Tool catalog): read, write, bash, grep here;
// read_history in Recall.hx, task_* in TaskBoard.hx, delegate's schema here
// (its run lives in AgentLoop, which owns the sub-agent loop). Each tool is a
// `Tool` record (name, description, JSON Schema, run); the registry is a map,
// and an agent's toolset is a list of names.
//
// Inputs arrive as decoded JSON (`Dynamic`); each tool pulls its fields
// through `Args`, which normalises hxcpp's Float-for-every-number decoding.
// Schemas are `DynamicAccess` trees: JSON Schema's `required` arrays and
// per-field `default`s read worse as anon-object literals.

import haxe.DynamicAccess;
import haxe.Json;
import haxe.io.Bytes;
import haxe.io.Eof;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;
import sys.thread.Lock;
import sys.thread.Mutex;
import sys.thread.Thread;
import Posix.Interrupt;

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

// SPEC §Architectural contracts shape. Anon-struct typedef so callers can
// build one with `{content: ..., isError: false, truncated: false, originalBytes: 0}`
// without `new`.
typedef ToolResult = {
    var content       : String;
    var isError       : Bool;
    var truncated     : Bool;
    var originalBytes : Int;
    // The transcript's `→ <result summary>` (SPEC §Transcript format); the
    // printer falls back to `error: <first line>` for errors without one.
    @:optional var summary : String;
};

// Tool contract. `inputSchema` is a JSON-Schema-shaped tree (anon object
// or DynamicAccess) that `haxe.Json.stringify` renders into the shape
// providers expect in their `tools: [...]` field.
//
// `run(input)`: `input` is Dynamic — callers either hand-build anon
// objects or decode JSON from the provider. Implementations do their own
// field extraction + validation.
typedef Tool = {
    var name        : String;
    var description : String;
    var inputSchema : Dynamic;
    var run         : Dynamic -> ToolResult;
};

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

class Registry {
    static var _tools:Map<String, Tool> = null;

    // Lazy init — first `get` / `all` call builds the map. Cheap but
    // defers any FileSystem.stat / Process spawn cost until actually
    // needed.
    public static function all():Map<String, Tool> {
        if (_tools == null) _tools = build();
        return _tools;
    }

    public static function get(name:String):Null<Tool> {
        return all().get(name);
    }

    public static function names():Array<String> {
        var a:Array<String> = [];
        for (k in all().keys()) a.push(k);
        a.sort(Reflect.compare);
        return a;
    }

    static function build():Map<String, Tool> {
        var m:Map<String, Tool> = new Map();
        for (t in [ReadTool.spec(), WriteTool.spec(), BashTool.spec(), GrepTool.spec(),
                   Recall.spec(), DelegateTool.spec()].concat(TaskBoard.specs()))
            m.set(t.name, t);
        return m;
    }

    // Serialize a tool's schema to JSON. Exposed for the --tool-test
    // flag and (step 6) the agent loop's request builder.
    public static function schemaJson(name:String):String {
        var t = get(name);
        if (t == null) return "null";
        return Json.stringify(t.inputSchema);
    }
}

// ---------------------------------------------------------------------------
// Helpers shared across tools
// ---------------------------------------------------------------------------

// Build a {type, description} property entry. Dynamic because nested
// schemas vary (some properties have `default`, some `enum`, etc.).
class Schema {
    // Property with description.
    public static function prop(type:String, description:String):DynamicAccess<Dynamic> {
        var p = new DynamicAccess<Dynamic>();
        p.set("type", type);
        p.set("description", description);
        return p;
    }

    // Property with description + default.
    public static function propWithDefault(type:String, description:String, def:Dynamic):DynamicAccess<Dynamic> {
        var p = prop(type, description);
        p.set("default", def);
        return p;
    }

    public static function stringEnum(description:String, values:Array<String>):DynamicAccess<Dynamic> {
        var p = prop("string", description);
        p.set("enum", values);
        return p;
    }

    public static function stringArray(description:String):DynamicAccess<Dynamic> {
        var p = prop("array", description);
        p.set("items", { type: "string" });
        return p;
    }

    // Top-level object schema.
    public static function obj(description:String, properties:DynamicAccess<Dynamic>, required:Array<String>):DynamicAccess<Dynamic> {
        var root = new DynamicAccess<Dynamic>();
        root.set("type", "object");
        root.set("description", description);
        root.set("properties", properties);
        root.set("required", required);
        // Forbid extra fields so a stray provider-injected key surfaces
        // as a schema violation rather than being silently ignored.
        root.set("additionalProperties", false);
        return root;
    }
}

// Tiny ToolResult constructors — keeps call sites readable without a
// helper class per variant.
class Results {
    public static inline function ok(content:String, truncated:Bool = false, originalBytes:Int = 0):ToolResult {
        if (originalBytes == 0) originalBytes = content.length;
        return { content: content, isError: false, truncated: truncated, originalBytes: originalBytes };
    }

    public static inline function error(msg:String):ToolResult {
        return { content: msg, isError: true, truncated: false, originalBytes: msg.length };
    }
}

// Optional-int extractor. `input.offset` etc. may be absent / null / a
// float (Json.parse yields Float for any number on hxcpp). Normalize.
class Args {
    public static function getString(input:Dynamic, name:String, required:Bool = false):Null<String> {
        if (input == null) {
            if (required) throw "missing field: " + name;
            return null;
        }
        var v:Dynamic = Reflect.field(input, name);
        if (v == null) {
            if (required) throw "missing field: " + name;
            return null;
        }
        if (!Std.isOfType(v, String)) throw "field " + name + " must be a string";
        return cast v;
    }

    // Always returns a concrete Int — callers pass the default explicitly
    // so we avoid Null<Int> → Int unboxing ambiguity on hxcpp.
    public static function getInt(input:Dynamic, name:String, defaultValue:Int):Int {
        if (input == null) return defaultValue;
        var v:Dynamic = Reflect.field(input, name);
        if (v == null) return defaultValue;
        if (Std.isOfType(v, Int)) return cast v;
        if (Std.isOfType(v, Float)) return Std.int(cast v);
        throw "field " + name + " must be an integer";
    }

    public static function getStringArray(input:Dynamic, name:String):Null<Array<String>> {
        var v:Dynamic = input == null ? null : Reflect.field(input, name);
        if (v == null) return null;
        if (!Std.isOfType(v, Array)) throw "field " + name + " must be an array of strings";
        return [for (x in (v : Array<Dynamic>)) Std.string(x)];
    }

    public static function getBool(input:Dynamic, name:String, defaultValue:Bool = false):Bool {
        if (input == null) return defaultValue;
        var v:Dynamic = Reflect.field(input, name);
        if (v == null) return defaultValue;
        if (Std.isOfType(v, Bool)) return cast v;
        throw "field " + name + " must be a boolean";
    }
}

// ---------------------------------------------------------------------------
// read
// ---------------------------------------------------------------------------
//
// `read(path, offset?, limit? = 2000)` → content of lines
// [offset .. offset+limit) joined with '\n'. Binary files rejected.
//
// SPEC §Tool catalog: "Binary files rejected with a clear error."
// Heuristic: look for a NUL byte in the first 8 KiB. Matches `git`'s
// own binary-detection rule.

class ReadTool {
    public static inline var DEFAULT_LIMIT = 2000;

    public static function spec():Tool {
        var props = new DynamicAccess<Dynamic>();
        props.set("path",   Schema.prop("string", "Absolute or relative path to the file to read."));
        props.set("offset", Schema.prop("integer", "Zero-based line offset to start reading from."));
        props.set("limit",  Schema.propWithDefault("integer", "Max number of lines to return.", DEFAULT_LIMIT));

        return {
            name: "read",
            description: "Read a UTF-8 text file with optional line offset + limit. Binary files are rejected.",
            inputSchema: Schema.obj("Input for the read tool.", props, ["path"]),
            run: run
        };
    }

    public static function run(input:Dynamic):ToolResult {
        var path:String;
        var offset:Int;
        var limit:Int;
        try {
            path   = Args.getString(input, "path", true);
            offset = Args.getInt(input, "offset", 0);
            limit  = Args.getInt(input, "limit", DEFAULT_LIMIT);
        } catch (e:Dynamic) {
            return Results.error("read: " + Std.string(e));
        }
        if (offset < 0) return Results.error("read: offset must be >= 0");
        if (limit < 0)  return Results.error("read: limit must be >= 0");

        if (!FileSystem.exists(path)) return Results.error("read: no such file: " + path);
        if (FileSystem.isDirectory(path)) return Results.error("read: is a directory: " + path);

        var originalBytes:Int = 0;
        try {
            originalBytes = FileSystem.stat(path).size;
        } catch (_:Dynamic) {
            // stat() can fail on exotic filesystems; not fatal — we'll
            // still read the content below.
        }

        // Binary detection: sniff first 8 KiB for a NUL byte. We read
        // via sys.io.File.read (Bytes) rather than getContent so we can
        // bail early without forcing a full-file slurp on e.g. a 500 MB
        // sqlite db.
        if (isProbablyBinary(path)) {
            return Results.error("read: file appears to be binary (NUL byte in first 8 KiB): " + path);
        }

        var text:String;
        try {
            text = File.getContent(path);
        } catch (e:Dynamic) {
            return Results.error("read: " + Std.string(e));
        }

        // Line split on '\n'. We preserve an implicit trailing empty
        // line if the file ends with '\n' (split behaviour matches
        // POSIX `wc -l` semantics: the trailing '\n' is a terminator,
        // not a separator, so a 3-line file has 3 entries after split
        // plus an empty final string which we drop).
        var lines = text.split("\n");
        if (lines.length > 0 && lines[lines.length - 1] == "") {
            lines.pop();
        }

        var totalLines = lines.length;
        if (offset >= totalLines) {
            return {
                content: "",
                isError: false,
                truncated: false,
                originalBytes: originalBytes,
                summary: "0 lines"
            };
        }

        var end = offset + limit;
        if (end > totalLines) end = totalLines;
        var truncated = (end < totalLines);

        var slice = lines.slice(offset, end);
        var content = slice.join("\n");
        // Restore a trailing newline so `read` output is a valid text
        // block (matches what `cat` would emit).
        if (slice.length > 0) content += "\n";

        return {
            content: content,
            isError: false,
            truncated: truncated,
            originalBytes: originalBytes,
            summary: slice.length + " lines"
        };
    }

    // First-8-KiB NUL-byte sniff. Opens the file as binary bytes so we
    // don't double-pay the UTF-8 decode cost.
    static function isProbablyBinary(path:String):Bool {
        try {
            var fin = File.read(path, true);
            var probe:Bytes;
            try {
                probe = fin.read(8192);
            } catch (_:Eof) {
                // File is smaller than 8 KiB — read what was buffered.
                try { fin.close(); } catch (_:Dynamic) {}
                return false;
            }
            try { fin.close(); } catch (_:Dynamic) {}
            for (i in 0...probe.length) {
                if (probe.get(i) == 0) return true;
            }
            return false;
        } catch (_:Dynamic) {
            return false;
        }
    }
}

// ---------------------------------------------------------------------------
// write
// ---------------------------------------------------------------------------
//
// `write(path, content)` → {bytes_written: <int>}
// - Creates parent directories (mkdir -p).
// - Overwrites without prompt (YOLO axiom).
// - Returns the JSON object shape SPEC calls out.

class WriteTool {
    public static function spec():Tool {
        var props = new DynamicAccess<Dynamic>();
        props.set("path",    Schema.prop("string", "Path to the file to create or overwrite."));
        props.set("content", Schema.prop("string", "UTF-8 string to write."));

        return {
            name: "write",
            description: "Write UTF-8 content to a file, creating parent directories. Overwrites existing files.",
            inputSchema: Schema.obj("Input for the write tool.", props, ["path", "content"]),
            run: run
        };
    }

    public static function run(input:Dynamic):ToolResult {
        var path:String;
        var content:String;
        try {
            path    = Args.getString(input, "path", true);
            content = Args.getString(input, "content", true);
        } catch (e:Dynamic) {
            return Results.error("write: " + Std.string(e));
        }

        // mkdir -p for the parent. SessionPaths.mkdirP in Session.hx already
        // implements a safe recursive create; we inline the same shape
        // here to avoid a cross-file dep from tools → session.
        var slash = path.lastIndexOf("/");
        if (slash > 0) {
            var parent = path.substr(0, slash);
            try {
                mkdirP(parent);
            } catch (e:Dynamic) {
                return Results.error("write: mkdir " + parent + ": " + Std.string(e));
            }
        }

        try {
            File.saveContent(path, content);
        } catch (e:Dynamic) {
            return Results.error("write: " + Std.string(e));
        }

        // bytes_written semantics: we report the *UTF-8 byte length*,
        // not the char length. On hxcpp, `String.length` is the
        // code-unit count which is sometimes byte-length-equivalent but
        // not always. Bytes.ofString handles the UTF-8 encoding.
        var bytesWritten = Bytes.ofString(content).length;

        var result = new DynamicAccess<Dynamic>();
        result.set("bytes_written", bytesWritten);
        return {
            content: Json.stringify(result),
            isError: false,
            truncated: false,
            originalBytes: bytesWritten,
            summary: bytesWritten + " bytes"
        };
    }

    // Private mkdir -p (duplicate of Session.SessionPaths.mkdirP to avoid
    // cross-file imports pulling the whole session module into tests).
    static function mkdirP(path:String):Void {
        if (path == null || path.length == 0) return;
        if (FileSystem.exists(path)) {
            if (FileSystem.isDirectory(path)) return;
            throw path + " exists and is not a directory";
        }
        var slash = path.lastIndexOf("/");
        if (slash > 0) {
            mkdirP(path.substr(0, slash));
        }
        try {
            FileSystem.createDirectory(path);
        } catch (e:Dynamic) {
            if (!FileSystem.exists(path)) throw e;
        }
    }
}

// ---------------------------------------------------------------------------
// bash
// ---------------------------------------------------------------------------
//
// `bash(command, timeout_s? = 120)` → stdout+stderr, truncated at 100 KiB /
// 2000 lines, then an `exit=<n>` line (or `killed after <n>s timeout`).
//
// Process group: `sys.io.Process` has no pre-exec hook, so the command runs
// through this binary in wrapper mode (`WRAPPER_FLAG`), which calls
// setpgid(0, 0), points stdin at /dev/null and execs `bash -c <command>`.
// The child's pid is therefore its process-group id. The parent also calls
// setpgid(pid, pid), the classic shell double-set, so the group exists
// whichever side runs first. On timeout or cancel the watchdog sends SIGTERM
// to the group, then SIGKILL after 2 s if output has not reached EOF.
//
// Draining: stdout on the calling thread, stderr on a second thread — reading
// one to EOF first deadlocks once the other fills its 64 KiB pipe.

class BashTool {
    public static inline var DEFAULT_TIMEOUT_S = 120;
    public static inline var MAX_BYTES         = 100 * 1024;
    public static inline var MAX_LINES         = 2000;
    public static inline var WRAPPER_FLAG      = "--internal-bash-in-own-group";
    public static inline var KILL_GRACE_S      = 2.0;

    // Absolute path of this executable, set by Main before any chdir.
    public static var selfPath:String = null;

    public static function spec():Tool {
        var props = new DynamicAccess<Dynamic>();
        props.set("command",   Schema.prop("string", "Shell command to execute via bash -c."));
        props.set("timeout_s", Schema.propWithDefault("integer", "Seconds before the process group is killed.", DEFAULT_TIMEOUT_S));

        return {
            name: "bash",
            description: "Run a shell command via bash -c (stdin is /dev/null). Captures stdout+stderr. Truncates at 100KB / 2000 lines. Kills the process group on timeout.",
            inputSchema: Schema.obj("Input for the bash tool.", props, ["command"]),
            run: run
        };
    }

    public static function run(input:Dynamic):ToolResult {
        var command:String;
        var timeoutS:Int;
        try {
            command  = Args.getString(input, "command", true);
            timeoutS = Args.getInt(input, "timeout_s", DEFAULT_TIMEOUT_S);
        } catch (e:Dynamic) {
            return Results.error("bash: " + Std.string(e));
        }
        if (timeoutS <= 0) timeoutS = DEFAULT_TIMEOUT_S;

        var p:Process = null;
        try {
            p = new Process(selfPath != null ? selfPath : Sys.programPath(), [WRAPPER_FLAG, command]);
        } catch (e:Dynamic) {
            return Results.error("bash: spawn: " + Std.string(e));
        }
        var pgid = p.getPid();
        Posix.setGroup(pgid, pgid);
        try p.stdin.close() catch (_:Dynamic) {}

        var state = new BashState();
        state.watch(pgid, timeoutS);

        var stderrDone = new Lock();
        Thread.create(function() {
            drain(p.stderr, state);
            stderrDone.release();
        });
        drain(p.stdout, state);
        stderrDone.wait();

        var code = try p.exitCode() catch (_:Dynamic) -1;
        try p.close() catch (_:Dynamic) {}
        state.finish();

        // A non-zero exit is an ordinary result (the model reads `exit=<n>`);
        // only a timeout or a cancel is an error. The agent loop replaces a
        // cancelled result with the SPEC's fixed `[cancelled by user]`.
        var trailer = switch (state.reason) {
            case TimedOut: "killed after " + timeoutS + "s timeout";
            case Cancelled: "[cancelled by user]";
            case Running: "exit=" + code;
        };
        return {
            content: state.snapshot() + trailer,
            isError: state.reason != Running,
            truncated: state.truncated,
            originalBytes: state.originalBytes,
            summary: state.reason == Running ? trailer + " · " + state.lineCount() + " lines" : trailer
        };
    }

    static function drain(from:haxe.io.Input, state:BashState):Void {
        try {
            while (true) state.addLine(from.readLine());
        } catch (_:Dynamic) {} // Eof, or the pipe closed under a kill
    }

    // The group first; if it does not exist yet, the process itself.
    public static function killGroup(pgid:Int, sig:Int):Void {
        if (!Posix.sendSignal(-pgid, sig)) Posix.sendSignal(pgid, sig);
    }
}

private enum BashEnd {
    Running;
    TimedOut;
    Cancelled;
}

// Output accumulator with the 100 KiB / 2000-line cap, shared by the stdout
// reader, the stderr thread and the watchdog.
private class BashState {
    var lock = new Mutex();
    var buf = new StringBuf();
    var lines = 0;
    var bytes = 0;
    var finished = false;
    public var truncated(default, null) = false;
    public var originalBytes(default, null) = 0;
    public var reason(default, null):BashEnd = Running;

    public function new() {}

    public function addLine(line:String):Void {
        lock.acquire();
        var lineBytes = Bytes.ofString(line).length + 1;
        originalBytes += lineBytes;
        seen++;
        if (!truncated) {
            if (lines >= BashTool.MAX_LINES || bytes + lineBytes > BashTool.MAX_BYTES) {
                truncated = true;
            } else {
                buf.add(line);
                buf.add("\n");
                lines++;
                bytes += lineBytes;
            }
        }
        lock.release();
    }

    // Lines of output seen (including any past the truncation cap).
    var seen = 0;

    public function lineCount():Int {
        lock.acquire();
        var n = seen;
        lock.release();
        return n;
    }

    public function snapshot():String {
        lock.acquire();
        var s = buf.toString();
        lock.release();
        return s;
    }

    public function finish():Void {
        lock.acquire();
        finished = true;
        lock.release();
    }

    function isFinished():Bool {
        lock.acquire();
        var f = finished;
        lock.release();
        return f;
    }

    // Polls for the deadline or a cancel; never signals after `finish`, so a
    // recycled pid is never hit.
    public function watch(pgid:Int, timeoutS:Int):Void {
        var self = this;
        Thread.create(function() {
            var deadline = Sys.time() + timeoutS;
            var why = Running;
            while (!self.isFinished()) {
                if (Interrupt.shared.get()) why = Cancelled;
                else if (Sys.time() >= deadline) why = TimedOut;
                if (why != Running) break;
                Sys.sleep(0.05);
            }
            if (why == Running) return;
            self.lock.acquire();
            self.reason = why;
            self.lock.release();
            BashTool.killGroup(pgid, Posix.TERM);
            var killAt = Sys.time() + BashTool.KILL_GRACE_S;
            while (!self.isFinished() && Sys.time() < killAt) Sys.sleep(0.05);
            if (!self.isFinished()) BashTool.killGroup(pgid, Posix.KILL);
        });
    }
}
// ---------------------------------------------------------------------------
// grep
// ---------------------------------------------------------------------------
//
// `grep(pattern, path?, glob?, case_insensitive?)` — shell out to `rg`
// first, fallback to `grep -R`. SPEC §Tool catalog.
//
// We probe `rg` availability by spawning `rg --version` on first use
// and caching the result. Cheaper than running every call through a
// try/catch retry loop. Probe runs at module init on first `grep` call
// via `RgProbe.available()`.

class GrepTool {
    public static function spec():Tool {
        var props = new DynamicAccess<Dynamic>();
        props.set("pattern",          Schema.prop("string", "Regex pattern to search for."));
        props.set("path",             Schema.prop("string", "File or directory to search (default: cwd)."));
        props.set("glob",             Schema.prop("string", "Glob filter for file paths (passed to --glob)."));
        props.set("case_insensitive", Schema.propWithDefault("boolean", "Case-insensitive match.", false));

        return {
            name: "grep",
            description: "Search for a regex pattern using ripgrep (fallback: grep -R). Respects .gitignore when rg is available.",
            inputSchema: Schema.obj("Input for the grep tool.", props, ["pattern"]),
            run: run
        };
    }

    public static function run(input:Dynamic):ToolResult {
        var pattern:String;
        var path:String;
        var glob:String;
        var caseInsensitive:Bool;
        try {
            pattern         = Args.getString(input, "pattern", true);
            path            = Args.getString(input, "path");
            glob            = Args.getString(input, "glob");
            caseInsensitive = Args.getBool(input, "case_insensitive", false);
        } catch (e:Dynamic) {
            return Results.error("grep: " + Std.string(e));
        }
        if (path == null || path.length == 0) path = ".";

        var useRg = RgProbe.available();
        var args:Array<String>;
        var binary:String;
        if (useRg) {
            binary = "rg";
            args = ["--no-heading", "--line-number", "--color=never"];
            if (caseInsensitive) args.push("-i");
            if (glob != null && glob.length > 0) {
                args.push("--glob");
                args.push(glob);
            }
            // `--` guards against patterns starting with `-`.
            args.push("--");
            args.push(pattern);
            args.push(path);
        } else {
            binary = "grep";
            args = ["-R", "-n"];
            if (caseInsensitive) args.push("-i");
            if (glob != null && glob.length > 0) {
                // POSIX grep has --include=<glob> — treat `glob` as
                // a filename pattern matching rg's --glob shape.
                args.push("--include=" + glob);
            }
            args.push("--");
            args.push(pattern);
            args.push(path);
        }

        var p:Process;
        try {
            p = new Process(binary, args);
        } catch (e:Dynamic) {
            return Results.error("grep: spawn " + binary + ": " + Std.string(e));
        }

        var buf = new StringBuf();
        var lineCount = 0;
        var byteCount = 0;
        var originalBytes = 0;
        var truncated = false;
        try {
            while (true) {
                var line:String;
                try { line = p.stdout.readLine(); }
                catch (_:Eof) break;
                if (line == null) break;
                var lb = line.length + 1;
                originalBytes += lb;
                if (!truncated && (lineCount >= BashTool.MAX_LINES || byteCount + lb > BashTool.MAX_BYTES)) {
                    truncated = true;
                }
                if (!truncated) {
                    buf.add(line);
                    buf.add("\n");
                    lineCount++;
                    byteCount += lb;
                }
            }
        } catch (_:Dynamic) {}

        var code:Int = -1;
        try { code = p.exitCode(); } catch (_:Dynamic) {}
        var errText = "";
        try { errText = p.stderr.readAll().toString(); } catch (_:Dynamic) {}
        try { p.close(); } catch (_:Dynamic) {}

        // Both `rg` and `grep` exit 1 when no matches are found. That's
        // a legitimate "empty result", not an error. Exit 0 = matches;
        // exit 2+ (or grep exit 2) = real error.
        var realError = (code >= 2);
        var content = buf.toString();
        if (realError) {
            return {
                content: (content.length > 0 ? content : "") + errText,
                isError: true,
                truncated: truncated,
                originalBytes: originalBytes
            };
        }
        return {
            content: content,
            isError: false,
            truncated: truncated,
            originalBytes: originalBytes,
            summary: lineCount == 0 ? "no matches" : lineCount + " matches"
        };
    }
}

// `delegate(agent, brief)`: the schema only. Running a sub-agent needs the
// caller's loop state (session, transcript, cancel, the call id), so
// AgentLoop intercepts the call before it reaches `run`.
class DelegateTool {
    public static final TARGETS = ["explorer", "planner"];

    public static function spec():Tool {
        var props = new DynamicAccess<Dynamic>();
        props.set("agent", Schema.stringEnum("The sub-agent to run. An agent cannot delegate to itself.", TARGETS));
        props.set("brief", Schema.prop("string", "What the sub-agent should do and report back."));
        return {
            name: "delegate",
            description: "Run a sub-agent (explorer: fast read-only reconnaissance; planner: design + task list) on a brief. It sees only the brief and its own earlier work in this session; its final reply comes back as this tool's result.",
            inputSchema: Schema.obj("Input for the delegate tool.", props, ["agent", "brief"]),
            run: function(_) return Results.error("delegate: only available inside an agent turn")
        };
    }
}

// One-shot probe for `rg`. Cached for the lifetime of the process.
//
// Running `rg --version` is ~2 ms on modern hardware; caching saves
// that per call. We deliberately don't use `command -v rg` because on
// hxcpp a failing Process spawn can throw a different shape than a
// successful-but-exit-nonzero run, and we want a single predictable
// code path.
private class RgProbe {
    static var cached:Null<Bool> = null;
    static var lock:Mutex = new Mutex();

    public static function available():Bool {
        lock.acquire();
        if (cached != null) {
            var r = cached;
            lock.release();
            return r;
        }
        lock.release();

        var ok = false;
        try {
            var p = new Process("rg", ["--version"]);
            try { p.stdout.readAll(); } catch (_:Dynamic) {}
            var code = -1;
            try { code = p.exitCode(); } catch (_:Dynamic) {}
            try { p.close(); } catch (_:Dynamic) {}
            ok = (code == 0);
        } catch (_:Dynamic) {
            ok = false;
        }

        lock.acquire();
        cached = ok;
        lock.release();
        return ok;
    }
}

// ---------------------------------------------------------------------------
// CLI entry point for --tool-test
// ---------------------------------------------------------------------------
//
// Parses a tool name + JSON args, invokes, serializes the ToolResult as
// a JSON object on stdout, returns an exit code mirroring isError.
//
// Intentionally lives on Tool.hx rather than Main.hx — keeps the CLI
// wiring next to the tools it drives and lets step 6 reuse `invoke`
// directly from the agent loop without importing through Main.

class ToolTest {
    // Returns exit code. stdout: ToolResult as JSON. stderr on usage errors.
    public static function run(name:String, jsonArgs:String):Int {
        var tool = Registry.get(name);
        if (tool == null) {
            Sys.stderr().writeString("tinyagent-haxe: --tool-test: unknown tool '" + name + "'. Known: " + Registry.names().join(", ") + "\n");
            return 2;
        }

        var input:Dynamic;
        try {
            input = Json.parse(jsonArgs);
        } catch (e:Dynamic) {
            Sys.stderr().writeString("tinyagent-haxe: --tool-test: invalid JSON args: " + Std.string(e) + "\n");
            return 2;
        }

        var result:ToolResult;
        try {
            result = tool.run(input);
        } catch (e:Dynamic) {
            // A well-behaved run() should never throw — it should return
            // Results.error(). Catch anyway so a bug doesn't crash the
            // whole CLI.
            result = {
                content: "tool threw: " + Std.string(e),
                isError: true,
                truncated: false,
                originalBytes: 0
            };
        }

        // Serialize as JSON matching SPEC's snake_case wire shape:
        //   { "content": "...", "is_error": bool, "truncated": bool,
        //     "original_bytes": int }
        var out = new DynamicAccess<Dynamic>();
        out.set("content", result.content);
        out.set("is_error", result.isError);
        out.set("truncated", result.truncated);
        out.set("original_bytes", result.originalBytes);

        Sys.stdout().writeString(Json.stringify(out));
        Sys.stdout().writeString("\n");
        Sys.stdout().flush();

        return result.isError ? 1 : 0;
    }
}
