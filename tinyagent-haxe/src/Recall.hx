// Random access to the conversation (SPEC §Safe buffer + `read_history`).
//
// Nothing is ever compacted. Each request carries the newest entries that fit
// the safe buffer (History.build makes the cut); this module renders the
// history manifest that points at the rest, and the `read_history` tool that
// fetches it. An entry's index is its JSONL line number, stable for the life
// of the session.

import haxe.DynamicAccess;
import haxe.Json;
import Session.SessionLog;
import Tool.Tool;
import Tool.ToolResult;
import Tool.Schema;
import Tool.Results;
import Tool.Args;

class Recall {
    public static inline var DEFAULT_LIMIT = 20;
    static inline var PREVIEW = 200;

    // Token estimate without a tokenizer: ceil(utf8 bytes of the line / 4).
    public static inline function tokens(lineBytes:Int):Int return Std.int((lineBytes + 3) / 4);

    // `TINYAGENT_SAFE_BUFFER_RATIO` (default 0.3) of the context window.
    public static function budget():Int {
        var v = Sys.getEnv("TINYAGENT_SAFE_BUFFER_RATIO");
        var r = v == null || v == "" ? Math.NaN : Std.parseFloat(v);
        if (Math.isNaN(r) || r <= 0 || r > 1) r = 0.3;
        return Std.int(Provider.Providers.contextWindow() * r);
    }

    // The manifest appended to the system prompt. `dropped` entries (indices
    // 0..dropped-1) are outside the safe buffer; `total` is the log length.
    public static function manifest(dropped:Int, total:Int):String {
        var head = "# History manifest\n";
        var how = "Call `read_history` (offset, limit, types, role, query; or expand_index for one full entry) to fetch older entries.";
        if (total == 0) return head + "The session log is empty.";
        if (dropped <= 0)
            return head + 'The session log has $total entries (indices 0..${total - 1}); all of your part of it is in the messages above. $how';
        return head + 'The session log has $total entries (indices 0..${total - 1}). Entries 0..${dropped - 1} exist but are outside the safe buffer and not shown above. $how';
    }

    public static function spec():Tool {
        var props = new DynamicAccess<Dynamic>();
        props.set("offset", Schema.prop("integer", "Skip this many matching entries (default 0, oldest first)."));
        props.set("limit", Schema.propWithDefault("integer", "Max entries to return.", DEFAULT_LIMIT));
        props.set("types", Schema.stringArray("Only these entry types: session_start, message, tool_use, tool_result, delegate_start, delegate_end."));
        props.set("role", Schema.prop("string", "Only messages with this role (user or assistant)."));
        props.set("query", Schema.prop("string", "Case-insensitive substring the entry's JSON must contain."));
        props.set("expand_index", Schema.prop("integer", "Return this one entry in full instead of summaries."));
        return {
            name: "read_history",
            description: "Read this session's log by entry index: ~200-char summaries of matching entries, or one full entry with expand_index. Use it to recall anything older than the messages you can see.",
            inputSchema: Schema.obj("Input for the read_history tool.", props, []),
            run: function(input) {
                var log = SessionLog.active;
                return log == null ? Results.error("read_history: no session") : run(log, input);
            }
        };
    }

    public static function run(log:SessionLog, input:Dynamic):ToolResult {
        var offset:Int, limit:Int, expand:Int;
        var types:Null<Array<String>>, role:Null<String>, query:Null<String>;
        try {
            offset = Args.getInt(input, "offset", 0);
            limit = Args.getInt(input, "limit", DEFAULT_LIMIT);
            expand = Args.getInt(input, "expand_index", -1);
            types = Args.getStringArray(input, "types");
            role = Args.getString(input, "role");
            query = Args.getString(input, "query");
        } catch (e:Dynamic) {
            return Results.error("read_history: " + Std.string(e));
        }
        var entries = log.entries();
        var total = entries.length;

        if (input != null && Reflect.field(input, "expand_index") != null) {
            if (expand < 0 || expand >= total) return Results.error('read_history: expand_index $expand out of range 0..${total - 1}');
            var full = Json.stringify(entries[expand], null, "  ");
            return { content: '[$expand] ' + full, isError: false, truncated: false, originalBytes: full.length, summary: "1 entries" };
        }
        if (offset < 0) offset = 0;
        if (limit <= 0) limit = DEFAULT_LIMIT;
        if (types != null && types.length == 0) types = null;
        if (role == "") role = null;
        var needle = query == null || query == "" ? null : query.toLowerCase();

        var lines:Array<String> = [];
        var matched = 0;
        for (i in 0...total) {
            var e:Dynamic = entries[i];
            if (types != null && types.indexOf(e.type) < 0) continue;
            if (role != null && e.role != role) continue;
            if (needle != null && Json.stringify(e).toLowerCase().indexOf(needle) < 0) continue;
            if (matched++ < offset || lines.length >= limit) continue;
            lines.push(render(i, e));
        }
        var header = 'session log: $total entries (indices 0..${total - 1}); $matched match'
            + (lines.length > 0 ? ', showing ${offset}..${offset + lines.length - 1} of them' : ', none in range');
        var content = header + "\n" + lines.join("\n");
        return { content: content, isError: false, truncated: false, originalBytes: content.length, summary: lines.length + " entries" };
    }

    // `[<i>] <ts> <type> <who>: <preview>`
    static function render(i:Int, e:Dynamic):String {
        var type:String = e.type;
        var who = "";
        var body = "";
        switch (type) {
            case "session_start":
                who = e.agent;
                body = 'cwd=${e.cwd} git_branch=${e.git_branch} model=${e.model}';
            case "message":
                who = e.role + "/" + e.agent;
                var blocks:Array<Dynamic> = Std.isOfType(e.content, Array) ? e.content : [];
                var parts = [];
                for (b in blocks) switch ((b.type : String)) {
                    case "text": parts.push((b.text : String));
                    case "tool_use": parts.push("[tool_use " + b.name + "]");
                    default:
                }
                body = parts.join(" ");
                if (e.stop_reason != null) body += " (stop=" + e.stop_reason + ")";
            case "tool_use":
                who = e.agent;
                body = e.name + " " + Json.stringify(e.input);
            case "tool_result":
                who = e.agent;
                body = (e.is_error == true ? "error: " : "") + Std.string(e.content);
            case "delegate_start":
                who = e.from + "→" + e.to;
                body = e.brief;
            case "delegate_end":
                who = e.from + "←" + e.to;
                body = e.summary;
            default:
        }
        return '[$i] ${e.ts} $type $who: ' + preview(body);
    }

    static function preview(s:String):String {
        s = StringTools.trim(~/\s+/g.replace(s == null ? "" : s, " "));
        return s.length > PREVIEW ? s.substr(0, PREVIEW) + "…" : s;
    }
}
