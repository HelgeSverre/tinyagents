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
- Providers: no SDKs. Both wire formats (OpenAI Chat Completions, Anthropic Messages) are hand-rolled over Ktor CIO with one shared SSE line reader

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
| `--debug-prompt "<text>"`         | One non-streaming request (with tools) to the coder's resolved provider/model. Raw JSON to stderr. Exit 0 / 1 (HTTP/transport) / 2 (missing key).                     |
| `--stream-prompt "<text>"`        | Streaming request (no tools) to the coder's provider. Text deltas to stdout (flushed per chunk), `[usage] input=N output=M` to stderr.                                |
| `--prompt "<text>"`               | Headless turn through the full agent loop. `session: <path>` + `[tool]` / `[usage]` lines on stderr, text on stdout. Exit 0 on `end_turn`, 1 on error, 2 on missing key. Composes with `--resume <id>` and `--agent <kind>`. `--agent-prompt` is an alias. |
| `--agent <kind>`                  | `explorer` / `planner` / `coder` (default). Picks the agent's provider, model and toolset.                                                                            |
| `--resume <id>` / `--resume last` | Reopen an existing session (`~/.tinyagent/sessions/<ulid>.jsonl`). Prior user + assistant messages replay into the scrollback, then the TUI appends to the same file. |
| `--tool-test <name> <json-args>`  | Step 5: invoke one of `read`/`write`/`bash`/`grep` and print the `ToolResult` as pretty JSON to stdout. No TUI, no session log — just exercises a tool.               |

## Status

Step 6 (agent loop) done, on both wire formats. Steps 7–8 pending, except the provider half of step 7 (the `anthropic` wire format + per-agent resolution), which landed early with the 2026-11-30 spec change.

- Step 1: footer + inline scrollback, raw-mode stdin via `stty`, coroutines + `Channel<Event>` driving input/render loops.
- Step 2: Ktor CIO + kotlinx.serialization for a one-shot non-streaming call. Since 2026-11-30 `Provider` is a sealed class with two implementations, `Provider.OpenAi` (default, `POST {OPENAI_BASE_URL}/chat/completions`) and `Provider.Anthropic` (`POST {ANTHROPIC_BASE_URL}/v1/messages`), both producing the same `Flow<Delta>`.
- Step 3: SSE streaming over the same CIO engine via `HttpStatement.execute { }` + `ByteReadChannel.readUTF8Line`. A sealed `Delta` ADT (`TextDelta`, `ToolUseStart`, `ToolUseDelta`, `Thinking`, `Stop`, `Ignore`) is produced as a cold `Flow<Delta>`. In the TUI, Enter-with-buffer launches a streaming `Job`; Esc cancels it.
- Step 4: Append-only JSONL at `~/.tinyagent/sessions/<ulid>.jsonl` + sibling `.meta.json` rewritten on clean exit / every 20 entries. Sealed `Entry` class (SessionStart / Message / ToolUse / ToolResult / DelegateStart / DelegateEnd — only the first two emitted today) with kotlinx.serialization polymorphic discriminator on `type`. Crockford base32 ULID. `--resume last` finds the most-recently-modified session file and replays user + assistant messages into the scrollback before opening the live TUI.
- Step 5: Four tools (`read`/`write`/`bash`/`grep`) as `suspend` functions on `Dispatchers.IO`. Sealed `Tool` ADT with per-tool JSON schemas (`Tool.catalogJson()` feeds the Messages API `tools` field at step 6). Unified `ToolResult { content, isError, truncated, originalBytes }`. `bash` caps output at 100 KB / 2000 lines, kills the process tree on timeout (default 120 s). `grep` prefers `rg` for `.gitignore` awareness, falls back to `grep -R`. `--tool-test` flag invokes any tool directly.
- Step 6: `runAgentLoop` is a `suspend fun` that collects one `Flow<Delta>` per turn, executes every `ToolUseStop` serially after `Stop`, logs `tool_use` + `tool_result` entries, and re-POSTs until `end_turn` (max 10 turns). History is seeded from the session log (`historyFor`), so `--resume` continues the conversation, including on the other provider. The JSONL always stores Anthropic-shaped blocks; `Provider.OpenAi` converts to `tool_calls` / `role:"tool"` messages on request build.

## Env

All read from the environment (`just` loads the repo-root `.env`). Full contract: `../SPECIFICATION.md` → Providers.

| Variable                                                | Default                     | Notes                                                                 |
| ------------------------------------------------------- | --------------------------- | --------------------------------------------------------------------- |
| `TINYAGENT_<AGENT>_PROVIDER` / `TINYAGENT_PROVIDER`     | `openai`                    | `openai` or `anthropic`. Anything else exits 2 at startup.            |
| `TINYAGENT_<AGENT>_MODEL` / `TINYAGENT_MODEL`           | provider default            | openai: `gpt-6-luna`; anthropic: explorer `claude-haiku-5-5`, planner/coder `claude-opus-5-5` |
| `OPENAI_API_KEY` / `ANTHROPIC_API_KEY`                  | none                        | Read at the first request, only for the provider in use.              |
| `OPENAI_BASE_URL`                                       | `https://api.openai.com/v1` | One trailing `/` is stripped.                                         |
| `ANTHROPIC_BASE_URL`                                    | `https://api.anthropic.com` | One trailing `/` is stripped.                                         |
| `OPENAI_REASONING_EFFORT`                               | `none`                      | Set to empty to omit the field (non-OpenAI servers).                  |

`<AGENT>` is `EXPLORER`, `PLANNER` or `CODER`. Empty provider/model variables count as unset.

## Notable deviations from SPEC

- No system prompt is sent yet: `prompts/*.md` are not embedded, so requests go out without `system` (step 8 territory with the task snapshot + history manifest).
- `TINYAGENT_CONTEXT_WINDOW` and `~/.tinyagent/config.toml` are not read; the footer budget is a fixed 1M.
- The JSONL `tool_use` entry carries an extra `agent` field.
- A sibling `.meta.json` is still written (permitted as a cache; the log is the source of truth for history).
- Anthropic `max_tokens` is 32000 when streaming and 1024 for the non-streaming `--debug-prompt` (the API rejects large non-streaming `max_tokens`). OpenAI always sends `max_completion_tokens: 32000`.
- The interactive UI is still the step-1 raw-mode footer TUI, not the plain line REPL the current spec describes.

## Known traps

- GraalVM native-image needs `reflect-config.json` for any reflective dep; kotlinx.serialization's compile-time codegen sidesteps most of that.
- Ktor 3.x SSE got stable OkHttp engine integration in 3.3 (Sep 2025) — pin to 3.3+.
- `gpt-6-luna` rejects function tools unless `reasoning_effort` is `"none"`, and rejects `max_tokens` (use `max_completion_tokens`). Both are 400s.
- OpenAI sends `usage` in a final chunk with empty `choices`, after the `finish_reason` chunk, so `Stop` is emitted only at `data: [DONE]`.
- First `nativeCompile` is ~60–90 s; cache in CI.
