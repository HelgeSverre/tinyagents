import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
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
val colorEnabled: Boolean by lazy { processEnv("NO_COLOR") == null && consoleIsTerminal }

/** stdin and stdout are both a terminal. JDK 22+ hands out a Console even when redirected; isTerminal() says whether it is one. */
val consoleIsTerminal: Boolean by lazy {
    val console = System.console() ?: return@lazy false
    runCatching { java.io.Console::class.java.getMethod("isTerminal").invoke(console) as Boolean }.getOrDefault(true)
}

/** Writes a turn to stdout in the SPEC §Transcript format. Shared by the REPL and `--prompt`. */
class Renderer(private val color: Boolean = colorEnabled) : TurnObserver {
    private var textAgent: String? = null      // agent whose text block is open
    private var outputAtLineStart = true

    private fun sgr(code: String, s: String) = if (color) "\u001b[${code}m$s\u001b[0m" else s
    fun dim(s: String) = sgr("2", s)

    override fun text(agent: String, chunk: String) {
        if (textAgent != agent) {
            endText()
            stdout.print(sgr("1", "[$agent] "))
            textAgent = agent
        }
        stdout.print(chunk)
        stdout.flush()
    }

    override fun toolCall(name: String, input: JsonObject) {
        endText()
        stdout.println(sgr("36", callLine(name, input)))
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
        endText()
        if (!outputAtLineStart) stdout.println()
        outputAtLineStart = true
        val line = resultSummary(name, result)
        if (result.isError && result.summary == null) stdout.println(sgr("31", "    → $line"))
        else stdout.println(dim("    → $line"))
    }

    override fun delegateEnd(outcome: String) {
        endText()
        if (!outputAtLineStart) stdout.println()
        outputAtLineStart = true
        stdout.println(sgr("36", "  ∘ delegate → $outcome"))
    }

    override fun error(message: String) {
        endText()
        stdout.println(sgr("31", "error: $message"))
    }

    fun cancelled() {
        endText()
        stdout.println("[cancelled]")
    }

    /** Close an open assistant line so whatever comes next starts on its own line. */
    fun endText() {
        if (textAgent != null) stdout.println()
        textAgent = null
    }

    /** `--resume` without `--prompt`: the log back into the scrollback, in transcript shape. */
    fun replay(entries: List<Entry>) {
        val names = HashMap<String, String>()
        val ranDelegates = entries.filterIsInstance<Entry.DelegateStart>().map { it.parentCallId }.toSet()
        var depth = 0   // inside a delegate span the user message is the brief, already on the delegate line
        for (e in entries) when (e) {
            is Entry.Message -> extractText(e.content).takeIf { it.isNotBlank() && !(e.role == "user" && depth > 0) }?.let {
                stdout.println(if (e.role == "user") "> $it" else sgr("1", "[${e.agent}] ") + it)
            }
            is Entry.ToolUse -> {
                names[e.callId] = e.name
                stdout.println(sgr("36", callLine(e.name, e.input as? JsonObject ?: JsonObject(emptyMap()))))
            }
            is Entry.ToolResult -> {
                val name = names[e.callId].orEmpty()
                val summary = when {
                    name == "delegate" && e.callId in ranDelegates -> null   // the delegate_end line says it
                    e.content == ToolResult.CANCELLED.content -> "cancelled"
                    name == "bash" -> e.content.lines().lastOrNull { it.isNotBlank() }.orEmpty()
                    e.isError -> "error: ${firstLine(e.content)}"
                    else -> "ok"
                }
                summary?.let { stdout.println(dim("    → $it")) }
            }
            is Entry.DelegateStart -> depth++
            is Entry.DelegateEnd -> {
                depth = (depth - 1).coerceAtLeast(0)
                val outcome = when {
                    e.summary == ToolResult.CANCELLED.content -> "cancelled"
                    e.summary.startsWith("${e.to} failed: ") -> "error: " + e.summary.removePrefix("${e.to} failed: ")
                    e.summary.startsWith("[${e.to} stopped: ") -> "error: " + e.summary.lineSequence().first().removeSurrounding("[", "]")
                    else -> "${e.summary.length} chars"
                }
                stdout.println(sgr("36", "  ∘ delegate → $outcome"))
            }
            is Entry.SessionStart -> Unit
        }
    }
}

/** Longer than `n` chars → first `n - 1` chars + `…`, so the total is `n`. */
private fun ellipsize(s: String, n: Int) = if (s.length > n) s.take(n - 1) + "…" else s

private fun firstLine(s: String) = ellipsize(s.lineSequence().firstOrNull { it.isNotBlank() } ?: "", 80)

private fun clip(s: String, n: Int): String = ellipsize(s.replace('\n', ' '), n)

/** `  ⊙ <tool>(<arg summary>)`, or `  ∘ delegate(<agent>, "<brief>")`. */
fun callLine(name: String, input: JsonObject): String {
    fun str(k: String) = input[k]?.jsonPrimitive?.contentOrNull
    fun int(k: String) = input[k]?.jsonPrimitive?.intOrNull
    if (name == "delegate") return "  ∘ delegate(${str("agent").orEmpty()}, \"${str("brief").orEmpty().replace('\n', ' ').take(60)}\")"
    val arg = when (name) {
        "bash" -> str("command").orEmpty()
        "read", "write" -> str("path").orEmpty()
        "grep" -> str("pattern").orEmpty() + (str("path")?.let { " in $it" } ?: "")
        "read_history" -> int("expand_index")?.let { "expand $it" } ?: "${int("offset") ?: 0}+${int("limit") ?: 20}"
        "task_create" -> str("title").orEmpty()
        "task_update" -> "${str("id").orEmpty()} ${str("status") ?: "text"}"
        "task_list", "task_get_active" -> ""
        else -> input.toString()
    }
    return "  ⊙ $name(${clip(arg, 80)})"
}

/** SPEC §Transcript format → result summary. */
fun resultSummary(name: String, r: ToolResult): String = when {
    r.summary != null && (!r.isError || name == "bash" || r === ToolResult.CANCELLED) -> r.summary
    r.isError -> "error: ${firstLine(r.content)}"
    else -> r.summary ?: "ok"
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

private val COMMANDS = listOf(
    "/help" to "list these commands",
    "/exit" to "exit (same as Ctrl-D)",
    "/quit" to "exit (same as Ctrl-D)",
)

/**
 * The interactive loop. The session file is created on the first submit,
 * after the key check (so a missing key writes nothing). SIGINT cancels the
 * in-flight turn's Job; at the idle prompt it exits like Ctrl-D.
 */
fun runRepl(settings: Settings, agentKind: AgentKind, resumeId: String?): Int {
    val config = settings[agentKind]
    var log: SessionLog? = resumeId?.let(SessionLog::resume)
    val cwd = log?.cwd ?: System.getProperty("user.dir")
    val renderer = Renderer()
    log?.let {
        // The status line is always the first line a session prints, replay or not.
        stdout.println(renderer.dim(statusLine(cwd, config, contextUsed(it.entries(), config.agent.id), settings.contextWindow)))
        renderer.replay(it.entries())
    }
    var providers: Providers? = null

    val inFlight = AtomicReference<Job?>(null)
    if (!installSigint { inFlight.get()?.cancel() ?: run { stdout.println(); exitProcess(0) } } && consoleIsTerminal) {
        System.err.println("warning: SIGINT is ignored by the parent process; Ctrl-C cannot cancel a turn")
    }

    val input = System.`in`.bufferedReader()
    try {
        while (true) {
            val used = log?.let { contextUsed(it.entries(), config.agent.id) } ?: 0
            stdout.println(renderer.dim(statusLine(cwd, config, used, settings.contextWindow)))
            stdout.print("> ")
            stdout.flush()
            val line = input.readLine()?.trim() ?: break
            if (line.isEmpty()) continue
            if (line.startsWith("/")) {
                when (line) {
                    "/exit", "/quit" -> return 0
                    "/help" -> COMMANDS.forEach { (c, doc) -> stdout.println("$c  $doc") }
                    else -> stdout.println("unknown command: $line  (try /help)")
                }
                continue
            }

            val ps = providers ?: try {
                settings.requireKeys()
                Providers().also { providers = it }
            } catch (e: ConfigError) {
                System.err.println("error: ${e.message}")
                return 2   // a missing key can't be fixed from inside the session
            }
            val session = log ?: SessionLog.start(cwd, config).also { log = it }
            val runtime = AgentRuntime(settings, ps, session, renderer)

            runBlocking {
                val turn = async(SupervisorJob()) { runtime.runAgent(agentKind, line) }
                inFlight.set(turn)
                try {
                    val result = turn.await()
                    renderer.endText()
                    // loop_cap already printed `error: stopped after 50 model round-trips`.
                    if (result.stopReason != "end_turn" && result.stopReason != "loop_cap") System.err.println("[stopped: ${result.stopReason}]")
                } catch (_: CancellationException) {
                    renderer.cancelled()
                } catch (e: Exception) {
                    renderer.error(errorMessage(e))
                } finally {
                    inFlight.set(null)
                }
            }
        }
        stdout.println()
        return 0
    } finally {
        providers?.close()
        log?.close()
    }
}

/**
 * Route SIGINT to `onInt`. False when HotSpot refuses because SIGINT was
 * ignored at startup (a `cmd &` job of a non-interactive shell).
 */
fun installSigint(onInt: () -> Unit): Boolean = try {
    Signal.handle(Signal("INT")) { onInt() }
    true
} catch (_: IllegalArgumentException) {
    false
}
