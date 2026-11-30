# tinyagent-swift

Swift implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- Swift 6.2+, SwiftPM, zero third-party dependencies.
- Terminal: a scrollback transcript plus a one-line prompt editor. `Terminal.swift` does termios (`tcgetattr`/`tcsetattr`), `ioctl(TIOCGWINSZ)`, byte reads with `poll` for the 50 ms lone-Esc timeout, and `DispatchSource` signal sources that restore the terminal on SIGTERM/SIGHUP; `LineEditor.swift` has the `KeyAction` enum, the byte → key decoder and the `LineEditor` struct (buffer, history, horizontal scroll). Raw mode only while a line is being edited; a turn (and a command) runs in the saved settings minus `ECHOCTL`; every exit path (`atexit`, SIGTERM, SIGHUP) puts the saved settings back exactly. Without a TTY on both stdin and stdout, a plain `readLine()`.
- HTTP/SSE: `URLSession` + `.bytes(for:)` with a ~40 LOC hand-rolled SSE line reader. No provider SDKs.
- Providers: `Providers.swift` has one `Provider` protocol (`urlRequest` + `decodeStream`, with `stream`/`complete` shared in a protocol extension), two conforming structs (`OpenAIProvider`, `AnthropicProvider`) and one `ProviderDelta` stream type.
- Prompts: `prompts/*.md` are compiled in. The `EmbedPrompts` build-tool plugin (`Plugins/EmbedPrompts`) runs the `embed-prompts` generator (`Sources/embed-prompts`), which writes `EmbeddedPrompts.swift` (escaped string constants) into the build directory. No resource bundle and no `Bundle.module`, so the release binary is self-contained.
- JSON: hand-rolled JSONL lines and task files (stable SPEC key order) + `JSONSerialization` for reading; `Encodable` for tool schemas, `Decodable` for task files.
- Subprocess: `posix_spawn` for `bash` (own process group, stdin `/dev/null`); Foundation `Process` for `rg`/`git`.

Sources (`Sources/tinyagent-swift/`): `main.swift` (CLI, session open/resume, `--prompt`, REPL, SIGINT, colors), `LineEditor.swift` (prompt line editor), `Terminal.swift` (raw mode, width, signals), `Agent.swift` (agent loop, `delegate`, transcript printing), `Tools.swift` (the seven-tool `ToolKind` enum: schemas, argument summaries, per-agent toolsets; `read`/`write`/`bash`/`grep`), `History.swift` (safe buffer, manifest, `read_history`), `Tasks.swift` (`task_*`, task file + archive), `Providers.swift` (resolution, request rebuild + repairs, both wire formats), `Session.swift` (ULID, timestamps, JSONL), `Config.swift` (env, key check, prompt rendering).

## Build

```sh
just build          # debug
just build-release  # optimized
just dev            # build + run
```

## Status

Complete (steps 1–8). Both wire formats with per-agent provider/model resolution, the full agent loop (tools, 50-round cap → `loop_cap`), explorer/planner/coder with serial in-process `delegate`, safe buffer + history manifest + `read_history`, `task_*` with per-session task files, `--prompt` / `--resume --prompt`, and the REPL with the SPEC prompt line editor. `scripts/smoke.sh <bin> full` passes 25/25; `scripts/tui-test` passes 15/15.

## Usage

`tinyagent-swift` with no flags starts the REPL as the coder (`--agent planner|explorer` picks another agent for the whole session). The first line printed is the status line (`<cwd> · <agent> · <model> · <used>/<budget>`), printed again after every turn that reached a provider. On a terminal the prompt is the SPEC line editor (Backspace/Delete, arrows, Home/End, Ctrl-A/E/B/F/U/K/W, Alt-B/F, Ctrl-arrows, Up/Down history, bracketed paste, Ctrl-L, Ctrl-C clears the line); otherwise input is a blocking `readLine()` and the line is echoed after `> ` so piped transcripts stay line-based. The transcript follows SPEC §Transcript format with SPEC §Colors: `[<agent>] …` text, `  ⊙ tool(args)`, `    → summary`, `  ∘ delegate(…)` / `  ∘ delegate → <n> chars`, `[cancelled]`, `error: …`. Tool output is not echoed. Commands: `/help` (prints `/help`, `/exit`, `/quit`), `/exit`, `/quit`; any other `/…` prints `unknown command: /…  (try /help)`.

Keys are checked on the first submit (exit 2 naming the variable), and the session file is created then, so an idle start-and-quit writes nothing. Ctrl-C during a turn cancels it (stream, sub-agent, and the running `bash` process group) and returns to the prompt. At the editor, Ctrl-C discards the line (`^C`) and never exits; Ctrl-D on an empty line, `/exit` or `/quit` exit 0. Without a TTY, SIGINT at the idle read and EOF exit 0. SIGTERM/SIGHUP restore the terminal, then the process dies by that signal. Color (SGR only) only when stdout is a TTY and `NO_COLOR` is unset or empty.

## Flags

Unknown flags exit 2 with usage. Exit codes everywhere: 0 success, 1 runtime failure, 2 usage/config error (unknown flag, agent or provider, bad `TINYAGENT_CONTEXT_WINDOW` / `TINYAGENT_SAFE_BUFFER_RATIO`, missing key, no session to resume, `--resume` with a different `--agent`).

- `--prompt "<text>"`: one user turn through the full agent loop, output on stdout, `session: <path>` on stderr. Exit 0 on `end_turn`; 1 on a provider error, `max_tokens`, `loop_cap` or SIGINT (which kills the tool's process group); 2 on missing key (checked before the session file exists).
- `--agent <explorer|planner|coder>`: the session's agent (default coder).
- `--resume <id|last>`: reopen a session by ULID or the most recently modified one (bare `--resume` = `last`). Moves into the `cwd` from `session_start` (warns and stays put if it is gone) and continues with the session's original agent; `--agent` naming a different one exits 2. With `--prompt` it appends one headless turn; otherwise the REPL replays prior messages after the first status line. Replay needs no keys and writes nothing.
- `--debug-prompt "<text>"`: one non-streaming request to the coder's provider/model with the coder's system prompt and tool schemas, `max_tokens` 1024; raw response JSON to stderr; no session file. Exit 0 / 1 / 2.
- `--tool-test <name> '<json-args>'` (debug aid): run one tool directly and print its `ToolResult` as one JSON line. Exit 0 whenever the tool ran, 2 on bad JSON or unknown tool. `read_history`, `task_*` and `delegate` need a session and return an error result here.
- `--help`: usage, exit 0.

## Env

Loaded from the repo-root `.env` by `just` (`set dotenv-load`). Full contract: `../SPECIFICATION.md` → Providers.

- `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` — checked at the first request (before anything is written) for every provider any agent resolves to. Missing → exit 2 naming the variable.
- `TINYAGENT_CONTEXT_WINDOW` — tokens, default `1000000`; the status line's budget and the safe buffer's base. Non-integer → exit 2.
- `TINYAGENT_SAFE_BUFFER_RATIO` — track extension (the spec puts this knob in `config.toml`, which is not read): fraction of the context window for the safe buffer, default `0.3`.
- `NO_COLOR` — any non-empty value disables color.
- Empty values count as unset everywhere except `OPENAI_REASONING_EFFORT`.
- `TINYAGENT_PROVIDER` / `TINYAGENT_<AGENT>_PROVIDER` — `openai` (default) | `anthropic`. Unknown value → startup error, exit 2.
- `TINYAGENT_MODEL` / `TINYAGENT_<AGENT>_MODEL` — defaults: openai `gpt-6-luna` for all agents; anthropic `claude-haiku-5-5` (explorer), `claude-opus-5-5` (planner, coder).
- `OPENAI_BASE_URL` (default `https://api.openai.com/v1`), `ANTHROPIC_BASE_URL` (default `https://api.anthropic.com`) — one trailing `/` stripped.
- `OPENAI_REASONING_EFFORT` — default `none` (required for function tools on `gpt-6-luna`); set empty to omit the field.

## Notable deviations from SPEC

- `~/.tinyagent/config.toml` is not read; the safe-buffer ratio comes from `TINYAGENT_SAFE_BUFFER_RATIO` instead.
- URLSession has no separate connect timeout: `timeoutIntervalForRequest` (the gap allowed between bytes, connecting included) carries the idle timeout (`120 s`, or `TINYAGENT_IDLE_TIMEOUT`), so connecting is bounded by that rather than by `30 s`. `timeoutIntervalForResource` is a week (the spec has no overall cap).

## Known traps

- `gpt-6-luna` 400s on Chat Completions with function tools unless `reasoning_effort` is `"none"` — verified (`OPENAI_REASONING_EFFORT=` reproduces it).
- SwiftPM resources (`Bundle.module`) ship as a separate `.bundle` next to the binary, so they don't give a single artifact. Prompts go through a build-tool plugin instead.
- Linux static binaries (via the Static Linux SDK) are ~2–3× larger than the equivalent Rust/Go output.
- macOS binaries stay dynamic against `libsystem.dylib` — `-c release` does not produce a fully static mach-O.
- A process that ignores SIGINT passes that to its children across `exec`. The REPL ignores SIGINT (the dispatch source handles it), so `bash` spawns with `POSIX_SPAWN_SETSIGDEF` to restore default dispositions. kqueue (the dispatch source) still reports a signal whose disposition is "ignore", so Ctrl-C works even when SIGINT was inherited as ignored; the REPL warns about that case only when stdin is a TTY.
- With stdin not a TTY and no path argument, `rg` searches stdin. The `grep` tool always passes a path (default `.`).
