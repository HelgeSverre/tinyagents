# tinyagent-haxe

Haxe implementation of tinyagent — a minimal AI coding agent. See `../SPECIFICATION.md` for the shared contract.

## Toolchain

- Haxe 4.3+ with hxcpp target; `-D static_link` for a single native binary.
- TUI: hand-rolled ANSI via `Sys.stdout()` + raw `Sys.stdin()` — no viable Haxe TUI lib exists for the footer-plus-scrollback pattern; upside is you understand every byte.
- HTTP: stdlib `haxe.Http` (sync), driven from a worker thread — idiomatic per SPEC §Implementation spirit (don't bolt Promises onto a stdlib that solves concurrency with threads).
- SSE: hand-rolled line-framed parser, ~30 LOC.
- JSON: stdlib `haxe.Json`. JSONL is per-line so no streaming decoder needed.
- Subprocess: `sys.io.Process` — `stdout`/`stderr` are `Input` streams, `kill()` is exposed. Good enough for `bash`.
- Concurrency: [haxe-concurrent](https://lib.haxe.org/p/haxe-concurrent/) — OS threads + `ConcurrentQueue` for input / agent / render loops.
- Provider SDKs: hand-rolled — neither Anthropic nor Groq ship a Haxe SDK.

## Build

```sh
just build           # debug (hxcpp, first build ~30–60 s)
just build-release   # -D no-debug -D no-traces
just dev             # build + run ./bin/Main
```

## Status

Step 5 (tools: `read`, `write`, `bash`, `grep` + `--tool-test` flag) code written; verification blocked until Haxe installed. Install via `brew install haxe` before building — steps 1–5 have all been written but none has been compiled or run yet. Prior-step code paths are unchanged; step 5 adds `src/Tool.hx` and the `--tool-test` flag dispatch in `Main.main`. Tools are **not** yet wired into the agent loop — that's step 6.

## Flags

- `--debug-prompt "<text>"` — bypass the TUI, issue a non-streaming Anthropic Messages API call, print the raw JSON response to stderr, exit 0. Exit 1 on transport / HTTP failure, exit 2 if `ANTHROPIC_API_KEY` is unset. Accepts `--debug-prompt=<text>` too. Also writes a session JSONL under `~/.tinyagent/sessions/<ulid>.jsonl` (step 4).
- `--stream-prompt "<text>"` — headless streaming. Prints `[user] <text>` to stdout, streams the model's reply to stdout token-by-token (flushed immediately), then on completion prints a newline to stdout and `[usage] input=<n> output=<m>` to stderr. Exit 0 on clean finish, 1 on transport / HTTP / parse error, 2 on missing `ANTHROPIC_API_KEY`. Accepts `--stream-prompt=<text>` too. **Requires `curl` on `$PATH`** — see Known traps. Also writes a session JSONL (step 4).
- `--resume <id>|last` — reopens `~/.tinyagent/sessions/<id>.jsonl` (or the most recently modified one for `last`), replays user + assistant messages into scrollback (prefixed `~` to mark them as historical), then boots the live TUI appending to the SAME file. Exit 2 if no session matches. Accepts `--resume=<id>` and bare `--resume` (equivalent to `--resume last`).
- `--tool-test <name> <json-args>` — step 5 headless tool harness. Invokes one of the four tools (`read`, `write`, `bash`, `grep`) with the given JSON input, prints the `ToolResult` as a single-line JSON object on stdout (keys: `content`, `is_error`, `truncated`, `original_bytes`), and exits 0 when `is_error=false`, 1 otherwise. Exit 2 on unknown tool name or invalid JSON. Does **not** open a session log — this is a pure tool harness. Examples:
  ```sh
  ./bin/Main --tool-test read '{"path":"README.md","limit":5}'
  ./bin/Main --tool-test write '{"path":"/tmp/x","content":"hi"}'
  ./bin/Main --tool-test bash '{"command":"echo hello","timeout_s":5}'
  ./bin/Main --tool-test grep '{"pattern":"typedef","path":"src"}'
  ```
- No flag → interactive TUI. Enter sends the buffered text as a streaming prompt; tokens render inline above the footer. Esc cancels an in-flight stream. Every session writes to `~/.tinyagent/sessions/<ulid>.jsonl` with a sibling `<ulid>.meta.json` rewritten on clean exit and every 20 entries as a mid-session crash checkpoint.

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

- `ANTHROPIC_API_KEY` — coder / planner models (required for `--debug-prompt`)
- `GROQ_API_KEY` — explorer model

## Known traps

- **Toolchain not installed on dev box.** Install Haxe 4.3+ via `brew install haxe` (or `apt`/`dnf`). hxcpp also needs a host C++ toolchain (clang/gcc) available on PATH. haxelib must fetch `haxe-concurrent` (`haxelib install haxe-concurrent`) before the first build — step 3 pulls it in for thread + mutex primitives.
- **curl is a runtime requirement for streaming.** The `--stream-prompt` flag and the TUI streaming path both shell out to `curl -N -sS --fail-with-body` via `sys.io.Process`. `haxe.Http` on hxcpp does _not_ stream — `onBytes`/`onData` fires once with the full body, which defeats the point. `curl` is on every practical dev machine (macOS, all mainstream Linux distros, Windows 10+), so this is a soft dependency, but install it explicitly if you hit "curl: command not found" on a minimal container. The step-2 `--debug-prompt` path is unaffected (it still uses `haxe.Http` by default).
- **hxcpp HTTPS is the step-2 unknown.** `haxe.Http` needs SSL for `https://api.anthropic.com`. hxcpp ships mbedTLS and HTTPS _usually_ works out of the box, but this has not been validated in this tree. Two escape hatches are pre-wired: `-lib hxssl` (if the haxelib still installs cleanly on 4.3) and `-D use_curl` (shell out to `curl` via `sys.io.Process`). See the comments in `build.hxml`.
- **Sparsest ecosystem of the four tinyagent impls** — expect to hand-roll most system bindings (SSE framing, ANSI TUI, both provider clients). No community crate/package rescues you here.
- **No async HTTP on hxcpp** — embrace threads + sync I/O. This is the idiomatic Haxe path per SPEC §Implementation spirit, which explicitly forbids introducing Promises/Futures when the stdlib solved concurrency differently. Step 3 cashes in on this: a dedicated reader thread blocks on `curl`'s stdout, the main thread handles input, and every `Tui` method is wrapped in a single `sys.thread.Mutex` so tokens and keystrokes can't clobber each other mid-ANSI-sequence.
- **Esc vs. arrow keys in raw mode.** A bare Esc byte (0x1B) is indistinguishable from the first byte of a CSI escape sequence (arrow keys, function keys) without a non-blocking read. During an active stream, any arrow-key press is treated as Esc → cancel. Acceptable for step 3; step 6+ may want to buffer and time-out-peek.
- **Haxe macros are powerful but have a learning curve** — budget time for the prompt-embedding macro in step 3 (compile-time slurp of `prompts/*.md` into string literals).
- **hxcpp first build compiles a lot of C++** (30–60 s on modern hardware). Incremental builds are much faster, but CI caches matter.
- **Haxe 5 is in beta (2025).** Pin to 4.3.x for now; plan to revisit after 5.0 releases to see whether macro / hxcpp stories change.
