# tinyagent-kotlin

Kotlin 2.1 / JVM implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- Kotlin 2.1+, Gradle 9+, JDK 21 toolchain
- GraalVM native-image 21+ for release builds (not wired yet; see deviations)
- Terminal: plain line REPL on `System.in` / `System.out`, no terminal library. SIGINT through `sun.misc.Signal`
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
| (none)                            | Interactive line REPL: status line, `> ` prompt, streamed reply, tool calls inline. Ctrl-D, `/exit` or Ctrl-C at the prompt exits; Ctrl-C during a turn cancels it. |
| `--prompt "<text>"`               | One headless turn through the full agent loop. Reply and tool lines on stdout, `session: <path>` and `[usage]` on stderr. Exit 0 on `end_turn`, 1 otherwise, 2 on config errors. |
| `--resume <id>` / `--resume last` | Reopen `~/.tinyagent/sessions/<ulid>.jsonl` (the working directory comes from its `session_start`). Alone: replay into the scrollback, then the REPL. With `--prompt`: append one turn. |
| `--agent <kind>`                  | `explorer` / `planner` / `coder` (default). Picks the agent's provider, model, prompt and toolset.                                                                  |
| `--debug-prompt "<text>"`         | One non-streaming request (coder system prompt + coder tools, 1024-token budget) to the coder's provider. Raw JSON to stderr, no session file. Exit 0 / 1 / 2.     |
| `--tool-test <name> <json-args>`  | Debug aid: run one of `read`/`write`/`bash`/`grep` in the current directory and print the `ToolResult` as JSON. No provider, no session.                            |
| `-h`, `--help`                    | Usage. Any other argument exits 2.                                                                                                                                  |

## Status

Steps 1–6 done, on both wire formats. Steps 7–8 pending, except the provider half of step 7 (the `anthropic` wire format + per-agent resolution), which landed early with the 2026-11-30 spec change.

- Step 1: plain line REPL (`Repl.kt`). One status line per turn (`~/dir · agent · model · used/budget`), `readLine()` for input, color only when stdout is a terminal and `NO_COLOR` is unset.
- Step 2: `Provider` is a sealed class with `Provider.OpenAi` (default, `POST {OPENAI_BASE_URL}/chat/completions`) and `Provider.Anthropic` (`POST {ANTHROPIC_BASE_URL}/v1/messages`). `--debug-prompt` sends the coder's rendered system prompt and tools.
- Step 3: SSE over Ktor CIO, turned into a cold `Flow<Delta>`. OpenAI stops at `[DONE]`, Anthropic at `message_stop`, so usage is never lost. Cancelling the collecting Job closes the socket.
- Step 4: append-only JSONL at `~/.tinyagent/sessions/<ulid>.jsonl` (directory mode 0700). Sealed `Entry` class; `message`, `tool_use` and `tool_result` all carry `agent`. No sidecar metadata: `--resume` reads `cwd` from `session_start` and the status line's usage from the last assistant message.
- Step 5: `read`/`write`/`bash`/`grep` as `suspend` functions taking the session's working directory. `bash` runs `bash -c` with stdin `/dev/null`, merges stdout+stderr, streams output to the terminal, caps at 100 KB / 2000 lines, reports `exit=<n>`, and kills the process tree (SIGTERM, SIGKILL after 2 s) on timeout or cancel.
- Step 6: `runTurn` rebuilds the request from the log on every round trip (`buildHistory`, applying the spec's repair rules), streams, logs the assistant message, runs every tool call it contained whatever the stop reason, and loops. 50 round trips per turn, then `loop_cap`.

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
| `TINYAGENT_CONTEXT_WINDOW`                          | `1000000`                   | Status-line budget (and the safe buffer, once step 8 lands). Non-numeric exits 2.             |
| `NO_COLOR`                                          | unset                       | Any non-empty value disables color.                                                           |
| `TINYAGENT_DEBUG_REQUEST`                           | unset                       | Debug aid: print every request body (never headers) to stderr as `[request] <url> <json>`.    |

`<AGENT>` is `EXPLORER`, `PLANNER` or `CODER`.

## Notable deviations from SPEC

- No single native binary yet: GraalVM `nativeCompile` is not wired, so the artifact is the Gradle `installDist` launcher script plus jars, and `just install` is a no-op.
- `~/.tinyagent/config.toml` is not read.
- The JVM cannot `setpgid`, so `bash` children share the agent's process group. Tree kills snapshot `ProcessHandle.descendants()` before signalling (the route the spec names for the JVM); a process that daemonizes out of the tree before the snapshot survives.
- Color needs a terminal on stdin as well as stdout: `System.console()` / `Console.isTerminal()` only report a terminal when both are one. This is stricter than the spec, never looser.
- If the parent process started the agent with SIGINT ignored (a `cmd &` job of a non-interactive shell), HotSpot refuses the SIGINT handler: the REPL prints a warning and Ctrl-C cannot cancel a turn.

## Known traps

- `gpt-6-luna` rejects function tools unless `reasoning_effort` is `"none"`, and rejects `max_tokens` (use `max_completion_tokens`). Both are 400s.
- OpenAI sends `usage` in a final chunk with empty `choices`, after the `finish_reason` chunk, so `Stop` is emitted only at `data: [DONE]`.
- `System.getProperty("user.home")` comes from the password database on macOS, not `$HOME`; read `$HOME` first or scratch-`HOME` test runs write to the real home.
- JDK 18+ picks `System.out`'s encoding from the locale, and a pipe with no `LANG` gets US-ASCII (`⊙` turns into `?`). Output goes through an explicit UTF-8 `PrintStream`.
- `Instant.toString()` prints microseconds on macOS JDKs; timestamps use an explicit `yyyy-MM-dd'T'HH:mm:ss.SSS'Z'` formatter.
- A shell's background job (`cmd &`) inherits SIGINT as ignored, and HotSpot then throws from `Signal.handle(Signal("INT"))`. Automated cancel tests must reset the disposition first (e.g. `perl -e '$SIG{INT}="DEFAULT"; exec @ARGV' tinyagent-kotlin`).
- First `nativeCompile` is ~60–90 s; cache in CI.
