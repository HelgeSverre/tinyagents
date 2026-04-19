// Step 6 — Agent loop.
//
// SPEC §Agent step: stream → on tool_use blocks → execute tools → build
// next turn with tool_result user message → re-POST → repeat until
// stop_reason=end_turn. Bounded at 10 turn-pairs.
//
// This file is the glue between:
//   - Provider.streamAgent (SSE parser that emits text + tool_use events)
//   - Registry (tool dispatch)
//   - SessionLog (JSONL append of assistant/tool_use/tool_result entries)
//   - the TUI / stdout sink (text rendering, per-tool inline notices)
//
// Concurrency: runs on the same reader-thread pattern as step 3's
// streamPrompt. The caller hands us a pre-constructed StopFlag + the
// ProcessHandle we should populate; we call streamAgent N times
// sequentially (NOT concurrently), so only one curl child is live at
// any moment. Esc cancellation: stopFlag is shared across turns, so
// cancelling mid-turn aborts the loop cleanly.
//
// Why a separate file from Main.hx: keeps the loop + message-building
// logic unit-testable (no TUI state), and makes the --agent-prompt
// headless path and the TUI path share code.
//
// APIs this file depends on that a real `haxe build.hxml` would need
// to validate:
//   - `haxe.Json.stringify` / `.parse` round-trip through
//     `sys.io.Process` stdin via curl. Used extensively — same
//     assumption Provider.hx step 2/3 already rest on.
//   - Structural typing of the `messages` array handed to
//     Provider.streamAgent. We build each message as a Dynamic
//     anon object. Field-order → JSON-key-order on hxcpp: same
//     assumption Session.hx step 4 relies on.
//   - `Reflect.setField` on a Dynamic anon object to tack on
//     optional fields (`usage`, `stop_reason`). Verified idiom in
//     Session.hx Entries builder.

import haxe.Json;
import sys.io.Process;
import Session.SessionLog;
import Session.Entries;
import Session.Time;
import Tool.ToolResult;
import Tool.Registry;

// Callbacks the loop invokes as events unfold. `onText` fires for every
// text_delta, `onToolNotice` for `[tool] <name>` inline markers (stderr
// in headless mode; scrollback in the TUI), `onTurnStart` / `onTurnEnd`
// for per-turn bookkeeping (token counters, activity line). `onDone`
// fires once the loop terminates (normally, max-turn, cancelled, or
// errored) with cumulative usage.
typedef AgentSink = {
    var onText       : (text:String) -> Void;              // text_delta chunk
    var onToolNotice : (name:String, input:String) -> Void; // "[tool] <name> <input-summary>"
    var onToolResult : (name:String, result:ToolResult) -> Void; // after execution
    var onTurnStart  : (turnIndex:Int) -> Void;            // turn starts (0-based)
    var onTurnEnd    : (turnIndex:Int, stopReason:String) -> Void;
    var onError      : (msg:String) -> Void;               // provider / parse / tool-dispatch
};

// Result shape the loop returns to the caller. stopReason is the final
// provider-reported reason (end_turn on clean finish, cancelled on
// user Esc, error on transport fail, max_turns on the safety cap).
typedef AgentRunResult = {
    var stopReason : String;  // end_turn | cancelled | error | max_turns
    var turns      : Int;     // number of turn-pairs run
    var toolCalls  : Int;     // total tool calls executed
    var tokensIn   : Int;     // cumulative input tokens
    var tokensOut  : Int;     // cumulative output tokens
    var assistantText : String; // concatenated final assistant text (what to show)
};

class AgentLoop {
    // SPEC §Agent step "Max 10 turn-pairs." A turn-pair is one
    // assistant-message + (optional) tool batch + follow-up user message.
    // We increment the counter after each assistant-message-with-tool_use
    // dispatch; stop_reason=end_turn exits the loop without consuming a
    // turn.
    public static inline var MAX_TURNS = 10;

    // System prompt — placeholder for step 6. SPEC has a template
    // system under prompts/*.md that step 8 renders with substitutions;
    // step 6 uses a minimal inline string so the verification target
    // ("create a file hello.txt with contents 'hi'") lands.
    //
    // Kept intentionally terse: the real coder.md lives at
    // ../prompts/coder.md and gets embedded in step 7+.
    public static inline var SYSTEM_PROMPT =
        "You are the coder agent for tinyagent. You have access to tools " +
        "for reading, writing, searching, and running shell commands. " +
        "When the user asks you to do something, call the appropriate " +
        "tool(s), verify the result, and report concisely. Prefer small " +
        "diffs. No comments unless asked.";

    // Entry point. Runs the full loop to terminal state. Blocks the
    // calling thread until done.
    //
    // Params:
    //   userPrompt  — the initial user turn's text.
    //   apiKey      — ANTHROPIC_API_KEY.
    //   session     — optional JSONL log. null to skip JSONL writes.
    //   sessionIdForEntries — prefix for entry ids (e.g. "<ulid>-t1-");
    //                          caller generates a unique turn suffix.
    //   sink        — event callbacks (see AgentSink).
    //   stopFlag    — shared with the input thread for Esc cancellation.
    //   handle      — shared curl process handle (kill() on Esc).
    public static function run(
        userPrompt : String,
        apiKey     : String,
        session    : SessionLog,
        agent      : String,
        sink       : AgentSink,
        stopFlag   : { function get():Bool; },
        handle     : { function set(p:Process):Void; function clear():Void; }
    ):AgentRunResult {
        // Build the initial messages list. SPEC §Safe buffer (step 8)
        // describes the shape [system_prompt, task_snapshot, safe_buffer,
        // history_manifest]. Step 6 is simpler — just a single user
        // message to start; system prompt goes in the top-level `system`
        // field per Anthropic's API, not as a role.
        var messages:Array<Dynamic> = [];
        messages.push({
            role: "user",
            content: [ { type: "text", text: userPrompt } ]
        });

        var tools = toolsForRequest();

        var result:AgentRunResult = {
            stopReason: "end_turn",
            turns: 0,
            toolCalls: 0,
            tokensIn: 0,
            tokensOut: 0,
            assistantText: ""
        };

        var userSeq = 1;   // already wrote user turn 1 above (caller does it too via Main.hx)
        var asstSeq = 0;
        var toolSeq = 0;

        // Accumulates all assistant *text* produced across turns —
        // what we show back to the caller as the "final answer". Tool
        // calls are side-effects; the user cares about the text in
        // between + after them.
        var allText = new StringBuf();

        var turn = 0;
        while (turn < MAX_TURNS) {
            if (stopFlag.get()) {
                result.stopReason = "cancelled";
                break;
            }
            sink.onTurnStart(turn);

            // Per-turn accumulators. We rebuild the assistant content
            // array from the stream events so we can push it back as
            // the provider-mandated "assistant" message in the next
            // turn's request (tool_use blocks must be echoed verbatim).
            var turnText = new StringBuf();
            var turnToolUses:Array<Dynamic> = [];  // {type:"tool_use",id,name,input}
            var turnErrored:Bool = false;
            var turnStopReason:String = null;
            var turnInTok  = 0;
            var turnOutTok = 0;

            // Per-turn tool-call capture: onToolStop fires once per
            // completed tool_use block. We push a record here and
            // dispatch after the stream terminates (stop_reason=tool_use)
            // rather than inline, so we don't race the SSE reader.
            Provider.streamAgent(
                messages,
                tools,
                SYSTEM_PROMPT,
                apiKey,
                {
                    onChunk: function(text:String) {
                        turnText.add(text);
                        allText.add(text);
                        sink.onText(text);
                    },
                    onToolStart: function(callId:String, name:String, index:Int) {
                        // Nothing to do here — we wait for the full
                        // input on onToolStop. We COULD render an
                        // early "[tool] <name> (preparing)" marker,
                        // but partial JSON isn't useful to show.
                    },
                    onToolStop: function(callId:String, name:String, index:Int, inputJson:String) {
                        // Parse the accumulated input JSON. Store
                        // both the raw string (for JSONL / next
                        // request) and a parsed Dynamic (for
                        // Tool.run). Defensive: a malformed input
                        // is recorded but tool dispatch will fail.
                        var parsed:Dynamic = null;
                        try { parsed = Json.parse(inputJson); }
                        catch (_:Dynamic) { parsed = {}; }
                        turnToolUses.push({
                            type: "tool_use",
                            id:   callId,
                            name: name,
                            input: parsed
                        });
                        sink.onToolNotice(name, inputJson);
                    },
                    onStop: function(stopReason:String, inTok:Int, outTok:Int) {
                        turnStopReason = stopReason;
                        turnInTok  = inTok;
                        turnOutTok = outTok;
                    },
                    onError: function(msg:String) {
                        turnErrored = true;
                        sink.onError(msg);
                    }
                },
                stopFlag,
                function(p:Process) { handle.set(p); }
            );
            handle.clear();

            result.tokensIn  += turnInTok;
            result.tokensOut += turnOutTok;

            // Stream aborted (Esc) or errored out → bail.
            if (stopFlag.get()) {
                result.stopReason = "cancelled";
                // Still persist the partial assistant text we captured
                // before the break.
                if (session != null) {
                    try {
                        session.append(Entries.assistantMessage(
                            session.id + "-a" + (++asstSeq), agent,
                            turnText.toString(), false, 0, 0, 0, "cancelled"
                        ));
                    } catch (_:Dynamic) {}
                }
                break;
            }
            if (turnErrored) {
                result.stopReason = "error";
                if (session != null) {
                    try {
                        session.append(Entries.assistantMessage(
                            session.id + "-a" + (++asstSeq), agent,
                            turnText.toString(), false, 0, 0, 0, "error"
                        ));
                    } catch (_:Dynamic) {}
                }
                break;
            }

            // Build the assistant message entry for JSONL + the
            // messages array (the provider wants the full content
            // list echoed back next turn).
            var assistantContent:Array<Dynamic> = [];
            if (turnText.length > 0) {
                assistantContent.push({ type: "text", text: turnText.toString() });
            }
            for (tu in turnToolUses) {
                assistantContent.push({
                    type: "tool_use",
                    id:    tu.id,
                    name:  tu.name,
                    input: tu.input
                });
            }

            // JSONL: one "assistant" message entry with the content
            // array (text blocks + tool_use blocks). We use a
            // specialised writer because Entries.assistantMessage from
            // step 4 assumes a text-only content list.
            if (session != null) {
                try {
                    session.append(assistantMessageWithBlocks(
                        session.id + "-a" + (++asstSeq), agent,
                        assistantContent,
                        turnInTok, turnOutTok, turnStopReason
                    ));
                    session.recordUsage(turnInTok, turnOutTok, 0);
                } catch (_:Dynamic) {}
            }

            // Append to provider-conversation for the next request.
            messages.push({ role: "assistant", content: assistantContent });

            // Terminal stop? Break before any tool dispatch. SPEC
            // §Agent step: on stop_reason=end_turn, return control.
            if (turnStopReason != "tool_use" || turnToolUses.length == 0) {
                sink.onTurnEnd(turn, turnStopReason);
                result.stopReason = (turnStopReason != null) ? turnStopReason : "end_turn";
                break;
            }

            // Dispatch all tool calls from this turn. Each tool's
            // output becomes one tool_result content block in a
            // single follow-up user message (Anthropic requires all
            // tool_use blocks from the prior assistant turn to have
            // matching tool_result blocks before the next assistant
            // turn).
            var toolResults:Array<Dynamic> = [];
            for (tu in turnToolUses) {
                if (stopFlag.get()) break;

                var tool = Registry.get(tu.name);
                var tr:ToolResult;
                if (tool == null) {
                    tr = {
                        content: "unknown tool: " + tu.name,
                        isError: true,
                        truncated: false,
                        originalBytes: 0
                    };
                } else {
                    try {
                        tr = tool.run(tu.input);
                    } catch (e:Dynamic) {
                        tr = {
                            content: "tool threw: " + Std.string(e),
                            isError: true,
                            truncated: false,
                            originalBytes: 0
                        };
                    }
                }
                result.toolCalls++;
                sink.onToolResult(tu.name, tr);

                // JSONL: two entries per call — one tool_use, one
                // tool_result. SPEC's JSONL shape has them as separate
                // lines, not nested inside the assistant message.
                if (session != null) {
                    var toolUseId = session.id + "-tu" + (++toolSeq);
                    try {
                        session.append({
                            type:   "tool_use",
                            id:     toolUseId,
                            ts:     Time.nowIso(),
                            call_id: tu.id,
                            name:   tu.name,
                            input:  tu.input
                        });
                    } catch (_:Dynamic) {}
                    try {
                        session.append({
                            type:   "tool_result",
                            id:     session.id + "-tr" + toolSeq,
                            ts:     Time.nowIso(),
                            call_id:        tu.id,
                            is_error:       tr.isError,
                            content:        tr.content,
                            truncated:      tr.truncated,
                            original_bytes: tr.originalBytes
                        });
                    } catch (_:Dynamic) {}
                }

                // Tool-result content block for the next request.
                toolResults.push({
                    type:         "tool_result",
                    tool_use_id:  tu.id,
                    content:      tr.content,
                    is_error:     tr.isError
                });
            }

            // Even if cancelled mid-dispatch, push any results we
            // collected so the provider-conversation stays coherent
            // if the user decides to resume (step 4 machinery).
            if (toolResults.length > 0) {
                messages.push({ role: "user", content: toolResults });
                userSeq++;
            }

            sink.onTurnEnd(turn, turnStopReason);
            turn++;
            result.turns = turn;

            if (stopFlag.get()) {
                result.stopReason = "cancelled";
                break;
            }
        }

        // MAX_TURNS hit without a clean end_turn → flag it. Caller
        // decides whether to error or warn; we just report.
        if (turn >= MAX_TURNS && result.stopReason == "end_turn") {
            result.stopReason = "max_turns";
        }

        result.assistantText = allText.toString();
        return result;
    }

    // Build the `tools` array the provider wants. Anthropic's shape:
    //   [ { name, description, input_schema }, ... ]
    // Our Tool spec stores inputSchema as a Dynamic tree — we map
    // camelCase → snake_case on the wire.
    public static function toolsForRequest():Array<Dynamic> {
        var out:Array<Dynamic> = [];
        for (name in Registry.names()) {
            var t = Registry.get(name);
            if (t == null) continue;
            out.push({
                name:         t.name,
                description:  t.description,
                input_schema: t.inputSchema
            });
        }
        return out;
    }

    // Special assistant-message entry builder: supports content arrays
    // that mix text + tool_use blocks. Entries.assistantMessage (step 4)
    // only handles text-only content; we can't extend it without
    // changing the step-4 shape, so we inline the shape here.
    static function assistantMessageWithBlocks(
        id:String, agent:String, content:Array<Dynamic>,
        inTok:Int, outTok:Int, stopReason:String
    ):Dynamic {
        return {
            type:    "message",
            id:      id,
            ts:      Time.nowIso(),
            role:    "assistant",
            agent:   agent,
            content: content,
            usage:   { "in": inTok, out: outTok, cache_read: 0 },
            stop_reason: (stopReason != null) ? stopReason : "end_turn"
        };
    }
}
