// The session's task list (SPEC §Data model → Tasks) and the `task_*` tools.
//
// One active file per session: `sessions/<ulid>/tasks-<uuid>.json`.
// `task_create` moves the previous one to `sessions/<ulid>/archive/`, so the
// active list is simply the one `tasks-*.json` left in the directory.

import haxe.DynamicAccess;
import haxe.Json;
import sys.FileSystem;
import sys.io.File;
import Session.SessionLog;
import Session.SessionPaths;
import Session.Clock;
import Tool.Tool;
import Tool.ToolResult;
import Tool.Schema;
import Tool.Results;
import Tool.Args;

typedef TaskItem = { id:String, status:String, text:String };

typedef TaskFile = {
    var id         : String;
    var session_id : String;
    var created_at : String;
    var updated_at : String;
    var title      : String;
    var items      : Array<TaskItem>;
};

class TaskBoard {
    public static final STATUSES = ["pending", "in_progress", "done", "skipped"];

    // ---- the file --------------------------------------------------------

    static function activePath(dir:String):Null<String> {
        if (!FileSystem.isDirectory(dir)) return null;
        for (f in FileSystem.readDirectory(dir))
            if (StringTools.startsWith(f, "tasks-") && StringTools.endsWith(f, ".json")) return dir + "/" + f;
        return null;
    }

    public static function load(log:SessionLog):Null<TaskFile> {
        var p = activePath(log.taskDir());
        return p == null ? null : try (Json.parse(File.getContent(p)) : TaskFile) catch (_:Dynamic) null;
    }

    static function save(log:SessionLog, t:TaskFile):Void {
        var p = log.taskDir() + "/tasks-" + t.id + ".json";
        var fresh = !FileSystem.exists(p);
        File.saveContent(p, Json.stringify(t, null, "  ") + "\n");
        if (fresh) Posix.setMode(p, 384); // 0600
    }

    // `{{task}}` and `task_list`: one `- [x] t1 text` line per item
    // (`[ ]` pending, `[~]` in_progress, `[-]` skipped), or null.
    public static function markdown(t:Null<TaskFile>):Null<String> {
        if (t == null) return null;
        return [for (it in t.items) {
            var box = switch (it.status) {
                case "done": "[x]";
                case "in_progress": "[~]";
                case "skipped": "[-]";
                default: "[ ]";
            };
            '- $box ${it.id} ${it.text}';
        }].join("\n");
    }

    public static function render(log:Null<SessionLog>):String {
        var md = log == null ? null : markdown(load(log));
        return md == null ? "none" : md;
    }

    // ---- tools -------------------------------------------------------------

    public static function specs():Array<Tool> {
        var create = new DynamicAccess<Dynamic>();
        create.set("title", Schema.prop("string", "Short title of the change the tasks implement."));
        create.set("items", Schema.stringArray("The tasks, in order; each with one verifiable outcome."));
        var update = new DynamicAccess<Dynamic>();
        update.set("id", Schema.prop("string", "Task id, e.g. t2."));
        update.set("status", Schema.stringEnum("New status.", STATUSES));
        update.set("text", Schema.prop("string", "New task text."));
        var none = new DynamicAccess<Dynamic>();
        return [
            tool("task_create", "Create the session's task list (archives the previous one). Items start as pending, with ids t1, t2, …",
                Schema.obj("Input for task_create.", create, ["title", "items"]), taskCreate),
            tool("task_update", "Set a task's status (pending, in_progress, done, skipped) and/or replace its text.",
                Schema.obj("Input for task_update.", update, ["id"]), taskUpdate),
            tool("task_list", "Show the active task list as markdown.", Schema.obj("No input.", none, []), taskList),
            tool("task_get_active", "Return the active task list file as JSON.", Schema.obj("No input.", none, []), taskGetActive)
        ];
    }

    static function tool(name:String, description:String, schema:Dynamic, body:(SessionLog, Dynamic) -> ToolResult):Tool {
        return {
            name: name, description: description, inputSchema: schema,
            run: function(input) {
                var log = SessionLog.active;
                if (log == null) return Results.error(name + ": no session");
                return try body(log, input) catch (e:Dynamic) Results.error(name + ": " + Std.string(e));
            }
        };
    }

    static function ok(content:String):ToolResult
        return { content: content, isError: false, truncated: false, originalBytes: content.length, summary: "ok" };

    static function taskCreate(log:SessionLog, input:Dynamic):ToolResult {
        var title = Args.getString(input, "title", true);
        var texts = Args.getStringArray(input, "items");
        if (texts == null || texts.length == 0) return Results.error("task_create: items must be a non-empty array of strings");
        var dir = log.taskDir();
        SessionPaths.privateDir(dir);
        var prior = activePath(dir);
        if (prior != null) {
            SessionPaths.privateDir(dir + "/archive");
            FileSystem.rename(prior, dir + "/archive/" + haxe.io.Path.withoutDirectory(prior));
        }
        var now = Clock.nowIso();
        var t:TaskFile = {
            id: uuid(), session_id: log.id, created_at: now, updated_at: now, title: title,
            items: [for (i in 0...texts.length) { id: "t" + (i + 1), status: "pending", text: texts[i] }]
        };
        save(log, t);
        return ok("created task list " + t.id + "\n" + markdown(t));
    }

    static function taskUpdate(log:SessionLog, input:Dynamic):ToolResult {
        var id = Args.getString(input, "id", true);
        var status = Args.getString(input, "status");
        var text = Args.getString(input, "text");
        if (status == null && text == null) return Results.error("task_update: give status and/or text");
        if (status != null && STATUSES.indexOf(status) < 0) return Results.error("task_update: status must be one of " + STATUSES.join(", "));
        var t = load(log);
        if (t == null) return Results.error("task_update: no active task list (use task_create)");
        var item = Lambda.find(t.items, it -> it.id == id);
        if (item == null) return Results.error("task_update: no task " + id);
        if (status != null) item.status = status;
        if (text != null) item.text = text;
        t.updated_at = Clock.nowIso();
        save(log, t);
        return ok(markdown(t));
    }

    static function taskList(log:SessionLog, _:Dynamic):ToolResult {
        var md = markdown(load(log));
        return ok(md == null ? "no active task list" : md);
    }

    // The active file's JSON verbatim, or `null`.
    static function taskGetActive(log:SessionLog, _:Dynamic):ToolResult {
        var p = activePath(log.taskDir());
        return ok(p == null ? "null" : File.getContent(p));
    }

    // RFC 4122 version 4.
    static function uuid():String {
        var hex = "0123456789abcdef";
        var b = new StringBuf();
        for (i in 0...36) {
            if (i == 8 || i == 13 || i == 18 || i == 23) b.add("-");
            else if (i == 14) b.add("4");
            else if (i == 19) b.add(hex.charAt(8 + Std.random(4)));
            else b.add(hex.charAt(Std.random(16)));
        }
        return b.toString();
    }
}
