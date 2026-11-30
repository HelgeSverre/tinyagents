// Step 5 — Tool catalog.
//
// Four tools with JSON Schema input definitions + structured `ToolResult`:
//   read   — UTF-8 file read with offset/limit and binary rejection
//   write  — parent-mkdir + overwrite, returns bytes_written
//   bash   — streaming stdout+stderr, 100KB/2000-line cap, process-tree
//            kill on timeout, exit ≠ 0 → isError
//   grep   — `rg` first, fallback `grep -R`; respects .gitignore via rg
//
// SPEC §Architectural contracts:
//   Tool { name; description; input_schema; run(input) -> ToolResult }
//   ToolResult { content: string; is_error: bool; truncated: bool;
//                original_bytes: int }
//
// Haxe-specific choices:
//
// 1. Tool typedef as an anon-struct. Haxe's structural typing lets any
//    object with the right fields satisfy the typedef — no class hierarchy.
//    `run` is `Dynamic -> ToolResult`; each implementation casts `input`
//    to the shape it expects via Reflect or direct dot access. A typed
//    per-tool input struct is tempting (we use one internally for
//    readability) but the boundary with the agent loop in step 6 will be
//    JSON, so Dynamic wins at the public edge.
//
// 2. ToolResult as a typedef of an anon struct — NOT a class. Lets the
//    agent loop construct / pattern-match without constructor ceremony.
//    Matches SPEC §Architectural contracts' `ToolResult` sketch 1:1.
//
// 3. Registry as a static `Map<String, Tool>` populated at class init.
//    SPEC's tool set is tiny and stable; a macro-generated registry would
//    buy us nothing at 4 entries. Revisit if step 7+ adds delegation +
//    task_* and the list doubles.
//
// 4. JSON schemas are built as `haxe.DynamicAccess<Dynamic>` trees — the
//    idiomatic way to build a heterogeneous JSON object in Haxe without
//    fighting the type checker. Anon-struct literals would be nicer but
//    JSON Schema has `type`, `description`, `properties`, `required`,
//    etc. and the nested-typed shape gets awkward. DynamicAccess keeps
//    it flat. Serialised once at construction (lazily on first access
//    would be premature).
//
// 5. `bash` timeout uses a watchdog Thread rather than a SIGALRM /
//    select() pattern. SPEC says "kill process tree on timeout" — we
//    approximate with `Process.kill()` which on hxcpp SIGTERMs the
//    direct child. True process-tree kill would need `kill -- -PID` on
//    the pgid, which Haxe's stdlib doesn't expose. Documented trap:
//    children of the `bash -c` shell that detach into their own pgroup
//    may outlive the watchdog. Acceptable for step 5; revisit if a tool
//    LLM starts spawning daemons.
//
// 6. `bash` streaming cap: we accumulate up to 100 KiB OR 2000 lines
//    (whichever first), then drain+discard the rest until EOF. `truncated`
//    is set on the result; `originalBytes` tracks the full byte count
//    including discarded output. This matches SPEC §Tool catalog's
//    "Truncate at 100KB / 2000 lines" and the ToolResult field name.
//
// APIs a real `haxe build.hxml` would most need to validate:
//   - `sys.io.Process.stdout.readByte()` / `readLine()` lifecycle across
//     a live child — used successfully in Provider.hx step 3, reused here.
//   - `sys.io.Process.kill()` on hxcpp — documented, not verified.
//   - `sys.io.Process.exitCode()` after `.kill()` — should return a
//     non-zero code (SIGTERM maps to 143 on POSIX; we don't assert the
//     specific number).
//   - `sys.FileSystem.stat(path).size` field availability on hxcpp —
//     docs claim `size: Int`, haven't seen a compile on 4.3 macOS yet.
//   - `sys.io.File.getContent(path)` throwing on binary / non-UTF-8 input
//     — docs describe it as "read the contents as a String". We detect
//     binary heuristically (NUL byte in first 8 KiB) rather than relying
//     on the throw.
//   - `haxe.Json.stringify` on deeply-nested DynamicAccess / Map trees —
//     Haxe docs say it handles DynamicAccess via Reflect fields; same
//     assumption step 2 already rests on.
//   - `sys.thread.Thread.create` callback seeing an outer-scope mutable
//     `timedOut` bool — Haxe closures capture by reference on sys targets.

import haxe.DynamicAccess;
import haxe.Json;
import haxe.io.Bytes;
import haxe.io.Eof;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;
import sys.thread.Mutex;
import sys.thread.Thread;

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

    // Construct the four tools. Kept in a single function so the
    // insertion order is obvious. Re-ordering here reorders `names()`
    // output.
    static function build():Map<String, Tool> {
        var m:Map<String, Tool> = new Map();

        m.set("read",  ReadTool.spec());
        m.set("write", WriteTool.spec());
        m.set("bash",  BashTool.spec());
        m.set("grep",  GrepTool.spec());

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
private class Schema {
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
private class Results {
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
private class Args {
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
                originalBytes: originalBytes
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
            originalBytes: originalBytes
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
            originalBytes: bytesWritten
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
// `bash(command, timeout_s? = 120)` → captured stdout+stderr, truncated
// at 100 KiB / 2000 lines.
//
// Concurrency shape:
//   - Main (calling) thread reads stdout line-by-line.
//   - Stderr is drained by a reader thread into a shared StringBuf (guarded
//     by a Mutex) so a stderr-heavy command doesn't deadlock on a full
//     pipe.
//   - Watchdog thread sleeps `timeout_s` seconds; if the process is still
//     alive, calls `.kill()` and sets `timedOut = true`.
//
// On return, combined output is: captured stdout+stderr in the order
// lines completed, NOT strictly interleaved — we don't get timestamps
// from the pipes. "Good enough" for an LLM reading a compile log.

class BashTool {
    public static inline var DEFAULT_TIMEOUT_S = 120;
    public static inline var MAX_BYTES         = 100 * 1024;
    public static inline var MAX_LINES         = 2000;

    public static function spec():Tool {
        var props = new DynamicAccess<Dynamic>();
        props.set("command",   Schema.prop("string", "Shell command to execute via bash -c."));
        props.set("timeout_s", Schema.propWithDefault("integer", "Seconds before the process is killed.", DEFAULT_TIMEOUT_S));

        return {
            name: "bash",
            description: "Run a shell command via bash -c. Captures stdout+stderr. Truncates at 100KB / 2000 lines. Kills on timeout.",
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
            p = new Process("bash", ["-c", command]);
        } catch (e:Dynamic) {
            return Results.error("bash: spawn: " + Std.string(e));
        }

        var state = new BashState();
        state.startWatchdog(p, timeoutS);

        // Drain stderr on a thread so the pipe doesn't fill up while we
        // block on stdout (the classic deadlock — bash writes 70 KB of
        // compiler errors to stderr, kernel pipe buffer is 64 KB, child
        // blocks on write(stderr), parent blocks on read(stdout), both
        // wait forever).
        var stderrThread = Thread.create(function() {
            try {
                while (true) {
                    var line:String;
                    try { line = p.stderr.readLine(); }
                    catch (_:Eof) break;
                    if (line == null) break;
                    state.addLine(line);
                }
            } catch (_:Dynamic) {}
        });

        // stdout is read on the calling thread — same pattern.
        try {
            while (true) {
                var line:String;
                try { line = p.stdout.readLine(); }
                catch (_:Eof) break;
                if (line == null) break;
                state.addLine(line);
            }
        } catch (_:Dynamic) {
            // Swallow: either the watchdog killed us, or the pipe broke.
            // We'll still report exit code + whatever we captured.
        }

        // Best effort: wait for exit. hxcpp's exitCode() blocks until
        // the child actually exits, which may be delayed if the
        // watchdog just SIGTERM'd it. No timeout on this wait — in the
        // worst case we hang on an uninterruptible child, but that's
        // why the LLM set a timeout in the first place.
        var code:Int = -1;
        try { code = p.exitCode(); } catch (_:Dynamic) {}
        try { p.close(); } catch (_:Dynamic) {}

        var output = state.snapshot();
        var truncated = state.truncated;
        var originalBytes = state.originalBytes;

        if (state.timedOut) {
            var prefix = "bash: timed out after " + timeoutS + "s\n";
            return {
                content: prefix + output,
                isError: true,
                truncated: truncated,
                originalBytes: originalBytes
            };
        }

        return {
            content: output,
            isError: (code != 0),
            truncated: truncated,
            originalBytes: originalBytes
        };
    }
}

// Thread-safe accumulator for bash stdout+stderr with the 100KB/2000-line
// cap. Extracted as a class so the watchdog thread, stderr reader thread,
// and main thread all share one lock.
private class BashState {
    var lock:Mutex;
    var buf:StringBuf;
    var lines:Int;
    var bytes:Int;
    public var truncated(default, null):Bool;
    public var originalBytes(default, null):Int;
    public var timedOut:Bool;

    public function new() {
        this.lock = new Mutex();
        this.buf = new StringBuf();
        this.lines = 0;
        this.bytes = 0;
        this.truncated = false;
        this.originalBytes = 0;
        this.timedOut = false;
    }

    // Append a line to the buffer; mark truncated if cap exceeded.
    // Still advances originalBytes regardless of truncation — that's
    // what SPEC's `original_bytes` field reports.
    public function addLine(line:String):Void {
        lock.acquire();
        var lineBytes = line.length + 1; // +1 for the newline
        originalBytes += lineBytes;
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

    public function snapshot():String {
        lock.acquire();
        var s = buf.toString();
        lock.release();
        return s;
    }

    // Launch the watchdog. `timeoutS` in seconds; Sys.sleep accepts
    // seconds as a Float.
    public function startWatchdog(p:Process, timeoutS:Int):Void {
        var self = this;
        Thread.create(function() {
            try {
                Sys.sleep(timeoutS);
            } catch (_:Dynamic) {}
            // After the sleep: if the child has already exited, kill()
            // is a no-op (or throws ESRCH) — swallow. If it hasn't,
            // SIGTERM + flag the timeout.
            var stillAlive = true;
            try {
                // There's no non-blocking "is still running" on
                // sys.io.Process. We send SIGTERM unconditionally; if
                // the child already exited, the kernel ignores it.
                p.kill();
            } catch (_:Dynamic) {
                stillAlive = false;
            }
            if (stillAlive) {
                self.lock.acquire();
                self.timedOut = true;
                self.lock.release();
            }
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
            originalBytes: originalBytes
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
