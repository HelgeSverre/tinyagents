# tinyagent-dart

Dart 3.11 implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Status

Full v1 surface is implemented in code:

| Step | Feature                                    | Status |
| ---- | ------------------------------------------ | ------ |
| 1    | Hello TUI (inline footer + scrollback)     | done   |
| 2    | Provider client (`openai`, non-streaming)  | done   |
| 3    | SSE streaming, Esc-cancel                  | done   |
| 4    | JSONL session log + `--resume`             | done   |
| 5    | Tools: `read` / `write` / `bash` / `grep`  | done   |
| 6    | Agent loop (tool_use → execute → continue) | done   |
| 7    | `anthropic` wire format + `delegate`       | done   |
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
tinyagent-dart --prompt "create /tmp/x with hi" [--agent explorer]
```

### Interactive keys

- Enter — submit prompt
- Esc — cancel current stream
- Ctrl-D — exit
- `/agent <kind>` — switch active agent
- `/exit` — quit

## Environment

Two wire formats, `openai` (Chat Completions, default) and `anthropic` (Messages). Anything else that speaks one of them (Groq, OpenRouter, Ollama, ...) is reached through its base URL.

| Variable                                     | Default                     |
| -------------------------------------------- | --------------------------- |
| `TINYAGENT_PROVIDER`                         | `openai`                    |
| `TINYAGENT_MODEL`                            | provider default per agent  |
| `TINYAGENT_<EXPLORER\|PLANNER\|CODER>_PROVIDER` | `TINYAGENT_PROVIDER`        |
| `TINYAGENT_<EXPLORER\|PLANNER\|CODER>_MODEL`    | `TINYAGENT_MODEL`           |
| `OPENAI_API_KEY` / `ANTHROPIC_API_KEY`       | none; checked at first request, exit 2 if missing |
| `OPENAI_BASE_URL`                            | `https://api.openai.com/v1` |
| `ANTHROPIC_BASE_URL`                         | `https://api.anthropic.com` |
| `OPENAI_REASONING_EFFORT`                    | `none`; set empty to omit the field |
| `TINYAGENT_CONTEXT_WINDOW`                   | `1000000`                   |

Provider defaults: `openai` runs `gpt-6-luna` for all three agents; `anthropic` runs `claude-haiku-5-5` for explorer and `claude-opus-5-5` for planner and coder. `just` recipes load the repo-root `.env`.

## Layout

```text
bin/tinyagent.dart     CLI + agent loop + interactive runtime
lib/src/core.dart      core types, content blocks, ULID, truncation helpers
lib/src/session.dart   JSONL session log + meta + resume helpers
lib/src/providers.dart sealed Provider (openai / anthropic), Delta, SSE decoders
lib/src/tools.dart     tool registry + all seven tools
lib/src/tui.dart       inline footer TUI with raw stdin
lib/src/agents.dart    per-agent provider/model resolution + prompt rendering
prompts/*.md           shared prompt sources
```

## Notable deviations from SPEC

- Tool output is emitted inline while `bash` runs, but there is no interactive re-expand control for collapsed tool output.
- Safe-buffer budgeting uses serialized JSON character count as a token proxy instead of a tokenizer round-trip.
- The interactive REPL keeps its inline footer, which puts stdin in raw mode and uses a scroll region. `--prompt` and `--debug-prompt` never touch the terminal.
- A `<ulid>.meta.json` cache is written next to each session log (the spec permits it; the JSONL stays the source of truth).
- `--batch` is still accepted as an alias for `--prompt`.
- `--prompt` exits 1 for any stop other than `end_turn` (provider error, `max_tokens`, the 24-iteration loop guard). The spec only names `end_turn` (0) and provider/transport errors (1).
