// Agent loop (SPEC §Agent step).
//
// Each model round-trip rebuilds the request from the session JSONL
// (History.build), streams the reply, logs the assistant message, then runs
// every tool call it carried — whatever the stop_reason — logging a
// `tool_use` / `tool_result` pair per call, and loops. The JSONL stores
// provider-neutral (Anthropic-shaped) blocks; Provider converts per wire
// format, so the same loop drives `openai` and `anthropic`, and a resumed
// session can switch provider between turns.

import haxe.Json;
import sys.io.Process;
import Provider.ModelSpec;
import Provider.Providers;
import Provider.Usage;
import Session.SessionLog;
import Session.Clock;
import Session.Git;
import Session.Ulid;
import Tool.ToolResult;
import Tool.Registry;

typedef AgentSink = {
    var onText       : (text:String) -> Void;
    var onToolCall   : (name:String, input:String) -> Void;
    var onToolResult : (name:String, result:ToolResult) -> Void;
    var onTurnStart  : (turnIndex:Int) -> Void;
    var onError      : (msg:String) -> Void;
};

typedef AgentRunResult = {
    var stopReason : String;  // end_turn | max_tokens | cancelled | error | loop_cap
    var turns      : Int;
    var toolCalls  : Int;
    var tokensIn   : Int;
    var tokensOut  : Int;
    var context    : Int;     // in + out of the last round-trip
};

typedef ToolCall = { id:String, name:String, input:Dynamic };

typedef Cancel = {
    function get():Bool;
    function set(p:Process):Void;
    function clear():Void;
};

class AgentLoop {
    public static inline var MAX_ROUND_TRIPS = 50;

    // Runs one user turn; the caller has appended the user message to
    // `session` and checked the provider keys.
    public static function run(spec:ModelSpec, session:SessionLog, sink:AgentSink, cancel:Cancel):AgentRunResult {
        var key = Providers.apiKey(spec.wire);
        var agent = spec.agent;
        var tools = toolsFor(agent);
        var system = Prompts.render(agent, spec.model, tools, session.cwd);
        var result:AgentRunResult = {
            stopReason: "end_turn", turns: 0, toolCalls: 0,
            tokensIn: 0, tokensOut: 0, context: 0
        };

        while (true) {
            if (cancel.get()) {
                result.stopReason = "cancelled";
                break;
            }
            if (result.turns >= MAX_ROUND_TRIPS) {
                result.stopReason = "loop_cap";
                break;
            }
            var messages = History.build(session.entries(), agent);
            sink.onTurnStart(result.turns);
            result.turns++;

            var text = new StringBuf();
            var calls:Array<ToolCall> = [];
            var errored = false;
            var stopReason:Null<String> = null;
            var usage:Usage = { inTok: 0, outTok: 0, cacheRead: 0 };

            Provider.stream(spec, key, system, messages, tools, Provider.MAX_TOKENS, {
                onChunk: function(t) {
                    text.add(t);
                    sink.onText(t);
                },
                onToolStart: function(_, _) {},
                onToolStop: function(callId, name, inputJson) {
                    var parsed:Dynamic = try Json.parse(inputJson) catch (_:Dynamic) {};
                    calls.push({ id: callId, name: name, input: parsed });
                },
                onStop: function(sr, u) {
                    stopReason = sr;
                    usage = u;
                },
                onError: function(msg) {
                    errored = true;
                    sink.onError(msg);
                }
            }, cancel, cancel.set);
            cancel.clear();

            result.tokensIn += usage.inTok;
            result.tokensOut += usage.outTok;

            if (cancel.get()) {
                // Keep the partial text; the unfinished tool calls never ran.
                if (text.length > 0) session.append(assistant(agent, [{ type: "text", text: text.toString() }], null, "cancelled"));
                result.stopReason = "cancelled";
                break;
            }
            if (errored || stopReason == null) {
                // A provider error never writes an assistant message.
                result.stopReason = "error";
                break;
            }
            result.context = usage.inTok + usage.outTok;

            var content:Array<Dynamic> = [];
            if (text.length > 0) content.push({ type: "text", text: text.toString() });
            for (c in calls) content.push({ type: "tool_use", id: c.id, name: c.name, input: c.input });
            if (content.length > 0) session.append(assistant(agent, content, usage, stopReason));

            // Tools run whenever the turn carries calls: some OpenAI-compatible
            // servers report `stop` alongside tool calls.
            if (calls.length == 0) {
                result.stopReason = stopReason;
                break;
            }
            for (c in calls) {
                session.append({
                    type: "tool_use", id: Ulid.generate(), ts: Clock.nowIso(),
                    agent: agent, call_id: c.id, name: c.name, input: c.input
                });
                sink.onToolCall(c.name, Json.stringify(c.input));
                var tr = cancel.get() ? fail("cancelled before execution") : execute(c);
                result.toolCalls++;
                session.append({
                    type: "tool_result", id: Ulid.generate(), ts: Clock.nowIso(),
                    agent: agent, call_id: c.id, is_error: tr.isError, content: tr.content,
                    truncated: tr.truncated, original_bytes: tr.originalBytes
                });
                sink.onToolResult(c.name, tr);
            }
        }
        return result;
    }

    static function assistant(agent:String, content:Array<Dynamic>, usage:Null<Usage>, stopReason:String):Dynamic {
        var e:Dynamic = {
            type: "message", id: Ulid.generate(), ts: Clock.nowIso(),
            role: "assistant", agent: agent, content: content
        };
        if (usage != null) e.usage = { "in": usage.inTok, out: usage.outTok, cache_read: usage.cacheRead };
        e.stop_reason = stopReason;
        return e;
    }

    static function execute(c:ToolCall):ToolResult {
        var tool = Registry.get(c.name);
        if (tool == null) return fail("unknown tool: " + c.name);
        return try tool.run(c.input) catch (e:Dynamic) fail("tool threw: " + Std.string(e));
    }

    static function fail(msg:String):ToolResult
        return { content: msg, isError: true, truncated: false, originalBytes: 0 };

    // SPEC §Agents toolsets, restricted to the tools this track implements
    // (read_history / task_* / delegate arrive in steps 7–8).
    public static function toolNames(agent:String):Array<String> {
        return switch (agent) {
            case "explorer": ["bash", "grep", "read"];
            case "planner": ["grep", "read"];
            default: ["bash", "grep", "read", "write"];
        };
    }

    // Neutral (Anthropic) tool shape; Provider converts for openai.
    public static function toolsFor(agent:String):Array<Dynamic> {
        var out:Array<Dynamic> = [];
        for (name in toolNames(agent)) {
            var t = Registry.get(name);
            if (t != null) out.push({ name: t.name, description: t.description, input_schema: t.inputSchema });
        }
        return out;
    }
}

// JSONL entries → neutral `{role, content:[blocks]}` messages for one agent,
// repaired per SPEC §Rebuilding a request from the log. The log itself is
// never rewritten.
class History {
    public static inline var INTERRUPTED = "[tool call interrupted: no result recorded]";

    public static function build(entries:Array<Dynamic>, agent:String):Array<Dynamic> {
        var out:Array<Dynamic> = [];
        function push(role:String, blocks:Array<Dynamic>) {
            if (blocks.length == 0) return;
            var last = out.length > 0 ? out[out.length - 1] : null;
            // Rule 5: consecutive same-role messages merge.
            if (last != null && last.role == role) last.content = (last.content : Array<Dynamic>).concat(blocks);
            else out.push({ role: role, content: blocks });
        }

        var inRequest = new Map<String, Bool>();  // tool_use ids already sent
        var pending:Array<String> = [];           // calls of the open assistant turn
        var results = new Map<String, Dynamic>();
        var lateText:Array<Dynamic> = [];         // user text that arrived before the results

        // Results for one assistant turn: one user message, before any text.
        function closeTurn() {
            if (pending.length == 0) return;
            var blocks:Array<Dynamic> = [for (id in pending) results.exists(id) ? results.get(id)
                : { type: "tool_result", tool_use_id: id, content: INTERRUPTED, is_error: true }]; // rule 2
            push("user", blocks.concat(lateText));
            pending = [];
            results.clear();
            lateText = [];
        }

        var delegateDepth = 0;
        for (e in entries) {
            var type:String = e.type;
            // Rule 1: a delegate's span belongs to the sub-agent.
            if (delegateDepth > 0) {
                if (type == "delegate_start") delegateDepth++;
                else if (type == "delegate_end") delegateDepth--;
                continue;
            }
            if (type == "delegate_start" && e.from == agent) {
                delegateDepth = 1;
                continue;
            }
            // Entries without a tag predate the `agent` requirement.
            if (e.agent != null && e.agent != agent) continue;
            var content:Array<Dynamic> = Std.isOfType(e.content, Array) ? e.content : [];

            switch (type) {
                case "message" if (e.role == "user"):
                    var texts = [for (b in content) if (b.type == "text" && b.text != null && b.text != "") b];
                    if (pending.length > 0) lateText = lateText.concat(texts) else push("user", texts);
                case "message" if (e.role == "assistant"):
                    closeTurn();
                    var blocks:Array<Dynamic> = [];
                    for (b in content) {
                        if (b.type == "text" && b.text != null && b.text != "") blocks.push(b);
                        else if (b.type == "tool_use" && b.id != null && !inRequest.exists(b.id)) { // rule 4
                            inRequest.set(b.id, true);
                            pending.push(b.id);
                            blocks.push(b);
                        }
                    }
                    push("assistant", blocks);
                case "tool_result":
                    // Rule 3 (no matching tool_use in the request) and rule 4
                    // (a second result for the same call) both drop it.
                    var id:String = e.call_id;
                    if (pending.indexOf(id) >= 0 && !results.exists(id))
                        results.set(id, { type: "tool_result", tool_use_id: id, content: Std.string(e.content), is_error: e.is_error == true });
                default:
                    // session_start, and standalone tool_use entries (calls are
                    // taken from the assistant message's content).
            }
        }
        closeTurn();

        // Providers want a user turn first. Dropping a leading assistant turn
        // orphans its results, so strip those too.
        while (out.length > 0 && out[0].role != "user") {
            out.shift();
            if (out.length > 0) {
                out[0].content = [for (b in (out[0].content : Array<Dynamic>)) if (b.type != "tool_result") b];
                if ((out[0].content : Array<Dynamic>).length == 0) out.shift();
            }
        }
        return out;
    }
}

// prompts/*.md, embedded at compile time via `-resource` in build.hxml.
class Prompts {
    public static function render(agent:String, model:String, tools:Array<Dynamic>, pwd:String):String {
        var tpl = haxe.Resource.getString(agent);
        if (tpl == null) tpl = haxe.Resource.getString("coder");
        var branch = Git.currentBranch();
        var toolList = [for (t in tools) "- `" + t.name + "` — " + firstLine(t.description)].join("\n");
        var vars = [
            "pwd" => pwd,
            "git_branch" => branch == "" ? "no git" : branch,
            "date" => DateTools.format(Date.now(), "%Y-%m-%d"),
            "model" => model,
            "tools" => toolList,
            "task" => "none",
            "observations" => ""
        ];
        for (k => v in vars) tpl = StringTools.replace(tpl, "{{" + k + "}}", v);
        return tpl;
    }

    static function firstLine(s:String):String {
        var i = s.indexOf("\n");
        return i < 0 ? s : s.substr(0, i);
    }
}
