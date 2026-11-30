import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.future.await
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.io.FilterInputStream
import java.io.InputStream
import java.io.InputStreamReader
import java.nio.charset.CharacterCodingException
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.util.concurrent.TimeUnit

// Tool implementations. `runTool` is the single entry point; it dispatches
// with an exhaustive `when` over the sealed `Tool`, so a new tool fails to
// compile until it has an implementation.
//
// The JVM cannot chdir, so every tool takes the session's working directory
// explicitly: relative paths resolve against it and subprocesses start in it.
// That is what lets `--resume` honour the `cwd` recorded in `session_start`.

private const val MAX_BYTES = 100 * 1024
private const val MAX_LINES = 2000
private const val READ_DEFAULT_LIMIT = 2000
private val DEV_NULL = File("/dev/null")

/** Where tool output goes while it runs. `bash` streams; the others report once. */
fun interface ToolOutput {
    fun chunk(text: String)
}

/**
 * What a tool may touch: the calling agent, the session's working directory,
 * the session log (null for `--tool-test`) and the way back into the agent
 * loop for `delegate`.
 */
class ToolContext(
    val agent: AgentKind,
    val cwd: Path,
    val log: SessionLog? = null,
    val delegate: suspend (target: AgentKind, brief: String) -> ToolResult =
        { _, _ -> ToolResult.error("delegate needs a session") },
)

suspend fun runTool(name: String, args: JsonObject, ctx: ToolContext, out: ToolOutput = ToolOutput {}): ToolResult {
    val tool = Tool.byName(name) ?: return ToolResult.error("unknown tool: $name")
    if (tool !in Tool.forAgent(ctx.agent)) return ToolResult.error("tool '$name' is not available to the ${ctx.agent.id} agent")
    return when (tool) {
        Tool.Read -> runRead(args, ctx.cwd)
        Tool.Write -> runWrite(args, ctx.cwd)
        Tool.Bash -> runBash(args, ctx.cwd, out)
        Tool.Grep -> runGrep(args, ctx.cwd)
        Tool.ReadHistory -> ctx.log?.let { readHistory(it.indexed(), args) } ?: ToolResult.error("read_history needs a session")
        Tool.TaskCreate, Tool.TaskUpdate, Tool.TaskList, Tool.TaskGetActive ->
            ctx.log?.let { runTask(tool, args, TaskStore(it.id)) } ?: ToolResult.error("${tool.toolName} needs a session")
        Tool.Delegate -> runDelegate(args, ctx)
    }
}

// ---------- delegate ----------

/** Validate, then hand back to the agent loop. Self-delegation is an error result naming the agent. */
private suspend fun runDelegate(args: JsonObject, ctx: ToolContext): ToolResult {
    val name = args.str("agent") ?: return ToolResult.error("delegate: missing required arg 'agent'")
    val brief = args.str("brief")?.takeIf { it.isNotBlank() } ?: return ToolResult.error("delegate: missing required arg 'brief'")
    val target = AgentKind.parse(name)?.takeIf { it in DELEGATE_TARGETS }
        ?: return ToolResult.error("delegate: unknown agent '$name' (expected ${DELEGATE_TARGETS.joinToString(" | ") { it.id }})")
    if (target == ctx.agent) return ToolResult.error("delegate: the ${target.id} agent cannot delegate to itself")
    return ctx.delegate(target, brief)
}

// ---------- task_* ----------

private fun runTask(tool: Tool, args: JsonObject, store: TaskStore): ToolResult = when (tool) {
    Tool.TaskCreate -> {
        val title = args.str("title")
        val items = (args["items"] as? kotlinx.serialization.json.JsonArray)
            ?.mapNotNull { it.jsonPrimitive.contentOrNull?.takeIf(String::isNotBlank) }
        when {
            title.isNullOrBlank() -> ToolResult.error("task_create: missing required arg 'title'")
            items.isNullOrEmpty() -> ToolResult.error("task_create: 'items' must be a non-empty array of strings")
            else -> ToolResult(store.create(title, items).markdown(), summary = "ok")
        }
    }
    Tool.TaskUpdate -> {
        val id = args.str("id")
        val status = args.str("status")?.let { s -> TaskStatus.parse(s) ?: return ToolResult.error(
            "task_update: unknown status '$s' (expected ${TaskStatus.entries.joinToString(" | ") { it.id }})") }
        val text = args.str("text")
        when {
            id == null -> ToolResult.error("task_update: missing required arg 'id'")
            status == null && text == null -> ToolResult.error("task_update: give a status or a text")
            else -> store.update(id) { it.copy(status = status ?: it.status, text = text ?: it.text) }.fold(
                { ToolResult(it.markdown(), summary = "ok") },
                { ToolResult.error("task_update: ${it.message}") },
            )
        }
    }
    Tool.TaskList -> ToolResult(store.active()?.markdown() ?: "no active task list", summary = "ok")
    Tool.TaskGetActive -> ToolResult(store.activeJson() ?: "null", summary = "ok")
    else -> ToolResult.error("not a task tool: ${tool.toolName}")
}

private fun JsonObject.str(k: String) = this[k]?.jsonPrimitive?.contentOrNull
private fun JsonObject.int(k: String) = this[k]?.jsonPrimitive?.intOrNull

// ---------- read / write ----------

private suspend fun runRead(args: JsonObject, cwd: Path): ToolResult = withContext(Dispatchers.IO) {
    val path = args.str("path") ?: return@withContext ToolResult("read: missing required arg 'path'", isError = true)
    val offset = (args.int("offset") ?: 0).coerceAtLeast(0)
    val limit = (args.int("limit") ?: READ_DEFAULT_LIMIT).coerceAtLeast(0)
    val p = cwd.resolve(path)
    try {
        val full = Files.readString(p, StandardCharsets.UTF_8)
        val lines = full.split("\n")
        val start = offset.coerceAtMost(lines.size)
        val end = (start + limit).coerceAtMost(lines.size)
        val shown = lines.subList(start, end)
        ToolResult(
            content = shown.joinToString("\n"),
            truncated = start > 0 || end < lines.size,
            originalBytes = Files.size(p),
            summary = "${shown.size - if (shown.lastOrNull() == "") 1 else 0} lines",
        )
    } catch (_: NoSuchFileException) {
        ToolResult("read: file not found: $path", isError = true)
    } catch (_: CharacterCodingException) {
        ToolResult("read: binary file rejected: $path (${runCatching { Files.size(p) }.getOrDefault(-1)} bytes)", isError = true)
    } catch (e: Exception) {
        ToolResult("read: ${e.message ?: e.javaClass.simpleName}", isError = true)
    }
}

private suspend fun runWrite(args: JsonObject, cwd: Path): ToolResult = withContext(Dispatchers.IO) {
    val path = args.str("path") ?: return@withContext ToolResult("write: missing required arg 'path'", isError = true)
    val content = args.str("content") ?: return@withContext ToolResult("write: missing required arg 'content'", isError = true)
    try {
        val p = cwd.resolve(path)
        p.parent?.let { Files.createDirectories(it) }
        val bytes = content.toByteArray(StandardCharsets.UTF_8)
        Files.write(p, bytes)
        ToolResult("""{"bytes_written":${bytes.size}}""", originalBytes = bytes.size.toLong(), summary = "${bytes.size} bytes")
    } catch (e: Exception) {
        ToolResult("write: ${e.message ?: e.javaClass.simpleName}", isError = true)
    }
}

// ---------- bounded output capture ----------

/** Keeps the first 100 KB / 2000 lines; keeps draining past the cap or the child blocks. */
private class Capture {
    private val sb = StringBuilder()
    private var lines = 0
    @Volatile var bytes = 0L
    @Volatile var truncated = false
        private set

    /** Append what fits; returns the part that was kept (to echo). */
    @Synchronized
    fun add(text: String): String {
        if (truncated) return ""
        for ((i, c) in text.withIndex()) {
            if (sb.length >= MAX_BYTES || lines >= MAX_LINES) {
                truncated = true
                return text.substring(0, i)
            }
            sb.append(c)
            if (c == '\n') lines++
        }
        return text
    }

    /** Lines of kept output (a final line without `\n` counts). */
    @Synchronized
    fun lineCount(): Int = lines + if (sb.isNotEmpty() && sb.last() != '\n') 1 else 0

    @Synchronized
    fun text(): String = sb.toString() + if (truncated) "\n[truncated at 100KB/2000 lines]" else ""

    /** Output followed by a status line (`exit=<n>`, `killed after …`) on its own line. */
    fun withTrailer(line: String): String = text().let { if (it.isEmpty() || it.endsWith("\n")) "$it$line" else "$it\n$line" }
}

/** Pump a stream into `capture` on a daemon thread, echoing kept text to `out`. */
private fun pump(input: InputStream, capture: Capture, out: ToolOutput): Thread {
    val counting = object : FilterInputStream(input) {
        override fun read(b: ByteArray, off: Int, len: Int): Int =
            super.read(b, off, len).also { if (it > 0) capture.bytes += it }
    }
    return Thread({
        runCatching {
            InputStreamReader(counting, StandardCharsets.UTF_8).use { r ->
                val buf = CharArray(4096)
                while (true) {
                    val n = r.read(buf)
                    if (n < 0) break
                    capture.add(String(buf, 0, n)).takeIf { it.isNotEmpty() }?.let(out::chunk)
                }
            }
        }
    }, "tool-pump").apply { isDaemon = true; start() }
}

// ---------- bash ----------

/**
 * SPEC §Platform notes: `bash -c` with stdin = /dev/null, stdout+stderr merged
 * (so nothing can deadlock on an undrained pipe), and on timeout *or*
 * cancellation the whole tree is killed: the JVM has no setpgid, so the tree
 * is snapshotted with `ProcessHandle.descendants()` before anything dies
 * (children of a dead bash re-parent to launchd and drop out of the tree),
 * SIGTERM'd with `destroy()`, and SIGKILL'd with `destroyForcibly()` after 2 s.
 */
private suspend fun runBash(args: JsonObject, cwd: Path, out: ToolOutput): ToolResult {
    val command = args.str("command") ?: return ToolResult("bash: missing required arg 'command'", isError = true)
    val timeoutS = (args.int("timeout_s") ?: 120).coerceAtLeast(1)
    val process = try {
        ProcessBuilder("bash", "-c", command)
            .directory(cwd.toFile())
            .redirectInput(ProcessBuilder.Redirect.from(DEV_NULL))
            .redirectErrorStream(true)
            .start()
    } catch (e: Exception) {
        return ToolResult("bash: failed to spawn: ${e.message}", isError = true)
    }
    val capture = Capture()
    val pumper = pump(process.inputStream, capture, out)
    try {
        val exited = withTimeoutOrNull(timeoutS * 1000L) { process.onExit().await() }
        if (exited == null) {
            withContext(NonCancellable + Dispatchers.IO) { killTree(process); pumper.join(1000) }
            val killed = "killed after ${timeoutS}s timeout"
            return ToolResult(capture.withTrailer(killed), isError = true,
                truncated = capture.truncated, originalBytes = capture.bytes, summary = killed)
        }
        withContext(Dispatchers.IO) { pumper.join(2000) }
        val exit = process.exitValue()
        // SPEC §Tools: a non-zero exit is not an error; the trailer carries it.
        return ToolResult(capture.withTrailer("exit=$exit"),
            truncated = capture.truncated, originalBytes = capture.bytes, summary = "exit=$exit · ${capture.lineCount()} lines")
    } finally {
        // Cancellation (SIGINT) lands here with the process still running.
        if (process.isAlive) withContext(NonCancellable + Dispatchers.IO) { killTree(process) }
    }
}

private fun killTree(process: Process) {
    val tree = process.descendants().toList() + process.toHandle()
    tree.forEach { it.destroy() }
    val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(2)
    for (h in tree) {
        val left = deadline - System.nanoTime()
        if (left > 0) runCatching { h.onExit().get(left, TimeUnit.NANOSECONDS) }
    }
    tree.filter { it.isAlive }.forEach { it.destroyForcibly() }
}

// ---------- grep ----------

private suspend fun runGrep(args: JsonObject, cwd: Path): ToolResult = withContext(Dispatchers.IO) {
    val pattern = args.str("pattern") ?: return@withContext ToolResult("grep: missing required arg 'pattern'", isError = true)
    val path = args.str("path")
    val glob = args.str("glob")
    val ci = args["case_insensitive"]?.jsonPrimitive?.booleanOrNull ?: false

    val rg = buildList {
        addAll(listOf("rg", "--color=never", "--no-heading", "-n"))
        if (ci) add("--ignore-case")
        if (glob != null) addAll(listOf("--glob", glob))
        addAll(listOf("--", pattern))
        if (path != null) add(path)
    }
    val grep = buildList {
        addAll(listOf("grep", "-rn"))
        if (ci) add("-i")
        if (glob != null) add("--include=$glob")
        addAll(listOf("--", pattern, path ?: "."))
    }
    search(rg, cwd) ?: search(grep, cwd) ?: ToolResult("grep: neither rg nor grep could be started", isError = true)
}

/** Run `rg`/`grep`; null when the binary is missing. Exit 1 means "no matches", not an error. */
private fun search(cmd: List<String>, cwd: Path): ToolResult? {
    val process = try {
        ProcessBuilder(cmd).directory(cwd.toFile())
            .redirectInput(ProcessBuilder.Redirect.from(DEV_NULL))
            .redirectErrorStream(true)
            .start()
    } catch (_: java.io.IOException) {
        return null
    }
    val capture = Capture()
    pump(process.inputStream, capture) {}.join()
    val exit = process.waitFor()
    val body = capture.text().ifEmpty { if (exit == 1) "no matches" else "" }
    val n = if (exit == 0) capture.lineCount() else 0
    return ToolResult(body, isError = exit > 1, truncated = capture.truncated, originalBytes = capture.bytes,
        summary = if (exit > 1) null else if (n == 0) "no matches" else "$n matches")
}
