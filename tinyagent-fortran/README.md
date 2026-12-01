# tinyagent-fortran

Modern Fortran (2018/2023) implementation of tinyagent — a minimal AI coding agent, built with `gfortran` as the entire compiler toolchain. See the top-level [`SPECIFICATION.md`](../SPECIFICATION.md) for the shared contract and [`JOURNAL.md`](JOURNAL.md) for design notes, measurements, and tradeoffs.

## Status

**Complete — steps 1–8 implemented.** Verified against both `scripts/tui-test` (15/15 golden scenarios) and `scripts/smoke.sh ... full` (25/25 live checks across OpenAI and Anthropic) on the first run.

| Step | Feature                                    | Status |
| ---- | ------------------------------------------ | ------ |
| 1    | Hello REPL (raw-mode editor + status line) | done   |
| 2    | Provider client (`openai`, non-streaming)  | done   |
| 3    | SSE streaming, idle timeout, Ctrl-C cancel | done   |
| 4    | JSONL session log + `--resume`             | done   |
| 5    | Tools: `read` / `write` / `bash` / `grep`  | done   |
| 6    | Agent loop (tool_use → execute → continue) | done   |
| 7    | `anthropic` wire format + `delegate`       | done   |
| 8    | `read_history` + safe buffer + planner     | done   |

## Toolchain

- GNU Fortran (`gfortran` 16.2.0) — compiles both `src/posix_shim.c` and all `.f90` modules into a single 338 KB native binary.
- `python3` at build time only to generate `src/mod_prompts_data.f90` from `prompts/*.md` (zero runtime disk reads).
- `curl` on `$PATH` for HTTPS transport (auth headers piped via `curl -K -` stdin; JSON body via mode-`0600` temp file removed after use).
- `rg` (ripgrep) on `$PATH` for the `grep` tool; falls back to `grep -R`.

Zero third-party Fortran libraries.

## Build

```sh
just build          # debug binary at ./tinyagent-fortran (~3.2s)
just build-release  # -O2 release binary (~5.9s, 338 KB)
just install        # copy to ~/.local/bin/tinyagent-fortran
```

## Run

```sh
tinyagent-fortran                                  # new coder session in $PWD
tinyagent-fortran --agent planner                  # a planner session
tinyagent-fortran --resume last                    # resume most recent session
tinyagent-fortran --resume 01K...Z                 # resume by ULID
tinyagent-fortran --debug-prompt "hello"           # one-shot raw JSON to stderr
tinyagent-fortran --prompt "write /tmp/x with hi"  # headless single turn
tinyagent-fortran --resume last --prompt "…"       # headless follow-up turn
```

## Directory layout

```
prompts/
  coder.md, explorer.md, planner.md   # compiled into src/mod_prompts_data.f90 at build time
src/
  posix_shim.c       # minimal C ABI shim for variadic/OS-struct POSIX calls (termios, ioctl, sigaction, fork/pipe/poll)
  mod_posix.f90      # iso_c_binding interfaces + Fortran string/file/env wrappers
  mod_util.f90       # str_buf builder, elemental rune_width, UTF-8 codec, 64-bit ULID/UUID, RFC3339, JSON escaping
  mod_json.f90       # flat index-arena recursive-descent JSON parser & serializer (zero pointer leaks)
  mod_types.f90      # core derived types & integer-indexed agent/provider enums
  mod_term.f90       # SGR rendering + array-sliced UTF-8 raw-mode one-line prompt editor
  mod_session.f90    # append-only JSONL log, --resume discovery, 30% safe buffer, request repair
  mod_tools.f90      # 2D logical tool-capability matrix, prompt renderer, transcript replay, all 7 tools
  mod_provider.f90   # OpenAI & Anthropic wire builders, curl -K - runner, poll() idle timeout, SSE parsers
  mod_agent.f90      # 50-round-trip streaming agent loop + serial delegate
  main.f90           # CLI parsing, env config, lazy key validation, REPL / --prompt / --debug-prompt
```

## Notable deviations from SPEC

- **POSIX C shim (`src/posix_shim.c`)**: Fortran's `iso_c_binding` cannot safely call variadic C functions (`ioctl(TIOCGWINSZ)`, 3-arg `open`) on Apple Silicon arm64 (where variadic arguments pass on the stack) or portably spell OS-specific `struct termios`/`struct stat`/`struct sigaction` layouts without C headers. A self-contained C shim compiled by `gfortran` itself bridges those OS syscalls while keeping 100% of application logic (JSON, SSE, line editing, session log, tools, agent loop) in Fortran.
- **HTTP via `curl -K -`**: Fortran has no stdlib HTTP/TLS client. Auth headers and API keys are piped on `curl`'s stdin (never on argv) and request bodies are passed via a mode-`0600` temp file under `~/.tinyagent/` removed immediately after use. Idle timeout (`TINYAGENT_IDLE_TIMEOUT`, default `120 s`) and `SIGINT` cancellation are driven directly via `poll()` and process-group `SIGTERM`/`SIGKILL`.
- **Optional `~/.tinyagent/config.toml`**: Not implemented (optional in v1); all configuration comes from environment variables and `.env`.
- **Thinking blocks**: `thinking_delta` blocks are not rendered in v1 (optional per spec).
