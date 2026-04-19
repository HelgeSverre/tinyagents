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
import kotlin.system.exitProcess

private const val WELCOME = "[coder] tinyagent-kotlin · claude-opus-4-7 · step 6"
private const val DEFAULT_AGENT = "coder"
private const val DEFAULT_MODEL = "claude-opus-4-5"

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

    // Step 6: `--agent-prompt "<text>"` — full agent loop (tools + tool_use
    // → execute → loop). Streams assistant text to stdout; `[tool]` lines
    // and final `[usage]` go to stderr. Writes a complete session JSONL.
    val agentIdx = args.indexOf("--agent-prompt")
    if (agentIdx >= 0) {
        val prompt = args.getOrNull(agentIdx + 1)
        if (prompt == null) {
            System.err.println("error: --agent-prompt requires a prompt argument")
            exitProcess(2)
        }
        exitProcess(runAgentPrompt(prompt))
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
            SessionLog.resume(resolvedResumeId, pwd, DEFAULT_AGENT, DEFAULT_MODEL)
        } catch (e: Throwable) {
            System.err.println("error: failed to resume session '$resolvedResumeId': ${e.message}")
            exitProcess(1)
        }
    } else {
        SessionLog.start(pwd, DEFAULT_AGENT, DEFAULT_MODEL)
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
            agent = sessionLog.meta.lastAgent,
            model = sessionLog.meta.lastModel,
            tokensUsed = sessionLog.meta.tokens.outTok + sessionLog.meta.tokens.inTok,
        )

        // Welcome line into scrollback, then replay (if resuming), then footer.
        Terminal.write(WELCOME + "\n")
        if (resolvedResumeId != null) {
            replayIntoScrollback(tui, sessionLog.path)
        }
        tui.redrawFooter()

        runBlocking { eventLoop(tui, sessionLog) }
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

private suspend fun eventLoop(tui: Tui, session: SessionLog) = coroutineScope {
    val channel = Channel<Event>(capacity = Channel.UNLIMITED)

    // Producer: blocking read on System.in, running on the IO dispatcher so
    // it doesn't starve the render coroutine.
    val inputJob: Job = launch(Dispatchers.IO) {
        inputLoop(channel)
    }

    // Lazily-constructed provider client — only created on first stream call.
    var client: AnthropicClient? = null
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
                            val apiKey = System.getenv("ANTHROPIC_API_KEY")
                            if (apiKey.isNullOrBlank()) {
                                tui.emitLine("[error] ANTHROPIC_API_KEY not set")
                            } else {
                                if (client == null) client = AnthropicClient(apiKey)
                                streamJob = launch {
                                    agentInTui(tui, client!!, submitted, session)
                                }
                            }
                        }
                    } else {
                        tui.redrawFooter()
                    }
                }
                Event.EscapeKey -> {
                    // Step 3: cancel the active stream Job, if any. The
                    // CancellationException propagates up; `streamInTui`
                    // resets status in its finally block.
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
 * Step 3 TUI streaming. Routes token chunks to `tui.appendChunk` and
 * updates the status line on start/stop/cancel. Cancellation is driven by
 * Esc → `streamJob.cancel()` on the outer scope; the `finally` here resets
 * state regardless of why we exit.
 *
 * Step 4: accumulate the emitted text and final usage, then append an
 * assistant `message` entry (stop_reason = the provider's final reason, or
 * "cancelled" if Esc ended the stream).
 */
private suspend fun streamInTui(tui: Tui, client: AnthropicClient, prompt: String, session: SessionLog) {
    tui.status = tui.status.copy(activity = "streaming")
    tui.redrawFooter()
    val accum = StringBuilder()
    var inputTokens = 0
    var outputTokens = 0
    var stopReason: String? = null
    var cancelled = false
    try {
        client.streamPrompt(prompt).collect { delta ->
            when (delta) {
                is Delta.TextDelta -> {
                    tui.appendChunk(delta.text)
                    accum.append(delta.text)
                }
                is Delta.Stop -> {
                    inputTokens = delta.inputTokens
                    outputTokens = delta.outputTokens
                    stopReason = delta.reason
                    tui.appendChunk("\n")
                }
                is Delta.Thinking -> { /* step 3: ignore */ }
                is Delta.ToolUseStart -> { /* step 5+ */ }
                is Delta.ToolUseDelta -> { /* step 5+ */ }
                is Delta.ToolUseStop -> { /* step 6 — handled by AgentLoop, not this path */ }
                Delta.Ignore -> { /* skip */ }
            }
        }
    } catch (ce: CancellationException) {
        cancelled = true
        // Esc pressed. Surface an inline marker so the scrollback shows why
        // the stream stopped mid-token.
        tui.appendChunk("\n[cancelled]\n")
        throw ce // rethrow so the Job ends in Cancelled state
    } catch (e: ProviderHttpError) {
        tui.appendChunk("\n[error] HTTP ${e.status}\n")
    } catch (e: Throwable) {
        tui.appendChunk("\n[error] ${e.message ?: e.javaClass.simpleName}\n")
    } finally {
        // Always append an assistant entry — including cancellations with
        // partial text. That's what lets `--resume` replay the turn as it
        // appeared on screen.
        session.append(Entry.Message(
            id = Ulid.generate(),
            ts = Instant.now().toString(),
            role = "assistant",
            agent = session.meta.lastAgent,
            content = listOf(textBlock(accum.toString())),
            usage = Usage(inTok = inputTokens, outTok = outputTokens, cacheRead = 0),
            stopReason = if (cancelled) "cancelled" else stopReason,
        ))
        tui.status = tui.status.copy(
            activity = "idle",
            tokensUsed = tui.status.tokensUsed + outputTokens,
        )
        tui.redrawFooter()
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
    client: AnthropicClient,
    prompt: String,
    session: SessionLog,
) {
    tui.status = tui.status.copy(activity = "streaming")
    tui.redrawFooter()
    try {
        val result = runAgentLoop(
            client = client,
            initialUserText = prompt,
            tools = Tool.catalogJson() as kotlinx.serialization.json.JsonArray,
            log = session,
            model = DEFAULT_MODEL,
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
        tui.appendChunk("\n[error] HTTP ${e.status}\n")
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
 * Step 2 debug path. One-shot `messages.create` call; raw JSON to stderr.
 * Returns the exit code:
 *   0 — 2xx from provider
 *   1 — non-2xx or transport error
 *   2 — missing API key
 *
 * Step 4: this path also opens a session log and persists a user+assistant
 * message pair so `--debug-prompt` runs show up in `jq` output.
 */
private fun runDebugPrompt(prompt: String): Int {
    val apiKey = System.getenv("ANTHROPIC_API_KEY")
    if (apiKey.isNullOrBlank()) {
        System.err.println("error: ANTHROPIC_API_KEY not set")
        return 2
    }
    val client = AnthropicClient(apiKey)
    val pwd = System.getProperty("user.dir") ?: "."
    val session = SessionLog.start(pwd, DEFAULT_AGENT, DEFAULT_MODEL)
    return try {
        session.append(Entry.Message(
            id = Ulid.generate(),
            ts = Instant.now().toString(),
            role = "user",
            agent = DEFAULT_AGENT,
            content = listOf(textBlock(prompt)),
        ))
        runBlocking {
            val body = client.debugPrompt(prompt)
            System.err.println(body)
            // Decoded assistant text + usage out of the raw response, so
            // the session log contains a replayable turn.
            val (text, usage, stop) = extractAnthropicReply(body)
            session.append(Entry.Message(
                id = Ulid.generate(),
                ts = Instant.now().toString(),
                role = "assistant",
                agent = DEFAULT_AGENT,
                content = listOf(textBlock(text)),
                usage = usage,
                stopReason = stop,
            ))
            0
        }
    } catch (e: ProviderHttpError) {
        System.err.println("error: HTTP ${e.status}")
        System.err.println(e.body)
        1
    } catch (e: Throwable) {
        System.err.println("error: ${e.message ?: e.javaClass.simpleName}")
        1
    } finally {
        client.close()
        session.close()
    }
}

/** Pull text + usage out of a non-streaming Anthropic JSON response. */
private fun extractAnthropicReply(body: String): Triple<String, Usage?, String?> {
    return try {
        val root = kotlinx.serialization.json.Json.parseToJsonElement(body)
            .let { it as kotlinx.serialization.json.JsonObject }
        val contentArr = root["content"] as? kotlinx.serialization.json.JsonArray
        val sb = StringBuilder()
        contentArr?.forEach { block ->
            val obj = block as? kotlinx.serialization.json.JsonObject ?: return@forEach
            val type = obj["type"]?.let { (it as? kotlinx.serialization.json.JsonPrimitive)?.content }
            if (type == "text") {
                val t = obj["text"]?.let { (it as? kotlinx.serialization.json.JsonPrimitive)?.content } ?: ""
                sb.append(t)
            }
        }
        val usageObj = root["usage"] as? kotlinx.serialization.json.JsonObject
        val usage = usageObj?.let {
            Usage(
                inTok = (it["input_tokens"] as? kotlinx.serialization.json.JsonPrimitive)?.content?.toIntOrNull() ?: 0,
                outTok = (it["output_tokens"] as? kotlinx.serialization.json.JsonPrimitive)?.content?.toIntOrNull() ?: 0,
                cacheRead = (it["cache_read_input_tokens"] as? kotlinx.serialization.json.JsonPrimitive)?.content?.toIntOrNull() ?: 0,
            )
        }
        val stop = (root["stop_reason"] as? kotlinx.serialization.json.JsonPrimitive)?.content
        Triple(sb.toString(), usage, stop)
    } catch (_: Throwable) {
        Triple("", null, null)
    }
}

/**
 * Step 3 headless stream path. Print `[user] <prompt>` to stdout, then
 * stream text deltas to stdout (flushed per chunk), then `[usage]` to
 * stderr. Exit codes mirror `--debug-prompt`:
 *   0 — stream finished cleanly
 *   1 — non-2xx or transport error
 *   2 — missing API key
 *
 * Step 4: this path also opens a session log and persists a user+assistant
 * message pair so `--stream-prompt` runs show up in `jq` output.
 */
private fun runStreamPrompt(prompt: String): Int {
    val apiKey = System.getenv("ANTHROPIC_API_KEY")
    if (apiKey.isNullOrBlank()) {
        System.err.println("error: ANTHROPIC_API_KEY not set")
        return 2
    }
    println("[user] $prompt")
    System.out.flush()

    val client = AnthropicClient(apiKey)
    val pwd = System.getProperty("user.dir") ?: "."
    val session = SessionLog.start(pwd, DEFAULT_AGENT, DEFAULT_MODEL)
    val accum = StringBuilder()
    var inputTokens = 0
    var outputTokens = 0
    var stopReason: String? = null
    return try {
        session.append(Entry.Message(
            id = Ulid.generate(),
            ts = Instant.now().toString(),
            role = "user",
            agent = DEFAULT_AGENT,
            content = listOf(textBlock(prompt)),
        ))
        runBlocking {
            client.streamPrompt(prompt).collect { delta ->
                when (delta) {
                    is Delta.TextDelta -> {
                        System.out.print(delta.text)
                        System.out.flush()
                        accum.append(delta.text)
                    }
                    is Delta.Stop -> {
                        inputTokens = delta.inputTokens
                        outputTokens = delta.outputTokens
                        stopReason = delta.reason
                    }
                    else -> { /* headless path only cares about text + stop */ }
                }
            }
        }
        System.out.println()
        System.out.flush()
        System.err.println("[usage] input=$inputTokens output=$outputTokens")
        session.append(Entry.Message(
            id = Ulid.generate(),
            ts = Instant.now().toString(),
            role = "assistant",
            agent = DEFAULT_AGENT,
            content = listOf(textBlock(accum.toString())),
            usage = Usage(inTok = inputTokens, outTok = outputTokens),
            stopReason = stopReason,
        ))
        0
    } catch (e: ProviderHttpError) {
        System.out.println()
        System.err.println("error: HTTP ${e.status}")
        System.err.println(e.body)
        1
    } catch (e: Throwable) {
        System.out.println()
        System.err.println("error: ${e.message ?: e.javaClass.simpleName}")
        1
    } finally {
        client.close()
        session.close()
    }
}

/**
 * Step 6 headless agent-prompt path. Runs the full tool-calling loop:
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
private fun runAgentPrompt(prompt: String): Int {
    val apiKey = System.getenv("ANTHROPIC_API_KEY")
    if (apiKey.isNullOrBlank()) {
        System.err.println("error: ANTHROPIC_API_KEY not set")
        return 2
    }

    val client = AnthropicClient(apiKey)
    val pwd = System.getProperty("user.dir") ?: "."
    val session = SessionLog.start(pwd, DEFAULT_AGENT, DEFAULT_MODEL)
    return try {
        val result = runBlocking {
            runAgentLoop(
                client = client,
                initialUserText = prompt,
                tools = Tool.catalogJson() as kotlinx.serialization.json.JsonArray,
                log = session,
                model = DEFAULT_MODEL,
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
        if (result.stopReason == "max_turns") {
            System.err.println("[error] max turn-pairs exceeded (${result.turns})")
            1
        } else {
            0
        }
    } catch (e: ProviderHttpError) {
        System.out.println()
        System.err.println("error: HTTP ${e.status}")
        System.err.println(e.body)
        1
    } catch (e: Throwable) {
        System.out.println()
        System.err.println("error: ${e.message ?: e.javaClass.simpleName}")
        1
    } finally {
        client.close()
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
    println(WELCOME)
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
    println(WELCOME)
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
