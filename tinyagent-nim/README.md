# tinyagent-nim

Nim 2.2 implementation of tinyagent — a minimal AI coding agent. See the
top-level `SPECIFICATION.md` for the shared contract and `JOURNAL.md` for design
notes and tradeoffs.

## Status

**Complete — steps 1–8 implemented.**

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
tinyagent --debug-prompt "hello"           # one-shot to the coder, raw JSON to stderr
tinyagent --prompt "write /tmp/x with hi"  # headless: one turn, `session: <path>` on stderr
tinyagent --resume last --prompt "…"       # headless follow-up turn in an existing session
```

### Interactive keys

- Enter — submit prompt
- Esc — cancel current stream
- Ctrl-D — exit
- `/agent <kind>` — switch active agent
- `/exit` — quit

## Environment

Two wire formats, resolved per agent (first match wins):

| Setting  | Lookup                                                                 |
| -------- | ---------------------------------------------------------------------- |
| provider | `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` → `openai`          |
| model    | `TINYAGENT_<AGENT>_MODEL` → `TINYAGENT_MODEL` → provider default        |

`<AGENT>` is `EXPLORER`, `PLANNER` or `CODER`. Defaults: `openai` →
`gpt-6-luna` for all three; `anthropic` → `claude-haiku-5-5` (explorer),
`claude-opus-5-5` (planner, coder).

- `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` — only the keys for providers some
  agent resolves to are needed; a missing one fails at the first request
  (exit 2 for `--prompt` / `--debug-prompt`).
- `OPENAI_BASE_URL` (default `https://api.openai.com/v1`),
  `ANTHROPIC_BASE_URL` (default `https://api.anthropic.com`). One trailing
  `/` is stripped. Point `OPENAI_BASE_URL` at Groq, OpenRouter, Ollama, … to
  use them.
- `OPENAI_REASONING_EFFORT` — default `none` (required for function tools on
  `gpt-6-luna`); set it to empty to omit the field.
- `TINYAGENT_CONTEXT_WINDOW` — tokens, default `1000000`; sizes the safe
  buffer (30 %) and the footer's budget.

`just` loads the repo-root `.env`.

## Directory layout

```
src/
  tinyagent.nim                 # entrypoint
  tinyagent/
    core.nim                    # sum types, ULID, truncation, content blocks
    tui.nim                     # raw termios + scroll region + footer
    app.nim                     # agent loop + streaming + tool dispatch
    providers.nim               # picks the wire format for a request
    providers/wire.nim          # ProviderKind, ProviderRequest, Delta, SSE reader
    providers/{openai,anthropic}.nim  # body builders + stream parsers
    session/log.nim             # JSONL writer + meta + loader
    tools/{read,write,bash,grep,task,read_history,delegate,registry}.nim
    agents/spec.nim             # AgentSpec + promptRender + staticRead
prompts/{explorer,planner,coder}.md   # embedded via staticRead
```

## Perf

- Cold start: **~4.5 ms** (`tinyagent --help`).
- Binary size: **580 KB** (arm64 macOS, `-d:release -d:lto --opt:speed`).
- Single binary, no runtime dependencies apart from `rg` for the `grep` tool.

## Notable deviations from SPEC

- The interactive REPL still uses raw mode, a scroll region and a redrawn
  4-line footer (step 1 predates the "plain line-based REPL" axiom). The
  terminal is restored on exit and the alternate screen is never used, but it
  is not the plain `readLine` loop the spec now asks for. `--prompt` makes no
  terminal mode changes at all.
- Headless output keeps the ANSI colours used by the TUI.
- A sibling `<ulid>.meta.json` is still written (permitted cache; the JSONL
  stays the source of truth).
- No interactive keybind to re-expand collapsed tool output; `jq` the JSONL.
- Only `/agent` and `/exit` slash commands (deliberately minimal).
- Safe-buffer budget counted in characters (chars/4 ≈ tokens) rather than a
  real tokenizer. Avoids a dependency; close enough in practice.
- `--resume <id>` combines with `--prompt` for a headless follow-up turn.

See `JOURNAL.md` for the longer discussion, LOC breakdown, and the traps I hit
(thread handles can't be returned by value; channels must live in shared
memory; `$` recursion on enum types).

## Known traps avoided

- `std/osproc` `readLine` is 100× slower than C (issue #9975).
- `errorStream` deadlocks under back-pressure.

Bash tool uses `poStdErrToStdOut` + raw `readData` polling + SIGKILL on
timeout — no `readLine`, no separate stderr pipe.
