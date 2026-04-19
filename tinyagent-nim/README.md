# tinyagent-nim

Nim 2.2 implementation of tinyagent — a minimal AI coding agent. See the
top-level `SPECIFICATION.md` for the shared contract and `JOURNAL.md` for design
notes and tradeoffs.

## Status

**Complete — steps 1–8 implemented.**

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

- Nim 2.2+, nimble 0.16+
- `rg` (ripgrep) on `$PATH` for the `grep` tool; falls back to `grep -R`.
- OpenSSL available to Nim (`-d:ssl`). Provided by Homebrew `openssl@3`.

No nimble dependencies — stdlib-only.

## Build

```sh
just build          # debug binary at ./tinyagent
just build-release  # -d:release -d:lto --opt:speed
just install        # copy to ~/.local/bin/tinyagent-nim
```

## Run

```sh
tinyagent                                  # new coder session in $PWD
tinyagent --agent planner                  # start in planner
tinyagent --resume last                    # resume most recent session
tinyagent --resume 01K...Z                 # resume by ULID
tinyagent --debug-prompt "hello"           # one-shot, dump raw JSON to stderr
tinyagent --batch "write /tmp/x with hi"   # headless (one turn, no TUI)
```

### Interactive keys

- Enter — submit prompt
- Esc — cancel current stream
- Ctrl-D — exit
- `/agent <kind>` — switch active agent
- `/exit` — quit

## Environment

- `ANTHROPIC_API_KEY` — Claude models (coder + planner).
- `GROQ_API_KEY` — Groq hosted Llama (explorer).

## Directory layout

```
src/
  tinyagent.nim                 # entrypoint
  tinyagent/
    core.nim                    # sum types, ULID, truncation, content blocks
    tui.nim                     # raw termios + scroll region + footer
    app.nim                     # agent loop + streaming + tool dispatch
    providers/{anthropic,groq}.nim
    session/log.nim             # JSONL writer + meta + loader
    tools/{read,write,bash,grep,task,read_history,delegate,registry}.nim
    agents/spec.nim             # AgentSpec + promptRender + staticRead
prompts/{explorer,planner,coder}.md   # embedded via staticRead
```

## Perf

- Cold start: **~4.5 ms** (`tinyagent --help`).
- Binary size: **549 KB** (arm64 macOS, `-d:release -d:lto --opt:speed`).
- Single binary, no runtime dependencies apart from `rg` for the `grep` tool.

## Deviations from spec

- No interactive keybind to re-expand collapsed tool output; streaming inline
  - JSONL grep covers the current workflow.
- Only `/agent` and `/exit` slash commands (deliberately minimal).
- Safe-buffer budget counted in characters (chars/4 ≈ tokens) rather than a
  real tokenizer. Avoids a dependency; close enough in practice.

See `JOURNAL.md` for the longer discussion, LOC breakdown, and the traps I hit
(thread handles can't be returned by value; channels must live in shared
memory; `$` recursion on enum types).

## Known traps avoided

- `std/osproc` `readLine` is 100× slower than C (issue #9975).
- `errorStream` deadlocks under back-pressure.

Bash tool uses `poStdErrToStdOut` + raw `readData` polling + SIGKILL on
timeout — no `readLine`, no separate stderr pipe.
