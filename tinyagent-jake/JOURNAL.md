# tinyagent-jake — Journal

## Metrics

| Metric | Value |
| --- | --- |
| Total LOC | 2,746 (`Jakefile.in`: 453, `tinyagent-jake.sh`: 245, `jq/`: 505, `helpers/`: 1,543) |
| Generated artifact | `build/Jakefile` (28 KB, prompts inlined) + `./tinyagent-jake` wrapper (93 B) |
| Build time (`just build-release`) | 222.7 ms |
| Cold start (`./tinyagent-jake --help`, 20 runs) | **16.3 ms** median (15.0–20.6 ms) |
| Single `jake` task overhead | ~11.2 ms median |
| `scripts/tui-test` | **15 passed, 0 failed** |
| `scripts/smoke.sh ... full` | **25 passed, 0 failed** |

## What was elegant

- **Native `@if env(VAR)` semantics match the spec out of the box.** In Jake 0.9.9, `@if env(TINYAGENT_PROVIDER)` evaluates to false when the variable is unset *or* set to the empty string `""` — matching the spec rule ("An empty variable counts as unset") with zero extra shell boilerplate.
- **Readable conditional dispatch.** Unlike GNU Make's macro gymnastics (`$(or $(strip ...))` and `$$` escaping), Jake's `@if eq({{provider}}, anthropic)` / `@elif` / `@else` / `@end` blocks read like real control flow for provider selection, API key checks, prompt selection, and per-agent toolsets.
- **Named task parameters and grouped recipes.** `task turn agent="coder" provider="openai" model="gpt-6-luna" is_subagent="0" depth="0":` and `@group` / `@desc` produce a clean 24-recipe, 4-group graph (`config`, `session`, `loop`, `tools`) inspectable via `jake -f build/Jakefile -l`.
- **Clean stderr separation.** All of Jake's task chrome (`→ turn`, `✓ turn 0.01s`, `Successfully ran 1 task`) goes to stderr, so keeping real stderr on fd 3 (`exec 3>&2`) and silencing Jake with `2>/dev/null` keeps stdout and PTY rendering 100% spotless.

## What fought back

- **Each recipe line runs in its own `/bin/sh` process.** Just like GNU Make without `.ONESHELL`, shell variables do not persist across lines in a Jake task; multi-statement blocks need `\` line continuations and POSIX `sh` syntax (`[` instead of `[[`).
- **`SIGINT` race on `13-cancel-stream`.** On the first `tui-test` run, 14/15 passed and `13-cancel-stream` failed with `[coder] partial[cancelled]` on the same row. Because `jake` (a Rust binary) exited immediately on `SIGINT` before `sse_stream.py` had flushed its trailing `\n` and `stream.json`, the wrapper's `cancel-cleanup` ran early. Wrapping the `jake agent-loop` / `jake prompt` invocations in `( trap '' INT; run_jake ... )` lets `jake` survive `SIGINT` while `sse_stream.py` (which restores `SIG_DFL` and installs its own handler) and `pgrp_run.py` (which installs its own Python `SIGINT` handler) catch Ctrl-C, clean up `curl` or the tool process group, flush cleanly, and return control to `jake turn`. With that one-line fix, `tui-test` went 15/15 and `smoke.sh ... full` passed 25/25 on the first run.
- **Directive spelling.** Jake 0.9.9 uses `@desc "..."` rather than `@description "..."`, and `@if eq({{param}}, value)` compares unquoted identifiers rather than quoted strings.

## Where the shell ends and Jake begins

Compared directly with `tinyagent-make`:
- Jake replaces Make's top-level macro expansion with runtime `@if` directives inside tasks, real named/defaulted parameters, and clean `@group` task organization.
- Like Make, Jake has no in-process data structures or persistent state across tasks, so the session log (`~/.tinyagent/sessions/<ulid>.jsonl`), per-depth scratch directories (`$STATE_DIR/d0`, `d1`, ...), `jq` filters, and POSIX helpers carry the data model, SSE streaming, raw-mode line editing, and process-group management.
