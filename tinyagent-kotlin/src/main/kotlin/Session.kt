import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import java.io.BufferedWriter
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.Paths
import java.nio.file.StandardOpenOption
import java.nio.file.attribute.PosixFilePermissions
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter

// SPEC §Data model: one append-only JSONL file per session at
// ~/.tinyagent/sessions/<ulid>.jsonl. There is no sidecar metadata file:
// static facts live in `session_start`, everything else is derived by
// scanning the log.
//
// `Entry` is a sealed class with one subtype per entry type. The codec is a
// hand-written `when` over the subtypes rather than kotlinx.serialization
// polymorphism: field names and the "type" discriminator are fixed by the
// spec, and an exhaustive `when` is smaller than the annotation plumbing.

sealed class Entry {
    abstract val id: String
    abstract val ts: String

    data class SessionStart(
        override val id: String,
        override val ts: String,
        val cwd: String,
        val gitBranch: String?,
        val agent: String,
        val model: String,
    ) : Entry()

    data class Message(
        override val id: String,
        override val ts: String,
        val role: String,
        val agent: String,
        val content: List<JsonElement>,
        val usage: Usage? = null,
        val stopReason: String? = null,
    ) : Entry()

    data class ToolUse(
        override val id: String,
        override val ts: String,
        val agent: String,
        val callId: String,
        val name: String,
        val input: JsonElement,
    ) : Entry()

    data class ToolResult(
        override val id: String,
        override val ts: String,
        val agent: String,
        val callId: String,
        val isError: Boolean,
        val content: String,
        val truncated: Boolean,
        val originalBytes: Long,
    ) : Entry()

    data class DelegateStart(
        override val id: String,
        override val ts: String,
        val from: String,
        val to: String,
        val parentCallId: String,
        val brief: String,
    ) : Entry()

    data class DelegateEnd(
        override val id: String,
        override val ts: String,
        val from: String,
        val to: String,
        val parentCallId: String,
        val summary: String,
    ) : Entry()
}

data class Usage(val inTok: Int = 0, val outTok: Int = 0, val cacheRead: Int = 0)

private val TS_FORMAT: DateTimeFormatter =
    DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'").withZone(ZoneOffset.UTC)

/** RFC 3339 UTC with milliseconds, e.g. `2026-11-30T09:04:24.123Z`. */
fun timestamp(): String = TS_FORMAT.format(Instant.now())

/** Fresh `id` + `ts` pair for a new entry. */
fun stamp(): Pair<String, String> = Ulid.generate() to timestamp()

// ---------- codec ----------

private val sessionJson = Json { ignoreUnknownKeys = true }

fun encodeEntry(entry: Entry): String {
    val obj = buildJsonObject {
        fun head(type: String) {
            put("type", type); put("id", entry.id); put("ts", entry.ts)
        }
        when (entry) {
            is Entry.SessionStart -> {
                head("session_start")
                put("cwd", entry.cwd)
                put("git_branch", entry.gitBranch)   // JSON null outside a repo
                put("agent", entry.agent)
                put("model", entry.model)
            }
            is Entry.Message -> {
                head("message")
                put("role", entry.role)
                put("agent", entry.agent)
                put("content", JsonArray(entry.content))
                entry.usage?.let {
                    putJsonObject("usage") { put("in", it.inTok); put("out", it.outTok); put("cache_read", it.cacheRead) }
                }
                entry.stopReason?.let { put("stop_reason", it) }
            }
            is Entry.ToolUse -> {
                head("tool_use")
                put("agent", entry.agent)
                put("call_id", entry.callId)
                put("name", entry.name)
                put("input", entry.input)
            }
            is Entry.ToolResult -> {
                head("tool_result")
                put("agent", entry.agent)
                put("call_id", entry.callId)
                put("is_error", entry.isError)
                put("content", entry.content)
                put("truncated", entry.truncated)
                put("original_bytes", entry.originalBytes)
            }
            is Entry.DelegateStart -> {
                head("delegate_start")
                put("from", entry.from); put("to", entry.to)
                put("parent_call_id", entry.parentCallId)
                put("brief", entry.brief)
            }
            is Entry.DelegateEnd -> {
                head("delegate_end")
                put("from", entry.from); put("to", entry.to)
                put("parent_call_id", entry.parentCallId)
                put("summary", entry.summary)
            }
        }
    }
    return sessionJson.encodeToString(JsonObject.serializer(), obj)
}

/** Parse one JSONL line; null for blank, malformed or unknown entries. */
fun parseEntry(line: String): Entry? {
    if (line.isBlank()) return null
    val o = runCatching { sessionJson.parseToJsonElement(line).jsonObject }.getOrNull() ?: return null
    fun s(k: String) = o[k]?.jsonPrimitive?.contentOrNull.orEmpty()
    fun b(k: String) = (o[k] as? JsonPrimitive)?.booleanOrNull ?: false
    val id = s("id")
    val ts = s("ts")
    return when (s("type")) {
        "session_start" -> Entry.SessionStart(id, ts, s("cwd"), o["git_branch"]?.jsonPrimitive?.contentOrNull, s("agent"), s("model"))
        "message" -> Entry.Message(
            id, ts, s("role"), s("agent"),
            content = (o["content"] as? JsonArray)?.toList().orEmpty(),
            usage = (o["usage"] as? JsonObject)?.let {
                Usage(it.intOr0("in"), it.intOr0("out"), it.intOr0("cache_read"))
            },
            stopReason = o["stop_reason"]?.jsonPrimitive?.contentOrNull,
        )
        "tool_use" -> Entry.ToolUse(id, ts, s("agent"), s("call_id"), s("name"), o["input"] ?: JsonObject(emptyMap()))
        "tool_result" -> Entry.ToolResult(
            id, ts, s("agent"), s("call_id"), b("is_error"), s("content"), b("truncated"),
            o["original_bytes"]?.jsonPrimitive?.contentOrNull?.toLongOrNull() ?: 0L,
        )
        "delegate_start" -> Entry.DelegateStart(id, ts, s("from"), s("to"), s("parent_call_id"), s("brief"))
        "delegate_end" -> Entry.DelegateEnd(id, ts, s("from"), s("to"), s("parent_call_id"), s("summary"))
        else -> null
    }
}

private fun JsonObject.intOr0(k: String) = this[k]?.jsonPrimitive?.intOrNull ?: 0

fun textBlock(text: String): JsonObject = buildJsonObject {
    put("type", "text")
    put("text", text)
}

fun extractText(content: List<JsonElement>): String = content
    .filterIsInstance<JsonObject>()
    .filter { it["type"]?.jsonPrimitive?.contentOrNull == "text" }
    .joinToString("") { it["text"]?.jsonPrimitive?.contentOrNull.orEmpty() }

// ---------- paths ----------

/** `$HOME`, falling back to the platform's idea of it. */
val homeDir: String = System.getenv("HOME")?.takeIf { it.isNotEmpty() } ?: System.getProperty("user.home")

object SessionPaths {
    val root: Path = Paths.get(homeDir, ".tinyagent")
    val dir: Path = root.resolve("sessions")

    /** `~/.tinyagent/` and `~/.tinyagent/sessions/`, mode 0700 — sessions contain tool output. */
    fun ensure() {
        ensureDir(root)
        ensureDir(dir)
    }

    fun ensureDir(d: Path) {
        Files.createDirectories(d)
        runCatching { Files.setPosixFilePermissions(d, PosixFilePermissions.fromString("rwx------")) }
    }

    /** Mode 0600 for session and task files. */
    fun restrict(file: Path) {
        runCatching { Files.setPosixFilePermissions(file, PosixFilePermissions.fromString("rw-------")) }
    }

    fun jsonl(id: String): Path = dir.resolve("$id.jsonl")
}

/** `git rev-parse --abbrev-ref HEAD` at `cwd`; null outside a repo. */
fun currentGitBranch(cwd: String): String? = runCatching {
    val p = ProcessBuilder("git", "rev-parse", "--abbrev-ref", "HEAD")
        .directory(java.io.File(cwd))
        .redirectInput(ProcessBuilder.Redirect.from(java.io.File("/dev/null")))
        .redirectError(ProcessBuilder.Redirect.DISCARD)
        .start()
    val out = p.inputStream.bufferedReader().readText().trim()
    out.takeIf { p.waitFor() == 0 && it.isNotEmpty() }
}.getOrNull()

// ---------- the log ----------

/** Append-only writer. Every line is flushed so `tail -f` / `jq` see it at once. */
class SessionLog private constructor(
    val id: String,
    val path: Path,
    val cwd: String,
    /** The agent the session runs for its whole life (from `session_start`). */
    val agent: String,
) : AutoCloseable {
    private val writer: BufferedWriter = run {
        val fresh = !Files.exists(path)
        Files.newBufferedWriter(path, StandardCharsets.UTF_8, StandardOpenOption.CREATE, StandardOpenOption.APPEND)
            .also { if (fresh) SessionPaths.restrict(path) }
    }

    @Synchronized
    fun append(entry: Entry) {
        writer.write(encodeEntry(entry))
        writer.newLine()
        writer.flush()
    }

    fun entries(): List<Entry> = readAllEntries(path)

    /** Every line with its index (= JSONL line number) and token estimate; unparseable lines keep their index. */
    fun indexed(): List<IndexedEntry> = readIndexed(path)

    override fun close() = writer.close()

    companion object {
        fun start(cwd: String, config: AgentConfig): SessionLog {
            SessionPaths.ensure()
            val id = Ulid.generate()
            return SessionLog(id, SessionPaths.jsonl(id), cwd, config.agent.id).also {
                it.append(Entry.SessionStart(id, timestamp(), cwd, currentGitBranch(cwd), config.agent.id, config.model))
            }
        }

        /** The `session_start` line of `<id>.jsonl`. */
        fun startOf(id: String): Entry.SessionStart {
            val path = SessionPaths.jsonl(id)
            if (!Files.isRegularFile(path)) throw ConfigError("no session to resume: $path")
            return Files.newBufferedReader(path).use { r -> r.readLine()?.let(::parseEntry) } as? Entry.SessionStart
                ?: throw ConfigError("not a session log (no session_start): $path")
        }

        /**
         * Reopen `<id>.jsonl`. Tools run in the recorded `cwd` when it still
         * exists (the JVM cannot chdir, so the cwd travels with the log);
         * otherwise warn and stay in the current directory.
         */
        fun resume(id: String): SessionLog {
            val start = startOf(id)
            val here = System.getProperty("user.dir")
            val cwd = when {
                start.cwd.isEmpty() -> here
                Files.isDirectory(Paths.get(start.cwd)) -> start.cwd
                else -> here.also { System.err.println("warning: session cwd ${start.cwd} no longer exists; staying in $here") }
            }
            return SessionLog(id, SessionPaths.jsonl(id), cwd, start.agent)
        }

        /** `--resume` argument → session id. `last` is the most recently modified log. */
        fun resolveId(arg: String): String {
            if (arg != "last") return arg
            val dir = SessionPaths.dir
            if (!Files.isDirectory(dir)) throw ConfigError("no session to resume in $dir")
            return Files.list(dir).use { s ->
                s.filter { it.fileName.toString().endsWith(".jsonl") }
                    .max(Comparator.comparing { Files.getLastModifiedTime(it) })
                    .map { it.fileName.toString().removeSuffix(".jsonl") }
                    .orElseThrow { ConfigError("no session to resume in $dir") }
            }
        }
    }
}

fun readAllEntries(path: Path): List<Entry> = readIndexed(path).mapNotNull { it.entry }

/** One JSONL line: its index, parsed entry (null if unparseable), raw text and token estimate. */
class IndexedEntry(val index: Int, val entry: Entry?, val raw: String) {
    /** SPEC §Safe buffer: `ceil(utf8_bytes(line) / 4)`. */
    val tokens: Int get() = (raw.toByteArray(StandardCharsets.UTF_8).size + 3) / 4
}

fun readIndexed(path: Path): List<IndexedEntry> =
    if (!Files.exists(path)) emptyList()
    else Files.readAllLines(path, StandardCharsets.UTF_8).let { lines ->
        // A trailing newline is not an entry; a blank line in the middle still holds its index.
        val n = if (lines.lastOrNull()?.isEmpty() == true) lines.size - 1 else lines.size
        List(n) { i -> IndexedEntry(i, parseEntry(lines[i]), lines[i]) }
    }

/** Context-window usage for the status line: the active agent's latest assistant usage. */
fun contextUsed(entries: List<Entry>, agent: String): Int =
    entries.lastOrNull { it is Entry.Message && it.agent == agent && it.usage != null }
        ?.let { (it as Entry.Message).usage!! }
        ?.let { it.inTok + it.outTok } ?: 0
