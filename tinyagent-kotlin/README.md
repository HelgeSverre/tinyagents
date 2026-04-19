# tinyagent-kotlin

Kotlin 2.1 / JVM implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- Kotlin 2.1+, Gradle 9+
- GraalVM native-image 21+ for release builds (landing at step 1)
- TUI: [Mordant](https://github.com/ajalt/mordant) v3 + raw ANSI (footer + inline scrollback)
- HTTP/SSE: [Ktor client 3.3+](https://ktor.io/docs/client-server-sent-events.html) with the SSE plugin
- JSON: [kotlinx.serialization](https://github.com/Kotlin/kotlinx.serialization) — compile-time codegen, GraalVM-friendly
- Subprocess: `java.lang.ProcessBuilder` + coroutine-wrapped stream readers
- Anthropic SDK: [xemantic/anthropic-sdk-kotlin](https://github.com/xemantic/anthropic-sdk-kotlin) (unofficial); Groq is hand-rolled

## Build

```sh
just build              # JVM assemble
just dev                # JVM run (interactive TUI)

# Non-interactive smoke (CI / automated agents):
java -jar build/libs/tinyagent-kotlin.jar --smoke
# Or feed keys via stdin:
printf 'hello\x04' | java -jar build/libs/tinyagent-kotlin.jar
```

`just build-release` and `just install` activate once `nativeCompile` is wired (post step 1). At scaffold time `install` is a no-op that prints a reminder and exits 0 — a JVM jar is not a self-contained single binary, which is what `install` is meant to produce.

## Flags

| Flag                              | Purpose                                                                                                                                                               |
| --------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `--smoke`                         | Non-interactive single-pass render + exit. For CI / scripted agents.                                                                                                  |
| `--no-tui`                        | Alias for `--smoke`.                                                                                                                                                  |
| `--debug-prompt "<text>"`         | Non-streaming `messages.create` to Anthropic. Dumps raw JSON response to stderr.                                                                                      |
| `--stream-prompt "<text>"`        | Streaming `messages.create`. Text deltas to stdout (flushed per chunk), `[usage] input=N output=M` to stderr.                                                         |
| `--resume <id>` / `--resume last` | Reopen an existing session (`~/.tinyagent/sessions/<ulid>.jsonl`). Prior user + assistant messages replay into the scrollback, then the TUI appends to the same file. |
| `--tool-test <name> <json-args>`  | Step 5: invoke one of `read`/`write`/`bash`/`grep` and print the `ToolResult` as pretty JSON to stdout. No TUI, no session log — just exercises a tool.               |

## Status

Step 5 (tools) done. Step 6 (agent loop) pending.

- Step 1: footer + inline scrollback, raw-mode stdin via `stty`, coroutines + `Channel<Event>` driving input/render loops.
- Step 2: Ktor CIO + kotlinx.serialization for a one-shot non-streaming call to `messages.create`.
- Step 3: SSE streaming over the same CIO engine via `HttpStatement.execute { }` + `ByteReadChannel.readUTF8Line`. A sealed `Delta` ADT (`TextDelta`, `ToolUseStart`, `ToolUseDelta`, `Thinking`, `Stop`, `Ignore`) is produced as a cold `Flow<Delta>`. In the TUI, Enter-with-buffer launches a streaming `Job`; Esc cancels it.
- Step 4: Append-only JSONL at `~/.tinyagent/sessions/<ulid>.jsonl` + sibling `.meta.json` rewritten on clean exit / every 20 entries. Sealed `Entry` class (SessionStart / Message / ToolUse / ToolResult / DelegateStart / DelegateEnd — only the first two emitted today) with kotlinx.serialization polymorphic discriminator on `type`. Crockford base32 ULID. `--resume last` finds the most-recently-modified session file and replays user + assistant messages into the scrollback before opening the live TUI.
- Step 5: Four tools (`read`/`write`/`bash`/`grep`) as `suspend` functions on `Dispatchers.IO`. Sealed `Tool` ADT with per-tool JSON schemas (`Tool.catalogJson()` feeds the Messages API `tools` field at step 6). Unified `ToolResult { content, isError, truncated, originalBytes }`. `bash` caps output at 100 KB / 2000 lines, kills the process tree on timeout (default 120 s). `grep` prefers `rg` for `.gitignore` awareness, falls back to `grep -R`. `--tool-test` flag invokes any tool directly; streaming loop wiring is deferred to step 6.

## Env

- `ANTHROPIC_API_KEY` (coder / planner)
- `GROQ_API_KEY` (explorer)

## Known traps

- GraalVM native-image needs `reflect-config.json` for any reflective dep; kotlinx.serialization's compile-time codegen sidesteps most of that.
- Ktor 3.x SSE got stable OkHttp engine integration in 3.3 (Sep 2025) — pin to 3.3+.
- Groq has no Kotlin SDK; hand-roll the OpenAI `chat.completions` streaming call over Ktor.
- First `nativeCompile` is ~60–90 s; cache in CI.
