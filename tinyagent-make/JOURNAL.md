# tinyagent-make — Journal

Notes from implementing `tinyagent` around **GNU Make 3.81** (`/usr/bin/make`) + `jq` + minimal POSIX helpers against `SPECIFICATION.md`.

## Measurements

| Metric | Value |
| --- | --- |
| `Makefile.in` | 376 total / 316 code lines |
| `tinyagent-make.sh` (CLI + REPL wrapper) | 235 total / 195 code lines |
| `jq/*.jq` + `tools_catalog.json` | 505 total / 477 code lines |
| `helpers/*.py` (line editor, SSE, pgrp, atomic ops) | 1,543 total / 1,407 code lines |
| Total across all files | 2,659 total / 2,395 code lines |
| Build time (`just build`) | < 0.05 s (prompt inlining into `build/tinyagent.mk`) |
| Cold start (`--help`, 20 runs) | **16.99 ms** median (16.55 ms min) |
| TUI golden suite (`scripts/tui-test`) | **15/15** passed |
| Live conformance (`scripts/smoke.sh full`) | **25/25** passed (OpenAI + Anthropic + mixed) |

### Breakdown by file

| File | Total | Code | Role |
| --- | ---: | ---: | --- |
| `Makefile.in` | 376 | 316 | Provider/model resolution, toolsets, `check-keys`, `debug-prompt`, `prompt`, `agent-loop`, `turn`, 10 `tool-*` targets, recursive `$(MAKE)` delegation |
| `tinyagent-make.sh` | 235 | 195 | Wrapper "binary", CLI parsing, REPL loop, `stty -echoctl`, fd-3 stderr channel |
| `jq/build_request.jq` | 222 | 206 | 30% safe buffer, repair rules 0–5, history manifest, OpenAI & Anthropic payload codecs |
| `jq/tools_catalog.json` | 125 | 125 | Static tool schemas + per-agent allowlists |
| `jq/replay.jq` | 94 | 87 | `--resume` scrollback renderer |
| `jq/read_history.jq` | 64 | 59 | `read_history` filter + `expand_index` |
| `helpers/ops.py` | 615 | 562 | ULID, RFC3339, JSONL append, `read`/`write`/`task_*`, formatting |
| `helpers/sse_stream.py` | 414 | 379 | `curl -K -` SSE streamer with `select()` idle timeout and `SIGINT` cancel |
| `helpers/lineedit.py` | 374 | 345 | Raw-mode UTF-8 one-line prompt editor (Axiom-4 deviation) |
| `helpers/pgrp_run.py` | 140 | 121 | `setpgid` process-group timeout/cancel runner (macOS lacks `setsid`) |

## What actually worked amazingly well in Make

- **Pure Make provider & model resolution.** Nested variable expansion (`$(PROV_$(AGENT))`, `$(DEFAULT_MODEL_$(PROV_coder)_coder)`), `$(or $(strip ...))`, `$(patsubst %/,%,...)` for stripping trailing slashes, and `ifeq ($(origin OPENAI_REASONING_EFFORT),undefined)` expressed the entire config contract in 30 lines of native GNU Make syntax — zero runtime parsing.
- **Recursive `$(MAKE)` for `tool-delegate`.** Passing `AGENT="$$target" IS_SUBAGENT=1 DEPTH="$$next_d"` to `$(MAKE) ... agent-loop` naturally gives the sub-agent its own resolved provider/model (so mixed-provider OpenAI coder → Anthropic explorer works automatically!) and isolates its per-depth scratch files in `$(STATE_DIR)/d$(DEPTH)`.
- **File-backed state prevents Make `$`-expansion bugs.** Passing paths (`STATE_DIR`, `SESSION_FILE`) instead of user text on the Make command line means arbitrary prompts containing `$`, `$(...)`, quotes, or newlines are never touched by Make's macro expander.
- **`jq` as the data model.** Putting the 30% safe buffer, repair rules 0–5, manifest generation, and both OpenAI and Anthropic wire conversions into one 206-line `jq/build_request.jq` file kept the JSON logic clean and declarative.

## What fought back (where Make ends and the helpers begin)

1. **GNU Make maps every non-zero recipe exit to exit code `2`.** The spec distinguishes exit `1` (runtime/provider/cancel/loop-cap failure) from exit `2` (usage/config/missing-key error). Because Make turns any recipe exit `1` into exit `2`, targets write the true exit code to `$(STATE_DIR)/exit_code` for the wrapper to return.
2. **GNU Make's own stderr noise on `SIGINT` and failures.** When `Ctrl-C` interrupts a running stream, GNU Make prints `make: *** [turn] Interrupt: 2` directly to stderr — which corrupts the PTY golden screen in `13-cancel-stream`. Redirecting real stderr to fd 3 (`exec 3>&2`) and running `make ... 2>/dev/null` kept Make's diagnostics off the terminal while preserving `session: <path>` and error messages on stderr.
3. **GNU Make aborts between recipe lines on `SIGINT`.** In `13-cancel-stream`, `sse_stream.py` caught `SIGINT`, flushed partial text, and exited cleanly — but Make itself had also received `SIGINT` and stopped before running the next recipe line that prints `[cancelled]`. Merging the stream + cancel check into one backslash-continued shell line with `trap '' INT` (resetting `SIG_DFL` in the child) plus a `cancel-cleanup` fallback target made `13-cancel-stream` pass cleanly.
4. **GNU Make 3.81 (stock macOS `/usr/bin/make`) has no `.ONESHELL:` and no `-E`/`--eval`.** Every un-continued recipe line runs in a fresh subshell, so multi-line heredocs fail unless moved to helper files or backslash-continued — keeping `Makefile.in` compatible with stock 2006 GNU Make 3.81 forced crisp single-command tool targets.
5. **Where the Makefile stops.** Realistically, Make is an orchestrator: it cannot hold in-process state across turns, manipulate `termios`, run `poll()` on a streaming socket, or create process groups on macOS. Recording those helpers honestly (`lineedit.py`, `sse_stream.py`, `pgrp_run.py`, `ops.py`) is the exact measurement the experiment set out to make.
