// Step 6 — Agent loop.
//
// SPEC §Agent step: build request → stream → on tool_use execute tools,
// append tool_result entries → re-request → repeat until the provider stops
// for any reason other than tool_use.
//
// The conversation sent to the provider is rebuilt from the session JSONL
// (History.fromEntries), which stores provider-neutral Anthropic-shaped
// blocks. Provider.requestBody converts to the active wire format, so the
// same loop drives both `openai` and `anthropic`, and `--resume` can switch
// provider between turns.
//
// Glue between Provider.stream (SSE → callbacks), Registry (tool dispatch),
// SessionLog (JSONL) and a sink (stdout in headless mode, Tui otherwise).

import haxe.Json;
import sys.io.Process;
import Provider.ModelSpec;
import Provider.Providers;
import Provider.Usage;
import Session.SessionLog;
import Session.Entries;
import Session.Clock;
import Session.Git;
import Tool.ToolResult;
import Tool.Registry;

typedef AgentSink = {
    var onText       : (text:String) -> Void;
    var onToolNotice : (name:String, input:String) -> Void;
    var onToolResult : (name:String, result:ToolResult) -> Void;
    var onTurnStart  : (turnIndex:Int) -> Void;
    var onTurnEnd    : (turnIndex:Int, stopReason:String) -> Void;
    var onError      : (msg:String) -> Void;
};

typedef AgentRunResult = {
    var stopReason : String;  // end_turn | max_tokens | cancelled | error | max_turns
    var turns      : Int;
    var toolCalls  : Int;
    var tokensIn   : Int;
    var tokensOut  : Int;
    var assistantText : String;
};

typedef ToolCall = { id:String, name:String, input:Dynamic };

class AgentLoop {
    // Safety cap on provider round-trips within one user turn.
    public static inline var MAX_TURNS = 50;

    // Runs one user turn to a terminal state. The caller has already
    // appended the user message to `session`; with no session the prompt
    // alone is sent. Throws Provider.MissingKey before any request if the
    // agent's provider key is unset.
    public static function run(
        spec       : ModelSpec,
        userPrompt : String,
        session    : SessionLog,
        sink       : AgentSink,
        stopFlag   : { function get():Bool; },
        handle     : { function set(p:Process):Void; function clear():Void; }
    ):AgentRunResult {
        var key = Providers.apiKey(spec.wire);
        var agent = spec.agent;
        var tools = toolsFor(agent);
        var system = Prompts.render(agent, spec.model, tools);

        var messages = session != null
            ? History.fromEntries(SessionLog.readAllEntries(session.id), agent)
            : [];
        if (messages.length == 0) messages.push({ role: "user", content: [{ type: "text", text: userPrompt }] });

        var result:AgentRunResult = {
            stopReason: "end_turn", turns: 0, toolCalls: 0,
            tokensIn: 0, tokensOut: 0, assistantText: ""
        };
        var allText = new StringBuf();
        inline function nextId(kind:String) return session.id + "-" + kind + EntrySeq.next();

        var turn = 0;
        while (true) {
            if (turn >= MAX_TURNS) {
                result.stopReason = "max_turns";
                break;
            }
            if (stopFlag.get()) {
                result.stopReason = "cancelled";
                break;
            }
            sink.onTurnStart(turn);

            var turnText = new StringBuf();
            var calls:Array<ToolCall> = [];
            var errored = false;
            var stopReason:String = null;
            var usage:Usage = { inTok: 0, outTok: 0, cacheRead: 0 };

            Provider.stream(spec, key, system, messages, tools, {
                onChunk: function(text) {
                    turnText.add(text);
                    allText.add(text);
                    sink.onText(text);
                },
                onToolStart: function(_, _) {},
                onToolStop: function(callId, name, inputJson) {
                    var parsed:Dynamic = try Json.parse(inputJson) catch (_:Dynamic) {};
                    calls.push({ id: callId, name: name, input: parsed });
                    sink.onToolNotice(name, inputJson);
                },
                onStop: function(sr, u) {
                    stopReason = sr;
                    usage = u;
                },
                onError: function(msg) {
                    errored = true;
                    sink.onError(msg);
                }
            }, stopFlag, function(p) handle.set(p));
            handle.clear();

            result.tokensIn += usage.inTok;
            result.tokensOut += usage.outTok;

            var cancelled = stopFlag.get();
            if (cancelled || errored || stopReason == null) {
                // Persist partial text only; dangling tool calls are dropped
                // so the log never holds a tool_use without its result.
                var reason = cancelled ? "cancelled" : "error";
                if (session != null && turnText.length > 0) {
                    try session.append(Entries.assistantMessage(nextId("a"), agent, turnText.toString(), false, 0, 0, 0, reason))
                    catch (_:Dynamic) {}
                }
                result.stopReason = reason;
                break;
            }

            var content:Array<Dynamic> = [];
            if (turnText.length > 0) content.push({ type: "text", text: turnText.toString() });
            for (c in calls) content.push({ type: "tool_use", id: c.id, name: c.name, input: c.input });

            if (session != null) {
                try {
                    session.append({
                        type: "message", id: nextId("a"), ts: Clock.nowIso(),
                        role: "assistant", agent: agent, content: content,
                        usage: { "in": usage.inTok, out: usage.outTok, cache_read: usage.cacheRead },
                        stop_reason: stopReason
                    });
                    session.recordUsage(usage.inTok, usage.outTok, usage.cacheRead);
                } catch (_:Dynamic) {}
            }
            if (content.length > 0) messages.push({ role: "assistant", content: content });

            if (stopReason != "tool_use" || calls.length == 0) {
                sink.onTurnEnd(turn, stopReason);
                result.stopReason = stopReason;
                break;
            }

            // Every tool_use gets a tool_result, even if cancelled mid-batch,
            // so the history stays valid for both wire formats.
            var results:Array<Dynamic> = [];
            for (c in calls) {
                var tr = stopFlag.get() ? fail("cancelled before execution") : execute(c);
                result.toolCalls++;
                sink.onToolResult(c.name, tr);
                if (session != null) {
                    try {
                        session.append({
                            type: "tool_use", id: nextId("tu"), ts: Clock.nowIso(),
                            call_id: c.id, name: c.name, input: c.input
                        });
                        session.append({
                            type: "tool_result", id: nextId("tr"), ts: Clock.nowIso(),
                            call_id: c.id, is_error: tr.isError, content: tr.content,
                            truncated: tr.truncated, original_bytes: tr.originalBytes
                        });
                    } catch (_:Dynamic) {}
                }
                results.push({ type: "tool_result", tool_use_id: c.id, content: tr.content, is_error: tr.isError });
            }
            messages.push({ role: "user", content: results });

            sink.onTurnEnd(turn, stopReason);
            turn++;
            result.turns = turn;
        }

        result.assistantText = allText.toString();
        return result;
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

// Entry ids within a session only need to be unique; a counter seeded from
// the clock keeps ids from colliding across resumed runs.
private class EntrySeq {
    static var n:Int = -1;
    public static function next():String {
        if (n < 0) n = Std.int((Sys.time() * 1000) % 100000000);
        return Std.string(++n);
    }
}

// JSONL entries → neutral `{role, content:[blocks]}` messages for one agent.
class History {
    public static function fromEntries(entries:Array<Dynamic>, agent:String):Array<Dynamic> {
        // Results are stored as separate entries; index them by call id.
        var results = new Map<String, Dynamic>();
        for (e in entries) if (e.type == "tool_result" && e.call_id != null) results.set(e.call_id, e);

        var out:Array<Dynamic> = [];
        function push(role:String, blocks:Array<Dynamic>) {
            if (blocks.length == 0) return;
            var last = out.length > 0 ? out[out.length - 1] : null;
            if (last != null && last.role == role) {
                var merged:Array<Dynamic> = last.content;
                last.content = merged.concat(blocks);
            } else {
                out.push({ role: role, content: blocks });
            }
        }

        for (e in entries) {
            if (e.type != "message") continue;
            if (e.agent != null && e.agent != agent) continue;
            var content:Array<Dynamic> = Std.isOfType(e.content, Array) ? e.content : [];
            if (e.role == "user") {
                push("user", [for (b in content) if (b.type == "text" && b.text != null && b.text != "") b]);
            } else if (e.role == "assistant") {
                var blocks:Array<Dynamic> = [];
                var answered:Array<Dynamic> = [];
                for (b in content) {
                    if (b.type == "text" && b.text != null && b.text != "") blocks.push(b);
                    else if (b.type == "tool_use" && results.exists(b.id)) {
                        blocks.push(b);
                        var r = results.get(b.id);
                        answered.push({ type: "tool_result", tool_use_id: b.id, content: Std.string(r.content), is_error: r.is_error == true });
                    }
                }
                push("assistant", blocks);
                push("user", answered);
            }
        }
        // Providers require the conversation to start with a user turn.
        while (out.length > 0 && out[0].role != "user") out.shift();
        return out;
    }
}

// prompts/*.md, embedded at compile time via `-resource` in build.hxml.
class Prompts {
    public static function render(agent:String, model:String, tools:Array<Dynamic>):String {
        var tpl = haxe.Resource.getString(agent);
        if (tpl == null) tpl = haxe.Resource.getString("coder");
        var pwd = try Sys.getCwd() catch (_:Dynamic) ".";
        if (pwd.length > 1 && StringTools.endsWith(pwd, "/")) pwd = pwd.substr(0, pwd.length - 1);
        var branch = Git.currentBranch(pwd);
        var toolList = [for (t in tools) "- `" + t.name + "` — " + firstLine(t.description)].join("\n");
        var vars = [
            "pwd" => pwd,
            "git_branch" => (branch == null || branch == "") ? "no git" : branch,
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
