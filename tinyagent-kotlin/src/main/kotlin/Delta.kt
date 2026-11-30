// Provider-shaped stream events. The provider layer turns raw SSE frames
// into a `Flow<Delta>`; callers pattern-match on this sealed hierarchy
// and never see JSON.
//
// SPEC §Architectural contracts:
//   Delta =
//     | TextDelta(text)
//     | ToolUseStart(call_id, name)
//     | ToolUseDelta(call_id, input_chunk)
//     | ToolUseStop(call_id, input)        -- step 6, composed from
//                                             content_block_stop on a
//                                             previously-started tool_use.
//     | Thinking(text)
//     | Stop(reason)
//
// Both wire formats (openai Chat Completions, anthropic Messages) produce
// this same flow. `ToolUseStop` carries the decoded input JsonObject so the
// agent loop never reassembles partial JSON; `Stop.reason` is normalized to
// the Anthropic vocabulary (`end_turn` / `tool_use` / `max_tokens`).
sealed class Delta {
    data class TextDelta(val text: String) : Delta()
    data class ToolUseStart(val callId: String, val name: String) : Delta()
    data class ToolUseDelta(val callId: String, val partialJson: String) : Delta()
    data class ToolUseStop(
        val callId: String,
        val name: String,
        val input: kotlinx.serialization.json.JsonObject,
    ) : Delta()
    data class Thinking(val text: String) : Delta()
    data class Stop(
        val reason: String?,
        val inputTokens: Int,
        val outputTokens: Int,
        val cacheRead: Int = 0,
    ) : Delta()
    // Unrecognized SSE frame — emitted so the consumer can tally/skip without
    // the parser silently swallowing data. Nothing in step 3 inspects it.
    data object Ignore : Delta()
}
