# tinyagent-sema

Sema implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- sema 2.0.0 (`brew install helgesverre/tap/sema-lang`). `sema build` embeds the program and `prompts/` (via `--include prompts`) into one binary.
- HTTP: agent turns stream through `curl -N` run under `proc/spawn`; key, headers and body go to curl on stdin (`-K -`). `--debug-prompt` uses sema's buffered `http/post`.
- Subprocesses: `proc/spawn` (own process group, live stdout/stderr buffers drained by reader threads).
- Signals: `sys/on-signal :int` + `sys/check-signals`, polled by every in-flight loop.
- JSON: built-in `json/encode` / `json/decode`; JSONL is one encode per line.
- Runtime dependencies on PATH: `bash`, `curl`, `sh`, `kill`, `chmod`; `git` and `rg` optional. All ship with stock macOS and common Linux distributions. GNU `timeout` is no longer used.

## Build

```sh
just build
just dev
```

## Status

Spec steps 1–6 done, plus the provider half of step 7: both wire formats and per-agent provider/model resolution. `delegate`, explorer, planner, `read_history`, the safe buffer and `task_*` (steps 7–8) are not implemented. Only the coder agent is wired; `--agent explorer|planner` exits 2.

- **Providers.** `openai` (Chat Completions SSE, the default) and `anthropic` (Messages SSE). Resolution per agent: `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` → `openai`, `TINYAGENT_<AGENT>_MODEL` → `TINYAGENT_MODEL` → provider default. An unknown provider exits 2 at startup, naming the variable. Keys are checked for every provider any agent resolves to, before anything is written: in `--prompt` before the session file is created, in the REPL on the first submit. A missing key exits 2.
- **Streaming.** Tokens render as they arrive: curl's stdout is polled every few ms and complete SSE frames are folded into the turn as they land. Usage is taken at end of stream (`[DONE]` / `message_stop`).
- **Request bodies.** `max_completion_tokens` / `max_tokens` = 32000 for agent turns, 1024 for `--debug-prompt`. OpenAI: `stream_options.include_usage`, `reasoning_effort` from `OPENAI_REASONING_EFFORT` (default `"none"`, omitted when empty), error tool results sent as `"Error: " + content`. Tools are always sent.
- **Session log as the only state.** Every round-trip rebuilds the request from `~/.tinyagent/sessions/<ulid>.jsonl` (directory mode 0700) and repairs it: missing tool results get `[tool call interrupted: no result recorded]`, orphaned results and duplicate `call_id`s are dropped, consecutive same-role messages merge with tool results first. No `.meta.json`. `--resume` reads `cwd` from `session_start` and works across providers in both directions.
- **Agent loop.** Tools run whenever a turn contains `tool_use` blocks, whatever the `stop_reason`. 50 round-trips per user turn, then `stop_reason` `loop_cap` (exit 1 in `--prompt`). A provider error or an empty reply never writes an assistant message.
- **Prompts.** `prompts/coder.md` is bundled into the binary and rendered per request: `{{pwd}}` (session cwd), `{{git_branch}}`, `{{date}}`, `{{model}}`, `{{tools}}` (from the tool registry), `{{task}}` = `none` until step 8.
- **Tools.** `bash` runs `bash -c <command>` with stdin `/dev/null` in its own process group and streams its output. On timeout or Ctrl-C it sends SIGTERM to the group and SIGKILL 2 s later; the result ends with `exit=<n>` or `killed after <n>s timeout`. `read`, `write`, `grep` resolve relative paths against the session cwd.
- **REPL.** Plain line loop: status line `<cwd> · <agent> · <model> · <used>/<budget>`, then `> `. Color only when stdin and stdout are TTYs and `NO_COLOR` is unset or empty. Ctrl-C during a request or tool cancels it and returns to the prompt; Ctrl-C or Ctrl-D at the idle prompt exits 0, as does `/exit`.

## Flags

- `--prompt "<text>"` — one headless user turn through the full agent loop. Text, `  ∘ tool(args)` lines and bash output go to stdout; `session: <path>` and a closing `[usage] <provider>/<model> input=N output=M turns=K tool_calls=T stop=<reason>` go to stderr. Exit 0 on `end_turn`, 1 on any other ending (provider/transport error, `max_tokens`, `loop_cap`, SIGINT), 2 on missing key. Works with stdin not a TTY. `--agent-prompt` is kept as an alias.
- `--resume <ulid>|last` — replays the session into scrollback, then opens the REPL appending to the same file. With `--prompt`, runs one headless turn on the resumed session without replaying. No such session: exit 2.
- `--debug-prompt "<text>"` — one non-streaming request to the coder's resolved provider/model with the rendered coder prompt and tool schemas; raw response JSON to stderr. Exit 0 / 1 (transport or HTTP error) / 2 (missing key). Writes no session.
- `--agent <kind>` — only `coder` today; unknown or unwired agents exit 2.
- `--tool-test <name> <json-args>` — debugging aid: runs one tool (`bash`, `grep`, `read`, `write`) and prints its result envelope, e.g. `./tinyagent-sema --tool-test bash '{"command":"ls","timeout_s":5}'`.
- `--help` — usage. Unknown flags and stray arguments exit 2.
- No flags — the REPL.

## Env

| Variable | Default | |
| --- | --- | --- |
| `TINYAGENT_PROVIDER`, `TINYAGENT_<AGENT>_PROVIDER` | `openai` | `openai` or `anthropic` |
| `TINYAGENT_MODEL`, `TINYAGENT_<AGENT>_MODEL` | provider default | |
| `OPENAI_API_KEY` | | checked only when an agent resolves to `openai` |
| `OPENAI_BASE_URL` | `https://api.openai.com/v1` | one trailing `/` stripped |
| `OPENAI_REASONING_EFFORT` | `none` | empty → field omitted |
| `ANTHROPIC_API_KEY` | | checked only when an agent resolves to `anthropic` |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | one trailing `/` stripped |
| `TINYAGENT_CONTEXT_WINDOW` | `1000000` | status-line budget |
| `NO_COLOR` | | set and non-empty → no escape sequences |

An empty variable counts as unset everywhere except `OPENAI_REASONING_EFFORT`. `just` recipes load the repo-root `.env` (`set dotenv-load`).

## Notable deviations from SPEC

- **Color needs a TTY on stdin too.** Sema can only test stdin for a TTY. stdout is probed by handing the terminal to `sh -c '[ -t 1 ]'` with `proc/run`, which refuses to run without a TTY on stdin; so with stdin redirected the output is always plain, even on a terminal.
- **Background jobs die with their command.** `proc/close` SIGKILLs the command's whole process group when the tool returns, so `server &` inside a `bash` call does not outlive the call.
- **Interactive lines are read by a child `bash`.** Sema's SIGINT handler uses `SA_RESTART`, so a blocked `io/read-line` would swallow Ctrl-C at the idle prompt. On a TTY each line is read by `bash -c 'read -r'` through `proc/run`; it dies on Ctrl-C, which the REPL treats like Ctrl-D. The line passes through a mode-0600 temp file in `$TMPDIR`. Piped stdin uses `io/read-line`.
- **The session cwd is not the process cwd.** Sema has no `chdir`, so a resumed session's cwd applies to tools (`proc/spawn :cwd`, path resolution) and the prompt, not to the process.
- `json/encode` sorts keys alphabetically in the JSONL; `jq` doesn't care.

## Known traps

- **`http/post` buffers.** Sema 2.0 has no streaming HTTP client (`http/stream` is the server-side SSE responder), hence curl.
- **curl config escapes.** Values in a `-K` config are double-quoted with `\\` and `\"` escaped, and curl turns `\n` into a newline, so the JSON body's own `\n` escapes must be doubled. The `write-out` value is written raw because it needs curl's `\n`.
- **`proc/kill` is SIGKILL only** and there is no pid accessor. The `bash` wrapper prints `$$` on stderr before `exec`, which gives the pgid for the SIGTERM.
- **`proc/wait` joins the reader threads**, so it blocks while any process still holds the pipes. The `bash` tool polls `proc/exit-code` and drains instead.
- **`\xHH;` hex escape keeps its trailing semicolon in output.** Use `\u00HH`.
- **`io/read-line` returns `nil` on EOF** in 2.0 (1.13 returned `""`).
- **`json/decode` returns keyword-keyed maps** and raises on bad input; keywords with dashes encode with the dash, so wire keys are underscore keywords.
- **Native `llm/chat` / `llm/stream` are not used.** `llm/chat` picks `max_tokens` vs `max_completion_tokens` by sniffing the base URL and owns the tool loop; `llm/stream` hides usage, stop reason and tool calls.
