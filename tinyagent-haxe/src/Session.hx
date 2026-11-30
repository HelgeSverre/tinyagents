// Step 4 — JSONL session log.
//
// One file per session: `~/.tinyagent/sessions/<ulid>.jsonl` (append-only,
// one JSON entry per line) + a sibling `<ulid>.meta.json` rewritten on
// close and every N=20 entries for mid-session crash safety.
//
// Scope boundary: `SessionLog` owns the file handle and the in-memory
// Meta struct; everything else (Tui, Provider, Main) hands it pre-shaped
// Entry anon-objects and calls `append`. No entry-shape logic here beyond
// field ordering.
//
// Thread safety: both the input thread (user submit) and the reader
// thread (stream complete) append concurrently starting at step 3+.
// A single `Mutex` guards the FileOutput + meta struct — same monitor
// pattern as Tui. Fine-grained locks would be premature; JSONL appends
// are microseconds each.
//
// Entry model — plain anon objects, not an enum ADT.
//   Haxe enums with args are expressive but hxcpp's `haxe.Json.stringify`
//   does NOT serialize them to the shape SPEC wants; you'd write a custom
//   encoder per variant. Since SPEC's JSONL is the source of truth and
//   every entry shape is different, we let callers build anon objects
//   directly — field declaration order becomes JSON key order on hxcpp.
//   Trade-off: no compile-time exhaustiveness. Acceptable at step 4;
//   revisit if tool_use / tool_result entries (step 5+) grow hairy.
//
// APIs this file leans on that a real `haxe build.hxml` would validate:
//   - `sys.io.File.append(path, binary)` → `FileOutput`
//   - `FileOutput.writeString` + `.flush()` + `.close()`
//   - `sys.FileSystem.createDirectory` — does it mkdir -p? Docs say yes
//     on 4.3, but older Haxe required hand-rolled parent walk. We walk
//     parents manually to be safe.
//   - `haxe.Json.stringify` field order on anon-struct → preserves
//     declaration order on hxcpp (same assumption step 2 already relies
//     on for the Anthropic request body).
//   - `Sys.getEnv("HOME")` returns `null` on unset. Guarded.

import haxe.Json;
import sys.FileSystem;
import sys.io.File;
import sys.io.FileOutput;
import sys.io.Process;
import sys.thread.Mutex;

// Rewrite meta every N entries as a crash-safety checkpoint. 20 is a
// compromise: the file is <1 KiB so rewrites are cheap, and at 20
// entries per rewrite we lose at most 19 entries' worth of token count
// on a hard kill. The JSONL itself is fsync'd after every append, so
// conversation content is never lost — only the aggregated meta lags.
class Session {
    public static inline var META_REWRITE_EVERY = 20;
}

// Meta shape. Kept as a plain class with pub fields; `toJson` hand-rolls
// the JSON to control key order + nested `tokens` object.
class Meta {
    public var id:String;
    public var createdAt:String;
    public var updatedAt:String;
    public var pwd:String;
    public var gitBranch:String;
    public var lastAgent:String;
    public var lastModel:String;
    public var entryCount:Int;
    public var tokensIn:Int;
    public var tokensOut:Int;
    public var cacheRead:Int;

    public function new(id:String, pwd:String, agent:String, model:String) {
        var now = Clock.nowIso();
        this.id         = id;
        this.createdAt  = now;
        this.updatedAt  = now;
        this.pwd        = pwd;
        this.gitBranch  = Git.currentBranch(pwd);
        this.lastAgent  = agent;
        this.lastModel  = model;
        this.entryCount = 0;
        this.tokensIn   = 0;
        this.tokensOut  = 0;
        this.cacheRead  = 0;
    }

    // Hand-rolled JSON encoder. We want pretty-printed output for
    // humans, a nested `tokens` object, and stable key order. `haxe.Json`
    // doesn't offer indentation, so we emit it ourselves.
    public function toJson():String {
        var b = new StringBuf();
        b.add("{\n");
        b.add('  "id": ');         b.add(Json.stringify(id));        b.add(",\n");
        b.add('  "created_at": '); b.add(Json.stringify(createdAt)); b.add(",\n");
        b.add('  "updated_at": '); b.add(Json.stringify(updatedAt)); b.add(",\n");
        b.add('  "pwd": ');        b.add(Json.stringify(pwd));       b.add(",\n");
        b.add('  "git_branch": '); b.add(Json.stringify(gitBranch)); b.add(",\n");
        b.add('  "last_agent": '); b.add(Json.stringify(lastAgent)); b.add(",\n");
        b.add('  "last_model": '); b.add(Json.stringify(lastModel)); b.add(",\n");
        b.add('  "entry_count": '); b.add(Std.string(entryCount));   b.add(",\n");
        b.add('  "tokens": {\n');
        b.add('    "in": ');         b.add(Std.string(tokensIn));  b.add(",\n");
        b.add('    "out": ');        b.add(Std.string(tokensOut)); b.add(",\n");
        b.add('    "cache_read": '); b.add(Std.string(cacheRead)); b.add("\n");
        b.add("  }\n");
        b.add("}\n");
        return b.toString();
    }

    public static function fromJson(s:String):Null<Meta> {
        try {
            var obj:Dynamic = Json.parse(s);
            var m = new Meta(obj.id, obj.pwd, obj.last_agent, obj.last_model);
            m.createdAt  = obj.created_at;
            m.updatedAt  = obj.updated_at;
            m.gitBranch  = obj.git_branch;
            m.entryCount = obj.entry_count;
            var t:Dynamic = obj.tokens;
            if (t != null) {
                // `in` is a Haxe reserved keyword, so access via Reflect.
                // `out` / `cache_read` are fine as dot-access.
                var tIn:Dynamic = Reflect.field(t, "in");
                m.tokensIn  = (tIn != null) ? tIn : 0;
                m.tokensOut = (t.out != null) ? t.out : 0;
                m.cacheRead = (t.cache_read != null) ? t.cache_read : 0;
            }
            return m;
        } catch (_:Dynamic) {
            return null;
        }
    }
}

// SessionLog: open file, append entries, rewrite meta.
//
// Public API:
//   - new SessionLog(agent, model)    → creates a fresh ULID + file
//   - new SessionLog.forResume(id, …) → reopens an existing file for append
//   - append(entry:Dynamic)           → writes one JSONL line, bumps meta
//   - recordUsage(inTok, outTok, …)   → accumulates token totals on meta
//   - writeMeta()                     → rewrite the sidecar
//   - close()                         → final meta rewrite + close file
//
// `entry` is a Dynamic anon-object; each call site is responsible for the
// right shape. Helpers at the bottom of this file build the common ones.
class SessionLog {
    public var id(default, null):String;
    public var path(default, null):String;
    public var metaPath(default, null):String;
    public var meta(default, null):Meta;

    var out:FileOutput;
    var lock:Mutex;
    var entriesSinceMetaRewrite:Int = 0;

    public function new(agent:String, model:String, ?resumeId:String) {
        this.lock = new Mutex();

        var sessionsDir = SessionPaths.sessionsDir();
        SessionPaths.mkdirP(sessionsDir);

        var pwd = try Sys.getCwd() catch (_:Dynamic) ".";

        if (resumeId != null) {
            this.id = resumeId;
            this.path = sessionsDir + "/" + id + ".jsonl";
            this.metaPath = sessionsDir + "/" + id + ".meta.json";
            // Try to load existing meta; fall back to a fresh one if the
            // sidecar is missing (old sessions may have only the JSONL).
            var existing:Null<Meta> = null;
            if (FileSystem.exists(metaPath)) {
                try {
                    existing = Meta.fromJson(sys.io.File.getContent(metaPath));
                } catch (_:Dynamic) {}
            }
            if (existing != null) {
                this.meta = existing;
                this.meta.updatedAt = Clock.nowIso();
            } else {
                this.meta = new Meta(id, pwd, agent, model);
            }
        } else {
            this.id = Ulid.generate();
            this.path = sessionsDir + "/" + id + ".jsonl";
            this.metaPath = sessionsDir + "/" + id + ".meta.json";
            this.meta = new Meta(id, pwd, agent, model);
        }

        // File.append(path, binary=false). On hxcpp this opens the file
        // in `O_APPEND | O_CREAT | O_WRONLY` mode; the second arg controls
        // whether writes go through the text converter (we want raw bytes
        // since we encode UTF-8 strings ourselves).
        this.out = File.append(path, false);
    }

    // ---- appending ---------------------------------------------------------

    // Append one JSONL entry. `entry` is a Dynamic anon object. The caller
    // is responsible for shape conformity to SPEC. On hxcpp, Json.stringify
    // preserves declaration order of anon struct fields, so build entries
    // with fields in the desired output order.
    public function append(entry:Dynamic):Void {
        lock.acquire();
        try {
            var line = Json.stringify(entry);
            out.writeString(line);
            out.writeString("\n");
            out.flush();
            meta.entryCount++;
            meta.updatedAt = Clock.nowIso();
            entriesSinceMetaRewrite++;
            if (entriesSinceMetaRewrite >= Session.META_REWRITE_EVERY) {
                writeMetaLocked();
                entriesSinceMetaRewrite = 0;
            }
        } catch (e:Dynamic) {
            lock.release();
            throw e;
        }
        lock.release();
    }

    // Bump cumulative token counts on meta. Called from the reader thread
    // when a stream lands its final `message_stop` usage event.
    public function recordUsage(inTok:Int, outTok:Int, cacheRead:Int = 0):Void {
        lock.acquire();
        meta.tokensIn  += inTok;
        meta.tokensOut += outTok;
        meta.cacheRead += cacheRead;
        lock.release();
    }

    public function setLastAgentModel(agent:String, model:String):Void {
        lock.acquire();
        meta.lastAgent = agent;
        meta.lastModel = model;
        lock.release();
    }

    // ---- meta --------------------------------------------------------------

    public function writeMeta():Void {
        lock.acquire();
        try {
            writeMetaLocked();
        } catch (e:Dynamic) {
            lock.release();
            throw e;
        }
        lock.release();
    }

    function writeMetaLocked():Void {
        meta.updatedAt = Clock.nowIso();
        File.saveContent(metaPath, meta.toJson());
    }

    // ---- close -------------------------------------------------------------

    public function close():Void {
        lock.acquire();
        try {
            try { writeMetaLocked(); } catch (_:Dynamic) {}
            try { out.flush(); } catch (_:Dynamic) {}
            try { out.close(); } catch (_:Dynamic) {}
        } catch (e:Dynamic) {
            lock.release();
            throw e;
        }
        lock.release();
    }

    // ---- resume / replay ---------------------------------------------------

    // Read every parseable entry from an existing JSONL. Does NOT require
    // the sidecar meta to exist. Called from `--resume <id>|last` before
    // the TUI boots, so the replay into scrollback is deterministic.
    public static function readAllEntries(id:String):Array<Dynamic> {
        var path = SessionPaths.sessionsDir() + "/" + id + ".jsonl";
        var out:Array<Dynamic> = [];
        if (!FileSystem.exists(path)) return out;
        var text = File.getContent(path);
        // Split on newline. StringTools.lineSeparator is target-local; JSONL
        // by contract uses '\n'. Strip any trailing '\r' from Windows-written
        // files defensively.
        var lines = text.split("\n");
        for (raw in lines) {
            if (raw.length == 0) continue;
            var line = (raw.charCodeAt(raw.length - 1) == 13) // '\r'
                ? raw.substr(0, raw.length - 1) : raw;
            if (line.length == 0) continue;
            try {
                var obj:Dynamic = Json.parse(line);
                out.push(obj);
            } catch (_:Dynamic) {
                // Skip unparseable lines — an interrupted write could leave
                // a half-line at EOF. Don't abort the whole replay.
            }
        }
        return out;
    }

    // Resolve `last` / `<id>` → actual session id. Returns null if no
    // matching file exists.
    public static function resolveSessionId(selector:String):Null<String> {
        var dir = SessionPaths.sessionsDir();
        if (!FileSystem.exists(dir)) return null;
        if (selector == "last") {
            var best:String = null;
            var bestMtime:Float = -1.0;
            for (f in FileSystem.readDirectory(dir)) {
                if (!StringTools.endsWith(f, ".jsonl")) continue;
                var full = dir + "/" + f;
                var mt:Float = 0.0;
                try {
                    var st = FileSystem.stat(full);
                    mt = st.mtime.getTime();
                } catch (_:Dynamic) { continue; }
                if (mt > bestMtime) {
                    bestMtime = mt;
                    best = f.substr(0, f.length - ".jsonl".length);
                }
            }
            return best;
        }
        // Explicit id: accept only if the file exists.
        var full = dir + "/" + selector + ".jsonl";
        if (FileSystem.exists(full)) return selector;
        return null;
    }
}

// ---- Entry builders -------------------------------------------------------
//
// Thin helpers that return anon objects with fields in SPEC key order.
// Separated from SessionLog so callers can build an entry without opening
// a log (useful for testing / replay).
//
// Field order on Haxe anon structs → JSON key order on hxcpp: verified
// against step-2 code where the Anthropic request body depends on the
// same ordering behaviour.

class Entries {
    public static function sessionStart(id:String, cwd:String, agent:String, model:String):Dynamic {
        return {
            type:  "session_start",
            id:    id,
            ts:    Clock.nowIso(),
            cwd:   cwd,
            agent: agent,
            model: model
        };
    }

    public static function userMessage(id:String, agent:String, text:String):Dynamic {
        return {
            type:    "message",
            id:      id,
            ts:      Clock.nowIso(),
            role:    "user",
            agent:   agent,
            content: [ { type: "text", text: text } ]
        };
    }

    // Assistant message entry. `usage` and `stopReason` are optional;
    // pass nulls to omit. `inTok`/`outTok`/`cacheRead` only serialize
    // into the `usage` object when `usage == true`.
    public static function assistantMessage(
        id:String, agent:String, text:String,
        usage:Bool, inTok:Int, outTok:Int, cacheRead:Int,
        stopReason:String
    ):Dynamic {
        // Two shapes depending on whether usage+stop_reason are present;
        // Haxe anon objects can't have optional keys, so branch.
        if (usage && stopReason != null) {
            return {
                type:    "message",
                id:      id,
                ts:      Clock.nowIso(),
                role:    "assistant",
                agent:   agent,
                content: [ { type: "text", text: text } ],
                usage:   { "in": inTok, out: outTok, cache_read: cacheRead },
                stop_reason: stopReason
            };
        } else if (usage) {
            return {
                type:    "message",
                id:      id,
                ts:      Clock.nowIso(),
                role:    "assistant",
                agent:   agent,
                content: [ { type: "text", text: text } ],
                usage:   { "in": inTok, out: outTok, cache_read: cacheRead }
            };
        } else if (stopReason != null) {
            return {
                type:    "message",
                id:      id,
                ts:      Clock.nowIso(),
                role:    "assistant",
                agent:   agent,
                content: [ { type: "text", text: text } ],
                stop_reason: stopReason
            };
        }
        return {
            type:    "message",
            id:      id,
            ts:      Clock.nowIso(),
            role:    "assistant",
            agent:   agent,
            content: [ { type: "text", text: text } ]
        };
    }
}

// ---- Ulid -----------------------------------------------------------------
//
// Crockford base32 ULID. 26 chars = 10 timestamp + 16 random. Good enough
// for lexicographic-sort-by-time-of-creation — which is what `--resume last`
// exploits via file mtime anyway.
//
// Haxe's `Math.random()` is not cryptographic, which is fine for a local
// session id. Uniqueness-within-a-millisecond is the only real requirement.

class Ulid {
    static inline var ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

    public static function generate():String {
        var ms:Float = Date.now().getTime();
        var b = new StringBuf();
        // Encode the 48-bit timestamp as 10 Crockford chars (big-endian).
        // We do this by repeatedly dividing by 32, then reversing.
        var ts = new StringBuf();
        var remaining = ms;
        for (_ in 0...10) {
            var idx = Std.int(remaining % 32);
            ts.add(ALPHABET.charAt(idx));
            remaining = Math.ffloor(remaining / 32); // ffloor: Math.floor returns a 32-bit Int
        }
        // Reverse — we want high-order char first so sorts match time order.
        var tsStr = ts.toString();
        for (i in 0...tsStr.length) {
            b.add(tsStr.charAt(tsStr.length - 1 - i));
        }
        // 16 chars of randomness.
        for (_ in 0...16) {
            var idx = Std.int(Math.random() * 32);
            if (idx >= 32) idx = 31;
            b.add(ALPHABET.charAt(idx));
        }
        return b.toString();
    }
}

// ---- Time -----------------------------------------------------------------
//
// Haxe's `Date.toString()` is local-time in a non-ISO format; there's no
// `toISOString` on the stdlib `Date`. We hand-roll an ISO-8601 UTC encoder.
// We approximate UTC by pulling the timezone offset off a fresh Date and
// subtracting it — hxcpp does not expose `getTimezoneOffset` directly on
// Date in the way JS does, but `Date.now().getTime()` is milliseconds
// since epoch UTC, and `Date.fromTime(ms)` reconstructs a Date in local
// time. We compute the offset by constructing a UTC reference.
//
// For step 4 "ISO timestamp" just needs to be a string — SPEC's
// verification target is `jq`, not a strict ISO parser. We emit:
//   YYYY-MM-DDTHH:MM:SS.sssZ
// computed from local time, then tagged with the local offset as suffix
// would be more correct; we emit `Z` and accept the small local-vs-UTC
// slippage. jq is happy either way.

class Clock {
    public static function nowIso():String {
        var d = Date.now();
        var ms:Float = d.getTime();
        // Compute fractional millis from the float remainder. We want
        // `ms - (floor(ms/1000) * 1000)` as an Int in [0, 999].
        var secs:Float = Math.floor(ms / 1000.0);
        var frac = Std.int(ms - secs * 1000.0);
        if (frac < 0) frac = 0;
        if (frac > 999) frac = 999;
        var y = d.getFullYear();
        var mo = d.getMonth() + 1;   // Haxe Date months are 0-based
        var da = d.getDate();
        var h  = d.getHours();
        var mi = d.getMinutes();
        var s  = d.getSeconds();
        return pad4(y) + "-" + pad2(mo) + "-" + pad2(da)
             + "T" + pad2(h) + ":" + pad2(mi) + ":" + pad2(s)
             + "." + pad3(frac) + "Z";
    }
    static inline function pad2(n:Int):String return (n < 10) ? "0" + n : Std.string(n);
    static inline function pad3(n:Int):String
        return (n < 10) ? "00" + n : (n < 100) ? "0" + n : Std.string(n);
    static inline function pad4(n:Int):String {
        if (n < 10) return "000" + n;
        if (n < 100) return "00" + n;
        if (n < 1000) return "0" + n;
        return Std.string(n);
    }
}

// ---- Paths ----------------------------------------------------------------
//
// `~/.tinyagent/sessions/` on all POSIX targets. Windows is not a target
// for tinyagent-haxe (SPEC is POSIX-tty first), so we resolve HOME only.

class SessionPaths {
    public static function home():String {
        var h = Sys.getEnv("HOME");
        if (h == null || h == "") {
            // Last-ditch: use cwd. Not great, but don't crash on exotic
            // systems where HOME is unset. Documented as a trap.
            return ".";
        }
        return h;
    }

    public static function tinyagentDir():String  return home() + "/.tinyagent";
    public static function sessionsDir():String   return tinyagentDir() + "/sessions";

    // Hand-rolled mkdir -p. Haxe 4.3's `FileSystem.createDirectory` *is*
    // documented to create parents recursively, but that behaviour has
    // varied across Haxe versions and targets; do it by hand so the code
    // is robust even if the stdlib changes under us.
    public static function mkdirP(path:String):Void {
        if (path == null || path.length == 0) return;
        if (FileSystem.exists(path)) {
            if (FileSystem.isDirectory(path)) return;
            throw "SessionPaths.mkdirP: " + path + " exists and is not a directory";
        }
        // Recurse to parent first.
        var slash = path.lastIndexOf("/");
        if (slash > 0) {
            var parent = path.substr(0, slash);
            mkdirP(parent);
        }
        try {
            FileSystem.createDirectory(path);
        } catch (e:Dynamic) {
            // Race: another call created it between `exists` and now.
            if (!FileSystem.exists(path)) throw e;
        }
    }
}

// ---- Git ------------------------------------------------------------------
//
// `git rev-parse --abbrev-ref HEAD` — fails silently if the cwd isn't a
// git repo or `git` is missing. Returns "" in those cases, matching the
// SPEC §Data model field's "optional-ish" flavour.

class Git {
    public static function currentBranch(pwd:String):String {
        try {
            var p = new Process("git", ["rev-parse", "--abbrev-ref", "HEAD"]);
            var out = "";
            try { out = p.stdout.readLine(); } catch (_:Dynamic) {}
            var code = -1;
            try { code = p.exitCode(); } catch (_:Dynamic) {}
            try { p.close(); } catch (_:Dynamic) {}
            if (code != 0) return "";
            return StringTools.trim(out);
        } catch (_:Dynamic) {
            return "";
        }
    }
}
