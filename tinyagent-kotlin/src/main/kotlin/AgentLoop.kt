import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.nio.file.Path

// SPEC §Agent step. One user turn is a `suspend fun`: each round trip
// rebuilds the request from the log, collects the provider's `Flow<Delta>`,
// logs the assistant message, then runs every tool call it contained and
// loops. Cancellation is structural: the caller cancels the turn's Job, the
// cold Flow closes its socket, a running `bash` kills its process tree, and
// the CancellationException unwinds through here.

private const val MAX_ROUND_TRIPS = 50
private const val INTERRUPTED = "[tool call interrupted: no result recorded]"

/** What the loop reports while it runs. The REPL and `--prompt` share one implementation. */
interface TurnObserver {
    fun text(chunk: String)
    fun toolCall(name: String, input: JsonObject)
    fun toolOutput(chunk: String)
    fun toolDone(name: String, result: ToolResult)
}

data class TurnResult(val stopReason: String, val roundTrips: Int, val toolCalls: Int, val lastUsage: Usage)

suspend fun runTurn(
    provider: Provider,
    config: AgentConfig,
    userText: String,
    log: SessionLog,
    observer: TurnObserver,
): TurnResult {
    val agent = config.agent.id
    val tools = Tool.forAgent(config.agent)
    val system = renderSystemPrompt(config, log.cwd)
    val cwd = Path.of(log.cwd)

    stamp().let { (id, ts) -> log.append(Entry.Message(id, ts, "user", agent, listOf(textBlock(userText)))) }

    var toolCalls = 0
    var usage = Usage()
    for (round in 1..MAX_ROUND_TRIPS) {
        val blocks = mutableListOf<JsonElement>()
        val calls = mutableListOf<Delta.ToolUseStop>()
        val text = StringBuilder()
        var stop: Delta.Stop? = null
        fun flushText() {
            if (text.isNotEmpty()) blocks += textBlock(text.toString()).also { text.clear() }
        }

        try {
            provider.stream(buildHistory(log.entries(), agent), tools, system, config.model).collect { d ->
                when (d) {
                    is Delta.TextDelta -> { observer.text(d.text); text.append(d.text) }
                    is Delta.ToolUseStop -> {
                        flushText()
                        blocks += buildJsonObject {
                            put("type", "tool_use"); put("id", d.callId); put("name", d.name); put("input", d.input)
                        }
                        calls += d
                    }
                    is Delta.Stop -> stop = d
                    is Delta.ToolUseStart, is Delta.ToolUseDelta, is Delta.Thinking -> Unit
                }
            }
        } catch (ce: CancellationException) {
            // Keep the text the user already saw; drop half-streamed tool calls.
            val partial = text.toString()
            if (blocks.isNotEmpty() || partial.isNotEmpty()) withContext(NonCancellable) {
                val kept = blocks.filter { (it as JsonObject)["type"]?.jsonPrimitive?.contentOrNull == "text" } +
                    listOfNotNull(partial.takeIf { it.isNotEmpty() }?.let(::textBlock))
                if (kept.isNotEmpty()) stamp().let { (id, ts) ->
                    log.append(Entry.Message(id, ts, "assistant", agent, kept, stopReason = "cancelled"))
                }
            }
            throw ce
        }
        flushText()

        val s = stop ?: Delta.Stop("end_turn", 0, 0)
        usage = Usage(s.inputTokens, s.outputTokens, s.cacheRead)
        val reason = s.reason ?: "end_turn"
        // An empty assistant message poisons every later request; never log one.
        if (blocks.isNotEmpty()) stamp().let { (id, ts) ->
            log.append(Entry.Message(id, ts, "assistant", agent, blocks.toList(), usage, reason))
        }

        // Tools run whenever the turn contains calls, whatever stop_reason says.
        if (calls.isEmpty()) return TurnResult(reason, round, toolCalls, usage)

        for (call in calls) {
            toolCalls++
            stamp().let { (id, ts) -> log.append(Entry.ToolUse(id, ts, agent, call.callId, call.name, call.input)) }
            observer.toolCall(call.name, call.input)
            val result = try {
                runTool(call.name, call.input, cwd) { observer.toolOutput(it) }
            } catch (ce: CancellationException) {
                withContext(NonCancellable) {
                    log.append(resultEntry(agent, call.callId, ToolResult("[cancelled by user]", isError = true)))
                }
                throw ce
            }
            observer.toolDone(call.name, result)
            log.append(resultEntry(agent, call.callId, result))
        }
    }
    return TurnResult("loop_cap", MAX_ROUND_TRIPS, toolCalls, usage)
}

private fun resultEntry(agent: String, callId: String, r: ToolResult): Entry.ToolResult {
    val (id, ts) = stamp()
    return Entry.ToolResult(id, ts, agent, callId, r.isError, r.content, r.truncated, r.originalBytes)
}

/**
 * SPEC §Rebuilding a request from the log. Returns provider-neutral
 * (Anthropic-shaped) `{role, content}` messages for `agent`, repaired:
 *  1. entries between `delegate_start` and `delegate_end` are dropped;
 *  2. a `tool_use` without a result gets a synthetic error result;
 *  3. a `tool_result` whose `tool_use` isn't in the request is dropped;
 *  4. duplicate `call_id`s keep the first.
 * Rule 5 (merge same-role messages) is Anthropic-only and lives in its `toWire`.
 * Standalone `tool_use` entries are skipped: calls come from the assistant message.
 */
fun buildHistory(entries: List<Entry>, agent: String): List<JsonObject> {
    val out = mutableListOf<JsonObject>()
    val seenCalls = HashSet<String>()
    val pending = LinkedHashMap<String, JsonObject?>()   // call_id → its result, in call order
    var delegateDepth = 0

    fun flushResults() {
        if (pending.isEmpty()) return
        val results = pending.map { (callId, r) -> r ?: toolResultBlock(callId, INTERRUPTED, true) }
        out += message("user", results)
        pending.clear()
    }

    for (e in entries) {
        when (e) {
            is Entry.DelegateStart -> delegateDepth++
            is Entry.DelegateEnd -> delegateDepth = (delegateDepth - 1).coerceAtLeast(0)
            is Entry.Message -> if (delegateDepth == 0 && e.agent == agent) {
                flushResults()
                val content = e.content.filter { b ->
                    val o = b as? JsonObject ?: return@filter false
                    if (o["type"]?.jsonPrimitive?.contentOrNull != "tool_use") return@filter true
                    val callId = o["id"]?.jsonPrimitive?.contentOrNull ?: return@filter false
                    seenCalls.add(callId).also { fresh -> if (fresh && e.role == "assistant") pending[callId] = null }
                }
                if (content.isNotEmpty()) out += message(e.role, content)
            }
            is Entry.ToolResult -> if (delegateDepth == 0 && (e.agent == agent || e.agent.isEmpty())) {
                if (e.callId in pending && pending[e.callId] == null) {
                    pending[e.callId] = toolResultBlock(e.callId, e.content, e.isError)
                }
            }
            is Entry.SessionStart, is Entry.ToolUse -> Unit
        }
    }
    flushResults()
    return out
}

private fun message(role: String, content: List<JsonElement>) = buildJsonObject {
    put("role", role)
    put("content", JsonArray(content))
}

private fun toolResultBlock(callId: String, content: String, isError: Boolean) = buildJsonObject {
    put("type", "tool_result")
    put("tool_use_id", callId)
    put("content", content)
    if (isError) put("is_error", true)
}
