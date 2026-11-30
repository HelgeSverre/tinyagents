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
import java.util.concurrent.atomic.AtomicReference
import kotlin.system.exitProcess

// SPEC §Terminal interaction: the transcript streams into the terminal's own
// scrollback. On a terminal the prompt is read by `LineEditor` (raw mode only
// while editing); otherwise by plain `readLine`. No alternate screen, no
// scroll regions, no footer.

/** UTF-8 stdout regardless of the JVM's locale guess (pipes get `stdout.encoding=US-ASCII` otherwise). */
val stdout = PrintStream(FileOutputStream(FileDescriptor.out), true, Charsets.UTF_8)

/** Color only when stdout is a terminal and NO_COLOR is unset or empty. */
val colorEnabled: Boolean by lazy { processEnv("NO_COLOR") == null && Terminal.stdoutIsTty }

/** SPEC §Colors: one SGR span per styled item, closed before the line ends. */
class Style(private val color: Boolean = colorEnabled) {
    fun sgr(code: String, s: String) = if (color) "\u001b[${code}m$s\u001b[0m" else s
    fun status(s: String) = sgr("90", s)
    fun agent(agent: String) = sgr(
        when (agent) {
            "planner" -> "1;33"
            "explorer" -> "1;35"
            else -> "1;36"
        },
        "[$agent]",
    )
    fun toolCall(line: String) = styledFrom(line, "⊙", "33")
    fun delegate(line: String) = styledFrom(line, "∘", "35")
    fun result(summary: String) = "    " + sgr(if (summary.startsWith("error:")) "31" else "90", "→ $summary")

    /** Indentation stays default; the span starts at `marker`. */
    private fun styledFrom(line: String, marker: String, code: String): String {
        val i = line.indexOf(marker).coerceAtLeast(0)
        return line.substring(0, i) + sgr(code, line.substring(i))
    }
}

/** Writes a turn to stdout in the SPEC §Transcript format. Shared by the REPL and `--prompt`. */
class Renderer(val style: Style = Style()) : TurnObserver {
    private var textAgent: String? = null      // agent whose text block is open
    private var atLineStart = true

    private fun out(s: String) {
        if (s.isEmpty()) return
        stdout.print(s)
        stdout.flush()
        atLineStart = s.endsWith('\n')
    }

    private fun line(s: String) {
        freshLine()
        out(s + "\n")
    }

    override fun text(agent: String, chunk: String) {
        if (textAgent != agent) {
            endText()
            out(style.agent(agent) + " ")
            textAgent = agent
        }
        out(chunk)
    }

    override fun toolCall(name: String, input: JsonObject) {
        endText()
        val l = callLine(name, input)
        line(if (name == "delegate") style.delegate(l) else style.toolCall(l))
    }

    override fun toolDone(name: String, result: ToolResult) {
        endText()
        line(style.result(resultSummary(name, result)))
    }

    override fun delegateEnd(outcome: String) {
        endText()
        line(style.delegate("  ∘ delegate → $outcome"))
    }

    override fun error(message: String) {
        endText()
        line(style.sgr("31", "error: $message"))
    }

    fun cancelled() {
        endText()
        line(style.sgr("33", "[cancelled]"))
    }

    fun status(s: String) = line(style.status(s))

    /** Close an open assistant block so whatever comes next starts on its own line. */
    fun endText() {
        textAgent = null
        freshLine()
    }

    private fun freshLine() {
        if (!atLineStart) out("\n")
    }

    /** `--resume` without `--prompt`: the log back into the scrollback, in transcript shape. */
    fun replay(entries: List<Entry>) {
        val names = HashMap<String, String>()
        val ranDelegates = entries.filterIsInstance<Entry.DelegateStart>().map { it.parentCallId }.toSet()
        var depth = 0   // inside a delegate span the user message is the brief, already on the delegate line
        for (e in entries) when (e) {
            is Entry.Message -> extractText(e.content).takeIf { it.isNotBlank() && !(e.role == "user" && depth > 0) }?.let {
                line(if (e.role == "user") style.sgr("1", "> ") + it else style.agent(e.agent) + " " + it)
            }
            is Entry.ToolUse -> {
                names[e.callId] = e.name
                toolCall(e.name, e.input as? JsonObject ?: JsonObject(emptyMap()))
            }
            is Entry.ToolResult -> {
                val name = names[e.callId].orEmpty()
                val summary = when {
                    name == "delegate" && e.callId in ranDelegates -> null   // the delegate_end line says it
                    e.content == ToolResult.CANCELLED.content -> "cancelled"
                    name == "bash" -> bashSummary(e.content)
                    name == "read" && !e.isError -> "${lineCount(e.content)} lines"
                    e.isError -> "error: ${firstLine(e.content)}"
                    else -> "ok"
                }
                summary?.let { line(style.result(it)) }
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
                delegateEnd(outcome)
            }
            is Entry.SessionStart -> Unit
        }
    }
}

/** Rebuild `exit=<n> · <k> lines` from a logged bash result (output, then an `exit=` / `killed after` trailer line). */
private fun bashSummary(content: String): String {
    val trailer = content.substringAfterLast('\n')
    val output = if (content.contains('\n')) content.substringBeforeLast('\n') + "\n" else ""
    return if (trailer.startsWith("exit=")) "$trailer · ${lineCount(output)} lines" else trailer
}

/** SPEC §Transcript format: number of `\n`, plus 1 for a non-empty unterminated last line. */
fun lineCount(s: String): Int = s.count { it == '\n' } + if (s.isNotEmpty() && !s.endsWith('\n')) 1 else 0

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
    val dir = if (cwd == homeDir || cwd.startsWith("$homeDir/")) "~" + cwd.removePrefix(homeDir) else cwd
    return "$dir · ${config.agent.id} · ${config.model} · ${compactCount(used)}/${compactCount(window)}"
}

/** `0`, `999`, `1k`, `1.2k`, `12.3k`, `1M`, `1.5M`: one decimal, half up, trailing `.0` dropped. Integer math, no float rounding. */
fun compactCount(n: Int): String {
    fun scaled(unit: Long, suffix: String): String {
        val tenths = (n * 10L + unit / 2) / unit
        return (if (tenths % 10 == 0L) "${tenths / 10}" else "${tenths / 10}.${tenths % 10}") + suffix
    }
    return when {
        n < 1_000 -> n.toString()
        n < 1_000_000 -> scaled(1_000, "k")
        else -> scaled(1_000_000, "M")
    }
}

/** How the REPL gets its next line: the line editor on a terminal, plain `readLine` otherwise. */
private fun interface LineSource {
    /** The submitted line, or null at Ctrl-D / EOF. */
    fun next(): String?
}

/**
 * The interactive loop. The session file is created on the first submit,
 * after the key check (so a missing key writes nothing). SIGINT cancels the
 * in-flight turn's Job; without a terminal, SIGINT at the idle read exits 0.
 */
fun runRepl(settings: Settings, agentKind: AgentKind, resumeId: String?): Int {
    val config = settings[agentKind]
    var log: SessionLog? = resumeId?.let(SessionLog::resume)
    val cwd = log?.cwd ?: System.getProperty("user.dir")
    val renderer = Renderer()
    fun currentStatus() = statusLine(cwd, config, log?.let { contextUsed(it.entries(), config.agent.id) } ?: 0, settings.contextWindow)

    // The status line is always the first line a session prints, replay or not.
    renderer.status(currentStatus())
    log?.let { renderer.replay(it.entries()) }
    var providers: Providers? = null

    val interactive = Terminal.stdinIsTty && Terminal.stdoutIsTty
    val source: LineSource = if (interactive) {
        val editor = LineEditor(colorEnabled, statusLine = { renderer.style.status(currentStatus()) })
        LineSource(editor::readLine)
    } else {
        val input = System.`in`.bufferedReader()
        LineSource {
            stdout.print("> ")
            stdout.flush()
            input.readLine()
        }
    }

    val inFlight = AtomicReference<Job?>(null)
    if (!installSigint { inFlight.get()?.cancel() ?: run { Terminal.restore(); stdout.println(); exitProcess(0) } } && interactive) {
        System.err.println("warning: SIGINT is ignored by the parent process; Ctrl-C cannot cancel a turn")
    }

    try {
        while (true) {
            val line = source.next()?.trim() ?: break
            if (line.isEmpty()) continue
            if (line.startsWith("/")) {
                when (line) {
                    "/exit", "/quit" -> return 0
                    "/help" -> listOf("/help", "/exit", "/quit").forEach(stdout::println)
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
            Terminal.enterTurn()   // cooked, ECHOCTL off: Ctrl-C cancels without echoing ^C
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
                } catch (_: DelegateFailed) {
                    renderer.endText()   // the `∘ delegate → error: …` line already said it
                } catch (e: Exception) {
                    renderer.error(errorMessage(e))
                } finally {
                    inFlight.set(null)
                }
            }
            renderer.status(currentStatus())
        }
        if (!interactive) stdout.println()
        return 0
    } finally {
        Terminal.restore()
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
