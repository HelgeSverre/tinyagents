// Agent loop (SPEC §Agent step), delegation, and the request builder.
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
import Session.LogLines;
import Session.Entries;
import Session.Clock;
import Session.Git;
import Session.Ulid;
import Tool.ToolResult;
import Tool.Registry;
import Tool.DelegateTool;

// Where a loop's transcript goes (Main.Output implements it). `forAgent`
// gives a delegated sub-agent its own `[<agent>]` prefix.
typedef AgentSink = {
    var onText          : (text:String) -> Void;
    var onToolCall      : (name:String, input:Dynamic) -> Void;
    var onToolResult    : (name:String, result:ToolResult) -> Void;
    var onDelegateStart : (agent:String, brief:String) -> Void;
    var onDelegateEnd   : (result:ToolResult) -> Void;
    var forAgent        : (agent:String) -> AgentSink;
};

typedef AgentRunResult = {
    var stopReason : String;  // end_turn | max_tokens | cancelled | error | loop_cap
    var turns      : Int;
    var toolCalls  : Int;
    var tokensIn   : Int;
    var tokensOut  : Int;
    var context    : Int;     // in + out of the last round-trip
    var finalText  : String;  // the last non-empty assistant text
    var error      : Null<String>; // provider error still to print (stopReason "error")
};

// How a delegation ended for the caller: a tool result to continue with, or
// a sub-agent failure (provider error) that ends the caller's turn as well.
enum DelegateOutcome {
    Returned(result:ToolResult);
    Failed(result:ToolResult);
}

typedef ToolCall = { id:String, name:String, input:Dynamic };

typedef Cancel = {
    function get():Bool;
    function set(p:Process):Void;
    function clear():Void;
};

class AgentLoop {
    public static inline var MAX_ROUND_TRIPS = 50;
    public static inline var CANCELLED = "[cancelled by user]";

    // Runs one agent loop to completion. The caller has appended the user
    // message (for a delegate, the brief as the sub-agent's user message) to `session` and checked the
    // provider keys. A delegated sub-agent is a nested call of this function
    // on the same session, with its own 50-round-trip cap.
    public static function run(spec:ModelSpec, session:SessionLog, sink:AgentSink, cancel:Cancel):AgentRunResult {
        var key = Providers.apiKey(spec.wire);
        var agent = spec.agent;
        var tools = toolsFor(agent);
        var branch = Git.currentBranch();
        var budget = Recall.budget();
        var result:AgentRunResult = {
            stopReason: "end_turn", turns: 0, toolCalls: 0,
            tokensIn: 0, tokensOut: 0, context: 0, finalText: "", error: null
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
            // Rebuilt from the log every round-trip: the safe buffer, the
            // manifest and the task snapshot all follow what was just written.
            var log = session.load();
            var req = History.build(log, agent, budget);
            var system = Prompts.render(agent, spec.model, tools, session.cwd, branch, TaskBoard.render(session))
                + "\n\n" + Recall.manifest(req.dropped, log.entries.length);
            result.turns++;

            var text = new StringBuf();
            var calls:Array<ToolCall> = [];
            var errored = false;
            var stopReason:Null<String> = null;
            var usage:Usage = { inTok: 0, outTok: 0, cacheRead: 0 };

            Provider.stream(spec, key, system, req.messages, tools, Provider.MAX_TOKENS, {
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
                    result.error = msg;
                }
            }, cancel, cancel.set);
            cancel.clear();

            result.tokensIn += usage.inTok;
            result.tokensOut += usage.outTok;
            if (text.length > 0) result.finalText = text.toString();

            if (cancel.get()) {
                // Keep the partial text; the unfinished tool calls never ran.
                if (text.length > 0) session.append(assistant(agent, [{ type: "text", text: text.toString() }], null, "cancelled"));
                result.stopReason = "cancelled";
                break;
            }
            if (errored || stopReason == null) {
                // A provider error never writes an assistant message.
                result.stopReason = "error";
                if (result.error == null) result.error = "stream ended without a stop reason";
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
            var aborted = false;
            for (c in calls) {
                if (aborted) break; // the unrun calls get synthetic results (History rule 2)
                session.append({
                    type: "tool_use", id: Ulid.generate(), ts: Clock.nowIso(),
                    agent: agent, call_id: c.id, name: c.name, input: c.input
                });
                var tr:ToolResult;
                if (c.name == "delegate") {
                    if (cancel.get()) tr = cancelled();
                    else switch (delegate(spec, session, sink, cancel, c)) {
                        case Returned(r): tr = r;
                        case Failed(r):
                            // A sub-agent's provider error ends this turn too;
                            // the delegate line already printed it.
                            tr = r;
                            aborted = true;
                            result.stopReason = "error";
                    }
                } else {
                    sink.onToolCall(c.name, c.input);
                    tr = cancel.get() ? cancelled() : execute(c);
                    if (cancel.get()) tr = cancelled();
                    sink.onToolResult(c.name, tr);
                }
                result.toolCalls++;
                session.append({
                    type: "tool_result", id: Ulid.generate(), ts: Clock.nowIso(),
                    agent: agent, call_id: c.id, is_error: tr.isError, content: tr.content,
                    truncated: tr.truncated, original_bytes: tr.originalBytes
                });
            }
            if (aborted) break;
        }
        return result;
    }

    // `delegate(agent, brief)`: pause this loop, run the target agent's loop
    // in-process on the same session (its entries tagged with its name,
    // bracketed by delegate_start / delegate_end), and hand its final text
    // back as the tool result.
    static function delegate(caller:ModelSpec, session:SessionLog, sink:AgentSink, cancel:Cancel, c:ToolCall):DelegateOutcome {
        var target:String = c.input != null && Std.isOfType(c.input.agent, String) ? c.input.agent : "";
        var brief:String = c.input != null && Std.isOfType(c.input.brief, String) ? c.input.brief : "";
        sink.onDelegateStart(target, brief);
        var refusal = if (target == caller.agent) 'delegate: the $target cannot delegate to itself'
            else if (DelegateTool.TARGETS.indexOf(target) < 0) 'delegate: unknown agent "$target" (expected explorer or planner)'
            else if (StringTools.trim(brief) == "") "delegate: brief is empty"
            else null;
        if (refusal != null) {
            // Transcript: the start line, then `    → error: <msg>`.
            var tr = fail(refusal);
            sink.onToolResult("delegate", tr);
            return Returned(tr);
        }

        session.append({
            type: "delegate_start", id: Ulid.generate(), ts: Clock.nowIso(),
            from: caller.agent, to: target, parent_call_id: c.id, brief: brief
        });
        // The brief is logged a second time as the sub-agent's user turn.
        session.append({
            type: "message", id: Ulid.generate(), ts: Clock.nowIso(),
            role: "user", agent: target, content: [{ type: "text", text: brief }]
        });
        var outcome:DelegateOutcome = try {
            var r = run(Providers.resolve(target), session, sink.forAgent(target), cancel);
            switch (r.stopReason) {
                case _ if (cancel.get()): Returned(cancelled());
                case "end_turn":
                    Returned({ content: r.finalText, isError: false, truncated: false, originalBytes: r.finalText.length });
                case "error":
                    Failed(fail(r.error != null ? r.error : 'the $target failed'));
                case "loop_cap":
                    Returned(fail('delegate: the $target stopped after $MAX_ROUND_TRIPS model round-trips'));
                default:
                    Returned(fail('delegate: the $target stopped with ${r.stopReason}' + (r.finalText != "" ? ": " + r.finalText : "")));
            }
        } catch (e:Dynamic) {
            Failed(fail('delegate: the $target failed: ' + Std.string(e)));
        };
        var tr = switch (outcome) {
            case Returned(r) | Failed(r): r;
        };
        session.append({
            type: "delegate_end", id: Ulid.generate(), ts: Clock.nowIso(),
            from: caller.agent, to: target, parent_call_id: c.id, summary: tr.content
        });
        sink.onDelegateEnd(tr);
        return outcome;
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

    static function cancelled():ToolResult
        return { content: CANCELLED, isError: true, truncated: false, originalBytes: 0, summary: "cancelled" };

    // SPEC §Agents toolsets.
    public static function toolNames(agent:String):Array<String> {
        var tasks = ["task_create", "task_update", "task_list", "task_get_active"];
        return switch (agent) {
            case "explorer": ["bash", "grep", "read", "read_history"];
            case "planner": ["grep", "read", "read_history"].concat(tasks).concat(["delegate"]);
            default: ["bash", "grep", "read", "write", "read_history"].concat(tasks).concat(["delegate"]);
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

    // Whether a user message for `agent` follows the delegate_start at `i`.
    static function briefFollows(log:LogLines, i:Int, agent:String):Bool {
        if (i + 1 >= log.entries.length) return false;
        var n:Dynamic = log.entries[i + 1];
        return n.type == "message" && n.role == "user" && (n.agent == null || n.agent == agent);
    }

    // `dropped`: entries 0..dropped-1 of the log are outside the safe buffer
    // (0 when nothing was cut).
    public static function build(log:LogLines, agent:String, budget:Int):{ messages:Array<Dynamic>, dropped:Int } {
        // Pass 1: the entries that belong in this agent's request. Rule 1: a
        // delegate span it started belongs to the sub-agent. Entries without
        // an `agent` tag predate the requirement and count for everyone.
        var mine:Array<Int> = [];
        var delegateDepth = 0;
        for (i in 0...log.entries.length) {
            var e:Dynamic = log.entries[i];
            var type:String = e.type;
            if (delegateDepth > 0) {
                if (type == "delegate_start") delegateDepth++;
                else if (type == "delegate_end") delegateDepth--;
                continue;
            }
            if (type == "delegate_start" && e.from == agent) {
                delegateDepth = 1;
                continue;
            }
            // A delegation to this agent: the user message logged right after
            // it is the agent's user turn. Haxe sessions from before that
            // message was written fall back to delegate_start's brief.
            if (type == "delegate_start" && e.to == agent) {
                if (!briefFollows(log, i, agent)) mine.push(i);
                continue;
            }
            // Standalone tool_use entries are for jq and read_history; calls
            // come from the assistant message's content.
            if (type != "message" && type != "tool_result") continue;
            if (e.agent != null && e.agent != agent) continue;
            mine.push(i);
        }

        // Safe buffer: newest first while the estimate fits the budget; stop
        // at the first entry that does not (never skip one to fit an older).
        // The newest user turn (and everything after it) is always kept, even
        // past the budget — an empty request is a 400. The budget counts only
        // this agent's entries.
        var keep = mine.length - 1;
        var k = mine.length;
        while (--k >= 0) {
            var e:Dynamic = log.entries[mine[k]];
            if ((e.type == "message" && e.role == "user") || e.type == "delegate_start") {
                keep = k;
                break;
            }
        }
        var start = mine.length;
        var used = 0;
        while (start > 0) {
            var t = Recall.tokens(log.bytes[mine[start - 1]]);
            if (used + t > budget && start <= keep) break;
            used += t;
            start--;
        }
        var dropped = start > 0 && start < mine.length ? mine[start] : 0;
        var entries = [for (k in start...mine.length) log.entries[mine[k]]];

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

        for (e in entries) {
            var type:String = e.type;
            var content:Array<Dynamic> = Std.isOfType(e.content, Array) ? e.content : [];

            switch (type) {
                case "delegate_start": // fallback only, see pass 1
                    var text:String = e.brief != null ? Std.string(e.brief) : "";
                    var texts:Array<Dynamic> = text != "" ? [{ type: "text", text: text }] : [];
                    if (pending.length > 0) lateText = lateText.concat(texts) else push("user", texts);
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

        // Rule 0: providers want a user turn first (the safe-buffer cut can
        // start mid-exchange). Dropping a leading assistant turn orphans its
        // results, so strip those too.
        while (out.length > 0 && out[0].role != "user") {
            out.shift();
            if (out.length > 0) {
                out[0].content = [for (b in (out[0].content : Array<Dynamic>)) if (b.type != "tool_result") b];
                if ((out[0].content : Array<Dynamic>).length == 0) out.shift();
            }
        }
        return { messages: out, dropped: dropped };
    }
}

// prompts/*.md, embedded at compile time via `-resource` in build.hxml.
class Prompts {
    public static function render(agent:String, model:String, tools:Array<Dynamic>, pwd:String, branch:Null<String>, task:String):String {
        var tpl = haxe.Resource.getString(agent);
        if (tpl == null) tpl = haxe.Resource.getString("coder");
        var toolList = [for (t in tools) "- `" + t.name + "` — " + firstLine(t.description)].join("\n");
        var vars = [
            "pwd" => pwd,
            "git_branch" => branch == null ? "no git branch" : branch,
            "date" => DateTools.format(Date.now(), "%Y-%m-%d"),
            "model" => model,
            "tools" => toolList,
            "task" => task,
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
