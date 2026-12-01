# tinyagent-just

[Just](https://just.systems) (1.58.0) implementation of tinyagent — the command runner driving the agent loop, parameterized per-tool recipes (`tool-bash`, `tool-read`, `tool-write`, `tool-grep`, `tool-read-history`, `tool-task-*`, `tool-delegate`), native `if`/`else` provider/model resolution, raw-string build-time prompt inlining, and recursive `just -f` delegation, with `jq` as the data model and file-backed state. See the top-level [`SPECIFICATION.md`](../SPECIFICATION.md) for the shared contract and [`JOURNAL.md`](JOURNAL.md) for design notes and measurements.

## Status

**Complete — steps 1–8 implemented.** Verified against both `scripts/tui-test` (15/15 golden scenarios) and `scripts/smoke.sh ... full` (25/25 live checks across OpenAI and Anthropic), with the expected build-file track deviations documented below.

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

- **Just 1.58.0** (`/opt/homebrew/bin/just`) — runs `build/agent.just` with `[no-cd]`, `set quiet`, exported `$param` recipe arguments, `if`/`else` expressions, `env()`, `trim_end_match()`, shebang recipes, and recursive `just -f` delegation.
- `jq` — handles the 30% safe buffer, request repair (rules 0–5), OpenAI/Anthropic payload construction, `read_history`, `task_list`/`task_get_active`, and `--resume` transcript replay.
- `curl` — HTTPS transport with auth headers piped via `curl -K -` stdin (never on argv) and body in a `0600` temp file.
- `python3` — powers the small POSIX helpers that Just/bash cannot express portably on macOS (raw-mode UTF-8 line editor, `select()` idle-timeout SSE reader, `setpgid` process-group runner, and atomic JSONL/ULID/file/task ops).
- `rg` (ripgrep) on `$PATH` for `tool-grep`; falls back to `grep -R`.

## Build

```sh
just build          # inlines prompts/*.md into build/agent.just and generates ./tinyagent-just
just build-release  # same as build
just install        # copy wrapper to ~/.local/bin/tinyagent-just
```

## Run

```sh
tinyagent-just                                  # new coder session in $PWD
tinyagent-just --agent planner                  # a planner session
tinyagent-just --resume last                    # resume most recent session
tinyagent-just --resume 01K...Z                 # resume by ULID
tinyagent-just --debug-prompt "hello"           # one-shot raw JSON to stderr
tinyagent-just --prompt "write /tmp/x with hi"  # headless single turn
tinyagent-just --resume last --prompt "…"       # headless follow-up turn
```

## Directory layout

```
agent.just.in         # Idiomatic Just source: provider/model resolution, toolsets, agent-loop, turn, parameterized tool-* recipes, recursive `just -f` delegate
tinyagent-just.sh     # thin CLI + REPL driver invoking `just -f build/agent.just ...`
Justfile              # 7-recipe track contract (default, dev, build, build-release, clean, install, uninstall)
prompts/              # coder.md, explorer.md, planner.md (inlined as raw '''...''' strings into build/agent.just at build time)
jq/
  tools_catalog.json  # static tool JSON schemas and agent allowlists
  build_request.jq    # 30% safe buffer, request repair (rules 0–5), manifest, OpenAI & Anthropic wire builders
  read_history.jq     # read_history filtering, formatting, and expand_index
  replay.jq           # --resume scrollback transcript renderer
helpers/
  lineedit.py         # raw-mode UTF-8 one-line prompt editor (Axiom-4 helper)
  sse_stream.py       # curl -K - SSE streamer with select() idle timeout and SIGINT cancel
  pgrp_run.py         # setpgid process-group runner with SIGTERM→SIGKILL timeout (macOS has no setsid)
  ops.py              # atomic JSONL/ULID/file/task operations invoked by Just recipes
```

## Notable deviations from SPEC

As anticipated in the root [`README.md`](../README.md#planned-languages) ("On the build-file tracks"):

1. **Not a single binary (Axiom 6).** The artifact is a generated Justfile (`build/agent.just`) + thin wrapper script (`./tinyagent-just`) + `jq` filters + small Python helpers + system `just`, `jq`, `curl`, `bash`, and `python3`.
2. **Prompts inlined into the build file at build time.** Because Just has no compiler to embed assets into an executable, `just build` inlines `prompts/{explorer,planner,coder}.md` verbatim into `build/agent.just` as exported raw triple-quoted strings (`export prompt_coder := '''...'''`); no prompt files are read from disk at runtime.
3. **Raw-mode line editor is an external helper (Axiom 4).** Just cannot hold in-process state or manipulate `termios`, so interactive TTY input delegates to `helpers/lineedit.py` (restoring the terminal before every `just` turn; swappable for `ledix` once available).
4. **POSIX helpers for streaming, process groups, and atomic ops.** Neither Just nor POSIX `bash` can measure per-chunk `select()`/`poll()` idle timeouts (`TINYAGENT_IDLE_TIMEOUT`), handle non-blocking `SIGINT` mid-SSE cleanly, or create process groups on macOS (which lacks `setsid`). `helpers/sse_stream.py`, `helpers/pgrp_run.py`, and `helpers/ops.py` fill those gaps while leaving orchestration, provider/model resolution, parameterized tool dispatch (`just -f ... tool-<name> ...`), and delegation (`just -f ... agent-loop ...`) in Just.
5. **Optional `~/.tinyagent/config.toml` and thinking blocks.** Not implemented (optional in v1).
