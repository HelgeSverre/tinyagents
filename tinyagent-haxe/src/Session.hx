// JSONL session log (SPEC §Data model).
//
// One append-only file per session: `~/.tinyagent/sessions/<ulid>.jsonl`.
// There is no sidecar: static facts (cwd, git branch, initial agent/model)
// come from the `session_start` line, everything else is derived by scanning
// the file, so `--resume` needs only the `.jsonl`.
//
// Entries are plain anon objects. hxcpp's `Json.stringify` serializes those
// directly; an enum ADT would need a hand-written encoder per variant for no
// gain, since nothing but the request builder reads entries back.

import haxe.Json;
import sys.FileSystem;
import sys.io.File;
import sys.io.FileOutput;
import sys.io.Process;
import sys.thread.Mutex;

class SessionLog {
    public var id(default, null):String;
    public var path(default, null):String;
    // Working directory recorded in `session_start`.
    public var cwd(default, null):String;

    var out:FileOutput;
    var lock = new Mutex();

    function new(id:String, cwd:String) {
        this.id = id;
        this.cwd = cwd;
        this.path = SessionPaths.file(id);
        this.out = File.append(path, true);
    }

    // A fresh session; writes its `session_start` line.
    public static function create(agent:String, model:String):SessionLog {
        SessionPaths.ensureSessionsDir();
        var cwd = Main.cwd();
        var log = new SessionLog(Ulid.generate(), cwd);
        log.append({
            type: "session_start", id: log.id, ts: Clock.nowIso(),
            cwd: cwd, git_branch: Git.currentBranch(), agent: agent, model: model
        });
        return log;
    }

    // Reopen an existing session for appending; cwd from its first line.
    public static function open(id:String):SessionLog {
        var entries = readAllEntries(id);
        var first:Dynamic = entries.length > 0 ? entries[0] : null;
        var cwd:String = first != null && first.type == "session_start" && first.cwd != null ? first.cwd : Main.cwd();
        return new SessionLog(id, cwd);
    }

    public function entries():Array<Dynamic> return readAllEntries(id);

    // One line per entry, flushed immediately. Throws on I/O failure.
    public function append(entry:Dynamic):Void {
        lock.acquire();
        try {
            out.writeString(Json.stringify(entry) + "\n");
            out.flush();
        } catch (e:Dynamic) {
            lock.release();
            throw e;
        }
        lock.release();
    }

    public function close():Void {
        lock.acquire();
        try out.close() catch (_:Dynamic) {}
        lock.release();
    }

    // Every parseable line; a half-written last line is skipped.
    public static function readAllEntries(id:String):Array<Dynamic> {
        var path = SessionPaths.file(id);
        var out:Array<Dynamic> = [];
        if (!FileSystem.exists(path)) return out;
        for (line in File.getContent(path).split("\n")) {
            if (StringTools.endsWith(line, "\r")) line = line.substr(0, line.length - 1);
            if (line.length == 0) continue;
            try out.push(Json.parse(line)) catch (_:Dynamic) {}
        }
        return out;
    }

    // `last` → most recently modified `.jsonl`; otherwise the id must exist.
    public static function resolveSessionId(selector:String):Null<String> {
        var dir = SessionPaths.sessionsDir();
        if (!FileSystem.exists(dir)) return null;
        if (selector != "last") return FileSystem.exists(SessionPaths.file(selector)) ? selector : null;
        var best:String = null;
        var bestMtime = -1.0;
        for (f in FileSystem.readDirectory(dir)) {
            if (!StringTools.endsWith(f, ".jsonl")) continue;
            var mt = try FileSystem.stat(dir + "/" + f).mtime.getTime() catch (_:Dynamic) continue;
            if (mt > bestMtime) {
                bestMtime = mt;
                best = f.substr(0, f.length - ".jsonl".length);
            }
        }
        return best;
    }

    // Context used by the latest assistant turn (`in + out`), for the status
    // line — a scan, not a stored counter.
    public static function lastContext(entries:Array<Dynamic>):Int {
        var i = entries.length;
        while (--i >= 0) {
            var e:Dynamic = entries[i];
            if (e.type == "message" && e.usage != null) {
                var inTok:Dynamic = Reflect.field(e.usage, "in");
                return Std.int(inTok != null ? inTok : 0) + Std.int(e.usage.out != null ? e.usage.out : 0);
            }
        }
        return 0;
    }
}

class Entries {
    public static function userMessage(agent:String, text:String):Dynamic {
        return {
            type: "message", id: Ulid.generate(), ts: Clock.nowIso(),
            role: "user", agent: agent, content: [{ type: "text", text: text }]
        };
    }
}

// Crockford base32 ULID: 10 chars of 48-bit millisecond time + 16 random.
// Float math throughout — Haxe's `Math.floor` returns a 32-bit Int and
// silently wraps the timestamp (SPEC → Platform notes).
class Ulid {
    static inline var ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

    public static function generate():String {
        var ms:Float = Date.now().getTime();
        var ts = [];
        for (_ in 0...10) {
            ts.unshift(ALPHABET.charAt(Std.int(ms % 32)));
            ms = Math.ffloor(ms / 32);
        }
        var b = new StringBuf();
        b.add(ts.join(""));
        for (_ in 0...16) b.add(ALPHABET.charAt(Std.int(Math.random() * 32) & 31));
        return b.toString();
    }
}

// RFC 3339 UTC with milliseconds: 2026-11-30T09:04:24.123Z.
class Clock {
    public static function nowIso():String {
        var d = Date.now();
        var ms = Std.int(d.getTime() % 1000);
        return d.getUTCFullYear() + "-" + pad(d.getUTCMonth() + 1, 2) + "-" + pad(d.getUTCDate(), 2)
            + "T" + pad(d.getUTCHours(), 2) + ":" + pad(d.getUTCMinutes(), 2) + ":" + pad(d.getUTCSeconds(), 2)
            + "." + pad(ms, 3) + "Z";
    }

    static function pad(n:Int, width:Int):String return StringTools.lpad(Std.string(n), "0", width);
}

class SessionPaths {
    public static function home():String {
        var h = Sys.getEnv("HOME");
        return (h == null || h == "") ? "." : h;
    }

    public static function sessionsDir():String return home() + "/.tinyagent/sessions";

    public static function file(id:String):String return sessionsDir() + "/" + id + ".jsonl";

    // Sessions hold tool output: the directory is created 0700.
    public static function ensureSessionsDir():Void {
        var dir = sessionsDir();
        if (FileSystem.isDirectory(dir)) return;
        FileSystem.createDirectory(dir);
        Posix.setMode(dir, 448); // 0700
    }
}

class Git {
    public static function currentBranch():String {
        try {
            var p = new Process("git", ["rev-parse", "--abbrev-ref", "HEAD"]);
            var out = try p.stdout.readAll().toString() catch (_:Dynamic) "";
            try p.stderr.readAll() catch (_:Dynamic) {}
            var code = p.exitCode();
            p.close();
            return code == 0 ? StringTools.trim(out) : "";
        } catch (_:Dynamic) {
            return "";
        }
    }
}
