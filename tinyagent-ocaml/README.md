# tinyagent-ocaml

OCaml implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Status

Steps 1–8 of the spec implemented, on the two-wire-format provider contract
(`openai` default, `anthropic`). `just build` is green. Cold start ~4 ms.

- Step 1 — Hello TUI: footer + inline scrollback, stdlib-only
- Step 2 — `--debug-prompt` dumps the coder's raw provider JSON (default `gpt-6-luna`) to stderr
- Step 3 — SSE streaming, tokens inline; Esc cancel wired through `cancel` flag
- Step 4 — Append-only JSONL + `<ulid>.meta.json`; `--resume <id>` and `--resume last`
- Step 5 — `read`, `write`, `bash` (streamed), `grep` (rg with grep fallback)
- Step 6 — Agent loop: stream → tool_use → execute → append → resume
- Step 7 — `anthropic` wire format, per-agent provider/model resolution, explorer, `delegate(agent, brief)`
- Step 8 — `read_history` (previews + `expand_index`), safe buffer at 30%, planner + `task_*`

## Toolchain

- opam 2.3+, OCaml 5.2+, dune 3.22+
- Direct dependencies: `yojson`, `ppx_yojson_conv` (ppx not actually used yet — retained for future derivers)
- System: `curl` for HTTP/SSE, `rg` for grep (grep -R fallback), `jq` only for inspection
- Zero HTTP/TLS OCaml deps — `curl` subprocess is the transport

## Build

```sh
just build              # debug
just build-release      # optimized
just install            # → ~/.local/bin/tinyagent-ocaml
```

## Run

```sh
# TTY session (coder by default)
just dev .

# One-shot (non-TTY friendly)
tinyagent-ocaml --prompt "create /tmp/hi.txt with 'hi'"

# Explorer / planner
tinyagent-ocaml --agent explorer --prompt "map this codebase"

# Resume
tinyagent-ocaml --resume last
tinyagent-ocaml --resume 01kphdxxkt6zns7ewtmxzsdfys

# Raw provider response for the coder's provider/model
tinyagent-ocaml --debug-prompt "hello"

# Coder on OpenAI, explorer on Anthropic, in one session
TINYAGENT_EXPLORER_PROVIDER=anthropic tinyagent-ocaml --prompt "what's in this codebase?"
```

`--prompt` runs one turn through the full loop, prints `session: <path>` to
stderr, and exits 0 on `end_turn`, 1 on a provider/transport error, 2 on a
missing key. It never touches the terminal, so it works with stdin piped or
`/dev/null`.

## Env

Resolution per agent follows `../SPECIFICATION.md` → Providers; `just` loads
the repo-root `.env`.

| Variable | Default | |
| --- | --- | --- |
| `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` | `openai` | `openai` or `anthropic`; anything else exits 2 at startup |
| `TINYAGENT_<AGENT>_MODEL` → `TINYAGENT_MODEL` | `gpt-6-luna` (openai); `claude-haiku-5-5` explorer / `claude-opus-5-5` planner+coder (anthropic) | |
| `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` | | read only at the first request to that provider |
| `OPENAI_BASE_URL` | `https://api.openai.com/v1` | any Chat Completions server (Groq, OpenRouter, Ollama, …) |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | |
| `OPENAI_REASONING_EFFORT` | `none` | set to empty to omit the field |
| `TINYAGENT_CONTEXT_WINDOW` | `1000000` | safe buffer = 30 %, also the status-line budget |

`<AGENT>` is `EXPLORER`, `PLANNER` or `CODER`. A trailing `/` on a base URL is
stripped.

## Layout

```
lib/
  util.ml              Util: ulid, paths, iso timestamp, replace_all, …
  config.ml            Env resolution: provider/model per agent, keys, base URLs, budget
  types.ml             ADTs: content_block, message, usage, stop_reason, delta
  session.ml           JSONL append + meta.json + resume + reconstruct
  sse.ml               Line-framed SSE parser (event / data)
  http.ml              Curl subprocess wrapper — one `post`, streamed or not, returns status + body
  openai.ml            `openai` wire format: /chat/completions; SSE → Types.delta
  anthropic.ml         `anthropic` wire format: /v1/messages; SSE → Types.delta
  provider.ml          WIRE module type, dispatch, history repair, error extraction
  tool.ml              Tool type + registry
  tool_{read,write,bash,grep}.ml              the core four
  tool_read_history.ml                        history manifest + summaries
  tool_tasks.ml                               task_create/update/list/get_active
  tool_delegate.ml                            dispatch callback into Runtime
  tasks.ml             Task-list persistence + archive
  agent.ml             Agent spec (model / prompt / toolset) + prompt render
  prompts.ml           Auto-generated from prompts/*.md (see gen/)
  runtime.ml           Agent loop: safe buffer, stream dispatch, delegate
  tui.ml               Footer + scrollback; key events → run_turn
  app.ml               CLI parsing: --debug-prompt / --prompt / TUI dispatch

gen/gen_prompts.ml     Build-time: prompts/*.md → lib/prompts.ml string literals
bin/main.ml            let () = Tinyagent_lib.App.main ()
test/test_safe_buffer.ml  Non-LLM assertion test for step 8 eviction
```

## Notable deviations from SPEC

- Entry type `tool_use` includes an `agent` field (spec doesn't show one). Kept for readability — extra fields are harmless for consumers.
- ULID is a near-ULID: 10 chars of Crockford-base32 time + 16 random chars (lowercase). Filesystem-friendly, monotonic-ish.
- `tool_use` entries are logged alongside the assistant `message` that already carries the same block; reconstruction reads only the `message`. Entries inside a `delegate_start`/`delegate_end` span are dropped when rebuilding the caller's history.
- `delegate_end.parent_call_id` is the caller's `delegate` call id.
- The session also writes a `<ulid>.meta.json` cache (the spec permits it); `--resume` reads `cwd` from it.
- The interactive TUI predates the plain-REPL wording of the spec: it uses raw mode and a scroll-region footer. `--prompt` is the headless path and touches neither.
- Max output tokens is 32 000 on both wire formats (`max_completion_tokens` on `openai`, `max_tokens` on `anthropic`).
- An OpenAI tool result with `is_error: true` is sent as `"Error: <content>"`, since Chat Completions has no error flag.
- Explorer's shell access matches the coder's (uniform `bash` tool). Destructive-operation boundaries are enforced via the system prompt, not a denylist — per the updated SPEC.

## Development

Tests (non-LLM assertions for safe buffer + read_history):

```sh
dune build && ./_build/default/test/test_safe_buffer.exe
```
