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
    // Working directory and agent recorded in `session_start`.
    public var cwd(default, null):String;
    public var agent(default, null):Null<String>;

    // The session this process is working in (one per process); the
    // session-bound tools (read_history, task_*) act on it.
    public static var active(default, null):Null<SessionLog> = null;

    var out:FileOutput;
    var lock = new Mutex();

    function new(id:String, cwd:String, agent:Null<String>) {
        this.id = id;
        this.cwd = cwd;
        this.agent = agent;
        this.path = SessionPaths.file(id);
        var fresh = !FileSystem.exists(path);
        this.out = File.append(path, true);
        if (fresh) Posix.setMode(path, 384); // 0600: sessions hold tool output
        active = this;
    }

    // A fresh session; writes its `session_start` line.
    public static function create(agent:String, model:String):SessionLog {
        SessionPaths.ensureSessionsDir();
        var cwd = Main.cwd();
        var log = new SessionLog(Ulid.generate(), cwd, agent);
        log.append({
            type: "session_start", id: log.id, ts: Clock.nowIso(),
            cwd: cwd, git_branch: Git.currentBranch(), agent: agent, model: model
        });
        return log;
    }

    // Reopen an existing session for appending; cwd from its first line.
    public static function open(id:String):SessionLog {
        var first = startOf(id);
        var cwd:String = first != null && first.cwd != null ? first.cwd : Main.cwd();
        return new SessionLog(id, cwd, first != null ? first.agent : null);
    }

    // The `session_start` line, or null.
    public static function startOf(id:String):Dynamic {
        var entries = readAllEntries(id);
        var first:Dynamic = entries.length > 0 ? entries[0] : null;
        return first != null && first.type == "session_start" ? first : null;
    }

    public function entries():Array<Dynamic> return readAllEntries(id);

    public function load():LogLines return readLog(id);

    // The directory holding this session's task files.
    public function taskDir():String return SessionPaths.sessionsDir() + "/" + id;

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

    public static function readAllEntries(id:String):Array<Dynamic> return readLog(id).entries;

    // One entry per line, so an entry's index is its line number (what
    // read_history and the history manifest address). A line that does not
    // parse (a half-written tail) keeps its index as an `unreadable` entry.
    // `bytes` is each line's UTF-8 length, for the safe-buffer token estimate.
    public static function readLog(id:String):LogLines {
        var path = SessionPaths.file(id);
        var log:LogLines = { entries: [], bytes: [], lines: [] };
        if (!FileSystem.exists(path)) return log;
        for (line in File.getContent(path).split("\n")) {
            if (StringTools.endsWith(line, "\r")) line = line.substr(0, line.length - 1);
            if (line.length == 0) continue;
            log.entries.push(try Json.parse(line) catch (_:Dynamic) { type: "unreadable" });
            log.bytes.push(haxe.io.Bytes.ofString(line).length);
            log.lines.push(line);
        }
        return log;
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

    // Context used by the agent's latest assistant reply (`in + out`), for
    // the status line — a scan, not a stored counter.
    public static function lastContext(entries:Array<Dynamic>, agent:String):Int {
        var i = entries.length;
        while (--i >= 0) {
            var e:Dynamic = entries[i];
            if (e.type == "message" && e.role == "assistant" && e.agent == agent && e.usage != null) {
                var inTok:Dynamic = Reflect.field(e.usage, "in");
                return Std.int(inTok != null ? inTok : 0) + Std.int(e.usage.out != null ? e.usage.out : 0);
            }
        }
        return 0;
    }
}

typedef LogLines = { entries:Array<Dynamic>, bytes:Array<Int>, lines:Array<String> };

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

    public static function rootDir():String return home() + "/.tinyagent";

    public static function sessionsDir():String return rootDir() + "/sessions";

    public static function file(id:String):String return sessionsDir() + "/" + id + ".jsonl";

    // Sessions hold tool output: `~/.tinyagent/` and everything under it
    // that we create is 0700.
    public static function ensureSessionsDir():Void {
        privateDir(rootDir());
        privateDir(sessionsDir());
    }

    public static function privateDir(dir:String):Void {
        if (FileSystem.isDirectory(dir)) return;
        FileSystem.createDirectory(dir);
        Posix.setMode(dir, 448); // 0700
    }
}

class Git {
    // null outside a git repository.
    public static function currentBranch():Null<String> {
        try {
            var p = new Process("git", ["rev-parse", "--abbrev-ref", "HEAD"]);
            var out = try p.stdout.readAll().toString() catch (_:Dynamic) "";
            try p.stderr.readAll() catch (_:Dynamic) {}
            var code = p.exitCode();
            p.close();
            var branch = StringTools.trim(out);
            return code == 0 && branch != "" ? branch : null;
        } catch (_:Dynamic) {
            return null;
        }
    }
}
