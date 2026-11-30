import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import sun.misc.Signal
import java.io.FileDescriptor
import java.io.FileOutputStream
import java.io.PrintStream
import java.util.Locale
import java.util.concurrent.atomic.AtomicReference
import kotlin.system.exitProcess

// SPEC §Terminal interaction: a plain line REPL. Read a line, stream the
// reply to stdout, print tool calls inline, let the terminal scroll. No raw
// mode, no cursor movement, no redrawn regions.

/** UTF-8 stdout regardless of the JVM's locale guess (pipes get `stdout.encoding=US-ASCII` otherwise). */
val stdout = PrintStream(FileOutputStream(FileDescriptor.out), true, Charsets.UTF_8)

/** Color only when stdout is a terminal and NO_COLOR is unset or empty. */
val colorEnabled: Boolean by lazy {
    if (processEnv("NO_COLOR") != null) return@lazy false
    val console = System.console() ?: return@lazy false
    // JDK 22+ hands out a Console even when redirected; isTerminal() says whether it is one.
    runCatching { java.io.Console::class.java.getMethod("isTerminal").invoke(console) as Boolean }.getOrDefault(true)
}

/** Writes a turn to stdout. Shared by the REPL and `--prompt`. */
class Renderer(private val agent: String, private val color: Boolean = colorEnabled) : TurnObserver {
    private var inText = false
    private var outputAtLineStart = true

    private fun sgr(code: String, s: String) = if (color) "\u001b[${code}m$s\u001b[0m" else s
    fun dim(s: String) = sgr("2", s)

    override fun text(chunk: String) {
        if (!inText) stdout.print(sgr("1", "[$agent] "))
        inText = true
        stdout.print(chunk)
        stdout.flush()
    }

    override fun toolCall(name: String, input: JsonObject) {
        endText()
        stdout.println(sgr("36", "  ⊙ $name(${summarize(name, input)})"))
        outputAtLineStart = true
    }

    override fun toolOutput(chunk: String) {
        val sb = StringBuilder()
        for (c in chunk) {
            if (outputAtLineStart) sb.append("    ")
            sb.append(c)
            outputAtLineStart = c == '\n'
        }
        stdout.print(dim(sb.toString()))
        stdout.flush()
    }

    override fun toolDone(name: String, result: ToolResult) {
        if (!outputAtLineStart) stdout.println()
        val lines = result.content.lines().filter { it.isNotBlank() }
        val head = (if (name == "bash") lines.lastOrNull() else lines.firstOrNull()).orEmpty().take(120)
        stdout.println(if (result.isError) sgr("31", "  ✗ $head") else dim("  → $head"))
        outputAtLineStart = true
    }

    /** Close an open assistant line so whatever comes next starts on its own line. */
    fun endText() {
        if (inText) stdout.println()
        inText = false
    }

    fun replay(entries: List<Entry>) {
        for (e in entries) when (e) {
            is Entry.Message -> if (e.role == "user") {
                extractText(e.content).takeIf { it.isNotBlank() }?.let { stdout.println("> $it") }
            } else {
                extractText(e.content).takeIf { it.isNotBlank() }?.let { stdout.println(sgr("1", "[${e.agent}] ") + it) }
            }
            is Entry.ToolUse -> stdout.println(sgr("36", "  ⊙ ${e.name}(${summarize(e.name, e.input as? JsonObject)})"))
            else -> Unit
        }
    }
}

private fun summarize(name: String, input: JsonObject?): String {
    if (input == null) return ""
    val key = when (name) {
        "bash" -> "command"
        "read", "write" -> "path"
        "grep" -> "pattern"
        else -> null
    }
    val s = key?.let { input[it]?.jsonPrimitive?.contentOrNull } ?: input.toString()
    val line = s.lineSequence().first()
    return if (line.length > 80 || line != s) line.take(77) + "…" else line
}

/** `~/code/foo · coder · <model> · 12.3k/1M` */
fun statusLine(cwd: String, config: AgentConfig, used: Int, window: Int): String {
    fun human(n: Int) = when {
        n >= 1_000_000 -> String.format(Locale.ROOT, "%.1fM", n / 1_000_000.0).replace(".0M", "M")
        n >= 1_000 -> String.format(Locale.ROOT, "%.1fk", n / 1_000.0).replace(".0k", "k")
        else -> n.toString()
    }
    val dir = if (cwd == homeDir || cwd.startsWith("$homeDir/")) "~" + cwd.removePrefix(homeDir) else cwd
    return "$dir · ${config.agent.id} · ${config.model} · ${human(used)}/${human(window)}"
}

/**
 * The interactive loop. The session file is created on the first submit,
 * after the key check (so a missing key writes nothing). SIGINT cancels the
 * in-flight turn's Job; at the idle prompt it exits like Ctrl-D.
 */
fun runRepl(settings: Settings, agentKind: AgentKind, resumeId: String?): Int {
    val config = settings[agentKind]
    var log: SessionLog? = resumeId?.let(SessionLog::resume)
    val cwd = log?.cwd ?: System.getProperty("user.dir")
    val renderer = Renderer(config.agent.id)
    log?.let { renderer.replay(it.entries()) }
    var used = log?.let { contextUsed(it.entries(), config.agent.id) } ?: 0
    var provider: Provider? = null

    val inFlight = AtomicReference<Job?>(null)
    try {
        Signal.handle(Signal("INT")) {
            inFlight.get()?.cancel() ?: run {
                stdout.println()
                exitProcess(0)
            }
        }
    } catch (_: IllegalArgumentException) {
        // HotSpot refuses signals that were ignored at startup (e.g. a `cmd &` job of a non-interactive shell).
        System.err.println("warning: SIGINT is ignored by the parent process; Ctrl-C cannot cancel a turn")
    }

    val input = System.`in`.bufferedReader()
    try {
        while (true) {
            stdout.println(renderer.dim(statusLine(cwd, config, used, settings.contextWindow)))
            stdout.print("> ")
            stdout.flush()
            val line = input.readLine()?.trim() ?: break
            if (line.isEmpty()) continue
            if (line == "/exit") return 0

            val p = provider ?: try {
                settings.requireKeys()
                Provider.open(config.provider).also { provider = it }
            } catch (e: ConfigError) {
                System.err.println("error: ${e.message}")
                return 2   // a missing key can't be fixed from inside the session
            }
            val session = log ?: SessionLog.start(cwd, config).also { log = it }

            runBlocking {
                val turn = async { runTurn(p, config, line, session, renderer) }
                inFlight.set(turn)
                try {
                    val result = turn.await()
                    renderer.endText()
                    used = result.lastUsage.inTok + result.lastUsage.outTok
                    if (result.stopReason != "end_turn") System.err.println("[stopped: ${result.stopReason}]")
                } catch (_: CancellationException) {
                    renderer.endText()
                    stdout.println("[cancelled]")
                } catch (e: ProviderHttpError) {
                    renderer.endText()
                    System.err.println("error: ${e.message}")
                } catch (e: Exception) {
                    renderer.endText()
                    System.err.println("error: ${e.message ?: e.javaClass.simpleName}")
                } finally {
                    inFlight.set(null)
                }
            }
        }
        stdout.println()
        return 0
    } finally {
        provider?.close()
        log?.close()
    }
}
