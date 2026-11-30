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

    // SPEC §Safe buffer: one line in the system prompt. `dropped` entries
    // (indices 0..dropped-1) are outside the safe buffer; `total` is the log
    // length.
    public static function manifest(dropped:Int, total:Int):String {
        var n = total - 1;
        if (dropped <= 0) return 'History: entries 0..$n are all in context.';
        return 'History: entries 0..${dropped - 1} are not in context; call read_history to fetch them. Entries $dropped..$n follow.';
    }

    public static function spec():Tool {
        var props = new DynamicAccess<Dynamic>();
        props.set("offset", Schema.prop("integer", "Entry index to start scanning from (default 0; entries are 0-based JSONL lines)."));
        props.set("limit", Schema.propWithDefault("integer", "Max entries to return.", DEFAULT_LIMIT));
        props.set("types", Schema.stringArray("Only these entry types: session_start, message, tool_use, tool_result, delegate_start, delegate_end."));
        props.set("role", Schema.prop("string", "Only messages with this role (user or assistant)."));
        props.set("query", Schema.prop("string", "Case-insensitive substring the rendered entry must contain."));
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
        var all = log.load();
        var entries = all.entries;
        var total = entries.length;

        if (input != null && Reflect.field(input, "expand_index") != null) {
            if (expand < 0 || expand >= total) return Results.error('read_history: expand_index $expand out of range 0..${total - 1}');
            var full = all.lines[expand];
            return { content: full, isError: false, truncated: false, originalBytes: full.length, summary: "1 entries" };
        }
        if (offset < 0) offset = 0;
        if (limit <= 0) limit = DEFAULT_LIMIT;
        if (types != null && types.length == 0) types = null;
        if (role == "") role = null;
        var needle = query == null || query == "" ? null : query.toLowerCase();

        // `offset` is the entry index the scan starts at; filters apply from
        // there; `limit` caps the entries returned.
        var lines:Array<String> = [];
        var i = offset;
        while (i < total && lines.length < limit) {
            var e:Dynamic = entries[i];
            var ok = (types == null || types.indexOf(e.type) >= 0) && (role == null || e.role == role);
            if (ok) {
                var line = render(i, e);
                if (needle == null || line.toLowerCase().indexOf(needle) >= 0) lines.push(line);
            }
            i++;
        }
        var content = lines.length > 0 ? lines.join("\n") : 'no matching entries (log has $total entries, 0..${total - 1})';
        return { content: content, isError: false, truncated: false, originalBytes: content.length, summary: lines.length + " entries" };
    }

    // `[<i>] <ts> <type> <agent/role/name>: <preview>` — `who` is whichever
    // of agent, role and name the entry carries, joined by `/`.
    static function render(i:Int, e:Dynamic):String {
        var type:String = e.type;
        var who = [for (f in ["agent", "role", "name"]) {
            var v:Dynamic = Reflect.field(e, f);
            if (v != null && v != "") Std.string(v);
        }].join("/");
        var body = "";
        switch (type) {
            case "session_start":
                body = 'cwd=${e.cwd} git_branch=${e.git_branch} model=${e.model}';
            case "message":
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
                body = Json.stringify(e.input);
            case "tool_result":
                body = (e.is_error == true ? "error: " : "") + Std.string(e.content);
            case "delegate_start":
                if (who == "") who = e.from + "→" + e.to;
                body = e.brief;
            case "delegate_end":
                if (who == "") who = e.from + "←" + e.to;
                body = e.summary;
            default:
        }
        return '[$i] ${e.ts} $type $who: ' + preview(body);
    }

    static function preview(s:String):String {
        s = StringTools.trim(~/\s+/g.replace(s == null ? "" : s, " "));
        return s.length > PREVIEW ? s.substr(0, PREVIEW - 1) + "…" : s;
    }
}
