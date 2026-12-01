# tinyagent-jake

[Jake](https://jakefile.dev) (0.9.9) implementation of tinyagent — a modern command runner's task graph driving the agent loop, one `tool-*` task per tool, native `@if` directives for provider/key/prompt/toolset dispatch, file-backed session state, `jq` as the data model, and recursive `jake -f ...` delegation. See the top-level [`SPECIFICATION.md`](../SPECIFICATION.md) for the shared contract and [`JOURNAL.md`](JOURNAL.md) for design notes and tradeoffs.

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

- **Jake 0.9.9** (`jake` on `$PATH` or `~/.local/bin/jake`) — task graph, `@group`/`@desc` metadata, typed task parameters, native `@if env(...)` / `@if eq(...)` conditionals, and recursive `jake -f build/Jakefile ...` invocation.
- `jq` — 30% safe buffer, request repair (rules 0–5), OpenAI/Anthropic payload construction, `read_history`, `task_list`/`task_get_active`, and `--resume` transcript replay.
- `curl` — HTTPS transport with auth headers piped via `curl -K -` stdin (never on argv) and request body in a `0600` temp file.
- `python3` — small POSIX helpers for capabilities Jake/POSIX `sh` cannot express portably on macOS (raw-mode UTF-8 line editor, `select()` idle-timeout SSE reader, `setpgid` process-group runner, and atomic JSONL/ULID ops).
- `rg` (ripgrep) on `$PATH` for `tool-grep`; falls back to `grep -R`.

## Build

```sh
just build          # inlines prompts/*.md into build/Jakefile and generates ./tinyagent-jake
just build-release  # same as build
just install        # copy wrapper to ~/.local/bin/tinyagent-jake
```

Inspect the compiled task graph at any time:

```sh
jake -f build/Jakefile -l
```

## Run

```sh
tinyagent-jake                                  # new coder session in $PWD
tinyagent-jake --agent planner                  # a planner session
tinyagent-jake --resume last                    # resume most recent session
tinyagent-jake --resume 01K...Z                 # resume by ULID
tinyagent-jake --debug-prompt "hello"           # one-shot raw JSON to stderr
tinyagent-jake --prompt "write /tmp/x with hi"  # headless single turn
tinyagent-jake --resume last --prompt "…"       # headless follow-up turn
```

## Directory layout

```
Jakefile.in           # Jake 0.9.9 task graph: @if provider/key/prompt dispatch, turn, agent-loop, tool-*, recursive jake delegate
tinyagent-jake.sh     # thin CLI + REPL wrapper invoking jake -f build/Jakefile
prompts/              # coder.md, explorer.md, planner.md (inlined as top-level Jake variables in build/Jakefile at build time)
jq/
  tools_catalog.json  # static tool JSON schemas and agent allowlists
  build_request.jq    # 30% safe buffer, request repair (rules 0–5), manifest, OpenAI & Anthropic wire builders
  read_history.jq     # read_history filtering, formatting, and expand_index
  replay.jq           # --resume scrollback transcript renderer
helpers/
  lineedit.py         # raw-mode UTF-8 one-line prompt editor (Axiom-4 helper)
  sse_stream.py       # curl -K - SSE streamer with select() idle timeout and SIGINT cancel
  pgrp_run.py         # setpgid process-group runner with SIGTERM→SIGKILL timeout (macOS has no setsid)
  ops.py              # atomic JSONL/ULID/file/task operations invoked by Jake tasks
```

## Notable deviations from SPEC

As anticipated in the root [`README.md`](../README.md#planned-languages) ("On the build-file tracks"):

1. **Not a single binary (Axiom 6).** The artifact is a generated Jakefile (`build/Jakefile`) + thin wrapper script (`./tinyagent-jake`) + `jq` filters + small Python helpers + system `jake`, `jq`, `curl`, `bash`, and `python3`.
2. **Prompts inlined into the Jakefile at build time.** Because Jake has no compiler to embed assets into an executable, `just build` base64-inlines `prompts/{explorer,planner,coder}.md` into `build/Jakefile` as top-level `prompt_*_b64` variables; no prompt files are read from disk at runtime.
3. **Raw-mode line editor is an external helper (Axiom 4).** Jake cannot hold in-process state or manipulate `termios`, so interactive TTY input delegates to `helpers/lineedit.py` (restoring the terminal before every `jake` turn; swappable for `ledix` once available).
4. **POSIX helpers for streaming and process groups.** Neither Jake nor POSIX `sh` can measure per-chunk `select()` idle timeouts (`TINYAGENT_IDLE_TIMEOUT`), handle non-blocking `SIGINT` mid-SSE without aborting the task runner, or create process groups on macOS (which lacks `setsid`). `helpers/sse_stream.py`, `helpers/pgrp_run.py`, and `helpers/ops.py` fill those gaps while leaving orchestration, provider/key/prompt `@if` dispatch, tool routing (`jake -f build/Jakefile tool-<name>`), and delegation (`jake -f build/Jakefile agent-loop`) in Jake.
5. **Optional `~/.tinyagent/config.toml` and thinking blocks.** Not implemented (optional in v1).
