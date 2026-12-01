# tinyagent-odin

Odin implementation of tinyagent — a minimal AI coding agent. See the top-level [`SPECIFICATION.md`](../SPECIFICATION.md) for the shared contract and [`JOURNAL.md`](JOURNAL.md) for design notes, measurements, and tradeoffs.

## Status

**Complete — steps 1–8 implemented.** Verified against both `scripts/tui-test` (15/15 golden scenarios) and `scripts/smoke.sh ... full` (25/25 live checks across OpenAI and Anthropic).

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

- Odin `dev-2026-09` (uses the unified `core:os`, `core:sys/posix`, `core:encoding/json`, `core:crypto`, `core:time`, and `#load`).
- `curl` on `$PATH` for HTTPS transport (headers and API keys passed via `curl -K -` stdin; request body via mode-`0600` temp file deleted after use).
- `rg` (ripgrep) on `$PATH` for the `grep` tool; falls back to `grep -R`.

Zero third-party packages — pure Odin `core:` stdlib.

## Build

```sh
just build          # debug binary at ./tinyagent-odin (~0.44s)
just build-release  # -o:speed release binary (~4.1s, 473 KB)
just install        # copy to ~/.local/bin/tinyagent-odin
```

## Run

```sh
tinyagent-odin                                  # new coder session in $PWD
tinyagent-odin --agent planner                  # a planner session
tinyagent-odin --resume last                    # resume most recent session
tinyagent-odin --resume 01K...Z                 # resume by ULID
tinyagent-odin --debug-prompt "hello"           # one-shot raw JSON to stderr
tinyagent-odin --prompt "write /tmp/x with hi"  # headless single turn
tinyagent-odin --resume last --prompt "…"       # headless follow-up turn
```

## Directory layout

Single flat `package tinyagent` under `src/` (idiomatic Odin — no artificial subpackage hierarchy):

```
prompts/
  coder.md, explorer.md, planner.md   # embedded at compile time via #load
src/
  main.odin       # CLI parsing, env config, signal handlers, REPL / --prompt / --debug-prompt
  types.odin      # data-oriented structs, enums, tagged unions (Content_Block, Delta)
  util.odin       # ULID (48-bit ms + 80-bit CSPRNG), UUIDv4, RFC3339, token formatting, UTF-8 width, JSON helpers
  prompts.odin    # compile-time #load prompt embedding and template substitution
  term.odin       # raw/cooked termios, TIOCGWINSZ, SGR styling, one-line UTF-8 prompt editor
  provider.odin   # curl -K - POSIX pipe runner, poll() idle timeout & cancel, OpenAI & Anthropic wire/SSE codecs
  session.odin    # append-only JSONL log, --resume discovery & replay, 30% safe buffer, request repair
  tools.odin      # static Tool_Def table + all tool implementations (bash, grep, read, write, read_history, task_*)
  agent.odin      # 50-round-trip agent loop + serial delegation
```

## Notable deviations from SPEC

- **HTTP via `curl -K -`**: Odin's `core:` stdlib has no TLS/HTTPS client, so HTTP requests spawn `curl -sS -N -i --connect-timeout 30 -K -` with auth headers piped over stdin (never on argv) and the JSON body passed via a mode-`0600` temp file under `~/.tinyagent/` removed immediately on return. Idle timeout (`TINYAGENT_IDLE_TIMEOUT`, default `120 s`) and SIGINT cancellation are enforced directly in Odin via `posix.poll()` and `kill(-pid, SIGTERM/SIGKILL)`.
- **Optional `~/.tinyagent/config.toml`**: Not implemented (optional in v1); all configuration comes from environment variables and `.env`.
- **Thinking blocks**: `Delta_Thinking` is parsed from Anthropic SSE streams but not rendered in v1 (optional per spec).
- **Platform constants**: `TIOCGWINSZ` and `ECHOCTL` are conditionally defined via `when ODIN_OS == .Darwin` vs Linux because `core:sys/posix/termios` omits non-POSIX extensions.
