# tinyagent-swift

Swift implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- Swift 6.2+, SwiftPM
- TUI: step 1 is dep-free (`termios` + ANSI escapes + raw `FileHandle.standardInput`). [TauTUI](https://github.com/steipete/TauTUI) is the tentative pick for later steps (3/6) once the footer mechanics are proven.
- HTTP/SSE: `URLSession` + `.bytes(for:)` with a ~40 LOC hand-rolled SSE line reader. No provider SDKs.
- Providers: `Sources/tinyagent-swift/Providers.swift` — one `Provider` protocol (`urlRequest` + `decodeStream`; `stream`/`complete` shared in a protocol extension), two conforming structs (`OpenAIProvider`, `AnthropicProvider`), one `ProviderDelta` stream type.
- JSON: hand-rolled JSONL lines (stable key order) + `JSONSerialization` for reading; `Codable` for tool schemas
- Subprocess: Foundation `Process` (zero third-party deps)

## Build

```sh
just build          # debug
just build-release  # optimized
just dev            # build + run
```

## Status

Step 5 (tools: `read`, `write`, `bash`, `grep` + `--tool-test` harness) done. Step 6 (agent loop wiring) pending.

Provider layer follows the current SPEC (2026-11-30): both wire formats (`openai` default, `anthropic`), per-agent provider/model resolution, provider-neutral JSONL with cross-provider `--resume`. The step-7 `delegate` / explorer wiring is not done.

## Flags

- `--debug-prompt "<text>"` — non-streaming one-shot to the **coder's** resolved provider/model, with the tool schemas, prints the raw response JSON to stderr, exits 0. Exits 2 if the resolved provider's key is unset (the message names the variable), 1 on HTTP/transport failure (shows `error.message`). Wins over `--smoke` when both are passed. Does **not** create a session file (dumping the raw response is the whole point; a session file would be noise).
- `--stream-prompt "<text>"` — streaming one-shot to the coder's resolved provider: prints `session: <path>` to stderr, the `[user] <prompt>` header, then each text delta to stdout as it arrives. At end of stream, prints `[usage] input=<n> output=<m> cache_read=<k>` to stderr and exits 0. With `--resume <id|last>` it appends to that session and sends the whole prior conversation, converted to the active provider's wire format (works across providers). `[ttfb] <ms>ms` is also logged to stderr at first chunk. Same exit codes as `--debug-prompt` (2 for missing key, 1 for HTTP/transport/parse error). Writes a full session file (`session_start` + user + assistant message) to `~/.tinyagent/sessions/` so the one-shot is visible to `jq` and `--resume`.
- `--tool-test <name> '<json-args>'` — step-5 verification harness. Invokes one tool directly (not via the agent loop) and prints the `ToolResult` as a single JSON line on stdout: `{"content":"…","is_error":false,"truncated":false,"original_bytes":N}`. Tools: `read`, `write`, `bash`, `grep`. Exit 0 on successful invocation (even if `is_error:true` inside the result — that's a tool outcome, not a runner failure). Exit 2 on parse or usage errors. Example: `tinyagent-swift --tool-test bash '{"command":"ls"}'`.
- `--resume <id>` / `--resume last` — reopen an existing session by ULID (or the most recently-modified one). Prior messages replay into the scrollback as `> …` (user) and `[<agent>] …` (assistant) lines, followed by a `--- resumed session <id> ---` separator, before the live TUI takes over. With `--smoke` or a non-TTY stdin, the replay is printed plainly and the process exits (no keys needed, session file untouched). New entries append to the same JSONL file; each TUI submit sends the full conversation rebuilt from the JSONL. No new `session_start` entry is written. If a sibling `<id>.meta.json` exists, `tokens` / `created_at` are restored; agent/model are the freshly resolved ones.
- `--agent-prompt "<text>"` — pre-step-6 harness: one user turn through the tool loop (coder, 4 tools), text to stdout, tool markers to stderr.
- `--smoke` — runs the render code path with stdin read as a plain buffer (no termios, no raw mode). Used for non-interactive smoke tests in CI / pipes. Example: `printf 'hi\x04' | tinyagent-swift --smoke`.
- `--no-tui` — prints the welcome line and exits. Useful for cold-start timing.

## Env

Loaded from the repo-root `.env` by `just` (`set dotenv-load`). Full contract: `../SPECIFICATION.md` → Providers.

- `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` — read only for a provider some request actually uses, at that request.
- `TINYAGENT_PROVIDER` / `TINYAGENT_<AGENT>_PROVIDER` — `openai` (default) | `anthropic`. Unknown value → startup error, exit 2.
- `TINYAGENT_MODEL` / `TINYAGENT_<AGENT>_MODEL` — defaults: openai `gpt-6-luna` for all agents; anthropic `claude-haiku-5-5` (explorer), `claude-opus-5-5` (planner, coder).
- `OPENAI_BASE_URL` (default `https://api.openai.com/v1`), `ANTHROPIC_BASE_URL` (default `https://api.anthropic.com`) — one trailing `/` stripped.
- `OPENAI_REASONING_EFFORT` — default `none` (required for function tools on `gpt-6-luna`); set empty to omit the field.

## Notable deviations from SPEC

- `TINYAGENT_CONTEXT_WINDOW` and `~/.tinyagent/config.toml` are not read yet (no safe buffer until step 8; status budget is fixed at 1M).
- Prompts are still read from disk at runtime by the `--agent-prompt` harness (not embedded) — step 6 work.
- `--prompt` (spec headless entrypoint) not implemented; `--stream-prompt` / `--agent-prompt` are the pre-step-6 stand-ins.
- `--debug-prompt` sends only the user text + tool schemas (no system prompt) and `max_completion_tokens`/`max_tokens` of 1024; normal requests use 32000.
- A sibling `.meta.json` is still written as a cache (SPEC permits it; never read for agent/model).

## Known traps

- `gpt-6-luna` 400s on Chat Completions with function tools unless `reasoning_effort` is `"none"` — verified (`OPENAI_REASONING_EFFORT=` reproduces it).
- Linux static binaries (via the Static Linux SDK) are ~2–3× larger than the equivalent Rust/Go output.
- macOS binaries stay dynamic against `libsystem.dylib` — `-c release` does not produce a fully static mach-O.
- TauTUI is young — spike the cursor-reposition recipe on Warp/Ghostty/iTerm before step 2.
