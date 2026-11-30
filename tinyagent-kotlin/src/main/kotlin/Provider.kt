import io.ktor.client.HttpClient
import io.ktor.client.engine.cio.CIO
import io.ktor.client.network.sockets.ConnectTimeoutException
import io.ktor.client.network.sockets.SocketTimeoutException
import io.ktor.client.plugins.HttpRequestTimeoutException
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.plugins.HttpTimeoutConfig
import io.ktor.client.request.accept
import io.ktor.client.request.headers
import io.ktor.client.request.prepareRequest
import io.ktor.client.request.setBody
import io.ktor.client.request.url
import io.ktor.client.statement.bodyAsChannel
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.HeadersBuilder
import io.ktor.http.HttpMethod
import io.ktor.http.contentType
import io.ktor.http.isSuccess
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.readUTF8Line
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.FlowCollector
import kotlinx.coroutines.flow.flow
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject

// SPEC §Providers: two wire formats, one `Flow<Delta>`.
//
// `Provider` is a sealed class with exactly two implementations — the
// compiler knows the full set, so `when (provider)` is exhaustive and there
// is no registry. Both share one Ktor CIO client and one hand-rolled SSE
// line reader; they differ only in (a) how the provider-neutral history is
// rendered into a request body and (b) how SSE frames map onto `Delta`.
//
// History is always Anthropic-shaped (SPEC §JSONL stays provider-neutral):
//   { "role": "user"|"assistant", "content": [ text | tool_use | tool_result ] }
// The OpenAI provider converts on request build; the Anthropic provider
// sends it nearly verbatim (minus blocks the API would reject).

/** Output budget for agent turns. */
const val MAX_OUTPUT_TOKENS = 32_000

/** `--debug-prompt` budget: Anthropic rejects large `max_tokens` on non-streaming requests. */
const val DEBUG_OUTPUT_TOKENS = 1024

/** Non-2xx response, or an in-stream `error` payload. `detail` is `error.message` when present. */
class ProviderHttpError(val status: Int, val body: String) : RuntimeException() {
    val detail: String = try {
        val err = Json.parseToJsonElement(body).jsonObject["error"]
        (err as? JsonObject)?.get("message")?.jsonPrimitive?.contentOrNull
            ?: (err as? JsonPrimitive)?.contentOrNull
            ?: body
    } catch (_: Throwable) {
        body
    }
    override val message: String get() = "HTTP $status: $detail"
}

/**
 * SPEC §Providers → Timeouts: no bytes for `seconds` while waiting for or
 * reading the response. The turn ends with `error: <message>`.
 */
class ProviderIdleTimeout(val provider: String, val seconds: Long) : RuntimeException() {
    override val message: String get() = "no data from $provider for ${seconds}s"
}

/** Connect timeout (SPEC §Providers → Timeouts). */
const val CONNECT_TIMEOUT_MS = 30_000L

/** Stream idle timeout default; `TINYAGENT_IDLE_TIMEOUT` (seconds) overrides it. */
const val DEFAULT_IDLE_TIMEOUT_S = 120L

/** Text, usage and stop reason pulled out of a non-streaming response (for the session log). */
data class Reply(val text: String, val usage: Usage?, val stopReason: String?)

sealed class Provider(
    val kind: ProviderKind,
    protected val apiKey: String,
    baseUrl: String,
    /** Idle timeout in seconds: no bytes for this long aborts the request. */
    val idleTimeoutS: Long = DEFAULT_IDLE_TIMEOUT_S,
) : AutoCloseable {
    protected val base: String = baseUrl.removeSuffix("/")
    protected val json = Json { encodeDefaults = false; ignoreUnknownKeys = true }

    // Connect 30 s; socketTimeoutMillis is Ktor's "max time between two data
    // packets", i.e. the spec's idle timeout. No overall request timeout.
    private val http = HttpClient(CIO) {
        install(HttpTimeout) {
            connectTimeoutMillis = CONNECT_TIMEOUT_MS
            socketTimeoutMillis = idleTimeoutS * 1000
            requestTimeoutMillis = HttpTimeoutConfig.INFINITE_TIMEOUT_MS
        }
    }

    /**
     * Ktor's timeout exceptions → the spec's messages. CIO reports an idle
     * socket as a `ClosedByteChannelException` whose cause chain holds the
     * `SocketTimeoutException`, so walk the chain. Cancellation passes through.
     */
    protected suspend fun <T> timeouts(block: suspend () -> T): T = try {
        block()
    } catch (e: kotlinx.coroutines.CancellationException) {
        throw e
    } catch (e: ConnectTimeoutException) {
        throw RuntimeException("could not connect to ${kind.id} within ${CONNECT_TIMEOUT_MS / 1000}s")
    } catch (e: Exception) {
        if (isIdleTimeout(e)) throw ProviderIdleTimeout(kind.id, idleTimeoutS)
        throw e
    }

    /** `TINYAGENT_DEBUG_REQUEST=1` dumps every request body (never headers, so never the key) to stderr. */
    var dumpRequests: Boolean = false

    abstract val endpoint: String
    protected abstract fun HeadersBuilder.auth()

    /** Request body for one turn. `stream = false` is the `--debug-prompt` shape. */
    abstract fun buildBody(
        messages: List<JsonObject>,
        tools: List<Tool>,
        system: String?,
        model: String,
        stream: Boolean,
    ): JsonObject

    /** Map an SSE stream onto deltas. Called inside the response scope. */
    protected abstract suspend fun FlowCollector<Delta>.parse(channel: ByteReadChannel)

    abstract fun extractReply(body: String): Reply

    /** Streaming turn. Cold: the POST starts on collect; cancelling the collector closes the socket. */
    fun stream(
        messages: List<JsonObject>,
        tools: List<Tool>,
        system: String?,
        model: String,
    ): Flow<Delta> = flow {
        val body = buildBody(messages, tools, system, model, stream = true)
        if (dumpRequests) System.err.println("[request] $endpoint ${json.encodeToString(JsonObject.serializer(), body)}")
        timeouts {
            http.prepareRequest {
                method = HttpMethod.Post
                url(endpoint)
                headers { auth() }
                contentType(ContentType.Application.Json)
                accept(ContentType.Text.EventStream)
                setBody(json.encodeToString(JsonObject.serializer(), body))
            }.execute { response ->
                if (!response.status.isSuccess()) throw ProviderHttpError(response.status.value, response.bodyAsText())
                parse(response.bodyAsChannel())
            }
        }
    }

    /** Non-streaming turn; returns the raw response body. */
    suspend fun complete(
        messages: List<JsonObject>,
        tools: List<Tool>,
        system: String?,
        model: String,
    ): String {
        val body = buildBody(messages, tools, system, model, stream = false)
        if (dumpRequests) System.err.println("[request] $endpoint ${json.encodeToString(JsonObject.serializer(), body)}")
        return timeouts {
            http.prepareRequest {
                method = HttpMethod.Post
                url(endpoint)
                headers { auth() }
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(JsonObject.serializer(), body))
            }.execute { response ->
                val text = response.bodyAsText()
                if (!response.status.isSuccess()) throw ProviderHttpError(response.status.value, text)
                text
            }
        }
    }

    override fun close() = http.close()

    companion object {
        /** Read the key + base URL for `kind`. Call after [Settings.requireKeys]; throws [ConfigError] otherwise. */
        fun open(kind: ProviderKind, env: Env = processEnv): Provider {
            val key = env(kind.keyVar) ?: throw ConfigError("${kind.keyVar} not set")
            val baseUrl = env(kind.baseUrlVar) ?: kind.defaultBaseUrl
            val idle = env("TINYAGENT_IDLE_TIMEOUT")?.trim()?.toLongOrNull()?.takeIf { it > 0 } ?: DEFAULT_IDLE_TIMEOUT_S
            return when (kind) {
                // Empty OPENAI_REASONING_EFFORT means "omit the field", so read it raw.
                ProviderKind.OPENAI -> OpenAi(key, baseUrl, System.getenv("OPENAI_REASONING_EFFORT") ?: "none", idle)
                ProviderKind.ANTHROPIC -> Anthropic(key, baseUrl, idle)
            }.also { it.dumpRequests = env("TINYAGENT_DEBUG_REQUEST") != null }
        }
    }

    // ------------------------------------------------------------------
    // openai — Chat Completions
    // ------------------------------------------------------------------

    class OpenAi(apiKey: String, baseUrl: String, private val reasoningEffort: String, idleTimeoutS: Long) :
        Provider(ProviderKind.OPENAI, apiKey, baseUrl, idleTimeoutS) {

        override val endpoint get() = "$base/chat/completions"
        override fun HeadersBuilder.auth() = append("Authorization", "Bearer $apiKey")

        override fun buildBody(
            messages: List<JsonObject>,
            tools: List<Tool>,
            system: String?,
            model: String,
            stream: Boolean,
        ) = buildJsonObject {
            put("model", model)
            if (stream) {
                put("stream", true)
                putJsonObject("stream_options") { put("include_usage", true) }
            }
            put("max_completion_tokens", if (stream) MAX_OUTPUT_TOKENS else DEBUG_OUTPUT_TOKENS)
            if (reasoningEffort.isNotEmpty()) put("reasoning_effort", reasoningEffort)
            put("messages", toWire(messages, system))
            if (tools.isNotEmpty()) put("tools", buildJsonArray {
                for (t in tools) addJsonObject {
                    put("type", "function")
                    putJsonObject("function") {
                        put("name", t.toolName)
                        put("description", t.description)
                        put("parameters", t.schema()["input_schema"]!!)
                    }
                }
            })
        }

        /**
         * Anthropic-shaped history → Chat Completions messages.
         *   user [tool_result…, text…] → one `tool` message per result, then a `user` message
         *   assistant [text…, tool_use…] → `{content: text|null, tool_calls: [...]}`
         * `arguments` is a JSON string on the wire.
         */
        private fun toWire(messages: List<JsonObject>, system: String?) = buildJsonArray {
            if (system != null) addJsonObject { put("role", "system"); put("content", system) }
            for (m in messages) {
                val blocks = m.blocks()
                when (m.role()) {
                    "assistant" -> {
                        val text = blocks.textOf()
                        val calls = blocks.filter { it.type() == "tool_use" }
                        if (text.isEmpty() && calls.isEmpty()) continue
                        addJsonObject {
                            put("role", "assistant")
                            put("content", if (text.isEmpty()) JsonNull else JsonPrimitive(text))
                            if (calls.isNotEmpty()) put("tool_calls", buildJsonArray {
                                for (c in calls) addJsonObject {
                                    put("id", c.str("id"))
                                    put("type", "function")
                                    putJsonObject("function") {
                                        put("name", c.str("name"))
                                        put("arguments", (c["input"] ?: JsonObject(emptyMap())).toString())
                                    }
                                }
                            })
                        }
                    }
                    else -> {
                        for (r in blocks.filter { it.type() == "tool_result" }) addJsonObject {
                            put("role", "tool")
                            put("tool_call_id", r.str("tool_use_id"))
                            // Chat Completions has no error flag.
                            val isError = (r["is_error"] as? JsonPrimitive)?.contentOrNull == "true"
                            put("content", if (isError) "Error: " + r.resultText() else r.resultText())
                        }
                        val text = blocks.textOf()
                        if (text.isNotEmpty()) addJsonObject { put("role", "user"); put("content", text) }
                    }
                }
            }
        }

        private class Call(val id: String, val name: String, val args: StringBuilder = StringBuilder())

        override suspend fun FlowCollector<Delta>.parse(channel: ByteReadChannel) {
            val calls = sortedMapOf<Int, Call>()
            var finish: String? = null
            var inTok = 0
            var outTok = 0
            var cached = 0
            readSse(channel) { _, data ->
                if (data == "[DONE]") return@readSse false
                val root = runCatching { json.parseToJsonElement(data).jsonObject }.getOrNull() ?: return@readSse true
                if (root["error"] != null) throw ProviderHttpError(200, data)
                (root["usage"] as? JsonObject)?.let { u ->
                    inTok = u.int("prompt_tokens")
                    outTok = u.int("completion_tokens")
                    cached = (u["prompt_tokens_details"] as? JsonObject)?.int("cached_tokens") ?: 0
                }
                val choice = (root["choices"] as? JsonArray)?.firstOrNull() as? JsonObject ?: return@readSse true
                val delta = choice["delta"] as? JsonObject
                delta?.get("content")?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotEmpty() }
                    ?.let { emit(Delta.TextDelta(it)) }
                (delta?.get("tool_calls") as? JsonArray)?.forEach { el ->
                    val tc = el as? JsonObject ?: return@forEach
                    val idx = tc["index"]?.jsonPrimitive?.intOrNull ?: 0
                    val fn = tc["function"] as? JsonObject
                    val call = calls.getOrPut(idx) {
                        Call(tc.str("id"), fn?.str("name").orEmpty()).also { emit(Delta.ToolUseStart(it.id, it.name)) }
                    }
                    fn?.get("arguments")?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotEmpty() }?.let {
                        call.args.append(it)
                        emit(Delta.ToolUseDelta(call.id, it))
                    }
                }
                choice["finish_reason"]?.jsonPrimitive?.contentOrNull?.let { finish = it }
                true
            }
            for (c in calls.values) emit(Delta.ToolUseStop(c.id, c.name, parseArgs(c.args.toString())))
            val reason = when (finish) {
                "tool_calls" -> "tool_use"
                "length" -> "max_tokens"
                else -> "end_turn"
            }
            emit(Delta.Stop(reason, inTok, outTok, cached))
        }

        override fun extractReply(body: String): Reply = runCatching {
            val root = json.parseToJsonElement(body).jsonObject
            val choice = (root["choices"] as? JsonArray)?.firstOrNull() as? JsonObject
            val text = (choice?.get("message") as? JsonObject)?.get("content")?.jsonPrimitive?.contentOrNull.orEmpty()
            val usage = (root["usage"] as? JsonObject)?.let {
                Usage(it.int("prompt_tokens"), it.int("completion_tokens"),
                    (it["prompt_tokens_details"] as? JsonObject)?.int("cached_tokens") ?: 0)
            }
            Reply(text, usage, choice?.get("finish_reason")?.jsonPrimitive?.contentOrNull)
        }.getOrDefault(Reply("", null, null))
    }

    // ------------------------------------------------------------------
    // anthropic — Messages
    // ------------------------------------------------------------------

    class Anthropic(apiKey: String, baseUrl: String, idleTimeoutS: Long) :
        Provider(ProviderKind.ANTHROPIC, apiKey, baseUrl, idleTimeoutS) {

        override val endpoint get() = "$base/v1/messages"
        override fun HeadersBuilder.auth() {
            append("x-api-key", apiKey)
            append("anthropic-version", "2023-06-01")
        }

        override fun buildBody(
            messages: List<JsonObject>,
            tools: List<Tool>,
            system: String?,
            model: String,
            stream: Boolean,
        ) = buildJsonObject {
            put("model", model)
            put("max_tokens", if (stream) MAX_OUTPUT_TOKENS else DEBUG_OUTPUT_TOKENS)
            if (stream) put("stream", true)
            if (system != null) put("system", system)
            put("messages", toWire(messages))
            if (tools.isNotEmpty()) put("tools", buildJsonArray { for (t in tools) add(t.schema()) })
        }

        /**
         * History is already Anthropic-shaped. Drop empty text and thinking
         * blocks the API rejects, then merge consecutive same-role messages
         * (repair rule 5) with tool results ahead of any text.
         */
        private fun toWire(messages: List<JsonObject>): JsonArray {
            val merged = mutableListOf<Pair<String, MutableList<JsonObject>>>()
            for (m in messages) {
                val kept = m.blocks().filter {
                    when (it.type()) {
                        "text" -> it.str("text").isNotEmpty()
                        "tool_use", "tool_result" -> true
                        else -> false
                    }
                }
                if (kept.isEmpty()) continue
                val last = merged.lastOrNull()
                if (last != null && last.first == m.role()) last.second += kept else merged += m.role() to kept.toMutableList()
            }
            return buildJsonArray {
                for ((role, blocks) in merged) addJsonObject {
                    put("role", role)
                    put("content", JsonArray(blocks.sortedBy { if (it.type() == "tool_result") 0 else 1 }))
                }
            }
        }

        override suspend fun FlowCollector<Delta>.parse(channel: ByteReadChannel) {
            val toolIds = HashMap<Int, String>()
            val toolNames = HashMap<Int, String>()
            val toolInput = HashMap<Int, StringBuilder>()
            var inTok = 0
            var outTok = 0
            var cached = 0
            var reason: String? = null
            var stopped = false
            readSse(channel) { event, data ->
                val root = runCatching { json.parseToJsonElement(data).jsonObject }.getOrNull() ?: return@readSse true
                val idx = root["index"]?.jsonPrimitive?.intOrNull ?: 0
                when (root["type"]?.jsonPrimitive?.contentOrNull ?: event) {
                    "message_start" -> (root["message"] as? JsonObject)?.get("usage")?.jsonObject?.let {
                        inTok = it.int("input_tokens")
                        outTok = it.int("output_tokens")
                        cached = it.int("cache_read_input_tokens")
                    }
                    "content_block_start" -> {
                        val cb = root["content_block"] as? JsonObject
                        if (cb?.type() == "tool_use") {
                            toolIds[idx] = cb.str("id")
                            toolNames[idx] = cb.str("name")
                            toolInput[idx] = StringBuilder()
                            emit(Delta.ToolUseStart(cb.str("id"), cb.str("name")))
                        }
                    }
                    "content_block_delta" -> {
                        val d = root["delta"] as? JsonObject
                        when (d?.type()) {
                            "text_delta" -> emit(Delta.TextDelta(d.str("text")))
                            "input_json_delta" -> {
                                val partial = d.str("partial_json")
                                toolInput.getOrPut(idx) { StringBuilder() }.append(partial)
                                emit(Delta.ToolUseDelta(toolIds[idx].orEmpty(), partial))
                            }
                            "thinking_delta" -> emit(Delta.Thinking(d.str("thinking")))
                        }
                    }
                    "content_block_stop" -> {
                        val id = toolIds[idx]
                        val name = toolNames[idx]
                        if (id != null && name != null) {
                            emit(Delta.ToolUseStop(id, name, parseArgs(toolInput[idx]?.toString().orEmpty())))
                        }
                    }
                    "message_delta" -> {
                        (root["usage"] as? JsonObject)?.let { outTok = it.int("output_tokens") }
                        (root["delta"] as? JsonObject)?.get("stop_reason")?.jsonPrimitive?.contentOrNull?.let { reason = it }
                    }
                    // Stop at message_stop, not message_delta: the latter carries the output-token count.
                    "message_stop" -> {
                        stopped = true
                        return@readSse false
                    }
                    "error" -> throw ProviderHttpError(200, data)
                }
                true
            }
            if (!stopped && reason == null) throw ProviderHttpError(200, """{"error":{"message":"stream ended before message_stop"}}""")
            emit(Delta.Stop(reason, inTok, outTok, cached))
        }

        override fun extractReply(body: String): Reply = runCatching {
            val root = json.parseToJsonElement(body).jsonObject
            val text = ((root["content"] as? JsonArray)?.toList() ?: emptyList()).textOf()
            val usage = (root["usage"] as? JsonObject)?.let {
                Usage(it.int("input_tokens"), it.int("output_tokens"), it.int("cache_read_input_tokens"))
            }
            Reply(text, usage, root["stop_reason"]?.jsonPrimitive?.contentOrNull)
        }.getOrDefault(Reply("", null, null))
    }

    protected fun parseArgs(raw: String): JsonObject =
        if (raw.isBlank()) JsonObject(emptyMap())
        else runCatching { json.parseToJsonElement(raw).jsonObject }.getOrDefault(JsonObject(emptyMap()))
}

/** True when `e` (or a cause) is a socket read timeout, i.e. the stream went idle. */
fun isIdleTimeout(e: Throwable): Boolean =
    generateSequence(e) { it.cause.takeIf { c -> c !== it } }.take(16)
        .any { it is java.net.SocketTimeoutException || it is SocketTimeoutException || it is HttpRequestTimeoutException }

// ---------- SSE + JSON helpers ----------

/**
 * Minimal SSE reader: `event:` / `data:` lines, blank line dispatches. Calls
 * `onEvent(eventName, data)` per frame; returning false stops reading (used
 * for OpenAI's `data: [DONE]`).
 */
private suspend fun readSse(channel: ByteReadChannel, onEvent: suspend (String, String) -> Boolean) {
    var event = ""
    val data = StringBuilder()
    while (true) {
        val line = channel.readUTF8Line()
        if (line == null || line.isEmpty()) {
            if (data.isNotEmpty() && !onEvent(event, data.toString())) return
            event = ""
            data.setLength(0)
            if (line == null) return
            continue
        }
        if (line.startsWith(":")) continue
        val colon = line.indexOf(':')
        val field = if (colon < 0) line else line.substring(0, colon)
        val value = if (colon < 0) "" else line.substring(colon + 1).removePrefix(" ")
        when (field) {
            "event" -> event = value
            "data" -> { if (data.isNotEmpty()) data.append('\n'); data.append(value) }
        }
    }
}

private fun JsonObject.str(key: String): String = this[key]?.jsonPrimitive?.contentOrNull.orEmpty()
private fun JsonObject.int(key: String): Int = this[key]?.jsonPrimitive?.intOrNull ?: 0
private fun JsonObject.type(): String = str("type")
private fun JsonObject.role(): String = str("role")
private fun JsonObject.blocks(): List<JsonObject> = (this["content"] as? JsonArray)?.filterIsInstance<JsonObject>().orEmpty()
private fun List<JsonElement>.textOf(): String =
    filterIsInstance<JsonObject>().filter { it.type() == "text" }.joinToString("") { it.str("text") }

/** tool_result content is a string in our log, but tolerate the array-of-text-blocks form. */
private fun JsonObject.resultText(): String = when (val c = this["content"]) {
    is JsonArray -> c.textOf()
    is JsonPrimitive -> c.contentOrNull.orEmpty()
    else -> ""
}
