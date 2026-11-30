# tinyagent-sema

Sema implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Toolchain

- sema 2.0.0 (`brew install helgesverre/tap/sema-lang`). `sema build` follows the `load`s from `src/main.sema` and embeds every source file plus `prompts/` (via `--include prompts`) into one binary.
- HTTP: agent turns stream through `curl -N` run under `proc/spawn`; key, headers and body go to curl on stdin (`-K -`). `--debug-prompt` uses sema's buffered `http/post`.
- Subprocesses: `proc/spawn` (own process group, live stdout/stderr buffers drained by reader threads).
- Signals: `sys/on-signal :int` + `sys/check-signals`, polled by every in-flight loop.
- JSON: built-in `json/encode` / `json/decode`; JSONL is one encode per line.
- Runtime dependencies on PATH: `bash`, `curl`, `sh`, `kill`, `chmod`; `git` and `rg` optional. All ship with stock macOS and common Linux distributions.

## Layout

| File | |
| --- | --- |
| `src/main.sema` | output, cancel flag, `--prompt`, the REPL, `--resume` replay, argv |
| `src/session.sema` | ULIDs, the JSONL log, request rebuilding (agent filter, delegate spans, safe buffer, repairs), history manifest |
| `src/tools.sema` | `bash`, `grep`, `read`, `write`, `read_history`, `task_*`, schemas, per-agent toolsets, transcript summaries |
| `src/providers.sema` | provider/model resolution, openai + anthropic request bodies, curl transport, both SSE folds |
| `src/agents.sema` | prompt rendering, the agent loop, `delegate`, `--debug-prompt` |

## Build

```sh
just build
just dev
```

## Status

Complete: spec steps 1–8. `scripts/smoke.sh <bin> full` passes 23/23.

- **Agents.** explorer (`bash grep read read_history`), planner (`grep read read_history task_* delegate`) and coder (all seven), each with its own provider/model and bundled prompt. `--agent` picks one for the session's life; `--resume` keeps the session's agent and `--resume` with a different `--agent` exits 2.
- **Delegation.** `delegate(agent, brief)` runs the target's loop in-process from inside the tool call (its own 50 round-trips), between `delegate_start` / `delegate_end` entries that carry `parent_call_id`. The sub-agent's request is the brief plus its own earlier entries; its last non-empty text is the tool result. Self-delegation and unknown targets return an error result without starting anything. Explorer can run on a different provider than its caller.
- **Providers.** `openai` (Chat Completions SSE, the default) and `anthropic` (Messages SSE). Connect timeout 30 s; a stream with no bytes for 120 s (`TINYAGENT_IDLE_TIMEOUT`) is killed, prints `error: no data from <provider> for <n>s`, logs no assistant message and ends the turn. Keys are checked for every provider any agent resolves to, before anything is written: in `--prompt` before the session file is created, in the REPL on the first submit. A missing key exits 2; an unknown provider exits 2 at startup, naming the variable.
- **Requests from the log.** Every round-trip rebuilds the request from `~/.tinyagent/sessions/<ulid>.jsonl`: the agent's own entries, minus its delegate spans; then the safe buffer (newest first while `ceil(bytes/4)` tokens fit in 30% of `TINYAGENT_CONTEXT_WINDOW`, stopping at the first entry that doesn't fit); then the repairs (start at a user turn, synthetic results for unanswered calls, orphans and duplicate `call_id`s dropped, same-role merge with results first). The budget counts only those entries, and the newest user turn is always kept. The system prompt ends with a one-line manifest: `History: entries 0..N are all in context.` when the budget dropped nothing, otherwise `History: entries 0..K are not in context; call read_history to fetch them. Entries K+1..N follow.`
- **`read_history`.** `offset` is an entry index (JSONL line, 0-based); `types`, `role` and `query` (case-insensitive substring of the rendered line) filter from there; `limit` (default 20) caps the lines returned. One line per entry: `[<index>] <ts> <type> <agent/role | agent/tool | from→to>: <200-char preview>`, plus a footer with the entry count. `expand_index` returns that entry's JSON line.
- **Tasks.** `task_create` writes `sessions/<ulid>/tasks-<uuid>.json` (items `t1…`, all `pending`) and moves the previous file, unchanged, to `sessions/<ulid>/archive/`. `task_update(id, status?, text?)`, `task_list()` (`# title` then `- [x] t1 text` lines with `[ ]` / `[~]` / `[-]`, or `no active task list`), `task_get_active()` (the file verbatim, or `null`). A non-zero `bash` exit is not an error (`is_error: false`, content ends `exit=<n>`); only timeout, cancel and spawn failure are. `{{task}}` renders the active list as markdown, or `none`.
- **Transcript.** Status line first, no banner. `[agent] ` opens each assistant text block, `  ⊙ tool(args)` / `    → summary` per call, bash output indented four spaces, `  ∘ delegate(…)` / `  ∘ delegate → n chars` (or `→ cancelled` / `→ error: <message>`) around a sub-agent, a refused delegate as the `∘` start line plus `    → error: <message>`, `[cancelled]`, `error: <message>`, `error: stopped after 50 model round-trips`.
- **Cancel.** Ctrl-C during a request or tool (also inside a delegated sub-agent) kills the stream or the tool's process group, logs `[cancelled by user]` for the tool and keeps non-empty partial text with `stop_reason: "cancelled"`, then returns to the prompt (`--prompt`: exit 1). Ctrl-C or Ctrl-D at the idle prompt exits 0.
- **Files.** `~/.tinyagent/`, `sessions/` and per-session directories 0700, session and task files 0600 (set with `chmod` from PATH: sema has no chmod builtin). `git_branch` is `null` outside a repository.

## Flags

- `--prompt "<text>"` — one headless user turn through the full agent loop. Transcript on stdout; `session: <path>` and a closing `[usage] <provider>/<model> input=N output=M turns=K tool_calls=T stop=<reason>` (the session agent's own round-trips) on stderr. Exit 0 on `end_turn`, 1 on any other ending, 2 on missing key. `--agent-prompt` is kept as an alias.
- `--agent explorer|planner|coder` — the session's agent (default coder).
- `--resume <ulid>|last` — replays the session into scrollback in transcript format, then opens the REPL appending to the same file. With `--prompt`, runs one headless turn on it without replaying. No such session: exit 2.
- `--debug-prompt "<text>"` — one non-streaming request to the coder's resolved provider/model; raw response JSON to stderr. Exit 0 / 1 / 2. Writes no session.
- `--tool-test <name> <json-args>` — debugging aid: runs one tool and prints its result envelope, e.g. `./tinyagent-sema --tool-test bash '{"command":"ls","timeout_s":5}'`. Session-bound tools (`read_history`, `task_*`) see no session here.
- `--help` — usage. Unknown flags and stray arguments exit 2.
- No flags — the REPL. Commands: `/help`, `/exit`, `/quit`; any other `/…` prints `unknown command: /…  (try /help)`.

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
| `TINYAGENT_IDLE_TIMEOUT` | `120` | seconds without a byte before a request is abandoned |
| `TINYAGENT_CONTEXT_WINDOW` | `1000000` | status-line budget; the safe buffer is 30% of it |
| `NO_COLOR` | | set and non-empty → no escape sequences |

An empty variable counts as unset everywhere except `OPENAI_REASONING_EFFORT`. `just` recipes load the repo-root `.env` (`set dotenv-load`).

## Notable deviations from SPEC

- **Color needs a TTY on stdin too.** Sema can only test stdin for a TTY. stdout is probed by handing the terminal to `sh -c '[ -t 1 ]'` with `proc/run`, which refuses to run without a TTY on stdin; so with stdin redirected the output is always plain, even on a terminal.
- **Background jobs die with their command.** `proc/close` SIGKILLs the command's whole process group when the tool returns, so `server &` inside a `bash` call does not outlive the call.
- **Interactive lines are read by a child `bash`.** Sema's SIGINT handler uses `SA_RESTART`, so a blocked `io/read-line` would swallow Ctrl-C at the idle prompt. On a TTY each line is read by `bash -c 'read -r'` through `proc/run`; it dies on Ctrl-C, which the REPL treats like Ctrl-D. The line passes through a mode-0600 temp file in `$TMPDIR`. Piped stdin uses `io/read-line`.
- **The session cwd is not the process cwd.** Sema has no `chdir`, so a resumed session's cwd applies to tools (`proc/spawn :cwd`, path resolution) and the prompt, not to the process.
- **No startup warning when SIGINT is ignored.** Sema cannot read a signal's disposition, so the "warn when SIGINT is ignored and stdin is a TTY" note is not implemented. Launch background tests through `perl -e '$SIG{INT}="DEFAULT"; exec @ARGV' --`.
- **No `~/.tinyagent/config.toml`** (optional in the spec); configuration is environment-only and the safe-buffer ratio is fixed at 0.3.
- **The idle timeout is enforced twice.** curl gets `connect-timeout = 30`, `speed-limit = 1`, `speed-time = <idle>` on its stdin config, but its low-speed check averages over a ~5 s window, so it fires up to ~6 s late (measured 9.5 s for a 3 s setting). The stream pump also tracks the time of the last chunk and kills curl at exactly `<idle>` seconds; curl's check (exit 28) is the backstop and maps to the same error line. `--debug-prompt` uses `http/post` with `:timeout` = the idle timeout over the whole (non-streamed) request.
- `json/encode` sorts keys alphabetically in the JSONL; `jq` doesn't care.

## Known traps

- **`http/post` buffers.** Sema 2.0 has no streaming HTTP client (`http/stream` is the server-side SSE responder), hence curl.
- **curl config escapes.** Values in a `-K` config are double-quoted with `\\` and `\"` escaped, and curl turns `\n` into a newline, so the JSON body's own `\n` escapes must be doubled. The `write-out` value is written raw because it needs curl's `\n`.
- **`proc/kill` is SIGKILL only** and there is no pid accessor. The `bash` wrapper prints `$$` on stderr before `exec`, which gives the pgid for the SIGTERM.
- **`proc/wait` joins the reader threads**, so it blocks while any process still holds the pipes. The `bash` tool polls `proc/exit-code` and drains instead.
- **`\xHH;` hex escape keeps its trailing semicolon in output.** Use `\u00HH`.
- **`io/read-line` returns `nil` on EOF** in 2.0 (1.13 returned `""`).
- **`/` on two integers is a rational**: `(/ 7 2)` prints `7/2`. The status line divides by floats.
- **`json/decode` returns keyword-keyed maps** and raises on bad input; keywords with dashes encode with the dash, so wire keys are underscore keywords.
- **Native `llm/chat` / `llm/stream` are not used.** `llm/chat` picks `max_tokens` vs `max_completion_tokens` by sniffing the base URL and owns the tool loop; `llm/stream` hides usage, stop reason and tool calls.
