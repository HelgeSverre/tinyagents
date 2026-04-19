# tinyagent-swift

Swift implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- Swift 6.2+, SwiftPM
- TUI: step 1 is dep-free (`termios` + ANSI escapes + raw `FileHandle.standardInput`). [TauTUI](https://github.com/steipete/TauTUI) is the tentative pick for later steps (3/6) once the footer mechanics are proven.
- HTTP/SSE: `URLSession` + `.bytes(for:)` with a ~50 LOC hand-rolled SSE parser
- JSON: `Foundation.Codable` (JSONL = `JSONDecoder` per line)
- Subprocess: [swift-subprocess](https://github.com/swiftlang/swift-subprocess) (official swiftlang)
- Anthropic SDK: [SwiftAnthropic](https://github.com/jamesrochabrun/SwiftAnthropic) (no first-party); Groq via reused URLSession client

## Build

```sh
just build          # debug
just build-release  # optimized
just dev            # build + run
```

## Status

Step 5 (tools: `read`, `write`, `bash`, `grep` + `--tool-test` harness) done. Step 6 (agent loop wiring) pending.

## Flags

- `--debug-prompt "<text>"` — non-streaming one-shot: POSTs to `v1/messages` (`claude-opus-4-5`, `max_tokens: 256`), prints the raw response JSON to stderr, exits 0. Exits 2 if `ANTHROPIC_API_KEY` is unset, 1 on HTTP/transport failure. Wins over `--smoke` when both are passed. Does **not** create a session file (dumping the raw response is the whole point; a session file would be noise).
- `--stream-prompt "<text>"` — streaming one-shot: POSTs with `"stream": true`, parses SSE, prints the `[user] <prompt>` header then each `text_delta` chunk to stdout as it arrives. On `message_stop`, prints `[usage] input=<n> output=<m>` to stderr and exits 0. `[ttfb] <ms>ms` is also logged to stderr at first chunk. Same exit codes as `--debug-prompt` (2 for missing key, 1 for HTTP/transport/parse error). Writes a full session file (`session_start` + user + assistant message) to `~/.tinyagent/sessions/` so the one-shot is visible to `jq` and `--resume`.
- `--tool-test <name> '<json-args>'` — step-5 verification harness. Invokes one tool directly (not via the agent loop) and prints the `ToolResult` as a single JSON line on stdout: `{"content":"…","is_error":false,"truncated":false,"original_bytes":N}`. Tools: `read`, `write`, `bash`, `grep`. Exit 0 on successful invocation (even if `is_error:true` inside the result — that's a tool outcome, not a runner failure). Exit 2 on parse or usage errors. Example: `tinyagent-swift --tool-test bash '{"command":"ls"}'`.
- `--resume <id>` / `--resume last` — reopen an existing session by ULID (or the most recently-modified one). Prior messages replay into the scrollback as `> …` (user) and `[coder] …` (assistant) lines, followed by a `--- resumed session <id> ---` separator, before the live TUI takes over. New entries append to the same JSONL file. No new `session_start` entry is written. If a sibling `<id>.meta.json` exists, `last_agent` / `last_model` / `tokens` are restored into the in-memory meta.
- `--smoke` — runs the render code path with stdin read as a plain buffer (no termios, no raw mode). Used for non-interactive smoke tests in CI / pipes. Example: `printf 'hi\x04' | tinyagent-swift --smoke`.
- `--no-tui` — prints the welcome line and exits. Useful for cold-start timing.

## Env

- `ANTHROPIC_API_KEY` (coder / planner)
- `GROQ_API_KEY` (explorer)

## Known traps

- No official Anthropic Swift SDK; rely on the community SwiftAnthropic package or hand-roll.
- Linux static binaries (via the Static Linux SDK) are ~2–3× larger than the equivalent Rust/Go output.
- macOS binaries stay dynamic against `libsystem.dylib` — `-c release` does not produce a fully static mach-O.
- TauTUI is young — spike the cursor-reposition recipe on Warp/Ghostty/iTerm before step 2.
