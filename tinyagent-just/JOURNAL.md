# tinyagent-just — Journal

Notes from implementing `tinyagent` around **Just 1.58.0** (`/opt/homebrew/bin/just`) + `jq` + `curl` + minimal POSIX helpers against `SPECIFICATION.md`.

## Measurements

| Metric | Value |
| --- | --- |
| `agent.just.in` | 533 total / 456 code lines |
| `tinyagent-just.sh` (CLI + REPL wrapper) | 236 total / 195 code lines |
| `jq/*.jq` + `tools_catalog.json` | 505 total / 477 code lines |
| `helpers/*.py` (line editor, SSE, pgrp, atomic ops) | 1,557 total / 1,420 code lines |
| Total across all source files | 2,831 total / 2,548 code lines |
| Build time (`just build-release`, 5 runs) | **142.3 ms** median (min 140.7 ms, max 156.3 ms) |
| Cold start (`./tinyagent-just --help`, 20 runs) | **14.7 ms** median (min 14.5 ms, max 16.9 ms) |
| `just -f build/agent.just check-providers` (20 runs) | **118.8 ms** median (min 116.2 ms, max 124.6 ms) |
| TUI golden suite (`scripts/tui-test`) | **15/15** passed |
| Live conformance (`scripts/smoke.sh full`) | **25/25** passed (OpenAI + Anthropic + mixed) |

### Breakdown by file

| File | Total | Code | Role |
| --- | ---: | ---: | --- |
| `agent.just.in` | 533 | 456 | Provider/model resolution (`if`/`else`, `env()`), toolsets, `check-keys`, `debug-prompt`, `prompt`, `agent-loop`, `turn`, 10 parameterized `tool-*` recipes, recursive `just -f` delegation |
| `tinyagent-just.sh` | 236 | 195 | Wrapper "binary", CLI parsing, REPL loop, `stty -echoctl`, fd-3 stderr channel |
| `jq/build_request.jq` | 222 | 206 | 30% safe buffer, repair rules 0–5, history manifest, OpenAI & Anthropic payload codecs |
| `jq/tools_catalog.json` | 125 | 125 | Static tool schemas + per-agent allowlists |
| `jq/replay.jq` | 94 | 87 | `--resume` scrollback renderer |
| `jq/read_history.jq` | 64 | 59 | `read_history` filter + `expand_index` |
| `helpers/ops.py` | 629 | 575 | ULID, RFC3339, JSONL append, `read`/`write`/`grep`/`task_*`, formatting |
| `helpers/sse_stream.py` | 414 | 379 | `curl -K -` SSE streamer with `select()` idle timeout and `SIGINT` cancel |
| `helpers/lineedit.py` | 374 | 345 | Raw-mode UTF-8 one-line prompt editor (Axiom-4 deviation) |
| `helpers/pgrp_run.py` | 140 | 121 | `setpgid` process-group timeout/cancel runner (macOS lacks `setsid`) |

## What worked genuinely well in Just

- **Real recipe parameters + `$param` exports.** Unlike Make's global variable overrides, every tool in `agent.just.in` has an explicit signature with defaults — `tool-bash $cmd $timeout="120" depth="0"`, `tool-read $path $offset="0" $limit="2000" depth="0"`, `tool-write $path $content $has_content="1" depth="0"`, `tool-delegate caller $target $brief $call_id depth="0"`. Prefixing arbitrary-string parameters with `$` exports them as environment variables to the recipe body, eliminating all shell-escaping hazards for quotes, backticks, `$()`, and newlines while keeping `just -f build/agent.just --list` self-documenting.
- **Readable build-time prompt inlining.** Just's triple-quoted raw strings (`export prompt_coder := '''...'''`) inline `prompts/{explorer,planner,coder}.md` verbatim into `build/agent.just` without base64 encoding and without interpolating `{{tools}}`, `{{pwd}}`, or `{{task}}`.
- **Native conditionals and `env()` semantics.** `env("OPENAI_REASONING_EFFORT", "none")` returns `"none"` when unset and `""` when explicitly set to empty — matching the spec's exact rule in one expression. `trim_end_match(..., "/")` strips a single trailing slash from base URLs, and chained `if ... { ... } else if ... { ... } else { ... }` handles per-agent provider/model resolution cleanly.
- **`[no-cd]` and shebang recipes.** Putting `[no-cd]` on every recipe preserves the caller's working directory across `tinyagent-just --resume` and recursive `just -f` calls. Shebang recipes (`#!/usr/bin/env bash`) remove Make's tab-indentation, backslash-continuation, and `$$`-escaping friction entirely.
- **Recursive `just -f` for `delegate`.** `tool-delegate` calls `{{just_bin}} -f "{{self}}" agent-loop "$target" "1" "$next_d"`, automatically isolating scratch files in `$TA_STATE_DIR/d<depth>` and resolving the sub-agent's own provider/model (making mixed-provider OpenAI coder → Anthropic explorer sessions trivial).

## Tradeoffs & friction (Just vs Make)

1. **Just's recipe-failure stderr footer.** When a recipe exits non-zero (e.g. `check-keys` exiting `2`), Just writes `error: Recipe ... failed with exit code 2` to stderr. Keeping real stderr on fd 3 (`exec 3>&2`) and passing `2>/dev/null` to `just` kept Just's runner diagnostics out of stderr and PTY goldens while preserving `session: <path>` and error messages.
2. **Bash command substitution strips trailing newlines.** Extracting `content` from `tool_input.json` to pass as a Just recipe parameter via `$(jq -r '.content // ""' ...)` would silently drop trailing `\n` from written files. Appending a sentinel (`+ "x"`) and stripping it (`${var%x}`) preserved exact file bytes across `tool-write`, `tool-bash`, and `tool-delegate`.
3. **Where Just ends and the helpers begin.** Like Make, Just is a task runner with no persistent in-process state between invocations: raw-mode `termios` line editing, `select()` SSE idle timeouts, and macOS `setpgid` process groups remain in `helpers/*.py`, while `jq` handles the 30% safe buffer, request repair, and transcript replay.
