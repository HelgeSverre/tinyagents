# tinyagent-sema

Sema implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- sema 1.13.0+ (installed via `brew install helgesverre/tap/sema-lang`).
- Build target: `sema build` (VM-hosted single binary; Rust-backed VM, fast startup). Sema 1.13 has no `--vm` flag — VM is the only build target; the `--tw` tree-walker flag exists on the runtime, not on `build`.
- LLM: native `llm/chat`, `llm/complete`, `deftool`, `defagent` — this is sema's sweet spot.
- HTTP: built-in `HTTP & JSON` module.
- JSON: built-in `json/decode`, `json/encode`; JSONL is trivial (per-line).
- Subprocess: built-in `System.shell`.
- TUI: hand-rolled ANSI (`Terminal Styling` for colors) + custom raw-stdin (gap).
- Concurrency: single-threaded VM; cooperative scheduling.

## Build

```sh
just build
just dev
```

## Status

Step 6 (agent loop with tool execution) done — the coder agent now makes Anthropic requests with `tools: [...]`, parses tool_use blocks out of the SSE stream, executes each tool, and feeds `tool_result` content back on the next turn. Loops until `end_turn` or 10 turn-pairs. `--agent-prompt "<text>"` is the headless entrypoint; the interactive TUI now runs the same loop on every Enter (replacing the old `llm/stream` call). Step 3's HTTP-buffering caveat still applies — tokens for a given turn render after that turn's HTTP POST returns, not truly mid-stream. Step 5 tools remain unchanged.

Step 5: four tools, each returning `{:content :is_error :truncated :original_bytes}`. `bash` uses coreutils `timeout N bash -c <cmd>` for process bound, concatenates stdout+stderr, caps at 100KB / 2000 lines, annotates timeout exits with a `[tool:bash timed out after Ns]` tail. `grep` prefers `rg -n` and falls back to `grep -R -n` when ripgrep is missing (rg/grep exit 1 = "no matches" = non-error). `read` splits on `\n`, applies `offset`/`limit` over the line list, catches non-UTF-8 reads in `try/catch`. `write` creates parent dirs with one `file/mkdir` call (sema's `file/mkdir` IS recursive — the step-4 JOURNAL was wrong on this, see correction).

Step 4: `~/.tinyagent/sessions/<ulid>.jsonl` (append-only) + sibling `.meta.json` rewritten on clean exit. Entries are plain maps dispatched on `:type`; SessionStart + Message emitted today, tool*use/tool_result/delegate*\* land at steps 6 and 7. `--resume last` finds the latest session and replays `> <user>` + `[coder] <assistant>` lines, then drops into the live TUI appending to the same file. Sema's JSON encoder sorts keys alphabetically — semantically equivalent, `jq` filtering unaffected.

Step 1 (Hello TUI) shipped in **degraded line-buffered mode**. Full raw-mode TUI remains blocked on upstream: sema 1.13 has no raw-stdin / `read-char` / `read-byte` builtin and cannot expose or manipulate `termios`. See `JOURNAL.md` for details and a suggested API shape.

Current behaviour:

- Welcome banner + ANSI-styled status block.
- `io/read-line` reads one line at a time from stdin.
- Submitted line echoes into scrollback as `> <line>`, then the **agent loop** fires: request-with-tools → parse SSE → execute any `tool_use` blocks → append `tool_result` content → re-POST. Each tool call renders as `  ∘ <name>(<args>)` in scrollback. Loop terminates on `end_turn` or after 10 turn-pairs. The status block redraws after the loop finishes.
- Slash commands: `/exit`, `/quit`, `/help`.
- Empty line (incl. Ctrl-D-induced EOF) exits cleanly with code 0.
- Terminal is never put into raw mode, so there's nothing to restore on exit.
- `--debug-prompt "<text>"` fires a one-shot non-streaming Anthropic call and dumps the raw JSON response to stderr.
- `--stream-prompt "<text>"` POSTs with `"stream": true`, walks Anthropic's SSE events, emits text-deltas inline, and prints `[usage] input=N output=M` to stderr on `message_stop`. Exits 0.
- `--agent-prompt "<text>"` runs the full multi-turn agent loop headlessly: text to stdout, `[tool] <name>(<args>)` markers to stderr, `[usage] input=N output=M turns=K tool_calls=T` on end_turn. Exits 0.

## Flags

- `--debug-prompt "<text>"` — Step-2 smoke path. POSTs `<text>` as a single user message to the Anthropic Messages API (`claude-opus-4-5`, `max_tokens=256`) and writes the raw response body to stderr. Exit codes: 0 on 2xx, 1 on non-2xx (body printed to stderr), 2 if `ANTHROPIC_API_KEY` is unset.
- `--stream-prompt "<text>"` — Step-3 headless streaming path. POSTs with `"stream": true` (`claude-opus-4-5`, `max_tokens=1024`), parses the SSE event stream, emits each `text_delta` inline to stdout, and prints `[usage] input=N output=M` to stderr on `message_stop`. Exit codes: 0 on 2xx, 1 on non-2xx, 2 on missing key.
- `--resume <ulid>|last` — Step-4 replay path. Loads `~/.tinyagent/sessions/<ulid>.jsonl`, replays each entry into scrollback via `render-entry`, then opens the live TUI appending to the same file. `last` resolves to the most recent session (ULID ordering = mtime ordering).
- `--tool-test <name> <json-args>` — Step-5 isolation path. Runs a single tool with the given JSON arguments and prints the full result envelope to stdout. Valid tool names: `bash`, `grep`, `read`, `write`. Examples:
  - `./tinyagent-sema --tool-test bash '{"command":"ls","timeout_s":5}'`
  - `./tinyagent-sema --tool-test read '{"path":"README.md","limit":5}'`
  - `./tinyagent-sema --tool-test write '{"path":"/tmp/x.txt","content":"hi"}'`
  - `./tinyagent-sema --tool-test grep '{"pattern":"tinyagent","path":".","case_insensitive":true}'`
- `--agent-prompt "<text>"` — Step-6 headless agent loop. Runs the coder agent with all four tools wired; text-deltas go to stdout, `[tool] <name>(<args>)` markers go to stderr, `[usage] input=N output=M turns=K tool_calls=T` prints on completion. Exit 0 on `end_turn`, 1 on non-2xx, 2 on missing key. Max 10 turn-pairs. Example:
  - `./tinyagent-sema --agent-prompt "Create a file /tmp/hi.txt with contents 'hi' using write, then verify with read."`
- With no flags, starts the step-1 line-buffered TUI — now running the full agent loop on every Enter (tool_use → execute → continue).

## Env

- `ANTHROPIC_API_KEY`
- `GROQ_API_KEY`

## Known traps

- **Raw terminal input not exposed** — confirmed in 1.13. No `read-char`, no `read-byte`, no `termios`/`stty` wrapper. `(shell "stty -icanon -echo")` would toggle the parent tty's attributes but `io/read-line` still buffers at the language level. Full fixed-footer TUI is blocked on an upstream builtin. See JOURNAL for a suggested API.
- **`io/read-line` can't distinguish EOF from empty line** — both return `""`. We treat empty as exit. Upstream could return `nil` on EOF (or expose `io/eof?`).
- **`\xHH;` hex escape keeps its trailing semicolon in output** — surprising, especially when writing ANSI codes. Use `\u00HH` (4-digit unicode) instead; that form eats the delimiter cleanly.
- **`shell` returns `{:exit-code :stdout :stderr}`, not a string** — the README's earlier "returns stdout as a string" framing is wrong for 1.13.
- Streaming subprocess output not exposed — capture-then-render workaround until upstream adds streaming (not hit yet).
- **HTTP streaming is half-wired** — `http/stream` exists as a builtin and returns a stream-handler record, but `http/post` / `http/request` / `http/get` ignore the handler and still buffer the full response body. In `--stream-prompt` we therefore parse the Anthropic SSE envelope _after_ it's fully returned, then emit text-deltas with a 20 ms sleep between them to demonstrate the per-delta render path. Not real network streaming. `llm/stream` by contrast is real streaming via callback — used in the TUI path — but hides the `usage` envelope.
- **Esc-cancel not possible during a stream** — same raw-stdin gap as Step 1. In interactive mode, the user has to wait for the stream to finish. Tracked under upstream issue #35 (raw-mode).
- Single-threaded VM — no real concurrency; input/agent/render loops will be cooperatively scheduled, Esc-to-cancel will piggy-back on the agent-step tick.
- Young language (v1.x) — expect to file upstream issues and possibly send PRs as the impl progresses.
- Upside: agent primitives are native. Estimated ~30–40% of the Rust baseline to reach SPEC step 7 — mostly glue around the TUI/subprocess gaps above.
