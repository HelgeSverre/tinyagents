import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import java.io.BufferedWriter
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.OutputStreamWriter
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.Paths
import java.nio.file.StandardOpenOption
import java.time.Instant

// Step 4: JSONL session log.
//
// SPEC §Data model: one entry per line, append-only, one file per session
// at ~/.tinyagent/sessions/<ulid>.jsonl; a sibling <ulid>.meta.json carries
// mutable session metadata rewritten on close (and periodically, so a crash
// doesn't lose the whole meta).
//
// Design choices that are worth flagging:
// - `Entry` is a sealed class with one subtype per SPEC entry type. We
//   hand-roll the JSON encoding into a `JsonObject` rather than lean on
//   kotlinx.serialization's polymorphism — the discriminator name ("type"),
//   snake_case field mapping, and content-block shape are already fixed by
//   the SPEC, and a plain `when`-dispatched encoder is smaller than the
//   @SerialName + @JsonClassDiscriminator plumbing once you account for all
//   six entry shapes. The `when`-pattern is exhaustiveness-checked by the
//   compiler so missing fields fail at compile time.
// - Writes go through a buffered writer over FileOutputStream(append=true);
//   we flush after every line so `tail -f` and `jq -c` on a live file work.
// - Only SessionStart + Message are emitted at step 4; ToolUse / ToolResult /
//   DelegateStart / DelegateEnd are modeled now so step 5+ only adds the
//   emitters, not the entry type.

// ---------- Entry ADT ----------

sealed class Entry {
    abstract val id: String
    abstract val ts: String

    data class SessionStart(
        override val id: String,
        override val ts: String,
        val cwd: String,
        val agent: String,
        val model: String,
    ) : Entry()

    data class Message(
        override val id: String,
        override val ts: String,
        val role: String,          // "user" | "assistant" | "system"
        val agent: String,
        val content: List<JsonElement>,  // polymorphic content blocks
        val usage: Usage? = null,
        val stopReason: String? = null,
    ) : Entry()

    data class ToolUse(
        override val id: String,
        override val ts: String,
        val callId: String,
        val name: String,
        val input: JsonElement,
        val agent: String,
    ) : Entry()

    data class ToolResult(
        override val id: String,
        override val ts: String,
        val callId: String,
        val isError: Boolean,
        val content: String,
        val truncated: Boolean,
        val originalBytes: Int,
    ) : Entry()

    data class DelegateStart(
        override val id: String,
        override val ts: String,
        val from: String,
        val to: String,
        val brief: String,
    ) : Entry()

    data class DelegateEnd(
        override val id: String,
        override val ts: String,
        val parentCallId: String,
        val summary: String,
    ) : Entry()
}

data class Usage(
    val inTok: Int = 0,
    val outTok: Int = 0,
    val cacheRead: Int = 0,
)

// ---------- JSON codec ----------

private val sessionJson = Json { encodeDefaults = false; ignoreUnknownKeys = true }

/** Encode an entry to a single-line JSON string (no trailing newline). */
fun encodeEntry(entry: Entry): String {
    val obj: JsonObject = when (entry) {
        is Entry.SessionStart -> buildJsonObject {
            put("type", "session_start")
            put("id", entry.id)
            put("ts", entry.ts)
            put("cwd", entry.cwd)
            put("agent", entry.agent)
            put("model", entry.model)
        }
        is Entry.Message -> buildJsonObject {
            put("type", "message")
            put("id", entry.id)
            put("ts", entry.ts)
            put("role", entry.role)
            put("agent", entry.agent)
            putJsonArray("content") {
                for (block in entry.content) add(block)
            }
            if (entry.usage != null) {
                putJsonObject("usage") {
                    put("in", entry.usage.inTok)
                    put("out", entry.usage.outTok)
                    put("cache_read", entry.usage.cacheRead)
                }
            }
            if (entry.stopReason != null) {
                put("stop_reason", entry.stopReason)
            }
        }
        is Entry.ToolUse -> buildJsonObject {
            put("type", "tool_use")
            put("id", entry.id)
            put("ts", entry.ts)
            put("call_id", entry.callId)
            put("name", entry.name)
            put("input", entry.input)
            put("agent", entry.agent)
        }
        is Entry.ToolResult -> buildJsonObject {
            put("type", "tool_result")
            put("id", entry.id)
            put("ts", entry.ts)
            put("call_id", entry.callId)
            put("is_error", entry.isError)
            put("content", entry.content)
            put("truncated", entry.truncated)
            put("original_bytes", entry.originalBytes)
        }
        is Entry.DelegateStart -> buildJsonObject {
            put("type", "delegate_start")
            put("id", entry.id)
            put("ts", entry.ts)
            put("from", entry.from)
            put("to", entry.to)
            put("brief", entry.brief)
        }
        is Entry.DelegateEnd -> buildJsonObject {
            put("type", "delegate_end")
            put("id", entry.id)
            put("ts", entry.ts)
            put("parent_call_id", entry.parentCallId)
            put("summary", entry.summary)
        }
    }
    return sessionJson.encodeToString(JsonObject.serializer(), obj)
}

/** Parse a single JSONL line into an Entry, or null on error / unknown type. */
fun parseEntry(line: String): Entry? {
    if (line.isBlank()) return null
    val root: JsonObject = try {
        sessionJson.parseToJsonElement(line).jsonObject
    } catch (_: Throwable) {
        return null
    }
    val type = root["type"]?.jsonPrimitive?.contentOrNull ?: return null
    val id = root["id"]?.jsonPrimitive?.contentOrNull ?: ""
    val ts = root["ts"]?.jsonPrimitive?.contentOrNull ?: ""
    return when (type) {
        "session_start" -> Entry.SessionStart(
            id = id, ts = ts,
            cwd = root["cwd"]?.jsonPrimitive?.contentOrNull ?: "",
            agent = root["agent"]?.jsonPrimitive?.contentOrNull ?: "coder",
            model = root["model"]?.jsonPrimitive?.contentOrNull ?: "",
        )
        "message" -> {
            val content = (root["content"] as? JsonArray)?.toList() ?: emptyList()
            val usage = (root["usage"] as? JsonObject)?.let {
                Usage(
                    inTok = it["in"]?.jsonPrimitive?.intOrNull ?: 0,
                    outTok = it["out"]?.jsonPrimitive?.intOrNull ?: 0,
                    cacheRead = it["cache_read"]?.jsonPrimitive?.intOrNull ?: 0,
                )
            }
            Entry.Message(
                id = id, ts = ts,
                role = root["role"]?.jsonPrimitive?.contentOrNull ?: "user",
                agent = root["agent"]?.jsonPrimitive?.contentOrNull ?: "coder",
                content = content,
                usage = usage,
                stopReason = root["stop_reason"]?.jsonPrimitive?.contentOrNull,
            )
        }
        "tool_use" -> Entry.ToolUse(
            id = id, ts = ts,
            callId = root["call_id"]?.jsonPrimitive?.contentOrNull ?: "",
            name = root["name"]?.jsonPrimitive?.contentOrNull ?: "",
            input = root["input"] ?: JsonObject(emptyMap()),
            agent = root["agent"]?.jsonPrimitive?.contentOrNull ?: "",
        )
        "tool_result" -> Entry.ToolResult(
            id = id, ts = ts,
            callId = root["call_id"]?.jsonPrimitive?.contentOrNull ?: "",
            isError = (root["is_error"] as? JsonPrimitive)?.content?.toBoolean() ?: false,
            content = root["content"]?.jsonPrimitive?.contentOrNull ?: "",
            truncated = (root["truncated"] as? JsonPrimitive)?.content?.toBoolean() ?: false,
            originalBytes = root["original_bytes"]?.jsonPrimitive?.intOrNull ?: 0,
        )
        "delegate_start" -> Entry.DelegateStart(
            id = id, ts = ts,
            from = root["from"]?.jsonPrimitive?.contentOrNull ?: "",
            to = root["to"]?.jsonPrimitive?.contentOrNull ?: "",
            brief = root["brief"]?.jsonPrimitive?.contentOrNull ?: "",
        )
        "delegate_end" -> Entry.DelegateEnd(
            id = id, ts = ts,
            parentCallId = root["parent_call_id"]?.jsonPrimitive?.contentOrNull ?: "",
            summary = root["summary"]?.jsonPrimitive?.contentOrNull ?: "",
        )
        else -> null
    }
}

/** Build a content block `{"type":"text","text": "..."}`. */
fun textBlock(text: String): JsonElement = buildJsonObject {
    put("type", "text")
    put("text", text)
}

/** Pull the concatenated plain text out of a content-block array (used on replay). */
fun extractText(content: List<JsonElement>): String {
    val sb = StringBuilder()
    for (block in content) {
        val obj = block as? JsonObject ?: continue
        if (obj["type"]?.jsonPrimitive?.contentOrNull == "text") {
            sb.append(obj["text"]?.jsonPrimitive?.contentOrNull ?: "")
        }
    }
    return sb.toString()
}

// ---------- Session meta ----------

data class SessionMeta(
    val id: String,
    val createdAt: String,
    var updatedAt: String,
    val pwd: String,
    val gitBranch: String,
    var lastAgent: String,
    var lastModel: String,
    var entryCount: Int = 0,
    var tokens: Usage = Usage(),
) {
    fun toJson(): String {
        val obj = buildJsonObject {
            put("id", id)
            put("created_at", createdAt)
            put("updated_at", updatedAt)
            put("pwd", pwd)
            put("git_branch", gitBranch)
            put("last_agent", lastAgent)
            put("last_model", lastModel)
            put("entry_count", entryCount)
            putJsonObject("tokens") {
                put("in", tokens.inTok)
                put("out", tokens.outTok)
                put("cache_read", tokens.cacheRead)
            }
        }
        // Pretty for humans — meta is small and read by `cat`, not `jq -c`.
        val pretty = Json { prettyPrint = true }
        return pretty.encodeToString(JsonObject.serializer(), obj)
    }
}

// ---------- Paths + git branch ----------

object SessionPaths {
    val dir: Path by lazy {
        Paths.get(System.getProperty("user.home"), ".tinyagent", "sessions")
    }
    fun ensure() {
        Files.createDirectories(dir)
    }
    fun jsonl(id: String): Path = dir.resolve("$id.jsonl")
    fun meta(id: String): Path = dir.resolve("$id.meta.json")
}

/** `git rev-parse --abbrev-ref HEAD` at `pwd`; empty string on failure. */
fun currentGitBranch(pwd: String): String = try {
    val p = ProcessBuilder("git", "rev-parse", "--abbrev-ref", "HEAD")
        .directory(java.io.File(pwd))
        .redirectErrorStream(true)
        .start()
    val out = p.inputStream.bufferedReader().readText().trim()
    if (p.waitFor() == 0) out else ""
} catch (_: Throwable) {
    ""
}

// ---------- SessionLog: writer + meta manager ----------

/**
 * Append-only session log. Owns the JSONL file handle and the in-memory
 * `SessionMeta`. Call [append] for each Entry; call [close] on clean
 * shutdown to flush the final meta. The meta is also rewritten every
 * [metaFlushEvery] entries (default 20) so a SIGKILL leaves a close-enough
 * sibling file behind.
 */
class SessionLog private constructor(
    val id: String,
    val path: Path,
    private val writer: BufferedWriter,
    val meta: SessionMeta,
    private val metaFlushEvery: Int = 20,
) : AutoCloseable {

    @Synchronized
    fun append(entry: Entry) {
        val line = encodeEntry(entry)
        writer.write(line)
        writer.newLine()
        writer.flush()
        meta.entryCount += 1
        meta.updatedAt = Instant.now().toString()
        // Accumulate tokens from assistant messages — that's where usage lives.
        if (entry is Entry.Message && entry.usage != null) {
            meta.tokens = Usage(
                inTok = meta.tokens.inTok + entry.usage.inTok,
                outTok = meta.tokens.outTok + entry.usage.outTok,
                cacheRead = meta.tokens.cacheRead + entry.usage.cacheRead,
            )
        }
        if (entry is Entry.Message) {
            meta.lastAgent = entry.agent
        }
        if (meta.entryCount % metaFlushEvery == 0) {
            persistMeta()
        }
    }

    /** Rewrite the .meta.json sibling from the current in-memory state. */
    @Synchronized
    fun persistMeta() {
        SessionPaths.ensure()
        // Atomic-ish: write to .tmp then rename. Avoids a torn file if we
        // SIGKILL mid-write.
        val target = SessionPaths.meta(id)
        val tmp = target.resolveSibling("${target.fileName}.tmp")
        Files.writeString(tmp, meta.toJson(), StandardCharsets.UTF_8)
        try {
            Files.move(tmp, target, java.nio.file.StandardCopyOption.REPLACE_EXISTING, java.nio.file.StandardCopyOption.ATOMIC_MOVE)
        } catch (_: Throwable) {
            // Fallback: non-atomic move. Some filesystems (notably older
            // Windows shares and a handful of net mounts) reject ATOMIC_MOVE.
            Files.move(tmp, target, java.nio.file.StandardCopyOption.REPLACE_EXISTING)
        }
    }

    @Synchronized
    override fun close() {
        try {
            persistMeta()
        } finally {
            writer.flush()
            writer.close()
        }
    }

    companion object {
        /**
         * Start a fresh session. Mints a ULID, creates the sessions dir if
         * needed, emits the `session_start` entry and writes an initial meta.
         */
        fun start(pwd: String, agent: String, model: String): SessionLog {
            SessionPaths.ensure()
            val id = Ulid.generate()
            val path = SessionPaths.jsonl(id)
            val writer = openAppendWriter(path)
            val now = Instant.now().toString()
            val meta = SessionMeta(
                id = id,
                createdAt = now,
                updatedAt = now,
                pwd = pwd,
                gitBranch = currentGitBranch(pwd),
                lastAgent = agent,
                lastModel = model,
            )
            val log = SessionLog(id, path, writer, meta)
            // The session_start entry's `id` is the session id itself
            // (mirrors the filename). Every other entry gets a fresh ULID.
            log.append(Entry.SessionStart(id = id, ts = now, cwd = pwd, agent = agent, model = model))
            log.persistMeta()
            return log
        }

        /**
         * Resume an existing session — reopen the same JSONL for append and
         * restore meta from the sibling .meta.json (or rebuild a minimal meta
         * if it's missing). The caller is responsible for replaying the
         * existing entries into scrollback *before* continuing to [append].
         */
        fun resume(id: String, pwd: String, agent: String, model: String): SessionLog {
            SessionPaths.ensure()
            val path = SessionPaths.jsonl(id)
            if (!Files.exists(path)) {
                throw FileNotFoundException("no session log at $path")
            }
            val writer = openAppendWriter(path)
            val now = Instant.now().toString()
            val loaded = loadMeta(id) ?: SessionMeta(
                id = id,
                createdAt = now,
                updatedAt = now,
                pwd = pwd,
                gitBranch = currentGitBranch(pwd),
                lastAgent = agent,
                lastModel = model,
            )
            loaded.updatedAt = now
            return SessionLog(id, path, writer, loaded)
        }

        private fun openAppendWriter(path: Path): BufferedWriter {
            // FileOutputStream(append=true) is the simplest append handle on
            // the JVM; wrap in a buffered UTF-8 writer. We flush after every
            // Entry write, so `jq -c` / `tail -f` see new lines immediately.
            val fos = FileOutputStream(path.toFile(), /* append = */ true)
            return BufferedWriter(OutputStreamWriter(fos, StandardCharsets.UTF_8))
        }
    }
}

// ---------- Resume helpers ----------

/** Read every entry out of a session log (skips malformed lines). */
fun readAllEntries(path: Path): List<Entry> {
    if (!Files.exists(path)) return emptyList()
    return Files.lines(path, StandardCharsets.UTF_8).use { stream ->
        stream.map { line -> parseEntry(line) }
            .filter { it != null }
            .map { it!! }
            .toList()
    }
}

/** Return the id of the most recently modified *.jsonl in the sessions dir. */
fun findLastSessionId(): String? {
    val dir = SessionPaths.dir
    if (!Files.isDirectory(dir)) return null
    return Files.list(dir).use { stream ->
        stream
            .filter { it.fileName.toString().endsWith(".jsonl") }
            .max(Comparator.comparing { Files.getLastModifiedTime(it) })
            .map { it.fileName.toString().removeSuffix(".jsonl") }
            .orElse(null)
    }
}

/** Load the sibling .meta.json if present; null on missing/invalid. */
fun loadMeta(id: String): SessionMeta? {
    val path = SessionPaths.meta(id)
    if (!Files.exists(path)) return null
    return try {
        val root = sessionJson.parseToJsonElement(Files.readString(path, StandardCharsets.UTF_8)).jsonObject
        val tokens = (root["tokens"] as? JsonObject)
        SessionMeta(
            id = root["id"]?.jsonPrimitive?.contentOrNull ?: id,
            createdAt = root["created_at"]?.jsonPrimitive?.contentOrNull ?: "",
            updatedAt = root["updated_at"]?.jsonPrimitive?.contentOrNull ?: "",
            pwd = root["pwd"]?.jsonPrimitive?.contentOrNull ?: "",
            gitBranch = root["git_branch"]?.jsonPrimitive?.contentOrNull ?: "",
            lastAgent = root["last_agent"]?.jsonPrimitive?.contentOrNull ?: "coder",
            lastModel = root["last_model"]?.jsonPrimitive?.contentOrNull ?: "",
            entryCount = root["entry_count"]?.jsonPrimitive?.intOrNull ?: 0,
            tokens = Usage(
                inTok = tokens?.get("in")?.jsonPrimitive?.intOrNull ?: 0,
                outTok = tokens?.get("out")?.jsonPrimitive?.intOrNull ?: 0,
                cacheRead = tokens?.get("cache_read")?.jsonPrimitive?.intOrNull ?: 0,
            ),
        )
    } catch (_: Throwable) {
        null
    }
}
