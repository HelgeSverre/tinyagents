import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.nio.file.Path
import java.util.EnumMap

// SPEC §Agent step. One agent loop is a `suspend fun`: each round trip
// rebuilds the request from the log, collects the provider's `Flow<Delta>`,
// logs the assistant message, then runs every tool call it contained and
// loops. `delegate` re-enters the same function for the sub-agent — the
// coroutine call stack *is* the spec's agent stack, so there is nothing to
// push or pop. Cancellation is structural: the caller cancels the turn's
// Job, the cold Flow closes its socket, a running `bash` kills its process
// tree, and the CancellationException unwinds through every level, logging
// `[cancelled by user]` results and closing delegate spans on the way out.

private const val MAX_ROUND_TRIPS = 50

/** What the loop reports while it runs. The REPL and `--prompt` share one implementation. */
interface TurnObserver {
    fun text(agent: String, chunk: String)
    fun toolCall(name: String, input: JsonObject)
    fun toolDone(name: String, result: ToolResult)
    /** A delegate that started has ended: `<n> chars`, `cancelled` or `error: <message>`. */
    fun delegateEnd(outcome: String)
    fun error(message: String)
}

data class TurnResult(val stopReason: String, val text: String, val roundTrips: Int, val toolCalls: Int, val lastUsage: Usage)

/** One open client per provider kind, shared by every agent in the session. */
class Providers(private val env: Env = processEnv) : AutoCloseable {
    private val open = EnumMap<ProviderKind, Provider>(ProviderKind::class.java)

    @Synchronized
    operator fun get(kind: ProviderKind): Provider = open.getOrPut(kind) { Provider.open(kind, env) }

    @Synchronized
    override fun close() = open.values.forEach { it.close() }
}

/** Everything an agent loop needs besides its own kind and input. */
class AgentRuntime(
    val settings: Settings,
    val providers: Providers,
    val log: SessionLog,
    val observer: TurnObserver,
) {
    private val budget = safeBufferBudget(settings.contextWindow)
    private val cwd: Path = Path.of(log.cwd)

    /** Run `kind`'s loop on `userText` until it stops calling tools (or hits the cap). */
    suspend fun runAgent(kind: AgentKind, userText: String): TurnResult {
        val config = settings[kind]
        val agent = kind.id
        val provider = providers[config.provider]
        val tools = Tool.forAgent(kind)

        stamp().let { (id, ts) -> log.append(Entry.Message(id, ts, "user", agent, listOf(textBlock(userText)))) }

        var toolCalls = 0
        var usage = Usage()
        var finalText = ""
        for (round in 1..MAX_ROUND_TRIPS) {
            val request = buildRequest(log.indexed(), agent, budget)
            val system = renderSystemPrompt(config, log.cwd, taskSnapshot(log.id)) + "\n\n" + request.manifest
            val blocks = mutableListOf<JsonElement>()
            val calls = mutableListOf<Delta.ToolUseStop>()
            val text = StringBuilder()
            var stop: Delta.Stop? = null
            fun flushText() {
                if (text.isNotEmpty()) blocks += textBlock(text.toString()).also { text.clear() }
            }

            try {
                provider.stream(request.messages, tools, system, config.model).collect { d ->
                    when (d) {
                        is Delta.TextDelta -> { observer.text(agent, d.text); text.append(d.text) }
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
                val kept = blocks.filter { (it as JsonObject)["type"]?.jsonPrimitive?.contentOrNull == "text" } +
                    listOfNotNull(text.toString().takeIf { it.isNotEmpty() }?.let(::textBlock))
                if (kept.isNotEmpty()) withContext(NonCancellable) {
                    stamp().let { (id, ts) -> log.append(Entry.Message(id, ts, "assistant", agent, kept, stopReason = "cancelled")) }
                }
                throw ce
            }
            flushText()

            val s = stop ?: Delta.Stop("end_turn", 0, 0)
            usage = Usage(s.inputTokens, s.outputTokens, s.cacheRead)
            val reason = s.reason ?: "end_turn"
            // An empty assistant message poisons every later request; never log one.
            if (blocks.isNotEmpty()) {
                stamp().let { (id, ts) -> log.append(Entry.Message(id, ts, "assistant", agent, blocks.toList(), usage, reason)) }
                extractText(blocks).takeIf { it.isNotBlank() }?.let { finalText = it }
            }

            // Tools run whenever the turn contains calls, whatever stop_reason says.
            if (calls.isEmpty()) return TurnResult(reason, finalText, round, toolCalls, usage)

            for (call in calls) {
                toolCalls++
                stamp().let { (id, ts) -> log.append(Entry.ToolUse(id, ts, agent, call.callId, call.name, call.input)) }
                observer.toolCall(call.name, call.input)
                // A delegate that actually ran prints its own end line; a refused one gets a normal result line.
                var delegated = false
                val ctx = ToolContext(kind, cwd, log) { target, brief ->
                    delegated = true
                    delegate(kind, call.callId, target, brief)
                }
                val result = try {
                    runTool(call.name, call.input, ctx)   // tool output is not echoed
                } catch (ce: CancellationException) {
                    withContext(NonCancellable) {
                        if (!delegated) observer.toolDone(call.name, ToolResult.CANCELLED)
                        log.append(resultEntry(agent, call.callId, ToolResult.CANCELLED))
                    }
                    throw ce
                } catch (df: DelegateFailed) {
                    // The sub-agent's provider error ends this turn too; answer the call first so the log stays paired.
                    log.append(resultEntry(agent, call.callId, ToolResult.error(df.summary)))
                    throw df
                }
                if (!delegated) observer.toolDone(call.name, result)
                log.append(resultEntry(agent, call.callId, result))
            }
        }
        observer.error("stopped after $MAX_ROUND_TRIPS model round-trips")
        return TurnResult("loop_cap", finalText, MAX_ROUND_TRIPS, toolCalls, usage)
    }

    /**
     * SPEC §Agents → Delegation: the sub-agent runs its own loop in-process,
     * bracketed by `delegate_start` / `delegate_end` carrying the caller's
     * `call_id`. Its final text is the caller's tool result. The span is
     * closed even when the sub-agent fails or the turn is cancelled.
     */
    private suspend fun delegate(from: AgentKind, parentCallId: String, to: AgentKind, brief: String): ToolResult {
        stamp().let { (id, ts) -> log.append(Entry.DelegateStart(id, ts, from.id, to.id, parentCallId, brief)) }
        var summary = ToolResult.CANCELLED.content
        try {
            val r = runAgent(to, brief)
            val ok = r.stopReason == "end_turn"
            summary = when {
                ok -> r.text.ifEmpty { "(${to.id} returned no text)" }
                else -> "[${to.id} stopped: ${r.stopReason}]" + if (r.text.isEmpty()) "" else "\n${r.text}"
            }
            observer.delegateEnd(if (ok) "${summary.length} chars" else "error: ${to.id} stopped: ${r.stopReason}")
            return ToolResult(summary, isError = !ok)
        } catch (ce: CancellationException) {
            withContext(NonCancellable) { observer.delegateEnd("cancelled") }
            throw ce
        } catch (e: DelegateFailed) {
            // A nested delegate already printed its line; this span ends with the same error.
            summary = e.summary
            observer.delegateEnd("error: ${e.message}")
            throw DelegateFailed(e.message.orEmpty(), "${to.id} failed: ${e.message}")
        } catch (e: Exception) {
            summary = "${to.id} failed: ${errorMessage(e)}"
            observer.delegateEnd("error: ${errorMessage(e)}")
            throw DelegateFailed(errorMessage(e), summary)
        } finally {
            withContext(NonCancellable) {
                stamp().let { (id, ts) -> log.append(Entry.DelegateEnd(id, ts, from.id, to.id, parentCallId, summary)) }
            }
        }
    }
}

/**
 * SPEC §Transcript format: a sub-agent's provider error ends the caller's
 * turn too. Its `∘ delegate → error: <message>` line is the only place the
 * error is printed, so the REPL and `--prompt` catch this without printing.
 */
class DelegateFailed(message: String, val summary: String) : RuntimeException(message)

/** `error.message` for provider errors, the exception message otherwise. */
fun errorMessage(e: Throwable): String = when (e) {
    is ProviderHttpError -> e.detail
    else -> e.message ?: e.javaClass.simpleName
}

private fun resultEntry(agent: String, callId: String, r: ToolResult): Entry.ToolResult {
    val (id, ts) = stamp()
    return Entry.ToolResult(id, ts, agent, callId, r.isError, r.content, r.truncated, r.originalBytes)
}
