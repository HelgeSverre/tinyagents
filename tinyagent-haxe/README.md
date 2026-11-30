# tinyagent-haxe

Haxe implementation of tinyagent — a minimal AI coding agent. See `../SPECIFICATION.md` for the shared contract.

## Toolchain

- Haxe 4.3+ with hxcpp target; `-D static_link` for a single native binary.
- TUI: hand-rolled ANSI via `Sys.stdout()` + raw `Sys.stdin()` — no viable Haxe TUI lib exists for the footer-plus-scrollback pattern; upside is you understand every byte.
- HTTP: `curl` via `sys.io.Process` for every request (streaming and `--debug-prompt`), driven synchronously from the calling thread — idiomatic per SPEC §Implementation spirit (don't bolt Promises onto a stdlib that solves concurrency with threads). `haxe.Http` was dropped: it does not stream on hxcpp.
- Providers: two wire formats behind `enum Wire { OpenAI; Anthropic; }` — `openai` (Chat Completions SSE, the default) and `anthropic` (Messages SSE). One SSE framing loop, one decoder class per format, both emitting the same callbacks.
- SSE: hand-rolled line-framed parser.
- JSON: stdlib `haxe.Json`. JSONL is per-line so no streaming decoder needed.
- Subprocess: `sys.io.Process` — `stdout`/`stderr` are `Input` streams, `kill()` is exposed. Good enough for `bash`.
- Concurrency: [haxe-concurrent](https://lib.haxe.org/p/haxe-concurrent/) — OS threads + `ConcurrentQueue` for input / agent / render loops.
- Provider SDKs: hand-rolled — neither OpenAI nor Anthropic ship a Haxe SDK.
- Prompts: `prompts/*.md` embedded at compile time with `-resource` in `build.hxml`, read back via `haxe.Resource` — no macro needed.

## Build

```sh
just build           # debug (hxcpp, first build ~30–60 s)
just build-release   # -D no-debug -D no-traces
just dev             # build + run ./bin/Main
```

## Status

Steps 1–6 build and run (`just build` on Haxe 4.3.7 + hxcpp 4.3.2, macOS 26 SDK). The earlier "never compiled" note was stale: Haxe → C++ generation had run (`bin/include/*.h` existed) but the C++ build never succeeded — see the first two Known traps. Step 6 (agent loop) is finished for both wire formats and exposed as the SPEC's headless `--prompt`. Steps 7–8 (`delegate`, `read_history`, safe buffer, `task_*`) are not started; explorer/planner resolve their own provider/model already, but nothing switches to them yet except `--agent`.

Verified against the real APIs (2026-11-30): `--debug-prompt`, `--stream-prompt` and `--prompt` on `openai`/`gpt-6-luna` and `anthropic`/`claude-haiku-5-5`, plus `--resume <id> --prompt …` continuing a session on the other provider in both directions.

## Flags

- `--prompt "<text>"` — SPEC headless turn. Runs one user turn through the full agent loop (streaming, tools), assistant text and inline tool markers (`⊙ write({...})`, `→ 19 bytes`) on stdout, errors and a final `[usage] … stop=<reason>` on stderr, and `session: <path>` on stderr before the first request. Exit 0 on `end_turn`, 1 on provider/transport error (or any other terminal reason), 2 on missing key. Combine with `--resume <id>|last` to append the turn to an existing session — the history is rebuilt from the JSONL and converted to whichever provider the agent now resolves to. Works with stdin not a TTY.
- `--agent <explorer|planner|coder>` — which agent's provider/model/prompt/toolset to use (default `coder`). Toolsets are the SPEC's, minus the tools this track hasn't built yet.
- `--debug-prompt "<text>"` — one non-streaming request (with tools and the coder system prompt) to the **coder's** resolved provider/model; raw response JSON to stderr. Exit 0 / 1 (transport or HTTP error) / 2 (missing key, naming the variable). Also writes a session JSONL.
- `--stream-prompt "<text>"` — headless streaming without tools: `[user] <text>` then tokens on stdout, `[usage] input=<n> output=<m>` on stderr. Same exit codes. Honours `--agent`.
- `--resume <id>|last` — without `--prompt`: reopens `~/.tinyagent/sessions/<id>.jsonl`, replays user + assistant messages into scrollback (prefixed `~`), then boots the live TUI appending to the same file. Exit 2 if no session matches. Needs no API key.
- `--tool-test <name> <json-args>` — step 5 headless tool harness. Invokes one of `read`, `write`, `bash`, `grep` with the given JSON input, prints the `ToolResult` as one JSON line (`content`, `is_error`, `truncated`, `original_bytes`), exits 0 when `is_error=false`, 1 otherwise, 2 on unknown tool or invalid JSON. No session log, no provider config. Examples:
  ```sh
  ./bin/Main --tool-test read '{"path":"README.md","limit":5}'
  ./bin/Main --tool-test write '{"path":"/tmp/x","content":"hi"}'
  ./bin/Main --tool-test bash '{"command":"echo hello","timeout_s":5}'
  ./bin/Main --tool-test grep '{"pattern":"typedef","path":"src"}'
  ```
- No flag → interactive TUI. Enter runs the agent loop on the buffered text (history comes from the session JSONL, so turns build on each other); Esc cancels an in-flight stream. Every session writes to `~/.tinyagent/sessions/<ulid>.jsonl` with a sibling `<ulid>.meta.json` rewritten on clean exit and every 20 entries.

## Verifying step 6

```sh
set -a; source ../.env; set +a
./bin/Main --prompt "Create hello.txt containing exactly: hi. Then read it back and confirm."
TINYAGENT_PROVIDER=anthropic ./bin/Main --resume last --prompt "Which tools did you call, in order?"
```

## Verifying step 5

The `--tool-test` flag is the step-5 equivalent of steps 2/3's `--debug-prompt`/`--stream-prompt` — a single-command smoke test per tool:

```sh
./bin/Main --tool-test read  '{"path":"src/Tool.hx","offset":0,"limit":10}'
./bin/Main --tool-test write '{"path":"/tmp/ta-step5","content":"hi\n"}'
./bin/Main --tool-test bash  '{"command":"ls src"}'
./bin/Main --tool-test grep  '{"pattern":"Tool","path":"src","case_insensitive":false}'
```

Each prints a `ToolResult` JSON blob. Cross-check `is_error` / `truncated` / `original_bytes` match your expectations. `rg` availability is probed on first `grep` call and cached; remove `rg` from `$PATH` to exercise the `grep -R` fallback.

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
| `TINYAGENT_PROVIDER` | `openai` | `openai` or `anthropic`; anything else is a startup error (exit 2) |
| `TINYAGENT_<AGENT>_PROVIDER` | — | per agent (`EXPLORER`, `PLANNER`, `CODER`), wins over the global one |
| `TINYAGENT_MODEL` | provider default | openai: `gpt-6-luna` for all; anthropic: explorer `claude-haiku-5-5`, planner/coder `claude-opus-5-5` |
| `TINYAGENT_<AGENT>_MODEL` | — | per agent, wins over `TINYAGENT_MODEL` |
| `OPENAI_API_KEY` / `ANTHROPIC_API_KEY` | — | read only at the first request for that provider; missing → exit 2 naming the variable |
| `OPENAI_BASE_URL` | `https://api.openai.com/v1` | one trailing `/` stripped; any Chat Completions server works |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | one trailing `/` stripped |
| `OPENAI_REASONING_EFFORT` | `none` | sent as `reasoning_effort`; set to empty to omit the field |
| `TINYAGENT_CONTEXT_WINDOW` | `1000000` | the status footer's budget |

An empty `TINYAGENT_*` variable counts as unset. OpenAI requests send `max_completion_tokens` (never `max_tokens`) and `stream_options.include_usage: true`; both formats use a 32000-token output cap.

## Known traps

- **Top-level class names become header files — and macOS is case-insensitive.** hxcpp writes `bin/include/<Class>.h` and puts `bin/include` on the include path, so a class named `Time` produced `Time.h`, which the SDK's `#include <time.h>` picked up instead of the system header ("unknown type name 'HX_DECLARE_CLASS0'" while creating the PCH). Renamed `Time` → `Clock` and `Paths` → `SessionPaths` (`<paths.h>` is the same trap). Never name a top-level class after a libc header.
- **`-D static_link` builds a library, not a program.** On hxcpp it emits `bin/libMain.a`. Removed: the default build already links the hxcpp runtime statically, so `bin/Main` is one self-contained binary.
- **`Math.floor` returns a 32-bit `Int`.** Epoch milliseconds overflow it; the ULID timestamp was garbage (`0008…`) until switched to `Math.ffloor`.
- **curl is a runtime requirement.** Every request shells out to `curl -sS --fail-with-body [-N] -K -`. `haxe.Http` on hxcpp does _not_ stream — `onBytes`/`onData` fires once with the full body. The whole request (URL, headers including the API key, JSON body) goes to curl as a config file on stdin, so the key never shows in `ps` or touches disk.
- **hxcpp does not preserve anon-struct field order in `haxe.Json.stringify`.** Earlier steps assumed it did. Harmless — neither the APIs nor the JSONL contract care about key order — but `jq` output won't match the SPEC's example order.
- **Sparsest ecosystem of the four tinyagent impls** — expect to hand-roll most system bindings (SSE framing, ANSI TUI, both provider clients). No community crate/package rescues you here.
- **No async HTTP on hxcpp** — embrace threads + sync I/O. This is the idiomatic Haxe path per SPEC §Implementation spirit, which explicitly forbids introducing Promises/Futures when the stdlib solved concurrency differently. Step 3 cashes in on this: a dedicated reader thread blocks on `curl`'s stdout, the main thread handles input, and every `Tui` method is wrapped in a single `sys.thread.Mutex` so tokens and keystrokes can't clobber each other mid-ANSI-sequence.
- **Esc vs. arrow keys in raw mode.** A bare Esc byte (0x1B) is indistinguishable from the first byte of a CSI escape sequence (arrow keys, function keys) without a non-blocking read. During an active stream, any arrow-key press is treated as Esc → cancel. Acceptable for step 3; step 6+ may want to buffer and time-out-peek.
- **Haxe macros are powerful but have a learning curve** — budget time for the prompt-embedding macro in step 3 (compile-time slurp of `prompts/*.md` into string literals).
- **hxcpp first build compiles a lot of C++** (30–60 s on modern hardware). Incremental builds are much faster, but CI caches matter.
- **Haxe 5 is in beta (2025).** Pin to 4.3.x for now; plan to revisit after 5.0 releases to see whether macro / hxcpp stories change.

## Notable deviations from SPEC

- **TUI is the step-1 footer design**, not the current SPEC's plain line REPL: raw mode, a redrawn footer, no ANSI-free fallback. Headless modes (`--prompt` etc.) don't touch the terminal. Not reworked in this pass.
- **No Ctrl-C cancel in the TUI**: Ctrl-C exits (130); Esc cancels a stream.
- **`openai` tool results with `is_error: true`** are sent as `tool` messages prefixed `[error] ` (Chat Completions has no error flag).
- **`--prompt` + `--resume`** is an extension: the SPEC lists `--resume` for the REPL only. It is how cross-provider resume is smoke-tested headlessly.
- **Safety cap of 50 provider round-trips** per user turn (`AgentLoop.MAX_TURNS`); hitting it ends the turn with `stop=max_turns`, exit 1 under `--prompt`.
- **`{{task}}` renders as `none`** and `{{observations}}` as empty until step 8.
- **`<ulid>.meta.json` sidecar** is still written (the SPEC now says derive from the log; a cache is allowed but must be reconstructable).
