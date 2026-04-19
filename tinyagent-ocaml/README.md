# tinyagent-ocaml

OCaml implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Status

Steps 1–8 of the spec implemented. `just build` is green. Cold start ~4 ms.

- Step 1 — Hello TUI: footer + inline scrollback, stdlib-only
- Step 2 — `--debug-prompt` dumps raw Anthropic JSON to stderr
- Step 3 — SSE streaming, tokens inline; Esc cancel wired through `cancel` flag
- Step 4 — Append-only JSONL + `<ulid>.meta.json`; `--resume <id>` and `--resume last`
- Step 5 — `read`, `write`, `bash` (streamed), `grep` (rg with grep fallback)
- Step 6 — Agent loop: stream → tool_use → execute → append → resume
- Step 7 — Groq client, explorer agent, `delegate(agent, brief)` tool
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

# Debug raw Anthropic response
tinyagent-ocaml --debug-prompt "hello"
```

## Env

- `ANTHROPIC_API_KEY` (coder / planner)
- `GROQ_API_KEY` (explorer)
- Optional: `TINYAGENT_CODER_MODEL`, `TINYAGENT_PLANNER_MODEL`, `TINYAGENT_EXPLORER_MODEL`
- Optional: `ANTHROPIC_BASE_URL`, `GROQ_BASE_URL`

## Layout

```
lib/
  util.ml              Util: ulid, paths, iso timestamp, replace_all, …
  config.ml            Defaults: models, safe-buffer budget, api bases
  types.ml             ADTs: content_block, message, usage, stop_reason, delta
  session.ml           JSONL append + meta.json + resume + reconstruct
  sse.ml               Line-framed SSE parser (event / data)
  http.ml              Curl subprocess wrapper — post_json + post_json_stream
  anthropic.ml         Anthropic /v1/messages; SSE → Types.delta
  groq.ml              Groq OpenAI-compatible chat/completions; SSE → Types.delta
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
- Context window for safe-buffer budget is a static table (200k for Opus, 128k for Llama Scout) rather than discovered from the model.
- Explorer's shell access matches the coder's (uniform `bash` tool). Destructive-operation boundaries are enforced via the system prompt, not a denylist — per the updated SPEC.

## Development

Tests (non-LLM assertions for safe buffer + read_history):

```sh
dune build && ./_build/default/test/test_safe_buffer.exe
```
