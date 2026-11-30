# tinyagent-ocaml

OCaml implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Status

Steps 1–8 of the spec implemented, on the two-wire-format provider contract
(`openai` default, `anthropic`). `just build` is green. Cold start ~4 ms.

- Step 1 — REPL with the spec's prompt line editor (`lib/line_editor.ml`) when stdin and stdout are TTYs, plain `input_line` otherwise; the status line is the first line printed (no banner) and repeats after every turn that reached a provider; `/help` prints `/help`, `/exit`, `/quit`; any other `/…` prints `unknown command: …  (try /help)` and sends nothing; Ctrl-D on an empty line, `/exit` and `/quit` exit 0, Ctrl-C at the prompt discards the line
- Step 2 — `--debug-prompt` dumps the coder's raw provider JSON (default `gpt-6-luna`) to stderr
- Step 3 — SSE streaming, tokens inline; Ctrl-C (SIGINT) cancels the in-flight request or tool and returns to the prompt
- Step 4 — Append-only JSONL, no sidecar; `session_start` carries `git_branch` (`null` outside git); `--resume <id>` and `--resume last` work from the `.jsonl` alone; every request is rebuilt from the log
- Step 5 — `read`, `write`, `bash` (output captured, not echoed), `grep` (rg with grep fallback)
- Step 6 — Agent loop: stream → tool_use → execute → append → resume
- Step 7 — `anthropic` wire format, per-agent provider/model resolution, explorer, `delegate(agent, brief)` (never to yourself; a sub-agent sees its briefs plus its own earlier entries)
- Step 8 — `read_history` (previews + `expand_index`), safe buffer at 30% (`ceil(bytes/4)` per JSONL entry, newest first), manifest with exact log indices, planner + `task_*`

## Toolchain

- opam 2.3+, OCaml 5.2+, dune 3.22+
- Libraries: `yojson` (the one third-party dependency), plus `unix` and `str` from the OCaml distribution
- System: `curl` for HTTP/SSE, `bash` for the `bash` tool, `rg` for grep (grep -R fallback), `jq` only for inspection
- Zero HTTP/TLS OCaml deps — `curl` subprocess is the transport. The API key never appears on its command line: URL and headers go in on stdin (`curl -K -`), the body via a 0600 temp file that is deleted afterwards

## Build

```sh
just build              # debug
just build-release      # optimized
just install            # → ~/.local/bin/tinyagent-ocaml
```

## Run

```sh
# Interactive REPL (coder by default); works with piped stdin too
just dev .

# One-shot (non-TTY friendly)
tinyagent-ocaml --prompt "create /tmp/hi.txt with 'hi'"

# Explorer / planner
tinyagent-ocaml --agent explorer --prompt "map this codebase"

# Resume (the session keeps its agent); or append one headless turn
tinyagent-ocaml --resume last
tinyagent-ocaml --resume 01M8NYKRCZ1Q8JPKAEQRK6545G
tinyagent-ocaml --resume last --prompt "what file did you create?"

# Raw provider response for the coder's provider/model
tinyagent-ocaml --debug-prompt "hello"

# Coder on OpenAI, explorer on Anthropic, in one session
TINYAGENT_EXPLORER_PROVIDER=anthropic tinyagent-ocaml --prompt "what's in this codebase?"
```

`--prompt` runs one turn through the full loop, prints `session: <path>` to
stderr, and exits 0 on `end_turn`, 1 on any other ending (provider/transport
error, `max_tokens`, `loop_cap`, Ctrl-C), 2 on a usage or configuration error
(unknown flag/agent/provider, missing key, no session to resume). Keys are
checked before the session file is created. It never touches the terminal, so
it works with stdin piped or `/dev/null`.

Flags: `--agent <explorer|planner|coder>`, `--resume <id|last>`, `--cwd <path>`,
`--prompt <text>`, `--debug-prompt <text>`, `-h/--help`. A session runs one
agent for its whole life: `--agent` picks it for a new session, `--resume`
continues with the session's agent, and `--resume` with an `--agent` naming a
different one exits 2. On `--resume` the process moves to the session's `cwd`
from `session_start` when it still exists (otherwise it warns and stays).

The transcript follows SPEC → Transcript format in both modes: `[<agent>] …`
opens each assistant text block, `  ⊙ <tool>(<args>)` / `    → <result>` for
tools (tool output itself is never echoed), `  ∘ delegate(<agent>,
"<brief>")` / `  ∘ delegate → <n> chars` around a sub-agent, `[cancelled]`,
`error: <message>`. `--resume` replays the earlier turns in the same format
after the status line. In `--prompt` mode SIGINT cancels the turn, kills the
tool's process group and exits 1.

Colors follow SPEC → Colors (status line 90, prompt bold, agent prefixes,
tool/result/delegate/error/cancel lines) only when stdout is a TTY and
`NO_COLOR` is unset or empty; piped output contains no escape sequences.

The line editor implements the spec's key table, horizontal scroll, display
width table, bracketed paste and session history. Raw mode is entered only
inside `Line_editor.read`; before a turn runs the saved cooked settings come
back with `ECHOCTL` cleared (so a cancelling Ctrl-C is not echoed as `^C`),
and they are restored exactly on every exit path (at_exit, SIGTERM, SIGHUP, which
then re-raise). `lib/term_stubs.c` (~30 lines of C) supplies what OCaml's
`Unix` lacks: `TIOCGWINSZ` and the `IEXTEN` / `ECHOCTL` flags.

## Env

Resolution per agent follows `../SPECIFICATION.md` → Providers; `just` loads
the repo-root `.env`.

| Variable | Default | |
| --- | --- | --- |
| `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` | `openai` | `openai` or `anthropic`; anything else exits 2 at startup |
| `TINYAGENT_<AGENT>_MODEL` → `TINYAGENT_MODEL` | `gpt-6-luna` (openai); `claude-haiku-5-5` explorer / `claude-opus-5-5` planner+coder (anthropic) | |
| `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` | | checked before the first request for every provider any agent resolves to; missing → exit 2 |
| `OPENAI_BASE_URL` | `https://api.openai.com/v1` | any Chat Completions server (Groq, OpenRouter, Ollama, …) |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | |
| `OPENAI_REASONING_EFFORT` | `none` | set to empty to omit the field |
| `TINYAGENT_CONTEXT_WINDOW` | `1000000` | safe buffer = 30 %, also the status-line budget |
| `TINYAGENT_IDLE_TIMEOUT` | `120` | seconds without a byte before a stream is aborted (`error: no data from <provider> for <n>s`) |

`<AGENT>` is `EXPLORER`, `PLANNER` or `CODER`. A trailing `/` on a base URL is
stripped. An empty variable counts as unset, except `OPENAI_REASONING_EFFORT`.

## Layout

```
lib/
  util.ml              Util: ULID, RFC 3339 ms timestamps, paths (0700 sessions dir), env, …
  config.ml            Env resolution: provider/model per agent, keys, base URLs, budget
  types.ml             ADTs: content_block, message, usage, stop_reason, delta
  session.ml           JSONL append, resume from session_start, per-agent reconstruct
  sse.ml               Line-framed SSE parser (event / data)
  http.ml              Curl subprocess wrapper — one `post` (config on stdin), streamed or not
  openai.ml            `openai` wire format: /chat/completions; SSE → Types.delta
  anthropic.ml         `anthropic` wire format: /v1/messages; SSE → Types.delta
  provider.ml          WIRE module type, dispatch, request repair (spec rules 2–5), error extraction
  tool.ml              Tool type + registry
  tool_{read,write,bash,grep}.ml              the core four (bash: setsid'd group, TERM→KILL)
  tool_read_history.ml                        history manifest + summaries
  tool_tasks.ml                               task_create/update/list/get_active
  tool_delegate.ml                            dispatch callback into Runtime
  tasks.ml             Task-list persistence + archive
  agent.ml             Agent spec (model / prompt / toolset) + prompt render
  prompts.ml           Auto-generated from prompts/*.md (see gen/)
  runtime.ml           Agent loop: safe buffer, stream dispatch, tools, delegate, 50-round cap
  line_editor.ml       Prompt line editor: raw mode, keys, UTF-8, scroll, history
  term_stubs.c         TIOCGWINSZ + IEXTEN/ECHOCTL (not in OCaml's Unix)
  repl.ml              REPL loop, transcript rendering + colors (shared with --prompt), replay, SIGINT
  app.ml               CLI parsing, exit codes: --debug-prompt / --prompt / REPL dispatch

gen/gen_prompts.ml     Build-time: prompts/*.md → lib/prompts.ml string literals
bin/main.ml            let () = Tinyagent_lib.App.main ()
test/test_safe_buffer.ml  Non-LLM assertions: eviction, read_history, repair rules, ids (temp HOME)
```

## Notable deviations from SPEC

- The stream idle timeout is measured by the program (time since curl last wrote a byte, checked every 50 ms), not with curl's `--speed-limit 1 --speed-time N`: curl averages speed over a sliding window, so it only approximates "no bytes for N s". The connect timeout is curl's `--connect-timeout 30`. Non-streaming `--debug-prompt` requests have no idle timeout.
- A sub-agent's provider error prints `  ∘ delegate → error: <msg>` and then ends the whole turn with `error: <msg>` (the spec's provider-error rule), so the message appears twice. A sub-agent that hits the loop cap returns an error result to its caller (`∘ delegate → error: stopped after 50 model round-trips`) and the caller continues.
- A SIGINT that arrives in the few milliseconds before the handler is installed (process startup) gets the default disposition, exit 130.
- An escape sequence whose next byte takes more than 100 ms to arrive is dropped (the spec only fixes the 50 ms lone-`ESC` window).
- A provider error without a JSON `error.message` prints `error: HTTP <status>: <body preview>`; with one, just the message.
- SIGTERM / SIGHUP restore the terminal and then re-raise the signal with the default disposition, so the exit status is "killed by signal", not a number.

## Development

Tests (non-LLM; use a throwaway `HOME`, never `~/.tinyagent`):

```sh
dune build && ./_build/default/test/test_safe_buffer.exe
```
