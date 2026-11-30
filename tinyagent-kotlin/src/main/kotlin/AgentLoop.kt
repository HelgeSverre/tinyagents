import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.collect
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.time.Instant

// Step 6: agent loop.
//
// SPEC §Agent step:
//   user submit
//     → build_request(active_agent, history, tools_for(active_agent))
//     → stream SSE from provider
//       · text          → write inline
//       · tool_use      → pause stream, execute tool, append tool_result, resume
//       · thinking      → render dimmed (optional)
//       → on stop_reason=end_turn: return control to user
//       → on stop_reason=tool_use: loop until done
//
// Language bet: a plain `suspend fun` that owns the turn loop and collects
// the `Flow<Delta>` per turn. Cancellation is carried by the host coroutine:
// Ktor closes the socket when the surrounding Job is cancelled (the Flow is
// cold), and the `while` loop around turns exits because `collect { }`
// rethrows CancellationException. That's the "Esc across turns" story from
// the spec writeup — one Job wraps both the network stream and the outer
// turn loop.
//
// Per-turn state:
// - `messages: MutableList<JsonObject>` — the running provider-neutral
//   (Anthropic-shaped) history sent on every re-POST. Seeded from the
//   session log via [historyFor], then the new user turn is appended. The
//   active `Provider` converts it to its own wire format.
// - `assistantBlocks` — content blocks accumulated from the current stream
//   (text, tool_use). Persisted as one assistant message entry + appended as
//   a new assistant message to the running history.
// - `pendingToolUses` — every tool_use block we see on this turn; after
//   `Stop`, we execute them serially, append a new user message whose
//   content is the tool_result blocks, and loop.
//
// Safety bound: max 10 turn-pairs (1 turn-pair = assistant stream + tool
// execution). Past that, abort with an error — prevents the loop from
// hanging on a misbehaving model.

/** Shape returned by [runAgentLoop] — what the CLI + TUI render at the end. */
data class AgentResult(
    val usageIn: Int,
    val usageOut: Int,
    val turns: Int,
    val toolCalls: Int,
    val stopReason: String,
)

/**
 * One tool invocation discovered in the assistant stream. Captured here so
 * the loop doesn't execute tools inside the Flow collector — that would
 * reenter the cold Flow's cancellation scope unexpectedly. Execute after
 * `Stop`, then build the next user message.
 */
private data class PendingToolUse(
    val callId: String,
    val name: String,
    val input: JsonObject,
)

private const val MAX_TURN_PAIRS = 10

/**
 * Run the full agent loop for a single user prompt. Returns on `end_turn`
 * (or cancellation / safety-bound abort).
 *
 * `onText` receives streaming text chunks (stdout for headless, `appendChunk`
 * for TUI). `onToolCall(name, input)` fires when a tool_use block completes;
 * `onToolDone(name, resultHead, isError)` fires after the tool runs.
 *
 * The caller owns the coroutine scope; cancelling the enclosing Job cancels
 * the in-flight POST and the loop exits with CancellationException rethrown.
 */
suspend fun runAgentLoop(
    provider: Provider,
    config: AgentConfig,
    initialUserText: String,
    log: SessionLog,
    system: String? = null,
    onText: (String) -> Unit = {},
    onToolCall: (String, JsonObject) -> Unit = { _, _ -> },
    onToolDone: (String, String, Boolean) -> Unit = { _, _, _ -> },
): AgentResult {
    val agent = config.agent.id
    val tools = Tool.forAgent(config.agent)

    // Prior turns come from the log (the source of truth), so `--resume`
    // continues the conversation — on whichever provider is now active.
    val messages: MutableList<JsonObject> = historyFor(readAllEntries(log.path), agent).toMutableList()

    // Persist the user turn immediately (step-4 discipline — the prompt is
    // on disk before we touch the wire).
    log.append(
        Entry.Message(
            id = Ulid.generate(),
            ts = Instant.now().toString(),
            role = "user",
            agent = agent,
            content = listOf(textBlock(initialUserText)),
        )
    )
    messages.add(buildJsonObject {
        put("role", "user")
        put("content", buildJsonArray { add(textBlock(initialUserText)) })
    })

    var totalIn = 0
    var totalOut = 0
    var turns = 0
    var toolCalls = 0
    var stopReason = "end_turn"

    while (turns < MAX_TURN_PAIRS) {
        turns += 1

        val assistantBlocks = mutableListOf<JsonElement>()
        val pendingToolUses = mutableListOf<PendingToolUse>()
        val textAccum = StringBuilder()
        var turnInputTokens = 0
        var turnOutputTokens = 0
        var turnCacheRead = 0
        var turnStopReason: String? = null

        try {
            provider.stream(
                messages = messages.toList(),
                tools = tools,
                system = system,
                model = config.model,
            ).collect { delta ->
                when (delta) {
                    is Delta.TextDelta -> {
                        onText(delta.text)
                        textAccum.append(delta.text)
                    }
                    is Delta.ToolUseStart -> { /* wait for Stop to dispatch */ }
                    is Delta.ToolUseDelta -> { /* accumulation happens provider-side */ }
                    is Delta.ToolUseStop -> {
                        // Flush any buffered text into a text block before
                        // the tool_use block — Anthropic requires the order
                        // observed in the stream to be preserved in history.
                        if (textAccum.isNotEmpty()) {
                            assistantBlocks.add(textBlock(textAccum.toString()))
                            textAccum.clear()
                        }
                        assistantBlocks.add(buildJsonObject {
                            put("type", "tool_use")
                            put("id", delta.callId)
                            put("name", delta.name)
                            put("input", delta.input)
                        })
                        pendingToolUses.add(PendingToolUse(delta.callId, delta.name, delta.input))
                        onToolCall(delta.name, delta.input)
                    }
                    is Delta.Thinking -> { /* ignored at step 6 */ }
                    is Delta.Stop -> {
                        turnInputTokens = delta.inputTokens
                        turnOutputTokens = delta.outputTokens
                        turnCacheRead = delta.cacheRead
                        turnStopReason = delta.reason
                    }
                    Delta.Ignore -> { /* skip */ }
                }
            }
        } catch (ce: CancellationException) {
            // Let the host unwind. Persist whatever we got first so the
            // session log reflects what the user saw.
            flushTrailingText(textAccum, assistantBlocks)
            if (assistantBlocks.isNotEmpty()) {
                log.append(
                    Entry.Message(
                        id = Ulid.generate(),
                        ts = Instant.now().toString(),
                        role = "assistant",
                        agent = agent,
                        content = assistantBlocks.toList(),
                        usage = Usage(inTok = turnInputTokens, outTok = turnOutputTokens, cacheRead = turnCacheRead),
                        stopReason = "cancelled",
                    )
                )
            }
            throw ce
        }

        flushTrailingText(textAccum, assistantBlocks)

        totalIn += turnInputTokens
        totalOut += turnOutputTokens
        stopReason = turnStopReason ?: "end_turn"

        // Persist assistant turn — even if it's empty (extremely rare, but
        // keeps the JSONL faithful to what the provider sent).
        log.append(
            Entry.Message(
                id = Ulid.generate(),
                ts = Instant.now().toString(),
                role = "assistant",
                agent = agent,
                content = assistantBlocks.toList(),
                usage = Usage(inTok = turnInputTokens, outTok = turnOutputTokens, cacheRead = turnCacheRead),
                stopReason = stopReason,
            )
        )

        // Append the assistant message to the running history so the next
        // POST reflects the full turn.
        messages.add(buildJsonObject {
            put("role", "assistant")
            put("content", JsonArray(assistantBlocks.toList()))
        })

        // No tool uses → turn is done. If provider said tool_use but we saw
        // none, still exit (defensive).
        if (pendingToolUses.isEmpty()) break

        // Execute each tool sequentially, collect tool_result blocks, append
        // as one user message. Each tool_result is also persisted as its own
        // JSONL entry (spec §Data model).
        val toolResultBlocks = mutableListOf<JsonElement>()
        for (tu in pendingToolUses) {
            toolCalls += 1
            log.append(
                Entry.ToolUse(
                    id = Ulid.generate(),
                    ts = Instant.now().toString(),
                    callId = tu.callId,
                    name = tu.name,
                    input = tu.input,
                    agent = agent,
                )
            )
            val result = runTool(tu.name, tu.input)
            val head = result.content.lineSequence().firstOrNull().orEmpty().take(200)
            onToolDone(tu.name, head, result.isError)

            log.append(
                Entry.ToolResult(
                    id = Ulid.generate(),
                    ts = Instant.now().toString(),
                    callId = tu.callId,
                    isError = result.isError,
                    content = result.content,
                    truncated = result.truncated,
                    originalBytes = result.originalBytes.toInt(),
                )
            )

            toolResultBlocks.add(toolResultBlock(tu.callId, result.content, result.isError))
        }

        messages.add(buildJsonObject {
            put("role", "user")
            put("content", JsonArray(toolResultBlocks.toList()))
        })

        // If the provider's stop_reason wasn't tool_use but we still saw
        // tool_use blocks (shouldn't happen), loop anyway — the spec is
        // clear: execute them and send results back.
    }

    if (turns >= MAX_TURN_PAIRS && stopReason != "end_turn") {
        stopReason = "max_turns"
    }

    return AgentResult(
        usageIn = totalIn,
        usageOut = totalOut,
        turns = turns,
        toolCalls = toolCalls,
        stopReason = stopReason,
    )
}

private fun flushTrailingText(acc: StringBuilder, blocks: MutableList<JsonElement>) {
    if (acc.isNotEmpty()) {
        blocks.add(textBlock(acc.toString()))
        acc.clear()
    }
}

/**
 * Rebuild the provider-neutral (Anthropic-shaped) message list for `agent`
 * from the session log. `tool_result` entries following an assistant turn
 * fold into one user message of `tool_result` blocks; a `tool_use` block
 * with no logged result (turn cancelled mid-tool) gets a synthetic error
 * result so both wire formats accept the history.
 */
fun historyFor(entries: List<Entry>, agent: String): List<JsonObject> {
    val out = mutableListOf<JsonObject>()
    var pending = emptyList<String>()          // tool_use ids awaiting results
    val results = mutableListOf<JsonElement>()

    fun flushResults() {
        val have = results.mapNotNull { (it as JsonObject)["tool_use_id"]?.jsonPrimitive?.contentOrNull }.toSet()
        for (id in pending) if (id !in have) results.add(toolResultBlock(id, "[cancelled before result]", true))
        if (results.isNotEmpty()) out.add(buildJsonObject {
            put("role", "user")
            put("content", JsonArray(results.toList()))
        })
        results.clear()
        pending = emptyList()
    }

    for (e in entries) when (e) {
        is Entry.Message -> {
            if (e.agent != agent) continue
            flushResults()
            out.add(buildJsonObject {
                put("role", e.role)
                put("content", JsonArray(e.content))
            })
            if (e.role == "assistant") {
                pending = e.content.mapNotNull { b ->
                    val o = b as? JsonObject ?: return@mapNotNull null
                    if (o["type"]?.jsonPrimitive?.contentOrNull == "tool_use") o["id"]?.jsonPrimitive?.contentOrNull else null
                }
            }
        }
        is Entry.ToolResult -> if (e.callId in pending) results.add(toolResultBlock(e.callId, e.content, e.isError))
        else -> Unit
    }
    flushResults()
    return out
}

private fun toolResultBlock(callId: String, content: String, isError: Boolean): JsonObject = buildJsonObject {
    put("type", "tool_result")
    put("tool_use_id", callId)
    put("content", content)
    if (isError) put("is_error", true)
}

/** Summarize a tool input JSON as a short one-line string for stderr/TUI. */
fun summarizeToolInput(input: JsonObject): String {
    if (input.isEmpty()) return ""
    val parts = input.entries.take(3).joinToString(", ") { (k, v) ->
        val s = v.toString()
        val trimmed = if (s.length > 60) s.substring(0, 57) + "..." else s
        "$k=$trimmed"
    }
    return parts
}
