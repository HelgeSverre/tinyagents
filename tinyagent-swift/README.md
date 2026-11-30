# tinyagent-swift

Swift implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- Swift 6.2+, SwiftPM, zero third-party dependencies.
- Terminal: a plain line REPL: `readLine()`, `print`, and a `DispatchSource` for SIGINT. No termios, no raw mode, no cursor movement.
- HTTP/SSE: `URLSession` + `.bytes(for:)` with a ~40 LOC hand-rolled SSE line reader. No provider SDKs.
- Providers: `Providers.swift` has one `Provider` protocol (`urlRequest` + `decodeStream`, with `stream`/`complete` shared in a protocol extension), two conforming structs (`OpenAIProvider`, `AnthropicProvider`) and one `ProviderDelta` stream type.
- Prompts: `prompts/*.md` are compiled in. The `EmbedPrompts` build-tool plugin (`Plugins/EmbedPrompts`) runs the `embed-prompts` generator (`Sources/embed-prompts`), which writes `EmbeddedPrompts.swift` (escaped string constants) into the build directory. No resource bundle and no `Bundle.module`, so the release binary is self-contained.
- JSON: hand-rolled JSONL lines (stable key order) + `JSONSerialization` for reading; `Codable` for tool schemas.
- Subprocess: `posix_spawn` for `bash` (own process group, stdin `/dev/null`); Foundation `Process` for `rg`/`git`.

Sources (`Sources/tinyagent-swift/`): `main.swift` (CLI, one-shot runners, REPL), `Providers.swift`, `Session.swift` (ULID, timestamps, JSONL), `Tools.swift`, `Config.swift` (env, key check, prompt rendering), `AgentHarness.swift` (`--agent-prompt`).

## Build

```sh
just build          # debug
just build-release  # optimized
just dev            # build + run
```

## Status

Steps 1–5 done: plain line REPL, both wire formats (`openai` default, `anthropic`) with per-agent provider/model resolution, SSE streaming with SIGINT cancel, JSONL session log with cross-provider `--resume`, and the `read` / `write` / `bash` / `grep` tools. Steps 6–8 (agent loop + `--prompt`, `delegate` + explorer, `read_history` + safe buffer + planner + `task_*`) are pending.

## Usage

`tinyagent-swift` with no flags starts the REPL as the coder. Each turn prints a status line (`<cwd> · coder · <model> · <used>/<budget>`), then a `> ` prompt read with `readLine()`, and streams the reply to stdout after `[coder] `. The REPL sends the rendered coder system prompt but no tools (tool execution is step 6). Keys are checked on the first submit, and the session file is created then too, so an idle start-and-quit writes nothing. Ctrl-C during a reply cancels the stream (`[cancelled]`) and returns to the prompt. Ctrl-C at the idle prompt, Ctrl-D/EOF or `/exit` exits 0. Color (SGR only) is used only when stdout is a TTY and `NO_COLOR` is unset or empty. Stdin may be a pipe: `printf 'say hi\n' | tinyagent-swift` runs one turn and exits at EOF.

## Flags

Unknown flags exit 2 with usage. Exit codes everywhere: 0 success, 1 runtime failure, 2 usage/config error (unknown flag or provider, bad `TINYAGENT_CONTEXT_WINDOW`, missing key, no session to resume).

- `--resume <id|last>`: reopen a session by ULID, or the most recently modified one (a bare `--resume` means `last`). The process moves to the `cwd` from the `session_start` line, replays prior messages as `> …` / `[<agent>] …` lines plus a `--- resumed session <id> ---` separator, then runs the REPL. Replay needs no keys and writes nothing: `--resume last </dev/null` replays and exits 0. The status line's usage is derived from the newest logged `usage`. New entries append to the same file. Each submit rebuilds the request from the JSONL (repairs per SPEC: agent filter, delegate ranges dropped, standalone `tool_use` skipped, duplicate call ids, orphaned results, synthetic `[tool call interrupted: no result recorded]`), so a session resumes on either provider.
- `--debug-prompt "<text>"`: one non-streaming request to the coder's resolved provider/model, with the rendered coder system prompt, the user text and the tool schemas, at `max_tokens` 1024. Prints the raw response JSON to stderr. Writes no session file. Exit 0 / 1 (HTTP or transport error, shows `error.message`) / 2 (missing key).
- `--stream-prompt "<text>" [--resume <id|last>]`: one streamed turn without tools, with the coder system prompt. Prints `session: <path>`, `[ttfb] <ms>ms` and `[usage] input=… output=… cache_read=…` to stderr, and the `[user] <prompt>` header plus text deltas to stdout. Keys are checked before the session file is created or appended to. A provider error exits 1 and logs no assistant message. A non-`end_turn` stop exits 1.
- `--agent-prompt "<text>"`: pre-step-6 harness. One coder turn through a minimal tool loop (the four tools, at most 10 round-trips), text to stdout, tool markers to stderr. Writes entries in SPEC order: assistant `message` → standalone `tool_use` → `tool_result`, all tagged `agent`. The step-6 loop and `--prompt` will replace it.
- `--tool-test <name> '<json-args>'`: runs one tool directly and prints the `ToolResult` as one JSON line: `{"content":"…","is_error":false,"truncated":false,"original_bytes":N}`. Exit 0 whenever the tool ran (even with `is_error:true`), 2 on bad JSON, unknown tool or missing args. Ctrl-C kills the command's process group. Example: `tinyagent-swift --tool-test bash '{"command":"ls"}'`.
- `--help`: usage, exit 0.

`--smoke` and `--no-tui` were removed. They existed to exercise the raw-mode renderer without a TTY. The REPL now works on piped stdin, so `printf 'hi\n' | tinyagent-swift` and `--help` (cold start) cover them.

## Env

Loaded from the repo-root `.env` by `just` (`set dotenv-load`). Full contract: `../SPECIFICATION.md` → Providers.

- `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` — checked at the first request (before anything is written) for every provider any agent resolves to. Missing → exit 2 naming the variable.
- `TINYAGENT_CONTEXT_WINDOW` — tokens, default `1000000`; the status line's budget. Non-integer → exit 2.
- `NO_COLOR` — any non-empty value disables color.
- Empty values count as unset everywhere except `OPENAI_REASONING_EFFORT`.
- `TINYAGENT_PROVIDER` / `TINYAGENT_<AGENT>_PROVIDER` — `openai` (default) | `anthropic`. Unknown value → startup error, exit 2.
- `TINYAGENT_MODEL` / `TINYAGENT_<AGENT>_MODEL` — defaults: openai `gpt-6-luna` for all agents; anthropic `claude-haiku-5-5` (explorer), `claude-opus-5-5` (planner, coder).
- `OPENAI_BASE_URL` (default `https://api.openai.com/v1`), `ANTHROPIC_BASE_URL` (default `https://api.anthropic.com`) — one trailing `/` stripped.
- `OPENAI_REASONING_EFFORT` — default `none` (required for function tools on `gpt-6-luna`); set empty to omit the field.

## Notable deviations from SPEC

- `~/.tinyagent/config.toml` is not read.
- `--prompt` and `--agent` are not implemented (step 6/7). `--stream-prompt` / `--agent-prompt` are the stand-ins.
- `{{tools}}` lists only the four implemented tools. `read_history`, `task_*` and `delegate` arrive with steps 7–8. `{{task}}` always renders `none`.
- The REPL and `--stream-prompt` do not execute tools. When a resumed history holds tool blocks they send `tools` (Anthropic requires it), and any tool call the model makes in reply is not logged.
- `TINYAGENT_CONTEXT_WINDOW` only sizes the status line's budget. There is no safe buffer until step 8.

## Known traps

- `gpt-6-luna` 400s on Chat Completions with function tools unless `reasoning_effort` is `"none"` — verified (`OPENAI_REASONING_EFFORT=` reproduces it).
- SwiftPM resources (`Bundle.module`) ship as a separate `.bundle` next to the binary, so they don't give a single artifact. Prompts go through a build-tool plugin instead.
- Linux static binaries (via the Static Linux SDK) are ~2–3× larger than the equivalent Rust/Go output.
- macOS binaries stay dynamic against `libsystem.dylib` — `-c release` does not produce a fully static mach-O.
- A process that ignores SIGINT passes that to its children across `exec`. The REPL ignores SIGINT (the dispatch source handles it), so `bash` spawns with `POSIX_SPAWN_SETSIGDEF` to restore default dispositions.
- With stdin not a TTY and no path argument, `rg` searches stdin. The `grep` tool always passes a path (default `.`).
