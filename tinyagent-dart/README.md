# tinyagent-dart

Dart 3.11 implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Status

Full v1 surface is implemented in code:

| Step | Feature                                    | Status |
| ---- | ------------------------------------------ | ------ |
| 1    | Hello TUI (inline footer + scrollback)     | done   |
| 2    | Provider client (Anthropic, non-streaming) | done   |
| 3    | SSE streaming, Esc-cancel                  | done   |
| 4    | JSONL session log + `--resume`             | done   |
| 5    | Tools: `read` / `write` / `bash` / `grep`  | done   |
| 6    | Agent loop (tool_use → execute → continue) | done   |
| 7    | Second agent (Groq explorer) + `delegate`  | done   |
| 8    | `read_history` + safe buffer + planner     | done   |

## Toolchain

- Dart SDK 3.11+
- No third-party package dependencies
- `rg` on `$PATH` for the `grep` tool; falls back to `grep -R`

## Build

```sh
just build          # debug AOT binary at ./build/debug/tinyagent-dart
just build-release  # optimized AOT binary at ./build/release/tinyagent-dart
just install        # copy to ~/.local/bin/tinyagent-dart
```

## Run

```sh
tinyagent-dart
tinyagent-dart --agent planner
tinyagent-dart --resume last
tinyagent-dart --resume 01K...Z
tinyagent-dart --debug-prompt "hello"
tinyagent-dart --batch "create /tmp/x with hi"
```

### Interactive keys

- Enter — submit prompt
- Esc — cancel current stream
- Ctrl-D — exit
- `/agent <kind>` — switch active agent
- `/exit` — quit

## Environment

- `ANTHROPIC_API_KEY` — Claude models (coder + planner)
- `GROQ_API_KEY` — Groq-hosted Llama (explorer)

## Layout

```text
bin/tinyagent.dart     CLI + agent loop + interactive runtime
lib/src/core.dart      core types, content blocks, ULID, truncation helpers
lib/src/session.dart   JSONL session log + meta + resume helpers
lib/src/providers.dart Anthropic + Groq clients and SSE decoding
lib/src/tools.dart     tool registry + all seven tools
lib/src/tui.dart       inline footer TUI with raw stdin
lib/src/agents.dart    agent specs + prompt rendering
prompts/*.md           shared prompt sources
```

## Notable deviations from SPEC

- Tool output is emitted inline while `bash` runs, but there is no interactive re-expand control for collapsed tool output.
- Safe-buffer budgeting uses serialized JSON character count as a token proxy instead of a tokenizer round-trip.
