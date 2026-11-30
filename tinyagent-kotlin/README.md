# tinyagent-kotlin

Kotlin 2.1 / JVM implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- Kotlin 2.1+, Gradle 9+, JDK 21 toolchain
- GraalVM native-image 21+ for release builds (not wired yet; see deviations)
- Terminal: hand-written prompt line editor (`LineEditor.kt`) over raw bytes from stdin, raw mode switched with `stty` on `/dev/tty` (`Terminal.kt`), no terminal library. Plain `readLine` when stdin or stdout is not a terminal. SIGINT and SIGWINCH through `sun.misc.Signal`
- HTTP/SSE: [Ktor client 3.3+](https://ktor.io/) CIO engine, with the SSE framing parsed by hand over `ByteReadChannel.readUTF8Line`
- JSON: [kotlinx.serialization](https://github.com/Kotlin/kotlinx.serialization) tree API (`JsonObject` builders)
- Subprocess: `java.lang.ProcessBuilder` + `ProcessHandle.descendants()` for tree kills, `onExit().await()` for cancellable waits
- Providers: no SDKs. Both wire formats (OpenAI Chat Completions, Anthropic Messages) are hand-rolled over Ktor CIO with one shared SSE line reader
- Prompts: `prompts/*.md` become `const val`s on a generated `EmbeddedPrompts` object (Gradle task `generatePrompts`), so they are compiled in

## Build

```sh
just build              # gradle installDist → build/install/tinyagent-kotlin/bin/tinyagent-kotlin
just dev [path]         # build, then run the REPL with [path] as the working directory

# Headless smoke (CI / automated agents):
build/install/tinyagent-kotlin/bin/tinyagent-kotlin --prompt "create hello.txt containing hi"
printf 'say hi\n' | build/install/tinyagent-kotlin/bin/tinyagent-kotlin
```

`just build-release` runs `gradle build`; `just install` is still a no-op that prints a reminder, because a JVM launcher script plus jars is not the single self-contained binary `install` is meant to ship.

## Flags

| Flag                              | Purpose                                                                                                                                                             |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| (none)                            | Interactive REPL: status line, `> ` prompt with the spec's line editor (arrows, word moves and kills, history, bracketed paste, Ctrl-L), streamed reply, tool call/result lines. Commands `/help`, `/exit`, `/quit`. Ctrl-D on an empty line or `/exit` exits 0; Ctrl-C at the prompt clears the line; Ctrl-C during a turn cancels it. |
| `--prompt "<text>"`               | One headless turn through the full agent loop (tools, `delegate`, `read_history`). Reply and tool lines on stdout, `session: <path>` and `[usage]` on stderr. Exit 0 on `end_turn`, 1 otherwise (SIGINT included), 2 on config errors. |
| `--resume <id>` / `--resume last` | Reopen `~/.tinyagent/sessions/<ulid>.jsonl` with the session's own agent. Tools run in its `session_start` cwd when that still exists (else a warning and the current directory). Alone: status line, replay, then the REPL. With `--prompt`: append one turn. |
| `--agent <kind>`                  | `explorer` / `planner` / `coder` (default) for the whole session. With `--resume`, naming a different agent than the session's exits 2.                           |
| `--debug-prompt "<text>"`         | One non-streaming request (coder system prompt + coder tools, 1024-token budget) to the coder's provider. Raw JSON to stderr, no session file. Exit 0 / 1 / 2.     |
| `--tool-test <name> <json-args>`  | Debug aid: run one coder tool in the current directory and print the `ToolResult` as JSON. No provider, no session (so `read_history`, `task_*` and `delegate` report an error). |
| `-h`, `--help`                    | Usage. Any other argument exits 2.                                                                                                                                  |

## Status

Complete: steps 1–8 on both wire formats. `scripts/smoke.sh <bin> full` passes 25/25 and `scripts/tui-test <bin>` 15/15 (2026-11-30).

- Step 1: REPL (`Repl.kt`) with the prompt line editor (`LineEditor.kt`: a sealed `KeyAction`, a `KeyReader` that decodes UTF-8 / CSI / SS3 / bracketed paste, and the editor with the spec's horizontal-scroll algorithm and display-width table) when stdin and stdout are terminals, plain `readLine()` otherwise. The status line (`~/dir · agent · model · used/budget`, `1.2k`/`1M` format) prints at startup and after every turn that reached a provider. Color only when stdout is a terminal and `NO_COLOR` is unset.
- Step 2: `Provider` is a sealed class with `Provider.OpenAi` (default, `POST {OPENAI_BASE_URL}/chat/completions`) and `Provider.Anthropic` (`POST {ANTHROPIC_BASE_URL}/v1/messages`). `--debug-prompt` sends the coder's rendered system prompt and tools.
- Step 3: SSE over Ktor CIO, turned into a cold `Flow<Delta>`. OpenAI stops at `[DONE]`, Anthropic at `message_stop`, so usage is never lost. Cancelling the collecting Job closes the socket.
- Step 4: append-only JSONL at `~/.tinyagent/sessions/<ulid>.jsonl` (directories 0700, files 0600). Sealed `Entry` class; `message`, `tool_use` and `tool_result` all carry `agent`; `git_branch` is `null` outside a repo. No sidecar metadata.
- Step 5: `read`/`write`/`bash`/`grep` as `suspend` functions taking the session's working directory. `bash` runs `bash -c` with stdin `/dev/null`, merges stdout+stderr, streams output, caps at 100 KB / 2000 lines, reports `exit=<n>`, and kills the process tree (SIGTERM, SIGKILL after 2 s) on timeout or cancel.
- Step 6: `AgentRuntime.runAgent` rebuilds the request from the log on every round trip, streams, logs the assistant message, runs every tool call whatever the stop reason, and loops. 50 round trips per agent loop, then `loop_cap`.
- Step 7: per-agent provider/model, one shared client per provider kind (`Providers`). `delegate` re-enters `runAgent` for the sub-agent in-process, so the coroutine stack is the agent stack; `delegate_start` / `delegate_end` carry the caller's `call_id`, and the span is closed in a `finally` even on cancel or sub-agent failure. Self-delegation and `coder` as a target are error results.
- Step 8: the safe buffer (`History.kt`) keeps the agent's newest entries within 30% of `TINYAGENT_CONTEXT_WINDOW` (`ceil(utf8 bytes / 4)` per JSONL line, stops at the first entry that doesn't fit), then applies repair rules 0–4 (only entries that reach the request count against the budget); a one-line `History: …` manifest after the system prompt names the dropped range. `read_history` renders `[index] ts type agent/role: <200-char preview>` lines or one raw entry. `task_*` keep one `tasks-<uuid>.json` per session (`Tasks.kt`, kotlinx.serialization data classes); `{{task}}` renders it as a markdown checklist.

## Env

All read from the environment (`just` loads the repo-root `.env`). An empty value counts as unset, except `OPENAI_REASONING_EFFORT`. Full contract: `../SPECIFICATION.md` → Providers.

| Variable                                            | Default                     | Notes                                                                                         |
| --------------------------------------------------- | --------------------------- | --------------------------------------------------------------------------------------------- |
| `TINYAGENT_<AGENT>_PROVIDER` / `TINYAGENT_PROVIDER` | `openai`                    | `openai` or `anthropic`. Anything else exits 2 at startup.                                    |
| `TINYAGENT_<AGENT>_MODEL` / `TINYAGENT_MODEL`       | provider default            | openai: `gpt-6-luna`; anthropic: explorer `claude-haiku-5-5`, planner/coder `claude-opus-5-5` |
| `OPENAI_API_KEY` / `ANTHROPIC_API_KEY`              | none                        | Checked for every provider any agent resolves to, before the first request and before any write. |
| `OPENAI_BASE_URL`                                   | `https://api.openai.com/v1` | One trailing `/` is stripped.                                                                 |
| `ANTHROPIC_BASE_URL`                                | `https://api.anthropic.com` | One trailing `/` is stripped.                                                                 |
| `OPENAI_REASONING_EFFORT`                           | `none`                      | Set to empty to omit the field (non-OpenAI servers).                                          |
| `TINYAGENT_CONTEXT_WINDOW`                          | `1000000`                   | Status-line budget; the safe buffer is 30% of it. Non-numeric exits 2.                        |
| `TINYAGENT_IDLE_TIMEOUT`                            | `120`                       | Seconds with no bytes from the provider before the turn ends with `error: no data from …`.    |
| `NO_COLOR`                                          | unset                       | Any non-empty value disables color.                                                           |
| `TINYAGENT_DEBUG_REQUEST`                           | unset                       | Debug aid: print every request body (never headers) to stderr as `[request] <url> <json>`.    |

`<AGENT>` is `EXPLORER`, `PLANNER` or `CODER`.

## Notable deviations from SPEC

- No single native binary yet: GraalVM `nativeCompile` is not wired, so the artifact is the Gradle `installDist` launcher script plus jars, and `just install` is a no-op.
- `~/.tinyagent/config.toml` is not read, so the safe-buffer ratio is fixed at 0.30.
- The JVM cannot `setpgid`, so `bash` children share the agent's process group. Tree kills snapshot `ProcessHandle.descendants()` before signalling (the route the spec names for the JVM); a process that daemonizes out of the tree before the snapshot survives.
- The JVM cannot `chdir` either: on `--resume` the session's cwd is passed to every tool instead of becoming the process cwd. Observable behaviour is the same.
- The JVM has no termios or `isatty`. Terminal detection runs one `sh -c '[ -t 0 ] … [ -t 1 ]'` child at startup that inherits both fds. Raw mode is `stty raw -echo -isig -iexten -ixon -icrnl -brkint opost min 1 time 0 < /dev/tty`; before a turn the terminal gets `stty <saved> -echoctl`; exit paths put back the saved `stty -g` string exactly. Commands and empty lines stay raw, so a prompt after a command costs no child, a prompt after a turn one, and a turn one. A JVM shutdown hook restores the terminal on Ctrl-D, `/exit`, fatal errors, SIGTERM and SIGHUP.
- The terminal width is not re-read on every redraw (that would be one `stty size` child per key). It is read when the editor starts a line and again after every SIGWINCH, which gives the same result.
- A SIGINT sent with `kill` while the editor is active (raw mode, so it can't come from the keyboard) exits 0 like Ctrl-D, terminal restored.
- If the parent process started the agent with SIGINT ignored (a `cmd &` job of a non-interactive shell), HotSpot refuses the SIGINT handler: Ctrl-C cannot cancel a turn, and the REPL warns when it is on a terminal.

Interpretations where the spec is open:

- `read_history.limit` is clamped to 1–200 (default 20).
- The stream idle timeout is Ktor's `HttpTimeout.socketTimeoutMillis` (no bytes between packets), so it also covers the wait for response headers. CIO surfaces it as a `ClosedByteChannelException` wrapping `SocketTimeoutException`; the provider maps any exception with that cause to `error: no data from <provider> for <n>s`.
- A sub-agent's provider error prints `  ∘ delegate → error: <message>` and ends the caller's turn (no second `error:` line). The caller's `delegate` call still gets an `is_error` result in the log so the history stays paired. With nested delegation each open span prints its own end line.
- A delegated sub-agent that stops on `loop_cap` or `max_tokens` prints `  ∘ delegate → error: <agent> stopped: <reason>` (its result is `is_error: true`).

## Known traps

- `gpt-6-luna` rejects function tools unless `reasoning_effort` is `"none"`, and rejects `max_tokens` (use `max_completion_tokens`). Both are 400s.
- OpenAI sends `usage` in a final chunk with empty `choices`, after the `finish_reason` chunk, so `Stop` is emitted only at `data: [DONE]`.
- `System.getProperty("user.home")` comes from the password database on macOS, not `$HOME`; read `$HOME` first or scratch-`HOME` test runs write to the real home.
- JDK 18+ picks `System.out`'s encoding from the locale, and a pipe with no `LANG` gets US-ASCII (`⊙` turns into `?`). Output goes through an explicit UTF-8 `PrintStream`.
- `Instant.toString()` prints microseconds on macOS JDKs; timestamps use an explicit `yyyy-MM-dd'T'HH:mm:ss.SSS'Z'` formatter.
- A shell's background job (`cmd &`) inherits SIGINT as ignored, and HotSpot then throws from `Signal.handle(Signal("INT"))`. Automated cancel tests must reset the disposition first (e.g. `perl -e '$SIG{INT}="DEFAULT"; exec @ARGV' tinyagent-kotlin`).
- First `nativeCompile` is ~60–90 s; cache in CI.
