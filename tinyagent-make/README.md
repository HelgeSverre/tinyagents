# tinyagent-make

GNU Make (3.81+) implementation of tinyagent — the original dependency engine running the agent loop, per-tool targets, provider/model resolution, and recursive `$(MAKE)` delegation, with `jq` as the data model and file-backed state. See the top-level [`SPECIFICATION.md`](../SPECIFICATION.md) for the shared contract and [`JOURNAL.md`](JOURNAL.md) for design notes and tradeoffs.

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

- Stock macOS **GNU Make 3.81** (`/usr/bin/make`) or GNU Make 4.x — no `.ONESHELL:` or GNU Make 4 extensions required.
- `jq` — handles the 30% safe buffer, request repair (rules 0–5), OpenAI/Anthropic payload construction, `read_history`, `task_list`/`task_get_active`, and `--resume` transcript replay.
- `curl` — HTTPS transport with auth headers piped via `curl -K -` stdin (never on argv) and body in a `0600` temp file.
- `python3` — powers the small POSIX helpers that Make/shell cannot express portably on macOS (raw-mode UTF-8 line editor, `poll()` idle-timeout SSE reader, `setpgid` process-group runner, and atomic JSONL/ULID ops).
- `rg` (ripgrep) on `$PATH` for `tool-grep`; falls back to `grep -R`.

## Build

```sh
just build          # inlines prompts/*.md into build/tinyagent.mk and generates ./tinyagent-make
just build-release  # same as build
just install        # copy wrapper to ~/.local/bin/tinyagent-make
```

## Run

```sh
tinyagent-make                                  # new coder session in $PWD
tinyagent-make --agent planner                  # a planner session
tinyagent-make --resume last                    # resume most recent session
tinyagent-make --resume 01K...Z                 # resume by ULID
tinyagent-make --debug-prompt "hello"           # one-shot raw JSON to stderr
tinyagent-make --prompt "write /tmp/x with hi"  # headless single turn
tinyagent-make --resume last --prompt "…"       # headless follow-up turn
```

## Directory layout

```
Makefile.in           # GNU Make 3.81 source: provider/model resolution, toolsets, agent-loop, turn, tool-*, recursive $(MAKE) delegate
tinyagent-make.sh     # thin CLI + REPL driver invoking make -s --no-print-directory -f build/tinyagent.mk
prompts/              # coder.md, explorer.md, planner.md (inlined as base64 into build/tinyagent.mk at build time)
jq/
  tools_catalog.json  # static tool JSON schemas and agent allowlists
  build_request.jq    # 30% safe buffer, request repair (rules 0–5), manifest, OpenAI & Anthropic wire builders
  read_history.jq     # read_history filtering, formatting, and expand_index
  replay.jq           # --resume scrollback transcript renderer
helpers/
  lineedit.py         # raw-mode UTF-8 one-line prompt editor (Axiom-4 helper)
  sse_stream.py       # curl -K - SSE streamer with select() idle timeout and SIGINT cancel
  pgrp_run.py         # setpgid process-group runner with SIGTERM→SIGKILL timeout (macOS has no setsid)
  ops.py              # atomic JSONL/ULID/file/task operations invoked by Make targets
```

## Notable deviations from SPEC

As anticipated in the root [`README.md`](../README.md#planned-languages) ("On the build-file tracks"):

1. **Not a single binary (Axiom 6).** The artifact is a generated Makefile (`build/tinyagent.mk`) + thin wrapper script (`./tinyagent-make`) + `jq` filters + small Python helpers + system `make`, `jq`, `curl`, `bash`, and `python3`.
2. **Prompts inlined into the build file at build time.** Because Make has no compiler to embed assets into an executable, `just build` base64-inlines `prompts/{explorer,planner,coder}.md` into `build/tinyagent.mk` as `PROMPT_*_B64` variables; no prompt files are read from disk at runtime.
3. **Raw-mode line editor is an external helper (Axiom 4).** GNU Make cannot hold in-process state or manipulate `termios`, so interactive TTY input delegates to `helpers/lineedit.py` (restoring the terminal before every `make` turn; swappable for `ledix` once available).
4. **POSIX helpers for streaming and process groups.** Neither Make nor POSIX `sh` can measure per-chunk `poll()` idle timeouts (`TINYAGENT_IDLE_TIMEOUT`), handle non-blocking `SIGINT` mid-SSE without Make aborting the recipe, or create process groups on macOS (which lacks `setsid`). `helpers/sse_stream.py`, `helpers/pgrp_run.py`, and `helpers/ops.py` fill those gaps while leaving orchestration, provider/model resolution, tool dispatch (`$(MAKE) tool-<name>`), and delegation (`$(MAKE) agent-loop`) in GNU Make.
5. **Optional `~/.tinyagent/config.toml` and thinking blocks.** Not implemented (optional in v1).
