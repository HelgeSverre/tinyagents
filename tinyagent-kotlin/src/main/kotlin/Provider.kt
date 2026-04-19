import io.ktor.client.HttpClient
import io.ktor.client.engine.cio.CIO
import io.ktor.client.request.accept
import io.ktor.client.request.headers
import io.ktor.client.request.post
import io.ktor.client.request.prepareRequest
import io.ktor.client.request.setBody
import io.ktor.client.request.url
import io.ktor.client.request.HttpRequestBuilder
import io.ktor.client.statement.bodyAsChannel
import io.ktor.client.statement.bodyAsText
import io.ktor.client.statement.HttpStatement
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.contentType
import io.ktor.http.isSuccess
import io.ktor.utils.io.readUTF8Line
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

// Minimal request-body shape. The response body is returned raw (unparsed)
// at step 2 — the caller just prints it. Step 3 adds a `stream: true` flag
// (omitted when false so the step-2 shape is byte-identical).
@Serializable
private data class AnthropicMessage(
    val role: String,
    val content: String,
)

@Serializable
private data class AnthropicRequest(
    val model: String,
    val max_tokens: Int,
    val messages: List<AnthropicMessage>,
    val stream: Boolean? = null,
)

/**
 * Thrown when the provider responds with a non-2xx status. The raw body is
 * exposed so Main can print it verbatim on stderr.
 */
class ProviderHttpError(val status: Int, val body: String) :
    RuntimeException("HTTP $status: $body")

class AnthropicClient(
    private val apiKey: String,
    private val baseUrl: String = "https://api.anthropic.com",
) {
    private val json = Json { encodeDefaults = false; ignoreUnknownKeys = true }

    // One long-lived client reused across debug + streaming calls. CIO
    // coroutine-cancels in-flight requests cleanly, which is what step 3's
    // Esc handling relies on.
    private val http = HttpClient(CIO)

    /**
     * Non-streaming `messages.create`. Returns the raw response body on 2xx.
     * Throws ProviderHttpError on non-2xx so the caller can control stderr
     * formatting + exit code.
     */
    suspend fun debugPrompt(prompt: String, model: String = "claude-opus-4-5"): String {
        val body = json.encodeToString(
            AnthropicRequest.serializer(),
            AnthropicRequest(
                model = model,
                max_tokens = 256,
                messages = listOf(AnthropicMessage(role = "user", content = prompt)),
            ),
        )

        val response = http.post("$baseUrl/v1/messages") {
            headers {
                append("x-api-key", apiKey)
                append("anthropic-version", "2023-06-01")
            }
            contentType(ContentType.Application.Json)
            setBody(body)
        }

        val text = response.bodyAsText()
        if (!response.status.isSuccess()) {
            throw ProviderHttpError(response.status.value, text)
        }
        return text
    }

    /**
     * Streaming `messages.create`. Emits a `Delta` per meaningful SSE event.
     *
     * Cancellation: the returned Flow is cold; consuming it launches an HTTP
     * request inside `http.prepareRequest(...).execute { }`. Cancelling the
     * consuming coroutine cancels the Ktor call, which closes the underlying
     * socket — exactly the behavior we want for Esc.
     *
     * Parse strategy: read the byte channel line-by-line. SSE framing is 4
     * line types + blank-line event separator. The interesting event payload
     * is always one `data:` line of JSON we decode with kotlinx.serialization
     * into a `JsonElement`, then dispatch on the `type` discriminator. We
     * keep per-event scratch state (current tool-use index → id/name) across
     * lines so `content_block_delta.input_json_delta` can attach to the right
     * call id without the caller reassembling.
     */
    fun streamPrompt(
        prompt: String,
        model: String = "claude-opus-4-5",
        maxTokens: Int = 1024,
    ): Flow<Delta> {
        val messages = buildJsonArray {
            add(buildJsonObject {
                put("role", "user")
                put("content", prompt)
            })
        }
        val body = buildJsonObject {
            put("model", model)
            put("max_tokens", maxTokens)
            put("stream", true)
            put("messages", messages)
        }
        return streamAgentRaw(body)
    }

    /**
     * Step 6 agent-loop streaming. Accepts a fully-built messages array (content
     * blocks, including tool_use / tool_result blocks) + the tool catalog + an
     * optional system prompt. Each turn re-POSTs with the grown messages array.
     *
     * Emits `Delta.ToolUseStop(callId, name, input)` on `content_block_stop`
     * for a tool_use block — decoded from the concatenated `input_json_delta`
     * partials accumulated during the stream. The agent loop never has to
     * reassemble JSON.
     */
    fun streamAgent(
        messages: JsonArray,
        tools: JsonArray,
        system: String? = null,
        model: String = "claude-opus-4-5",
        maxTokens: Int = 4096,
    ): Flow<Delta> {
        val body = buildJsonObject {
            put("model", model)
            put("max_tokens", maxTokens)
            put("stream", true)
            if (system != null) put("system", system)
            put("messages", messages)
            put("tools", tools)
        }
        return streamAgentRaw(body)
    }

    private fun streamAgentRaw(body: JsonObject): Flow<Delta> = flow {
        val bodyJson = json.encodeToString(JsonObject.serializer(), body)

        val statement: HttpStatement = http.prepareRequest {
            method = HttpMethod.Post
            url("$baseUrl/v1/messages")
            headers {
                append("x-api-key", apiKey)
                append("anthropic-version", "2023-06-01")
            }
            contentType(ContentType.Application.Json)
            accept(ContentType.Text.EventStream)
            setBody(bodyJson)
        }

        statement.execute { response ->
            if (!response.status.isSuccess()) {
                val err = response.bodyAsText()
                throw ProviderHttpError(response.status.value, err)
            }

            val channel = response.bodyAsChannel()

            // Per-message scratch state. Anthropic can interleave multiple
            // content blocks; we key tool-use metadata on `index`.
            var eventName = ""
            val dataBuf = StringBuilder()
            val toolIds = HashMap<Int, String>()
            val toolNames = HashMap<Int, String>()
            val toolInput = HashMap<Int, StringBuilder>()
            var inputTokens = 0
            var outputTokens = 0

            while (true) {
                val line = channel.readUTF8Line() ?: break

                if (line.isEmpty()) {
                    // Dispatch one event.
                    if (dataBuf.isNotEmpty()) {
                        val delta = parseFrame(
                            eventName = eventName,
                            data = dataBuf.toString(),
                            toolIds = toolIds,
                            toolNames = toolNames,
                            toolInput = toolInput,
                            onInputTokens = { inputTokens = it },
                            onOutputTokens = { outputTokens = it },
                            stopTokens = { inputTokens to outputTokens },
                        )
                        if (delta != null) emit(delta)
                    }
                    eventName = ""
                    dataBuf.setLength(0)
                    continue
                }
                if (line.startsWith(":")) continue // comment
                val colon = line.indexOf(':')
                val (field, rawValue) = if (colon < 0) line to "" else line.substring(0, colon) to line.substring(colon + 1)
                val value = if (rawValue.startsWith(" ")) rawValue.substring(1) else rawValue
                when (field) {
                    "event" -> eventName = value
                    "data" -> {
                        if (dataBuf.isNotEmpty()) dataBuf.append('\n')
                        dataBuf.append(value)
                    }
                    else -> { /* id / retry / unknown — ignore */ }
                }
            }
        }
    }

    private fun parseFrame(
        eventName: String,
        data: String,
        toolIds: HashMap<Int, String>,
        toolNames: HashMap<Int, String>,
        toolInput: HashMap<Int, StringBuilder>,
        onInputTokens: (Int) -> Unit,
        onOutputTokens: (Int) -> Unit,
        stopTokens: () -> Pair<Int, Int>,
    ): Delta? {
        val root: JsonObject = try {
            json.parseToJsonElement(data).jsonObject
        } catch (_: Throwable) {
            return Delta.Ignore
        }
        val type = root["type"]?.jsonPrimitive?.contentOrNull ?: eventName
        return when (type) {
            "message_start" -> {
                val usage = root["message"]?.jsonObject?.get("usage")?.jsonObject
                usage?.get("input_tokens")?.jsonPrimitive?.intOrNull?.let(onInputTokens)
                usage?.get("output_tokens")?.jsonPrimitive?.intOrNull?.let(onOutputTokens)
                null
            }
            "content_block_start" -> {
                val idx = root["index"]?.jsonPrimitive?.intOrNull ?: 0
                val cb = root["content_block"]?.jsonObject
                val kind = cb?.get("type")?.jsonPrimitive?.contentOrNull
                if (kind == "tool_use") {
                    val id = cb.get("id")?.jsonPrimitive?.contentOrNull ?: ""
                    val name = cb.get("name")?.jsonPrimitive?.contentOrNull ?: ""
                    toolIds[idx] = id
                    toolNames[idx] = name
                    toolInput[idx] = StringBuilder()
                    Delta.ToolUseStart(id, name)
                } else null
            }
            "content_block_delta" -> {
                val idx = root["index"]?.jsonPrimitive?.intOrNull ?: 0
                val d = root["delta"]?.jsonObject ?: return null
                when (d["type"]?.jsonPrimitive?.contentOrNull) {
                    "text_delta" -> {
                        val t = d["text"]?.jsonPrimitive?.contentOrNull ?: ""
                        Delta.TextDelta(t)
                    }
                    "input_json_delta" -> {
                        val partial = d["partial_json"]?.jsonPrimitive?.contentOrNull ?: ""
                        val id = toolIds[idx] ?: ""
                        toolInput.getOrPut(idx) { StringBuilder() }.append(partial)
                        Delta.ToolUseDelta(id, partial)
                    }
                    "thinking_delta" -> {
                        val t = d["thinking"]?.jsonPrimitive?.contentOrNull ?: ""
                        Delta.Thinking(t)
                    }
                    else -> null
                }
            }
            "content_block_stop" -> {
                // Only interesting when it closes a tool_use block — emit
                // `ToolUseStop(callId, name, input)` with the decoded JSON so
                // the agent loop can dispatch without reassembling partials.
                val idx = root["index"]?.jsonPrimitive?.intOrNull ?: return null
                val callId = toolIds[idx] ?: return null
                val name = toolNames[idx] ?: return null
                val raw = toolInput[idx]?.toString().orEmpty()
                val input: JsonObject = try {
                    if (raw.isBlank()) JsonObject(emptyMap())
                    else json.parseToJsonElement(raw).jsonObject
                } catch (_: Throwable) {
                    JsonObject(emptyMap())
                }
                // Don't clear the maps — a re-used index would be odd; leave
                // them for the final Stop to tidy implicitly on loop exit.
                Delta.ToolUseStop(callId, name, input)
            }
            "message_delta" -> {
                val d = root["delta"]?.jsonObject
                val reason = d?.get("stop_reason")?.jsonPrimitive?.contentOrNull
                val usage = root["usage"]?.jsonObject
                usage?.get("output_tokens")?.jsonPrimitive?.intOrNull?.let(onOutputTokens)
                // We emit `Stop` here (carries final usage) rather than on
                // `message_stop` because `message_delta` is where Anthropic
                // puts `usage.output_tokens` + `delta.stop_reason`.
                val (inTok, outTok) = stopTokens()
                Delta.Stop(reason, inTok, outTok)
            }
            "message_stop" -> null
            "ping" -> null
            else -> Delta.Ignore
        }
    }

    fun close() {
        http.close()
    }
}
