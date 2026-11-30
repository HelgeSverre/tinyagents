# tinyagent-dart

Dart 3.11 implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Status

Full v1 surface is implemented in code:

| Step | Feature                                    | Status |
| ---- | ------------------------------------------ | ------ |
| 1    | Hello REPL (plain line loop + status line) | done   |
| 2    | Provider client (`openai`, non-streaming)  | done   |
| 3    | SSE streaming, Ctrl-C (SIGINT) cancel      | done   |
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
tinyagent-dart --resume last --prompt "what file did you create?"
```

Unknown flags and stray arguments exit 2, as does `--resume` with no matching session. `--prompt` exits 0 on `end_turn`, 1 on any other ending (provider error, `max_tokens`, `loop_cap` after 50 round-trips, cancel), 2 on a missing key.

### Interactive

A plain line REPL: a status line (`cwd · agent · model · used/budget`), then a `> ` prompt read with a blocking line read. No raw mode, no footer, no escape sequences except color, and color only when stdout is a TTY and `NO_COLOR` is unset or empty.

- Enter — submit prompt
- Ctrl-C — cancel the in-flight request or tool (kills the `bash` process group) and return to the prompt; at the idle prompt it exits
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
| `OPENAI_API_KEY` / `ANTHROPIC_API_KEY`       | none; checked for every resolved provider before the first request and before anything is written, exit 2 if missing |
| `OPENAI_BASE_URL`                            | `https://api.openai.com/v1` |
| `ANTHROPIC_BASE_URL`                         | `https://api.anthropic.com` |
| `OPENAI_REASONING_EFFORT`                    | `none`; set empty to omit the field |
| `TINYAGENT_CONTEXT_WINDOW`                   | `1000000`                   |

Provider defaults: `openai` runs `gpt-6-luna` for all three agents; `anthropic` runs `claude-haiku-5-5` for explorer and `claude-opus-5-5` for planner and coder. `just` recipes load the repo-root `.env`.

## Layout

```text
bin/tinyagent.dart     sealed Cli parse, --prompt / --debug-prompt, line REPL
lib/src/loop.dart      request rebuild + repair, safe buffer, stream loop, agent turn
lib/src/core.dart      core types, content blocks, ULID, timestamps, truncation
lib/src/session.dart   JSONL session log (lazy create, resume derived from the log)
lib/src/providers.dart sealed Provider (openai / anthropic), Delta, SSE decoders
lib/src/tools.dart     tool registry + all seven tools (bash in its own process group)
lib/src/term.dart      color gating + status line
lib/src/agents.dart    per-agent provider/model resolution, key check, prompt rendering
prompts/*.md           shared prompt sources
```

## Notable deviations from SPEC

- Safe-buffer budgeting uses serialized JSON character count (÷4) as a token proxy instead of a tokenizer round-trip.
- Repair rule 5 (merge consecutive same-role messages, results first) runs for both providers, not only Anthropic; the OpenAI converter then splits the merged message back into `tool` messages followed by user text, so the wire result is the same.
- When an assistant turn has several tool calls, entries are written `tool_use → tool_result` per call, not all `tool_use` entries first.
- SIGINT at the idle prompt uses the default disposition (the process dies with status 130) rather than a handler that exits 0: the prompt is a blocking `readLineSync`, so no Dart handler can run there.
- Esc-to-cancel is not implemented (needs raw mode; optional in the spec).
