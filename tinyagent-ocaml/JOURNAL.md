# tinyagent-ocaml — JOURNAL

Implementation notes on steps 2–8.

## Tradeoffs

### HTTP transport: curl subprocess, not cohttp-eio

The spec calls out `cohttp-eio + tls-eio` as recommended, but those add a
sizeable build-surface (eio + domainslib + tls + nocrypto + mirage-crypto + X.509).
For a single-binary tool whose only HTTP need is `POST /v1/messages` with SSE,
that's a lot. `curl` is guaranteed-present on macOS and any Linux distro, handles
TLS + redirects + SSE chunking perfectly, and the subprocess wrapper is ~100 LOC
(`lib/http.ml`). Streaming cancel maps to `SIGTERM`. Easy. No regrets.

### JSON codecs: hand-written, not ppx

The ppx_yojson_conv derivers emit adjacent-tag encoding (`{"tag":"Text","arg":"…"}`),
which doesn't match Anthropic's internal-tag convention (`{"type":"text","text":"…"}`).
I kept the ppx in the dep list for future use but the actual codecs in
`types.ml` + `session.ml` are hand-rolled — ~80 LOC total, easier to debug and to
evolve when the wire format shifts.

### Inline records across module boundaries

OCaml's inline-record variants (`| Tool_use of { call_id; name; input }`)
can be _pattern-matched_ from other modules but cannot be _constructed_. The
fix is a three-line smart constructor (`mk_tool_use ~call_id ~name ~input`).
The compiler's error message ("constructor expects 0 arguments") is confusing,
took me a minute to recognize. Worth remembering.

### Prompts embedded via dune rule

`gen/gen_prompts.ml` is a 30-line OCaml program that reads the three
`prompts/*.md` files and emits `lib/prompts.ml` with escaped string literals.
`dune build` runs it automatically. Cleaner than `ppx_blob` (which adds a ppx
dep for a single trick) and works with no runtime file IO.

### Module layout: flat, not nested

I skipped the `providers/` `tools/` `session/` `agents/` nesting suggested in the
prompt. With 20 modules, a flat `lib/` with `tool_*.ml` prefix is easier to
navigate, composes fine with dune, and avoids nested dune-configs. If it grew
past 40 files I'd regroup.

## Surprises

- **Dune builds are instant** after the initial cold build; edit-compile loop
  is sub-second even with a 2.3 MB binary.
- **Cold start is 4 ms.** OCaml native binaries are tiny/fast — this is nicer
  than any of the GC'd alternatives I've tried.
- **The `[DONE]` marker** in OpenAI-compatible SSE isn't a JSON payload;
  I had to special-case it in `groq.ml`. Anthropic uses proper `event:` tags
  - `{"type":"message_stop"}` which is cleaner.
- **Anthropic tool_use input streams as `input_json_delta`**, not
  structured per-field, so the accumulator buffers raw fragments and parses at
  the end. That also means malformed JSON in the stream becomes `` `String raw``
  rather than a crash (see `acc_to_blocks` in `runtime.ml`).
- **Terminal raw mode** with `Unix.tcsetattr` + `c_vmin=0, c_vtime=1` gives
  a cheap non-blocking poll that doesn't busy-loop. Simpler than any `select`
  dance.

## What felt elegant

- **ADT-first design.** `content_block`, `delta`, `entry`, `status` all as sum
  types with exhaustiveness — 90 % of the bugs the compiler could catch, did.
- **One `Tool.t` record, one registry per agent.** The whole tool system is
  `(string * Tool.t) list`. Hot-swap an agent's toolset is a `List.filter`.
- **Streaming dispatch as pure function over deltas.** `handle_delta` accumulates
  into a mutable `acc`, then `acc_to_blocks` reads it back. Parsing is decoupled
  from the provider.
- **`run_delegate` as a callback on `run_ctx`.** No circular module deps: the
  `delegate` tool pulls the sub-agent loop from the caller. `tool_delegate.ml`
  is 39 lines.
- **Prompt templating via string substitution.** No mustache, no templating DSL.
  6 `{{var}}` placeholders, 6 `Util.replace_all` calls. Done.

## What fought me

- **Inline-record construction from outside the defining module.** Took 2 build
  cycles to recognize. Smart-constructor workaround is fine but felt un-OCaml.
- **`function` + inline-record pattern + no local type hint** = cryptic
  "expects 0 arguments" error. Always annotate the arg when pattern-matching a
  foreign inline record.
- **`Stdlib.input` vs `input` variable shadowing.** `let input = …` in a
  large function shadows `Stdlib.input`. Qualify. (Hit this in `tool_grep.ml`.)
- **Yojson is split between `Yojson.Safe.Util.to_*` and `Yojson.Safe.t`** — I
  often forgot `open Yojson.Safe.Util` inside a block. Minor papercut.
- **The TUI is still the crudest part.** No multiline input, no history, no
  tab-complete. `just dev` is usable but not polished. Step 1 code grew into
  step 8 without a refactor.

## LOC by module (excluding generated `prompts.ml`)

```
  31  tool_write.ml
  34  tool.ml
  39  tool_delegate.ml
  49  config.ml
  63  sse.ml
  70  tool_read.ml
  76  tool_grep.ml
  77  agent.ml
 107  tool_tasks.ml
 113  tool_read_history.ml
 118  http.ml
 125  tasks.ml
 127  tool_bash.ml
 137  util.ml
 145  anthropic.ml
 145  types.ml
 149  app.ml
 215  groq.ml
 257  session.ml
 263  tui.ml
 304  runtime.ml

  32  gen/gen_prompts.ml        (build-time embedder)
  74  test/test_safe_buffer.ml
   1  bin/main.ml

 ~2750 total
```

## Startup + binary

```
$ time ./tinyagent-ocaml --help
 ./tinyagent-ocaml --help  0.00s user 0.00s system 77% cpu 0.004 total
$ ls -la _build/default/bin/main.exe
 -r-xr-xr-x 1 helge staff 2363096   main.exe   (2.3 MB)
```

Under 300 ms cold-start target with a lot of headroom.

## Open items / known weak spots

- **Esc cancellation in TUI** is wired to the runtime's `cancel` flag but the
  keybind only fires between characters of user input, not during active
  streaming — `read_event_nb` only runs in the main loop. A second thread or
  a select-based poll inside the streaming callback would fix it.
- **No resize reflow.** `stty size` is polled each main-loop iteration, which
  is adequate for footer redraw but doesn't re-emit the scrollback cleanly.
- **`rough_tokens` is chars / 4.** Fine for our 300k budget (never hit in
  practice). If someone wants accuracy, swap in a tiktoken-ish port.
- **Tool output streaming to the TUI** is currently aggregated-then-collapsed,
  not interleaved character-by-character as `tool_bash.ml` runs. The `on_stream`
  hook exists; wiring it to `write_scrollback` would light up bash-like streaming.
- **No `.tinyagent.toml`** — config is env-var driven. Easy to add.

## End-to-end sanity test

"create file /tmp/tinyagent-ocaml-test.txt with content 'ok'":
→ coder streams → `bash("printf 'ok' > …")` → tool_end → "Created …" → exit.
File exists, content is `ok`.

"briefly describe this codebase":
→ coder → `delegate(explorer, …)` → explorer runs 2 tool calls
(`read README.md`, `bash ls`) → returns a 10-line summary → coder incorporates.

Synthetic 50-turn session (`test/test_safe_buffer.exe`):
→ budget 60 000 tokens, 100 msgs of ~12.5k tokens each → 96 evicted, 4 kept.
`read_history({query:"Question 3"})` returns 5 matching previews.
`read_history({expand_index:3})` returns the full 50 kB entry.

## 2026-11-30 — Two wire formats, providers per agent

The spec dropped provider-specific clients. There are now exactly two wire
formats, `openai` (Chat Completions) and `anthropic` (Messages), and every
agent resolves its own provider and model from the environment. Default is
`openai` / `gpt-6-luna` for all three agents.

- **`groq.ml` became `openai.ml`.** Most of it was already Chat Completions;
  Groq is now just an `OPENAI_BASE_URL`. The request gained
  `stream_options.include_usage`, `max_completion_tokens` (gpt-6-luna 400s on
  `max_tokens`) and `reasoning_effort: "none"` (it 400s on function tools at
  any other effort). Usage now comes from the standard final chunk, not
  Groq's `x_groq` side channel.
- **`provider.ml` holds a `WIRE` module type** and picks a first-class module
  per agent: `(module Openai)` or `(module Anthropic)`. The runtime never
  matches on a provider again. This is the one place I wanted a module type
  rather than a variant, and it reads well.
- **The history needed repair, not just conversion.** `reconstruct_messages`
  used to re-add every standalone `tool_use` entry next to the assistant
  message that already held it, and it kept the explorer's entries inside the
  coder's history. Neither showed up within a single turn (the loop uses its
  in-memory history), only on the second TUI turn or on `--resume`. Now it
  skips `tool_use` entries, drops everything between `delegate_start` and
  `delegate_end`, and tags each tool_result with the caller's agent. A
  `sanitize` pass before every request drops orphaned calls/results, merges
  same-role neighbours and puts tool_results first, so a crashed turn or a
  safe-buffer cut can't 400 either API.
- **Errors became exceptions.** `Types.Provider_error` and
  `Config.Missing_key` abort the turn, including from inside a `delegate`
  (the delegate tool re-raises them rather than turning them into a tool
  error). An error is no longer written into the log as assistant text.
  `--prompt` maps them to exit 1 and 2.
- **Curl reports the status on stderr** with `-w '%{stderr}…%{http_code}'`,
  so a streamed body stays clean and an HTTP 400 JSON body is no longer
  silently swallowed by the SSE parser. `http.ml` went from two functions to
  one `post`.
- `bash` now gets `/dev/null` as stdin. It used to inherit the terminal,
  which is wrong in raw mode and could hang under `--prompt`.
- `TINYAGENT_CONTEXT_WINDOW` (default 1M) replaces the per-model table, so
  the safe buffer is 300k tokens by default.

Smoke-tested against both real APIs, headless: `--debug-prompt`, a
write+read turn, a delegate to the explorer, a `read_history` call, the same
on `anthropic`/`claude-haiku-5-5`, coder on OpenAI with the explorer on
Anthropic, `--resume` of an OpenAI session on Anthropic and the reverse, a
trailing-slash base URL, and a missing key (exit 2). LOC went from 2707 to
2695.
