# tinyagent-nim

Nim 2.2 implementation of tinyagent — a minimal AI coding agent. See the
top-level `SPECIFICATION.md` for the shared contract and `JOURNAL.md` for design
notes and tradeoffs.

## Status

**Complete — steps 1–8 implemented.**

| Step | Feature                                    | Status |
| ---- | ------------------------------------------ | ------ |
| 1    | Hello REPL (plain line loop + status line) | done   |
| 2    | Provider client (`openai`, non-streaming)  | done   |
| 3    | SSE streaming, Ctrl-C cancel               | done   |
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

### Interactive REPL

A plain line loop: a status line (`cwd · agent · model · used/budget`), a
`> ` prompt read with `readLine`, the reply and tool calls streamed inline.
No raw mode, no cursor movement; color only when stdout is a TTY and
`NO_COLOR` is unset or empty.

- Enter — submit the line
- Ctrl-C — while a request or tool runs: cancel it (the `bash` command's
  process group gets SIGTERM, then SIGKILL after 2 s) and return to the
  prompt; at the idle prompt: exit
- Ctrl-D / `/exit` — exit
- `/agent <kind>` — switch active agent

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
  agent resolves to are needed. A missing one exits 2 before anything is
  written in `--prompt` / `--debug-prompt`; interactively it is reported on
  submit, before the user message is logged. Empty counts as unset.
- `OPENAI_BASE_URL` (default `https://api.openai.com/v1`),
  `ANTHROPIC_BASE_URL` (default `https://api.anthropic.com`). One trailing
  `/` is stripped. Point `OPENAI_BASE_URL` at Groq, OpenRouter, Ollama, … to
  use them.
- `OPENAI_REASONING_EFFORT` — default `none` (required for function tools on
  `gpt-6-luna`); set it to empty to omit the field.
- `TINYAGENT_CONTEXT_WINDOW` — tokens, default `1000000`; sizes the safe
  buffer (30 %) and the status line's budget.

`just` loads the repo-root `.env`.

## Directory layout

```
src/
  tinyagent.nim                 # entrypoint
  tinyagent/
    core.nim                    # sum types, ULID, truncation, content blocks
    term.nim                    # TTY/NO_COLOR-gated color + SIGINT handler
    app.nim                     # request rebuild/repair, agent loop, REPL
    providers.nim               # picks the wire format for a request
    providers/wire.nim          # ProviderKind, ProviderRequest, Delta, async SSE reader
    providers/{openai,anthropic}.nim  # body builders + stream parsers
    session/log.nim             # JSONL writer + loader (no sidecar meta)
    tools/{read,write,bash,grep,task,read_history,delegate,registry}.nim
    agents/spec.nim             # AgentSpec + promptRender + staticRead
prompts/{explorer,planner,coder}.md   # embedded via staticRead
```

## Perf

- Cold start: **~4.2 ms** (`tinyagent --help`, hyperfine, release build).
- Binary size: **880 KB** (arm64 macOS, `-d:release -d:lto --opt:speed`; asyncdispatch costs ~300 KB).
- Single binary, no runtime dependencies apart from `rg` for the `grep` tool.

## Notable deviations from SPEC

- Tool output is streamed raw (dimmed on a TTY); there is no head+tail
  collapse or re-expand keybind. `jq` the JSONL.
- Only `/agent` and `/exit` slash commands (deliberately minimal).
- Safe-buffer budget counted in characters (chars/4 ≈ tokens) rather than a
  real tokenizer. Avoids a dependency; close enough in practice.
- No Esc-to-cancel (it needs raw mode); Ctrl-C covers cancel.
- Optional `~/.tinyagent/config.toml` is not read; environment only.

See `JOURNAL.md` for the longer discussion, LOC breakdown, and the traps I hit
(thread handles can't be returned by value; channels must live in shared
memory; `$` recursion on enum types).

## Known traps avoided

- The sync `HttpClient.request` reads the whole body before returning, so
  "streaming" through it shows the reply all at once. The SSE reader uses
  `AsyncHttpClient` on the worker thread and drives the dispatcher in 50 ms
  slices, which also lets Ctrl-C land mid-read.
- `std/osproc` can't create a process group, its `readLine` is 100× slower
  than C (issue #9975) and `errorStream` deadlocks under back-pressure. The
  `bash` tool calls `posix_spawn` directly: `bash -c`, stdin `/dev/null`,
  stdout+stderr on one pipe read with `poll`, `POSIX_SPAWN_SETPGROUP`, group
  kill on timeout/cancel.
