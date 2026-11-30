# tinyagent-sema

Sema implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- sema 1.13.0+ (installed via `brew install helgesverre/tap/sema-lang`); last built and smoke-tested with sema 2.0.0.
- Build target: `sema build` (VM-hosted single binary; Rust-backed VM, fast startup). Sema 1.13 has no `--vm` flag — VM is the only build target; the `--tw` tree-walker flag exists on the runtime, not on `build`.
- LLM: sema ships native `llm/chat` / `llm/stream`, but this track speaks both wire formats over raw `http/post` (see Known traps).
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

Spec steps 1–6 done, plus the provider half of step 7: both wire formats and per-agent provider/model resolution. `delegate`, explorer, planner, `read_history`, the safe buffer and `task_*` (steps 7–8) are not implemented. Only the coder agent is wired; `--agent explorer|planner` exits 2.

- **Providers.** `openai` (Chat Completions SSE, the default) and `anthropic` (Messages SSE), both over raw `http/post`. Resolution follows the spec per agent: `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` → `openai`, `TINYAGENT_<AGENT>_MODEL` → `TINYAGENT_MODEL` → provider default (`gpt-6-luna`; Anthropic: explorer `claude-haiku-5-5`, planner/coder `claude-opus-5-5`). An unknown provider exits 2 at startup; a missing key exits 2 at the first request, naming the variable.
- **OpenAI body.** Always `max_completion_tokens` (32000, never `max_tokens`), `stream_options.include_usage: true`, and `reasoning_effort` from `OPENAI_REASONING_EFFORT` (default `"none"`, omitted when the variable is set to empty). `gpt-6-luna` returns 400 without `"none"`.
- **Session log as the only state.** Every turn rebuilds the request from `~/.tinyagent/sessions/<ulid>.jsonl`: entries for the active agent are folded into Anthropic-shaped messages, then converted to the active wire format. `--resume` therefore carries the full conversation, across providers in either direction. Tool results are logged in full (capped at 100KB / 2000 lines by the tool), so the log holds exactly what the model saw.
- **REPL.** Line-buffered: `io/read-line`, text streamed after each turn's body is parsed, tool calls inline as `  ∘ name(args)`, status line `<cwd> · <agent> · <model> · <used>/<budget>` redrawn after each turn. A provider error prints `error: HTTP <status>: <error.message>` and returns to the prompt.

## Flags

- `--prompt "<text>"` — one headless user turn through the full agent loop. Text and `  ∘ tool(args)` lines go to stdout; `session: <path>` and a closing `[usage] <provider>/<model> input=N output=M turns=K tool_calls=T` go to stderr. Exit 0 on `end_turn`, 1 on provider/transport error (or any other stop reason), 2 on missing key. Works with stdin not a TTY. `--agent-prompt` is kept as an alias.
- `--debug-prompt "<text>"` — one non-streaming request (with tools) to the coder's resolved provider/model; raw response JSON to stderr. Exit 0 / 1 (transport or HTTP error) / 2 (missing key). Writes no session.
- `--resume <ulid>|last` — replays the session into scrollback, then opens the REPL appending to the same file. Combined with `--prompt`, runs one headless turn on the resumed session without replaying.
- `--agent <kind>` — only `coder` today.
- `--tool-test <name> <json-args>` — runs one tool (`bash`, `grep`, `read`, `write`) and prints its result envelope:
  - `./tinyagent-sema --tool-test bash '{"command":"ls","timeout_s":5}'`
  - `./tinyagent-sema --tool-test read '{"path":"README.md","limit":5}'`
- No flags — the line-buffered REPL.

## Env

| Variable | Default | |
| --- | --- | --- |
| `TINYAGENT_PROVIDER`, `TINYAGENT_<AGENT>_PROVIDER` | `openai` | `openai` or `anthropic` |
| `TINYAGENT_MODEL`, `TINYAGENT_<AGENT>_MODEL` | provider default | |
| `OPENAI_API_KEY` | | read only when an agent resolves to `openai` |
| `OPENAI_BASE_URL` | `https://api.openai.com/v1` | one trailing `/` stripped |
| `OPENAI_REASONING_EFFORT` | `none` | empty → field omitted |
| `ANTHROPIC_API_KEY` | | read only when an agent resolves to `anthropic` |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | one trailing `/` stripped |
| `TINYAGENT_CONTEXT_WINDOW` | `1000000` | status-line budget |

`just` recipes load the repo-root `.env` (`set dotenv-load`).

## Notable deviations from SPEC

- **Not real network streaming.** `http/post` buffers the full body (still true in sema 2.0), so each turn's SSE is parsed after the request returns. The SSE parsers and the per-delta render path are real.
- **No Esc / Ctrl-C cancel, no raw input.** Sema exposes no raw stdin.
- **System prompt is hardcoded**, not rendered from `prompts/coder.md`. `sema build --include` could bundle the prompt files; not done yet.
- **Tools run whenever a turn contains `tool_use` blocks**, even if an OpenAI-compatible server reports `finish_reason: "stop"`; the logged `stop_reason` still follows the spec mapping.
- **An empty environment variable counts as unset** for provider/model/base-URL resolution (`OPENAI_REASONING_EFFORT` excepted, where empty means "omit").
- **`<ulid>.meta.json`** is still written next to each session as a cache; nothing reads it.
- `json/encode` sorts keys alphabetically in the JSONL; `jq` doesn't care.

## Known traps

- **Raw terminal input not exposed** — confirmed in 1.13. No `read-char`, no `read-byte`, no `termios`/`stty` wrapper. `(shell "stty -icanon -echo")` would toggle the parent tty's attributes but `io/read-line` still buffers at the language level. Full fixed-footer TUI is blocked on an upstream builtin. See JOURNAL for a suggested API.
- **EOF vs empty line** — sema 1.13's `io/read-line` returned `""` for both; 2.0 returns `nil` on EOF. Both exit the REPL.
- **`\xHH;` hex escape keeps its trailing semicolon in output** — surprising, especially when writing ANSI codes. Use `\u00HH` (4-digit unicode) instead; that form eats the delimiter cleanly.
- **`shell` returns `{:exit-code :stdout :stderr}`, not a string** — the README's earlier "returns stdout as a string" framing is wrong for 1.13.
- Streaming subprocess output not exposed — capture-then-render workaround until upstream adds streaming (not hit yet).
- **HTTP streaming is half-wired** — `http/stream` exists, but `http/post` / `http/request` buffer the full response body. We parse the SSE after it returns. sema's `llm/stream` does stream, but hides usage, stop reason and tool calls, so the agent loop can't use it.
- Single-threaded VM — no real concurrency; input/agent/render loops will be cooperatively scheduled, Esc-to-cancel will piggy-back on the agent-step tick.
- Young language (v1.x) — expect to file upstream issues and possibly send PRs as the impl progresses.
- **Native `llm/chat` is not used.** It picks `max_tokens` vs `max_completion_tokens` and `reasoning_effort` by sniffing the base URL (a non-OpenAI base URL gets `max_tokens`) and runs its own tool loop over its own message shape. The spec needs exact control of the body and a provider-neutral log, so both wire formats are hand-encoded.
