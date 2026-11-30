import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.system.exitProcess

// Entrypoints. Exit codes (SPEC §Configuration): 0 success; 1 runtime
// failure; 2 usage or configuration error. Every `ConfigError` maps to 2.

private const val USAGE = """usage: tinyagent-kotlin [--agent explorer|planner|coder] [--resume <id|last>]
       tinyagent-kotlin --prompt "<text>" [--agent <kind>] [--resume <id|last>]
       tinyagent-kotlin --debug-prompt "<text>"
       tinyagent-kotlin --tool-test <name> '<json-args>'"""

/** What the command line asked for. */
sealed interface Mode {
    data object Help : Mode
    data object Repl : Mode
    data class Prompt(val text: String) : Mode
    data class DebugPrompt(val text: String) : Mode
    data class ToolTest(val name: String, val argsJson: String) : Mode
}

/** `agent` is null when `--agent` was not given: coder for a new session, the session's own agent on resume. */
data class Cli(val mode: Mode, val agent: AgentKind?, val resume: String?) {
    companion object {
        fun parse(args: Array<String>): Cli {
            var mode: Mode = Mode.Repl
            var agent: AgentKind? = null
            var resume: String? = null
            val it = args.iterator()
            fun value(flag: String) = if (it.hasNext()) it.next() else throw ConfigError("$flag requires a value")
            while (it.hasNext()) {
                when (val arg = it.next()) {
                    "-h", "--help" -> mode = Mode.Help
                    "--agent" -> agent = value(arg).let { v ->
                        AgentKind.parse(v) ?: throw ConfigError("unknown agent '$v' (expected explorer | planner | coder)")
                    }
                    "--resume" -> resume = value(arg)
                    "--prompt" -> mode = Mode.Prompt(value(arg))
                    "--debug-prompt" -> mode = Mode.DebugPrompt(value(arg))
                    "--tool-test" -> mode = Mode.ToolTest(value(arg), value(arg))
                    else -> throw ConfigError("unknown argument '$arg'\n$USAGE")
                }
            }
            return Cli(mode, agent, resume)
        }
    }
}

fun main(args: Array<String>) {
    // CIO's body-decoder coroutines also fail when the idle timeout closes the
    // socket; the turn reports that once as `error: no data from …`, so keep
    // their stack traces off stderr. Anything else still prints.
    val fallback = Thread.getDefaultUncaughtExceptionHandler()
    Thread.setDefaultUncaughtExceptionHandler { t, e ->
        if (isIdleTimeout(e)) return@setDefaultUncaughtExceptionHandler
        fallback?.uncaughtException(t, e) ?: run { System.err.print("Exception in thread \"${t.name}\" "); e.printStackTrace() }
    }
    val code = try {
        val cli = Cli.parse(args)
        when (val mode = cli.mode) {
            Mode.Help -> 0.also { println(USAGE) }
            is Mode.ToolTest -> runToolTest(mode)
            is Mode.DebugPrompt -> runDebugPrompt(Settings.load(), mode.text)
            is Mode.Prompt -> {
                val settings = Settings.load()
                val (agent, resumeId) = resolveAgent(cli)
                runPrompt(settings, agent, resumeId, mode.text)
            }
            Mode.Repl -> {
                val settings = Settings.load()
                val (agent, resumeId) = resolveAgent(cli)
                runRepl(settings, agent, resumeId)
            }
        }
    } catch (e: ConfigError) {
        System.err.println("error: ${e.message}")
        2
    }
    exitProcess(code)
}

/**
 * SPEC §Agents: `--resume` continues with the session's original agent;
 * an explicit `--agent` naming a different one is a usage error.
 */
private fun resolveAgent(cli: Cli): Pair<AgentKind, String?> {
    val resumeId = cli.resume?.let(SessionLog::resolveId) ?: return (cli.agent ?: AgentKind.CODER) to null
    val recorded = SessionLog.startOf(resumeId).agent
    val sessionAgent = AgentKind.parse(recorded) ?: throw ConfigError("session $resumeId has unknown agent '$recorded'")
    if (cli.agent != null && cli.agent != sessionAgent) {
        throw ConfigError("session $resumeId runs the ${sessionAgent.id} agent; --agent ${cli.agent.id} cannot resume it")
    }
    return sessionAgent to resumeId
}

/**
 * SPEC §--prompt: one headless turn. Key check → session file → turn. Reply
 * and tool lines on stdout, `session: <path>` and diagnostics on stderr.
 * SIGINT cancels the turn (killing a running tool's process tree) and exits 1.
 */
private fun runPrompt(settings: Settings, agent: AgentKind, resumeId: String?, text: String): Int {
    val config = settings[agent]
    settings.requireKeys()   // before anything is written
    val log = resumeId?.let(SessionLog::resume) ?: SessionLog.start(System.getProperty("user.dir"), config)
    System.err.println("session: ${log.path}")
    val renderer = Renderer()
    return Providers().use { providers ->
        log.use {
            runBlocking {
                val turn = async(SupervisorJob()) { AgentRuntime(settings, providers, log, renderer).runAgent(agent, text) }
                installSigint { turn.cancel() }
                try {
                    val r = turn.await()
                    renderer.endText()
                    System.err.println("[usage] in=${r.lastUsage.inTok} out=${r.lastUsage.outTok} round_trips=${r.roundTrips} tool_calls=${r.toolCalls}")
                    when (r.stopReason) {
                        "end_turn" -> 0
                        "loop_cap" -> 1   // `error: stopped after 50 model round-trips` is already on stdout
                        else -> 1.also { System.err.println("error: turn ended with stop_reason=${r.stopReason}") }
                    }
                } catch (_: CancellationException) {
                    renderer.cancelled()
                    1
                } catch (_: DelegateFailed) {
                    renderer.endText()
                    1
                } catch (e: Exception) {
                    renderer.error(errorMessage(e))
                    1
                }
            }
        }
    }
}

/**
 * SPEC §--debug-prompt: one non-streaming request to the coder's provider
 * with the coder's system prompt and tools; raw response JSON to stderr.
 * Writes no session file.
 */
private fun runDebugPrompt(settings: Settings, text: String): Int {
    val coder = settings[AgentKind.CODER]
    return Provider.open(coder.provider).use { provider ->
        try {
            val system = renderSystemPrompt(coder, System.getProperty("user.dir"))
            val messages = listOf(buildJsonObject {
                put("role", "user")
                put("content", buildJsonArray { add(textBlock(text)) })
            })
            System.err.println(runBlocking { provider.complete(messages, Tool.forAgent(coder.agent), system, coder.model) })
            0
        } catch (e: ProviderHttpError) {
            System.err.println("error: HTTP ${e.status}")
            System.err.println(e.body)
            1
        } catch (e: Exception) {
            System.err.println("error: ${e.message ?: e.javaClass.simpleName}")
            1
        }
    }
}

private val prettyJson = Json { prettyPrint = true }

/** Debug aid: run one tool directly and print its `ToolResult` as JSON. No session, no provider. */
private fun runToolTest(mode: Mode.ToolTest): Int {
    val args = runCatching { Json.parseToJsonElement(mode.argsJson) as JsonObject }.getOrElse {
        throw ConfigError("--tool-test args must be a JSON object")
    }
    val ctx = ToolContext(AgentKind.CODER, java.nio.file.Path.of(System.getProperty("user.dir")))
    val result = runBlocking { runTool(mode.name, args, ctx) }
    stdout.println(prettyJson.encodeToString(JsonObject.serializer(), result.toJson()))
    return 0
}
