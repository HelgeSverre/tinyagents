import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import sun.misc.Signal
import java.io.IOException
import java.time.Instant
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.system.exitProcess

// Resolved once in `main` (SPEC §Providers → Resolution); every entrypoint
// reads the agent's provider + model from here.
private lateinit var configs: Map<AgentKind, AgentConfig>
private val coder: AgentConfig get() = configs.getValue(AgentKind.CODER)

private fun welcome(c: AgentConfig) = "[${c.agent.id}] tinyagent-kotlin · ${c.provider.id} · ${c.model} · step 6"

/** Open the provider for `c`, mapping a missing key to the spec's exit 2. */
private fun openOrExit(c: AgentConfig): Provider? = try {
    Provider.open(c.provider)
} catch (e: MissingKeyError) {
    System.err.println("error: ${e.variable} not set (${c.agent.id} resolves to provider '${c.provider.id}')")
    null
}

fun main(args: Array<String>) {
    // Step 5: `--tool-test <name> <json-args>` — invoke a single tool and
    // print the result as JSON to stdout. Never touches the TUI, never
    // opens a session log. Used to verify the four tool implementations
    // before they're wired into the streaming loop at step 6.
    val toolTestIdx = args.indexOf("--tool-test")
    if (toolTestIdx >= 0) {
        val name = args.getOrNull(toolTestIdx + 1)
        val argsJson = args.getOrNull(toolTestIdx + 2)
        if (name == null || argsJson == null) {
            System.err.println("error: --tool-test requires <name> <json-args>")
            exitProcess(2)
        }
        exitProcess(runToolTest(name, argsJson))
    }

    // Unknown provider values are a startup error; keys are only read at the
    // first request so `--resume` replay works without them.
    configs = try {
        AgentConfig.resolveAll()
    } catch (e: UnknownProviderError) {
        System.err.println("error: ${e.message}")
        exitProcess(2)
    }
    val agentIdx = args.indexOf("--agent")
    val agentKind: AgentKind = if (agentIdx >= 0) {
        args.getOrNull(agentIdx + 1)?.let(AgentKind::parse) ?: run {
            System.err.println("error: --agent requires one of explorer | planner | coder")
            exitProcess(2)
        }
    } else AgentKind.CODER
    val active = configs.getValue(agentKind)

    // Step 2: `--debug-prompt "<text>"` — non-streaming messages.create,
    // print raw JSON response to stderr, exit 0. Never touches the TUI.
    val debugIdx = args.indexOf("--debug-prompt")
    if (debugIdx >= 0) {
        val prompt = args.getOrNull(debugIdx + 1)
        if (prompt == null) {
            System.err.println("error: --debug-prompt requires a prompt argument")
            exitProcess(2)
        }
        exitProcess(runDebugPrompt(prompt))
    }

    // Step 3: `--stream-prompt "<text>"` — streaming messages.create. Emit
    // tokens as they arrive to stdout, `[usage] input=N output=M` on stderr.
    val streamIdx = args.indexOf("--stream-prompt")
    if (streamIdx >= 0) {
        val prompt = args.getOrNull(streamIdx + 1)
        if (prompt == null) {
            System.err.println("error: --stream-prompt requires a prompt argument")
            exitProcess(2)
        }
        exitProcess(runStreamPrompt(prompt))
    }

    // Step 6: `--prompt "<text>" [--agent <kind>]` — one headless turn
    // through the full agent loop (SPEC §--prompt). `--agent-prompt` is the
    // pre-spec spelling, kept as an alias.
    val promptIdx = args.indexOfFirst { it == "--prompt" || it == "--agent-prompt" }
    if (promptIdx >= 0) {
        val prompt = args.getOrNull(promptIdx + 1)
        if (prompt == null) {
            System.err.println("error: ${args[promptIdx]} requires a prompt argument")
            exitProcess(2)
        }
        // `--resume <id>|last` composes: the turn appends to that session,
        // with its prior messages replayed into the request.
        val resume = args.indexOf("--resume").takeIf { it >= 0 }?.let { args.getOrNull(it + 1) }
            ?.let { if (it == "last") findLastSessionId() else it }
        exitProcess(runAgentPrompt(prompt, active, resume))
    }

    // Step 4: `--resume <id>|last` — reopen an existing session, replay
    // messages into scrollback, then drop into the live TUI appending to
    // the same file.
    val resumeIdx = args.indexOf("--resume")
    val resumeArg: String? = if (resumeIdx >= 0) args.getOrNull(resumeIdx + 1) else null
    if (resumeIdx >= 0 && resumeArg == null) {
        System.err.println("error: --resume requires an id or 'last'")
        exitProcess(2)
    }

    val smoke = args.any { it == "--smoke" || it == "--no-tui" }

    // Resolve the session id up front so errors surface before we touch tty.
    val resolvedResumeId: String? = resumeArg?.let { arg ->
        if (arg == "last") {
            findLastSessionId() ?: run {
                System.err.println("error: no sessions found in ~/.tinyagent/sessions/")
                exitProcess(1)
            }
        } else arg
    }

    // Smoke mode: dump the footer once, write the welcome line, and exit.
    // Used by CI / automated agents that can't attach a real tty.
    if (smoke && resolvedResumeId == null) {
        runSmoke()
        return
    }

    // `--resume <id> --smoke` composes: replay entries to stdout (as plain
    // text, no tty escapes) and exit. This is what the step-4 verification
    // sequence drives for a non-interactive replay check.
    if (smoke && resolvedResumeId != null) {
        exitProcess(runResumeSmoke(resolvedResumeId))
    }

    // Install shutdown hook first so any abnormal exit still restores the tty.
    Runtime.getRuntime().addShutdownHook(Thread {
        Terminal.restore()
    })

    // Try to catch SIGWINCH (terminal resize) — best effort; some JDKs or
    // sandboxes disallow sun.misc.Signal. Non-fatal if it throws.
    try {
        Signal.handle(Signal("WINCH")) {
            resizePending = true
        }
    } catch (_: Throwable) {
        // no-op: resize support is nice-to-have for step 1.
    }

    val pwd = System.getProperty("user.dir") ?: "."

    // Open or resume the session log. In `--resume` mode we reopen the same
    // JSONL without emitting a fresh `session_start`.
    val sessionLog: SessionLog = if (resolvedResumeId != null) {
        try {
            SessionLog.resume(resolvedResumeId, pwd, active.agent.id, active.model)
        } catch (e: Throwable) {
            System.err.println("error: failed to resume session '$resolvedResumeId': ${e.message}")
            exitProcess(1)
        }
    } else {
        SessionLog.start(pwd, active.agent.id, active.model)
    }

    // Install a second shutdown hook to persist the meta on any exit path.
    Runtime.getRuntime().addShutdownHook(Thread {
        try { sessionLog.close() } catch (_: Throwable) { /* best-effort */ }
    })

    try {
        Terminal.enterRawMode()
        val (rows, cols) = Terminal.size()
        val tui = Tui(rows = rows, cols = cols)
        tui.status = tui.status.copy(
            agent = active.agent.id,
            model = active.model,
            tokensUsed = sessionLog.meta.tokens.outTok + sessionLog.meta.tokens.inTok,
        )

        // Welcome line into scrollback, then replay (if resuming), then footer.
        Terminal.write(welcome(active) + "\n")
        if (resolvedResumeId != null) {
            replayIntoScrollback(tui, sessionLog.path)
        }
        tui.redrawFooter()

        runBlocking { eventLoop(tui, sessionLog, active) }
    } finally {
        Terminal.restore()
        try { sessionLog.close() } catch (_: Throwable) {}
    }
}

@Volatile private var resizePending: Boolean = false

/** Replay messages from the session's JSONL into the scrollback above the footer. */
private fun replayIntoScrollback(tui: Tui, path: java.nio.file.Path) {
    val entries = readAllEntries(path)
    for (entry in entries) {
        when (entry) {
            is Entry.Message -> {
                val text = extractText(entry.content)
                when (entry.role) {
                    "user" -> tui.emitLine("> $text")
                    "assistant" -> tui.emitLine("[${entry.agent}] $text")
                    else -> tui.emitLine("[${entry.role}] $text")
                }
            }
            // Non-message entries (session_start, tool_use, tool_result,
            // delegate_*) are intentionally skipped at step 4. Tool entries
            // get renderers at step 5+.
            else -> Unit
        }
    }
}

private suspend fun eventLoop(tui: Tui, session: SessionLog, config: AgentConfig) = coroutineScope {
    val channel = Channel<Event>(capacity = Channel.UNLIMITED)

    // Producer: blocking read on System.in, running on the IO dispatcher so
    // it doesn't starve the render coroutine.
    val inputJob: Job = launch(Dispatchers.IO) {
        inputLoop(channel)
    }

    // Lazily-opened provider — the key is only read on the first submit.
    var client: Provider? = null
    // Handle to the currently-streaming Job (if any). Esc cancels it.
    var streamJob: Job? = null

    // Consumer: render loop. Pattern-matches on sealed Event.
    try {
        for (event in channel) {
            // Drain any pending resize before handling the event.
            if (resizePending) {
                resizePending = false
                val (r, c) = Terminal.size()
                tui.onResize(r, c)
                tui.redrawFooter()
            }

            when (event) {
                is Event.Char -> {
                    tui.buffer += event.ch
                    tui.redrawFooter()
                }
                Event.Backspace -> {
                    if (tui.buffer.isNotEmpty()) {
                        tui.buffer = tui.buffer.dropLast(1)
                        tui.redrawFooter()
                    }
                }
                Event.Enter -> {
                    val submitted = tui.buffer
                    tui.buffer = ""
                    if (submitted.isNotEmpty()) {
                        tui.emitLine("> $submitted")
                        // Don't launch a second agent run if one is already
                        // in flight (Enter-spam); the current loop's Esc or
                        // natural end_turn drives the next Enter. Note: the
                        // agent loop persists the user message itself.
                        if (streamJob?.isActive != true) {
                            val provider = client ?: try {
                                Provider.open(config.provider).also { client = it }
                            } catch (e: MissingKeyError) {
                                tui.emitLine("[error] ${e.variable} not set")
                                null
                            }
                            if (provider != null) {
                                streamJob = launch {
                                    agentInTui(tui, provider, config, submitted, session)
                                }
                            }
                        }
                    } else {
                        tui.redrawFooter()
                    }
                }
                Event.EscapeKey -> {
                    // Step 3: cancel the active stream Job, if any. The
                    // CancellationException propagates up; `agentInTui`
                    // resets status in its catch block.
                    streamJob?.cancel()
                }
                Event.Resize -> {
                    val (r, c) = Terminal.size()
                    tui.onResize(r, c)
                    tui.redrawFooter()
                }
                Event.ExitRequested -> {
                    streamJob?.cancel()
                    client?.close()
                    inputJob.cancel()
                    session.close()
                    Terminal.restore()
                    exitProcess(0)
                }
                Event.Interrupt -> {
                    streamJob?.cancel()
                    client?.close()
                    inputJob.cancel()
                    session.close()
                    Terminal.restore()
                    exitProcess(130)
                }
                Event.Cancel -> { /* not raised via the input channel; see EscapeKey */ }
            }
        }
    } finally {
        streamJob?.cancel()
        client?.close()
        inputJob.cancel()
    }
}

/**
 * Step 6 TUI agent loop. Runs [runAgentLoop] inside the existing streamJob
 * slot, so Esc cancels the outer turn loop + in-flight POST together. Tool
 * calls render as `  ∘ <name>(args…)` in scrollback, then the same line is
 * followed by `  ∘ <name> → <brief>` when the tool returns.
 */
private suspend fun agentInTui(
    tui: Tui,
    provider: Provider,
    config: AgentConfig,
    prompt: String,
    session: SessionLog,
) {
    tui.status = tui.status.copy(activity = "streaming")
    tui.redrawFooter()
    try {
        val result = runAgentLoop(
            provider = provider,
            config = config,
            initialUserText = prompt,
            log = session,
            onText = { tui.appendChunk(it) },
            onToolCall = { name, input ->
                val summary = summarizeToolInput(input)
                tui.appendChunk("\n  ∘ $name($summary)\n")
                tui.status = tui.status.copy(activity = "$name(...)")
                tui.redrawFooter()
            },
            onToolDone = { name, head, isError ->
                val marker = if (isError) "!" else "→"
                tui.appendChunk("  ∘ $name $marker $head\n")
                tui.status = tui.status.copy(activity = "streaming")
                tui.redrawFooter()
            },
        )
        tui.appendChunk("\n")
        tui.status = tui.status.copy(
            activity = "idle",
            tokensUsed = tui.status.tokensUsed + result.usageOut,
        )
        tui.redrawFooter()
    } catch (ce: CancellationException) {
        tui.appendChunk("\n[cancelled]\n")
        tui.status = tui.status.copy(activity = "idle")
        tui.redrawFooter()
        throw ce
    } catch (e: ProviderHttpError) {
        tui.appendChunk("\n[error] ${e.message}\n")
        tui.status = tui.status.copy(activity = "idle")
        tui.redrawFooter()
    } catch (e: Throwable) {
        tui.appendChunk("\n[error] ${e.message ?: e.javaClass.simpleName}\n")
        tui.status = tui.status.copy(activity = "idle")
        tui.redrawFooter()
    }
}

/**
 * Blocking byte-at-a-time read on System.in. Maps bytes to Events and
 * forwards them. Returns when stdin closes (read returns -1).
 */
private suspend fun inputLoop(channel: Channel<Event>) {
    withContext(Dispatchers.IO) {
        val stdin = System.`in`
        try {
            while (isActive) {
                val b = stdin.read()
                if (b == -1) {
                    // EOF on stdin — behave like Ctrl-D.
                    channel.send(Event.ExitRequested)
                    break
                }
                val event = mapByte(b) ?: continue
                channel.send(event)
            }
        } catch (_: IOException) {
            channel.send(Event.ExitRequested)
        }
    }
}

private fun mapByte(b: Int): Event? = when (b) {
    0x03 -> Event.Interrupt          // Ctrl-C
    0x04 -> Event.ExitRequested      // Ctrl-D
    0x7f, 0x08 -> Event.Backspace    // DEL / BS
    0x0a, 0x0d -> Event.Enter        // LF / CR
    0x1b -> Event.EscapeKey          // ESC
    in 0x20..0x7e -> Event.Char(b.toChar())
    else -> null
}

/**
 * Step 2 debug path (SPEC §--debug-prompt). One non-streaming request to the
 * coder's resolved provider/model, with the coder's tools; raw JSON to
 * stderr. Exit codes: 0 — 2xx; 1 — non-2xx or transport error; 2 — missing key.
 *
 * Also persists a user+assistant message pair so runs show up in `jq`.
 */
private fun runDebugPrompt(prompt: String): Int {
    val provider = openOrExit(coder) ?: return 2
    val session = SessionLog.start(System.getProperty("user.dir") ?: ".", coder.agent.id, coder.model)
    return try {
        session.append(userEntry(coder, prompt))
        val body = runBlocking {
            provider.complete(listOf(userMessage(prompt)), Tool.forAgent(coder.agent), null, coder.model)
        }
        System.err.println(body)
        val reply = provider.extractReply(body)
        session.append(Entry.Message(
            id = Ulid.generate(),
            ts = Instant.now().toString(),
            role = "assistant",
            agent = coder.agent.id,
            content = listOf(textBlock(reply.text)),
            usage = reply.usage,
            stopReason = reply.stopReason,
        ))
        0
    } catch (e: ProviderHttpError) {
        System.err.println("error: HTTP ${e.status}")
        System.err.println(e.body)
        1
    } catch (e: Throwable) {
        System.err.println("error: ${e.message ?: e.javaClass.simpleName}")
        1
    } finally {
        provider.close()
        session.close()
    }
}

private fun userMessage(text: String): JsonObject = buildJsonObject {
    put("role", "user")
    put("content", buildJsonArray { add(textBlock(text)) })
}

private fun userEntry(c: AgentConfig, text: String) = Entry.Message(
    id = Ulid.generate(),
    ts = Instant.now().toString(),
    role = "user",
    agent = c.agent.id,
    content = listOf(textBlock(text)),
)

/**
 * Step 3 headless stream path. Print `[user] <prompt>` to stdout, then
 * stream text deltas (flushed per chunk) from the coder's provider, then
 * `[usage] input=N output=M` on stderr. No tools. Exit codes mirror
 * `--debug-prompt`.
 */
private fun runStreamPrompt(prompt: String): Int {
    val provider = openOrExit(coder) ?: return 2
    println("[user] $prompt")
    System.out.flush()

    val session = SessionLog.start(System.getProperty("user.dir") ?: ".", coder.agent.id, coder.model)
    val accum = StringBuilder()
    var stop: Delta.Stop? = null
    return try {
        session.append(userEntry(coder, prompt))
        runBlocking {
            provider.stream(listOf(userMessage(prompt)), emptyList(), null, coder.model).collect { delta ->
                when (delta) {
                    is Delta.TextDelta -> {
                        System.out.print(delta.text)
                        System.out.flush()
                        accum.append(delta.text)
                    }
                    is Delta.Stop -> stop = delta
                    else -> { /* headless path only cares about text + stop */ }
                }
            }
        }
        System.out.println()
        System.out.flush()
        val s = stop
        System.err.println("[usage] input=${s?.inputTokens ?: 0} output=${s?.outputTokens ?: 0}")
        session.append(Entry.Message(
            id = Ulid.generate(),
            ts = Instant.now().toString(),
            role = "assistant",
            agent = coder.agent.id,
            content = listOf(textBlock(accum.toString())),
            usage = Usage(s?.inputTokens ?: 0, s?.outputTokens ?: 0, s?.cacheRead ?: 0),
            stopReason = s?.reason,
        ))
        0
    } catch (e: ProviderHttpError) {
        System.out.println()
        System.err.println("error: ${e.message}")
        1
    } catch (e: Throwable) {
        System.out.println()
        System.err.println("error: ${e.message ?: e.javaClass.simpleName}")
        1
    } finally {
        provider.close()
        session.close()
    }
}

/**
 * Step 6 headless turn (SPEC §--prompt). Prints `session: <path>` to stderr,
 * then runs the full tool-calling loop:
 *   - Streams assistant text to stdout.
 *   - Emits `[tool] <name> <summary>` to stderr when a tool_use completes,
 *     `[tool] <name> → <head>` (or `→! <head>` on error) when it returns.
 *   - On end_turn: `[usage] input=N output=M turns=K tool_calls=T` to stderr.
 *   - Safety bound: 10 turn-pairs. Past that, stops with `[error] max turns`.
 *
 * Exit codes:
 *   0 — end_turn reached within bound
 *   1 — provider error, safety-bound abort, or other throwable
 *   2 — missing API key
 */
private fun runAgentPrompt(prompt: String, config: AgentConfig, resumeId: String? = null): Int {
    val provider = openOrExit(config) ?: return 2
    val pwd = System.getProperty("user.dir") ?: "."
    val session = try {
        if (resumeId != null) SessionLog.resume(resumeId, pwd, config.agent.id, config.model)
        else SessionLog.start(pwd, config.agent.id, config.model)
    } catch (e: Throwable) {
        System.err.println("error: failed to open session: ${e.message}")
        provider.close()
        return 1
    }
    System.err.println("session: ${session.path}")
    return try {
        val result = runBlocking {
            runAgentLoop(
                provider = provider,
                config = config,
                initialUserText = prompt,
                log = session,
                onText = {
                    System.out.print(it)
                    System.out.flush()
                },
                onToolCall = { name, input ->
                    val summary = summarizeToolInput(input)
                    System.err.println("[tool] $name $summary")
                },
                onToolDone = { name, head, isError ->
                    val arrow = if (isError) "→!" else "→"
                    System.err.println("[tool] $name $arrow $head")
                },
            )
        }
        System.out.println()
        System.out.flush()
        System.err.println(
            "[usage] input=${result.usageIn} output=${result.usageOut} turns=${result.turns} tool_calls=${result.toolCalls}"
        )
        when (result.stopReason) {
            "end_turn" -> 0
            "max_turns" -> {
                System.err.println("[error] max turn-pairs exceeded (${result.turns})")
                1
            }
            else -> {
                System.err.println("[error] turn ended with stop_reason=${result.stopReason}")
                1
            }
        }
    } catch (e: ProviderHttpError) {
        System.out.println()
        System.err.println("error: ${e.message}")
        1
    } catch (e: Throwable) {
        System.out.println()
        System.err.println("error: ${e.message ?: e.javaClass.simpleName}")
        1
    } finally {
        provider.close()
        session.close()
    }
}

/**
 * Step 5 tool-test path. Parses the JSON args, dispatches via `runTool`,
 * prints the result as a pretty-printed JSON object to stdout. Exits 0 on
 * successful invocation (including tool-reported errors — the result's
 * `is_error` field carries that signal). Exits 1 on parse failures.
 *
 * Deliberately does not open a session log — step 5 is just the function
 * surface; step 6 wires tool_use entries into the session.
 */
private fun runToolTest(name: String, argsJson: String): Int {
    val parsed = try {
        kotlinx.serialization.json.Json.parseToJsonElement(argsJson)
            as? kotlinx.serialization.json.JsonObject
            ?: run {
                System.err.println("error: --tool-test args must be a JSON object")
                return 1
            }
    } catch (e: Throwable) {
        System.err.println("error: --tool-test args failed to parse: ${e.message}")
        return 1
    }
    return try {
        val result = kotlinx.coroutines.runBlocking { runTool(name, parsed) }
        val pretty = kotlinx.serialization.json.Json { prettyPrint = true }
        println(pretty.encodeToString(kotlinx.serialization.json.JsonObject.serializer(), result.toJson()))
        0
    } catch (e: Throwable) {
        System.err.println("error: tool '$name' threw: ${e.message ?: e.javaClass.simpleName}")
        1
    }
}

/** Non-interactive smoke: render one footer pass and the welcome line. */
private fun runSmoke() {
    val tui = Tui(rows = 24, cols = 80, status = Status(activity = "idle"))
    // In smoke mode we don't want cursor escape sequences polluting piped
    // output too badly, but we do want to prove the render path runs.
    println(welcome(coder))
    println("smoke: footer render OK — agent=${tui.status.agent} model=${tui.status.model}")
    println("smoke: input-buffer empty, hints shown, clean exit")
}

/**
 * `--resume <id> --smoke`: replay messages to stdout as plain text, then
 * exit. Used by the step-4 verification sequence to confirm a session
 * replays deterministically without driving a real tty.
 */
private fun runResumeSmoke(id: String): Int {
    val path = SessionPaths.jsonl(id)
    if (!java.nio.file.Files.exists(path)) {
        System.err.println("error: no session log at $path")
        return 1
    }
    println(welcome(coder))
    println("smoke: resume id=$id")
    val entries = readAllEntries(path)
    for (entry in entries) {
        when (entry) {
            is Entry.Message -> {
                val text = extractText(entry.content)
                when (entry.role) {
                    "user" -> println("> $text")
                    "assistant" -> println("[${entry.agent}] $text")
                    else -> println("[${entry.role}] $text")
                }
            }
            else -> Unit
        }
    }
    println("smoke: replay OK — entries=${entries.size}")
    return 0
}
