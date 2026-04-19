import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import java.io.BufferedReader
import java.io.InputStreamReader
import java.nio.charset.MalformedInputException
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.Paths
import java.util.concurrent.TimeUnit

// Step 5: Tool implementations.
//
// Every implementation is `suspend` so it can run off `Dispatchers.IO`
// without parking the caller thread (read/write/bash/grep all hit the
// filesystem or a subprocess). `runTool(name, args)` is the single entry
// point — `when`-dispatches on the `Tool` sealed class, so adding a fifth
// tool fails the compile check until every branch handles it.

private const val BASH_MAX_BYTES: Long = 100L * 1024L  // 100 KB
private const val BASH_MAX_LINES: Int = 2000
private const val READ_DEFAULT_LIMIT: Int = 2000

/**
 * Dispatch a tool invocation by name. Unknown names yield an `isError`
 * result rather than throwing — keeps the agent loop from blowing up on a
 * hallucinated tool call.
 */
suspend fun runTool(name: String, args: JsonObject): ToolResult {
    val tool = Tool.byName(name) ?: return ToolResult(
        content = "unknown tool: $name",
        isError = true,
    )
    return when (tool) {
        Tool.Read -> runRead(args)
        Tool.Write -> runWrite(args)
        Tool.Bash -> runBash(args)
        Tool.Grep -> runGrep(args)
    }
}

// ---------- read ----------

private suspend fun runRead(args: JsonObject): ToolResult = withContext(Dispatchers.IO) {
    val path = args["path"]?.jsonPrimitive?.contentOrNull
        ?: return@withContext ToolResult("read: missing required arg 'path'", isError = true)
    val offset = (args["offset"]?.jsonPrimitive?.intOrNull ?: 0).coerceAtLeast(0)
    val limit = (args["limit"]?.jsonPrimitive?.intOrNull ?: READ_DEFAULT_LIMIT).coerceAtLeast(0)

    val p: Path = Paths.get(path)
    try {
        val full = Files.readString(p, StandardCharsets.UTF_8)
        val originalBytes = full.toByteArray(StandardCharsets.UTF_8).size.toLong()
        val allLines = full.split("\n")
        val totalLines = allLines.size
        val start = offset.coerceAtMost(totalLines)
        val end = (start + limit).coerceAtMost(totalLines)
        val slice = allLines.subList(start, end)
        val truncated = start > 0 || end < totalLines
        val content = slice.joinToString("\n")
        ToolResult(
            content = content,
            isError = false,
            truncated = truncated,
            originalBytes = originalBytes,
        )
    } catch (_: NoSuchFileException) {
        ToolResult("read: file not found: $path", isError = true)
    } catch (_: MalformedInputException) {
        val size = try { Files.size(p) } catch (_: Throwable) { -1L }
        ToolResult(
            content = "binary file: $path ($size bytes)",
            isError = true,
            originalBytes = if (size > 0) size else 0L,
        )
    } catch (e: java.nio.charset.CharacterCodingException) {
        val size = try { Files.size(p) } catch (_: Throwable) { -1L }
        ToolResult(
            content = "binary file: $path ($size bytes)",
            isError = true,
            originalBytes = if (size > 0) size else 0L,
        )
    } catch (e: Throwable) {
        ToolResult("read: ${e.message ?: e.javaClass.simpleName}", isError = true)
    }
}

// ---------- write ----------

private suspend fun runWrite(args: JsonObject): ToolResult = withContext(Dispatchers.IO) {
    val path = args["path"]?.jsonPrimitive?.contentOrNull
        ?: return@withContext ToolResult("write: missing required arg 'path'", isError = true)
    val content = args["content"]?.jsonPrimitive?.contentOrNull
        ?: return@withContext ToolResult("write: missing required arg 'content'", isError = true)
    try {
        val p = Paths.get(path)
        p.parent?.let { Files.createDirectories(it) }
        Files.writeString(p, content, StandardCharsets.UTF_8)
        val bytes = content.toByteArray(StandardCharsets.UTF_8).size.toLong()
        ToolResult(
            content = """{"bytes_written":$bytes}""",
            isError = false,
            truncated = false,
            originalBytes = bytes,
        )
    } catch (e: Throwable) {
        ToolResult("write: ${e.message ?: e.javaClass.simpleName}", isError = true)
    }
}

// ---------- bash ----------

private suspend fun runBash(args: JsonObject): ToolResult = withContext(Dispatchers.IO) {
    val command = args["command"]?.jsonPrimitive?.contentOrNull
        ?: return@withContext ToolResult("bash: missing required arg 'command'", isError = true)
    val timeoutS = args["timeout_s"]?.jsonPrimitive?.intOrNull ?: 120

    val pb = ProcessBuilder("bash", "-c", command).redirectErrorStream(true)
    val process = try {
        pb.start()
    } catch (e: Throwable) {
        return@withContext ToolResult(
            "bash: failed to spawn: ${e.message ?: e.javaClass.simpleName}",
            isError = true,
        )
    }

    // Close stdin so commands that try to read block immediately with EOF.
    try { process.outputStream.close() } catch (_: Throwable) { /* best effort */ }

    // Read merged stdout+stderr in a dedicated thread so the main coroutine
    // can wait on timeouts. Bounded at 100 KB / 2000 lines — anything beyond
    // is dropped and the result flagged as `truncated`.
    val sb = StringBuilder()
    var producedBytes = 0L
    var producedLines = 0
    var truncated = false
    val reader = BufferedReader(InputStreamReader(process.inputStream, StandardCharsets.UTF_8))
    val pumpThread = Thread({
        try {
            reader.use { r ->
                val buf = CharArray(4096)
                while (true) {
                    val n = r.read(buf)
                    if (n < 0) break
                    for (i in 0 until n) {
                        val c = buf[i]
                        producedBytes += if (c.code < 0x80) 1 else c.toString().toByteArray(StandardCharsets.UTF_8).size.toLong()
                        if (!truncated) {
                            sb.append(c)
                            if (c == '\n') {
                                producedLines++
                                if (producedLines >= BASH_MAX_LINES) truncated = true
                            }
                            if (sb.length >= BASH_MAX_BYTES) truncated = true
                        }
                    }
                }
            }
        } catch (_: Throwable) {
            // Stream closed on process kill — expected.
        }
    }, "bash-pump")
    pumpThread.isDaemon = true
    pumpThread.start()

    val finished = process.waitFor(timeoutS.toLong(), TimeUnit.SECONDS)
    if (!finished) {
        // Kill tree: destroy() first, brief grace period, then destroyForcibly().
        try {
            process.descendants().forEach { it.destroy() }
        } catch (_: Throwable) { /* ProcessHandle may be unavailable */ }
        process.destroy()
        if (!process.waitFor(500, TimeUnit.MILLISECONDS)) {
            try {
                process.descendants().forEach { it.destroyForcibly() }
            } catch (_: Throwable) { /* ignore */ }
            process.destroyForcibly()
            process.waitFor(500, TimeUnit.MILLISECONDS)
        }
        pumpThread.join(500)
        return@withContext ToolResult(
            content = sb.toString() + "\n[bash: timed out after ${timeoutS}s — killed]",
            isError = true,
            truncated = truncated,
            originalBytes = producedBytes,
        )
    }
    pumpThread.join(2000)
    val exit = process.exitValue()
    val suffix = if (truncated) "\n[truncated at ${BASH_MAX_BYTES / 1024}KB/${BASH_MAX_LINES} lines]" else ""
    ToolResult(
        content = sb.toString() + suffix,
        isError = exit != 0,
        truncated = truncated,
        originalBytes = producedBytes,
    )
}

// ---------- grep ----------

private suspend fun runGrep(args: JsonObject): ToolResult = withContext(Dispatchers.IO) {
    val pattern = args["pattern"]?.jsonPrimitive?.contentOrNull
        ?: return@withContext ToolResult("grep: missing required arg 'pattern'", isError = true)
    val path = args["path"]?.jsonPrimitive?.contentOrNull
    val glob = args["glob"]?.jsonPrimitive?.contentOrNull
    val caseInsensitive = args["case_insensitive"]?.jsonPrimitive?.booleanOrNull ?: false

    // Prefer `rg` for .gitignore awareness. Fall back to `grep -R` if `rg`
    // is missing or fails to spawn. Exit codes 0 (matches) and 1 (no
    // matches) both count as success for both tools.
    val rgCmd = buildList {
        add("rg")
        add("--color=never")
        add("--no-heading")
        add("-n")
        if (caseInsensitive) add("--ignore-case")
        if (glob != null) {
            add("--glob")
            add(glob)
        }
        add("--")
        add(pattern)
        if (path != null) add(path)
    }

    val rgResult = try {
        runSearchProcess(rgCmd)
    } catch (e: Throwable) {
        null
    }
    if (rgResult != null) return@withContext rgResult

    val grepCmd = buildList {
        add("grep")
        add("-rn")
        if (caseInsensitive) add("-i")
        add("--")
        add(pattern)
        add(path ?: ".")
    }
    try {
        runSearchProcess(grepCmd) ?: ToolResult("grep: fallback failed to spawn", isError = true)
    } catch (e: Throwable) {
        ToolResult("grep: ${e.message ?: e.javaClass.simpleName}", isError = true)
    }
}

/**
 * Run a search subprocess (`rg` or `grep`) with the 100 KB / 2000 line cap
 * applied. Returns null if the binary couldn't be spawned (caller falls
 * back); exits 0 and 1 are both "success" since 1 means "no matches".
 */
private fun runSearchProcess(cmd: List<String>): ToolResult? {
    val pb = ProcessBuilder(cmd).redirectErrorStream(true)
    val process = try {
        pb.start()
    } catch (_: java.io.IOException) {
        return null  // binary not on PATH
    }
    try { process.outputStream.close() } catch (_: Throwable) {}

    val sb = StringBuilder()
    var producedBytes = 0L
    var producedLines = 0
    var truncated = false
    val reader = BufferedReader(InputStreamReader(process.inputStream, StandardCharsets.UTF_8))
    reader.use { r ->
        val buf = CharArray(4096)
        while (true) {
            val n = r.read(buf)
            if (n < 0) break
            for (i in 0 until n) {
                val c = buf[i]
                producedBytes += if (c.code < 0x80) 1 else c.toString().toByteArray(StandardCharsets.UTF_8).size.toLong()
                if (!truncated) {
                    sb.append(c)
                    if (c == '\n') {
                        producedLines++
                        if (producedLines >= BASH_MAX_LINES) truncated = true
                    }
                    if (sb.length >= BASH_MAX_BYTES) truncated = true
                }
            }
        }
    }
    val exit = process.waitFor()
    val isError = exit != 0 && exit != 1
    val suffix = if (truncated) "\n[truncated at ${BASH_MAX_BYTES / 1024}KB/${BASH_MAX_LINES} lines]" else ""
    return ToolResult(
        content = sb.toString() + suffix,
        isError = isError,
        truncated = truncated,
        originalBytes = producedBytes,
    )
}
