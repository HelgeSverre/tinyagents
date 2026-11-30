# tinyagent-haxe

Haxe implementation of tinyagent — a minimal AI coding agent. See `../SPECIFICATION.md` for the shared contract.

## Toolchain

- Haxe 4.3+ with the hxcpp target; `bin/Main` is one native binary (the hxcpp runtime links statically). No haxelib dependencies.
- Terminal: a plain line REPL on `Sys.stdin().readLine()` / `Sys.stdout()`. No raw mode, no footer, no cursor movement; color only when stdout is a TTY and `NO_COLOR` is unset or empty.
- HTTP: `curl` via `sys.io.Process` for every request (streaming and `--debug-prompt`), driven synchronously from the calling thread. `haxe.Http` was dropped: it does not stream on hxcpp.
- Providers: two wire formats behind `enum Wire { OpenAI; Anthropic; }` — `openai` (Chat Completions SSE, the default) and `anthropic` (Messages SSE). One SSE framing loop, one decoder class per format, both emitting the same callbacks.
- JSON: stdlib `haxe.Json`. JSONL is per-line so no streaming decoder needed.
- POSIX: the handful of calls the stdlib lacks (`kill`, `setpgid`, `sigaction`, `isatty`, `chmod`, `execlp`) are inline C++ through hxcpp's `untyped __cpp__` in `src/Posix.hx`.
- Concurrency: `sys.thread` only — a SIGINT watcher thread, and per `bash` call a stderr drain thread plus a watchdog.
- Prompts: `prompts/*.md` embedded at compile time with `-resource` in `build.hxml`, read back via `haxe.Resource` — no macro needed.

## Build

```sh
just build           # debug (hxcpp, first build ~30–60 s)
just build-release   # -D no-debug -D no-traces
just dev             # build + run ./bin/Main
```

## Status

**Complete (steps 1–8, v1).** `just build` on Haxe 4.3.7 + hxcpp 4.3.2, macOS 26 SDK. Both wire formats, per-agent provider/model, `delegate` (explorer/planner as in-process sub-agents), the safe buffer + history manifest, `read_history`, the planner and the `task_*` tools. `scripts/smoke.sh bin/Main full`: 24/25 against the real `openai`/`gpt-6-luna` and `anthropic`/`claude-haiku-5-5` APIs (2026-11-30). The one failure, T3, is a script bug: T8 reassigns `$d` before T3 reads `head -1 $d/out`, so T3 checks a `--prompt` transcript instead of N6's REPL output. N6's first line does match T3's regex. See JOURNAL.

## Flags

- No flag → interactive REPL. The first line is the status line (`<cwd> · <agent> · <model> · <used>/<budget>`, `<used>` = `in + out` of the agent's latest reply), then a `> ` prompt; reads one line and streams the turn to stdout in the SPEC transcript format (`[coder] …`, `  ⊙ tool(args)` / `    → summary`, `  ∘ delegate(explorer, "…")` … `  ∘ delegate → <n> chars`, `[cancelled]`, `error: …`). Commands: `/help`, `/exit`, `/quit`; any other `/…` prints `unknown command: /…  (try /help)`. Ctrl-D (EOF), `/exit` or `/quit` exits 0. Ctrl-C (SIGINT) during a turn cancels the request or kills the running tool's process group and returns to the prompt; at the idle prompt it exits. The session file is created on the first submit, after the key check.
- `--prompt "<text>"` — SPEC headless turn. One user turn through the full agent loop; assistant text and tool markers on stdout (never colored), `session: <path>` then a final `[usage] … stop=<reason>` on stderr. Exit 0 on `end_turn`, 1 on anything else (provider/transport error, `max_tokens`, `cancelled`, `loop_cap`), 2 on a missing key — checked for every provider any agent resolves to, before the session file is created. Works with stdin not a TTY.
- `--resume <id>|last` — appends to `~/.tinyagent/sessions/<id>.jsonl` (bare `--resume` means `last`), continuing with the session's original agent; `--agent` naming a different one exits 2. Interactive: status line, then prior messages and tool calls replayed into scrollback (prefixed `~`), then the prompt. With `--prompt`: one headless turn appended to that session, on whichever provider the agent now resolves to. Either way the session's `cwd` comes from its `session_start` line, and the process changes into it if it still exists. Exit 2 if no session matches. Needs no key until the first submit.
- `--agent <explorer|planner|coder>` — the session's agent for its whole life (default `coder`); toolsets as in the SPEC. The others are reached only through `delegate`.
- `--debug-prompt "<text>"` — one non-streaming request (coder system prompt + coder tools, `max_tokens` 1024) to the coder's resolved provider/model; raw response JSON to stderr. Writes no session file. Exit 0 / 1 (transport or HTTP error) / 2 (missing key).
- `--stream-prompt "<text>"` — debugging aid: streaming without tools or system prompt, `[user] <text>` then tokens on stdout, `[usage] input=<n> output=<m>` on stderr. No session file. Honours `--agent`.
- `--tool-test <name> <json-args>` — debugging aid: runs one tool (`read`, `write`, `bash`, `grep`; the session-bound `read_history` / `task_*` and `delegate` return an error without a session) and prints the `ToolResult` as one JSON line. Exit 0 when `is_error=false`, 1 otherwise, 2 on unknown tool or invalid JSON. No session, no provider config.
  ```sh
  ./bin/Main --tool-test bash '{"command":"sleep 30","timeout_s":2}'   # → "killed after 2s timeout"
  ./bin/Main --tool-test grep '{"pattern":"typedef","path":"src"}'
  ```
- `-h` / `--help`. Any other flag or a stray argument → usage on stderr, exit 2.

## Verifying steps 7–8

```sh
../scripts/smoke.sh "$PWD/bin/Main" full          # real APIs, temp HOME
./bin/Main --prompt "Use the delegate tool to ask the explorer what is in src/, then summarize."
TINYAGENT_EXPLORER_PROVIDER=anthropic ./bin/Main --prompt "Delegate to the explorer: list the files here."
./bin/Main --agent planner --prompt "Plan adding a --version flag to a CLI in 3 tasks using task_create"
ls ~/.tinyagent/sessions/<ulid>/            # tasks-<uuid>.json, archive/
# safe buffer: a tiny window pushes old turns out; the agent recalls them with read_history
TINYAGENT_CONTEXT_WINDOW=4000 ./bin/Main --resume last --prompt "What did I ask you first?"
```

## Verifying step 6

```sh
set -a; source ../.env; set +a
./bin/Main --prompt "Create hello.txt containing exactly: hi. Then read it back and confirm."
TINYAGENT_PROVIDER=anthropic ./bin/Main --resume last --prompt "Which tools did you call, in order?"
```

## Verifying step 5

```sh
./bin/Main --tool-test read  '{"path":"src/Tool.hx","offset":0,"limit":10}'
./bin/Main --tool-test write '{"path":"/tmp/ta-step5","content":"hi\n"}'
./bin/Main --tool-test bash  '{"command":"ls src"}'
./bin/Main --tool-test grep  '{"pattern":"Tool","path":"src","case_insensitive":false}'
```

`rg` availability is probed on first `grep` call and cached; remove `rg` from `$PATH` to exercise the `grep -R` fallback.

## Verifying step 4

After running a session:

```sh
ls ~/.tinyagent/sessions/
jq -c 'select(.type=="message")' ~/.tinyagent/sessions/<ulid>.jsonl
./bin/Main --resume last
```

## Env

All configuration is environment variables; `just` loads the repo-root `.env` (`set dotenv-load`).

| Variable | Default | Notes |
| --- | --- | --- |
| `TINYAGENT_PROVIDER` | `openai` | `openai` or `anthropic`; anything else is a startup error (exit 2) naming the variable |
| `TINYAGENT_<AGENT>_PROVIDER` | — | per agent (`EXPLORER`, `PLANNER`, `CODER`), wins over the global one |
| `TINYAGENT_MODEL` | provider default | openai: `gpt-6-luna` for all; anthropic: explorer `claude-haiku-5-5`, planner/coder `claude-opus-5-5` |
| `TINYAGENT_<AGENT>_MODEL` | — | per agent, wins over `TINYAGENT_MODEL` |
| `OPENAI_API_KEY` / `ANTHROPIC_API_KEY` | — | checked for every provider some agent resolves to, before the first request and before anything is written; missing → exit 2 naming the variable |
| `OPENAI_BASE_URL` | `https://api.openai.com/v1` | one trailing `/` stripped; any Chat Completions server works |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | one trailing `/` stripped |
| `OPENAI_REASONING_EFFORT` | `none` | sent as `reasoning_effort`; set to empty to omit the field |
| `TINYAGENT_CONTEXT_WINDOW` | `1000000` | sizes the safe buffer and the status line's budget |
| `TINYAGENT_SAFE_BUFFER_RATIO` | `0.3` | track extra: share of the context window the safe buffer may use (SPEC: "configurable"; this track has no `config.toml`) |
| `NO_COLOR` | — | non-empty disables color in the REPL |

An empty `TINYAGENT_*` variable counts as unset. OpenAI requests send `max_completion_tokens` (never `max_tokens`) and `stream_options.include_usage: true`; agent turns use a 32000-token output cap, `--debug-prompt` 1024.

## Known traps

- **`sys.io.Process.kill()` does nothing on macOS or Linux (hxcpp 4.3.2).** `_hx_std_process_kill` only calls `kill(2)` under `#elif defined(APPLETV)`; on every other POSIX target the body is empty. The old Esc-cancel and the old `bash` watchdog both relied on it and never killed anything. All kills now go through `Posix.sendSignal(pid, …)`.
- **hxcpp process reads treat `EINTR` as end of file** (`read() <= 0` → 0 bytes). The SIGINT handler is installed with `SA_RESTART`, or a Ctrl-C would look like curl closing its stream.
- **No pre-exec hook, so no process group from `sys.io.Process`.** The `bash` tool re-executes this binary in a hidden wrapper mode (`--internal-bash-in-own-group <cmd>`), which calls `setpgid(0, 0)`, opens `/dev/null` as stdin and `execlp`s `bash -c`. The parent also calls `setpgid(pid, pid)`, so the group exists whichever side runs first. Timeout or cancel → `kill(-pgid, SIGTERM)`, then `SIGKILL` 2 s later if output has not reached EOF. No `setsid` binary involved.
- **Top-level class names become header files — and macOS is case-insensitive.** hxcpp writes `bin/include/<Class>.h` and puts `bin/include` on the include path, so a class named `Time` produced `Time.h`, which the SDK's `#include <time.h>` picked up instead of the system header. Renamed `Time` → `Clock` and `Paths` → `SessionPaths`. Re-checked every class (including the step-8 `Recall` and `TaskBoard`) against the SDK's top-level headers on 2026-11-30: no collisions (`Clock`, `History`, `Session` only match headers in subdirectories — `mach/clock.h`, `readline/history.h`, `xpc/session.h` — which an `#include <dir/x.h>` never resolves to `bin/include`). Avoid `Term`, `Spawn`, `Signal`.
- **C macros leak into Haxe member names.** `public static inline var SIGTERM = 15` generates `static int SIGTERM;`, which `<signal.h>`'s `#define SIGTERM 15` turns into a syntax error. The constants are `Posix.TERM` / `Posix.KILL`.
- **`-D static_link` builds a library, not a program.** On hxcpp it emits `bin/libMain.a`. Removed: the default build already links the hxcpp runtime statically.
- **`Math.floor` returns a 32-bit `Int`.** Epoch milliseconds overflow it; the ULID timestamp was garbage (`0008…`) until switched to `Math.ffloor`.
- **`Date` getters are local time.** The old `Clock` stamped local time with a `Z` suffix; it now uses `getUTC*`.
- **curl is a runtime requirement.** Every request shells out to `curl -sS --fail-with-body [-N] -K -`. The whole request (URL, headers including the API key, JSON body) goes to curl as a config file on stdin, so the key never shows in `ps` or touches disk.
- **hxcpp does not preserve anon-struct field order in `haxe.Json.stringify`.** Harmless — neither the APIs nor the JSONL contract care about key order — but `jq` output won't match the SPEC's example order.
- **hxcpp first build compiles a lot of C++** (~23 s clean on an M2). Incremental builds are much faster.

## Notable deviations from SPEC

- **`bash` output is not streamed to stdout while the command runs** (the SPEC makes streamed tool output optional): the transcript shows `  ⊙ bash(…)` and, when it finishes, `    → exit=<n> · <k> lines`. The full output goes to the model and the log.
- **Stream idle timeout is a watchdog thread, not curl's low-speed abort.** curl's `speed-limit`/`speed-time` averages over a ~5 s window, so with `TINYAGENT_IDLE_TIMEOUT=3` it fired after ~9 s. A thread SIGTERMs curl when no SSE line has arrived for the window (measured: 3.3 s). The curl options stay in the stdin config as a backstop, and exit 28 "too slow" maps to the same `error: no data from <provider> for <n>s` line. Bytes are counted per line, not per byte; SSE servers send whole lines.
- **No `~/.tinyagent/config.toml`** (optional in the SPEC); everything is environment variables.
- **SIGINT handling ignores an inherited `SIG_IGN`**: the handler is installed with `sigaction` regardless, so a background launch can still be cancelled; no startup warning is needed or printed.
- **`read`**: binary detection via NUL-byte sniff on the first 8 KiB (same rule `git` uses).
- **`grep`**: exit 1 from `rg`/`grep` (no match) is an empty result, not an error; ≥2 is an error. On the `grep -R` fallback, `glob` maps to `--include=<glob>`.
