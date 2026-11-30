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
tinyagent --agent planner                  # a planner session (the agent is fixed for its life)
tinyagent --resume last                    # resume most recent session, with its original agent
tinyagent --resume 01K...Z                 # resume by ULID (chdirs into its session_start cwd)
tinyagent --debug-prompt "hello"           # one-shot to the coder, raw JSON to stderr
tinyagent --prompt "write /tmp/x with hi"  # headless: one turn, `session: <path>` on stderr
tinyagent --resume last --prompt "…"       # headless follow-up turn in an existing session
```

`--resume` together with an `--agent` that differs from the session's agent
is a usage error (exit 2). Exit codes: 0 ok, 1 runtime failure or a
non-`end_turn` ending, 2 usage/configuration error.

### Interactive REPL

The status line (`cwd · agent · model · used/budget`, numbers as `1.2k` /
`1M`) is always the first line, then a `> ` prompt. The reply and tool calls
stream inline in the spec's transcript format (`[coder] …`,
`  ⊙ bash(ls)`, `    → exit=0 · 4 lines`, `  ∘ delegate(…)`); tool output
itself is not echoed. Color only when stdout is a TTY and `NO_COLOR` is unset
or empty.

When stdin and stdout are both TTYs the prompt is the built-in line editor
(`src/tinyagent/lineedit.nim`): raw mode only while editing, bracketed
paste, UTF-8 aware, horizontal scrolling instead of wrapping, session
history. Otherwise (pipes, the smoke test) a plain `readLine`.

- Editing — Backspace/Ctrl-H, Delete, ←/→ (Ctrl-B/F), Ctrl-←/→ and
  Alt-B/F (words), Home/End (Ctrl-A/E), Ctrl-U/K/W, ↑/↓ (Ctrl-P/N) history,
  Ctrl-L clear screen
- Enter — submit the line
- Ctrl-C — at the prompt: discard the line (shown with `^C`), never exits;
  while a request or tool runs: cancel it (the `bash` command's process
  group gets SIGTERM, then SIGKILL after 2 s), print `[cancelled]` and
  return to the prompt. Piped stdin: Ctrl-C at the idle read exits 0. In
  `--prompt` mode it cancels the turn and exits 1.
- Ctrl-D on an empty line / `/exit` / `/quit` — exit 0, terminal restored
  (also on SIGTERM/SIGHUP while editing)
- `/help` — prints `/help`, `/exit`, `/quit`; any other `/…` prints
  `unknown command`

The session file is created on its first entry, so a session that never
sends anything (or stops on a missing key, exit 2) leaves no file.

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
  written: in `--prompt` / `--debug-prompt` up front, interactively on the
  first submit. Empty counts as unset.
- `OPENAI_BASE_URL` (default `https://api.openai.com/v1`),
  `ANTHROPIC_BASE_URL` (default `https://api.anthropic.com`). One trailing
  `/` is stripped. Point `OPENAI_BASE_URL` at Groq, OpenRouter, Ollama, … to
  use them.
- `OPENAI_REASONING_EFFORT` — default `none` (required for function tools on
  `gpt-6-luna`); set it to empty to omit the field.
- `TINYAGENT_CONTEXT_WINDOW` — tokens, default `1000000`; sizes the safe
  buffer (30 %) and the status line's budget.
- `TINYAGENT_IDLE_TIMEOUT` — seconds, default `120`. A stream that sends no
  bytes for this long is dropped: `error: no data from <provider> for <n>s`,
  no assistant message logged, `--prompt` exits 1.

`just` loads the repo-root `.env`.

## Directory layout

```
src/
  tinyagent.nim                 # entrypoint
  tinyagent/
    core.nim                    # sum types, ULID, truncation, content blocks
    term.nim                    # TTY/NO_COLOR-gated color + SIGINT handler
    lineedit.nim                # prompt line editor (raw mode, keys, scroll, history)
    app.nim                     # request rebuild/repair, agent loop, REPL
    providers.nim               # picks the wire format for a request
    providers/wire.nim          # ProviderKind, ProviderRequest, Delta, streaming HTTP/1.1 + SSE reader
    providers/{openai,anthropic}.nim  # body builders + stream parsers
    session/log.nim             # JSONL writer + loader (no sidecar meta)
    tools/{read,write,bash,grep,task,read_history,delegate,registry}.nim
    agents/spec.nim             # AgentSpec + promptRender + staticRead
prompts/{explorer,planner,coder}.md   # embedded via staticRead
```

## Perf

- Cold start: **~4.5 ms** (`tinyagent --help`, hyperfine, release build; 4.3 ms debug).
- Binary size: **747 KB** (arm64 macOS, `-d:release -d:lto --opt:speed`).
- Single binary, no runtime dependencies apart from `rg` for the `grep` tool.

## Notable deviations from SPEC

- No separate 30 s connect timeout: connecting and waiting for the response
  headers share the idle timeout (120 s by default). A dead host still
  fails; it just takes the idle timeout instead of 30 s.
- SIGTERM/SIGHUP restore the terminal and then re-raise the signal, so the
  process dies by that signal (no exit code is specified).
- Optional `~/.tinyagent/config.toml` is not read; environment only.
- SIGINT is handled even when the parent started us with it ignored (a C
  `sigaction` overrides `SIG_IGN`), so there is no startup warning for that
  case.

See `JOURNAL.md` for the longer discussion, LOC breakdown, and the traps I hit
(thread handles can't be returned by value; channels must live in shared
memory; `$` recursion on enum types).

## Known traps avoided

- The sync `HttpClient.request` reads the whole body before returning, and
  `AsyncHttpClient` reads a `Connection: close` body (no length, not
  chunked) in 4000-byte blocks, so neither streams every server. The SSE
  reader is a ~150-line HTTP/1.1 client over an unbuffered `AsyncSocket`
  (chunked, Content-Length and close framing) on the worker thread, driving
  the dispatcher in 50 ms slices, which also lets Ctrl-C land mid-read.
- `std/osproc` can't create a process group, its `readLine` is 100× slower
  than C (issue #9975) and `errorStream` deadlocks under back-pressure. The
  `bash` tool calls `posix_spawn` directly: `bash -c`, stdin `/dev/null`,
  stdout+stderr on one pipe read with `poll`, `POSIX_SPAWN_SETPGROUP`, group
  kill on timeout/cancel.
