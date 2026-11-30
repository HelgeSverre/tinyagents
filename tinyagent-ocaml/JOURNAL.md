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

## 2026-11-30 — Conformance pass against the tightened spec

The spec (3c5472d) dropped the footer TUI and the `.meta.json` sidecar and
turned a set of cross-track traps into requirements. This pass audits the
track against each point.

- **The TUI is gone.** `tui.ml` (raw mode, DECSTBM scroll region, redrawn
  footer, `stty size` polling) is replaced by `repl.ml`: print a status line,
  `input_line stdin`, stream the turn, repeat. It also works with piped stdin,
  which the old TUI refused. The inline rendering (`⊙ bash(…)`, `→ exit=0`,
  streamed tool output) is shared with `--prompt`, and color only appears
  when stdout is a TTY and `NO_COLOR` is empty. 263 lines of terminal code
  became 141.
- **SIGINT without raw mode.** One `Sys.Signal_handle`: while a request or
  tool is in flight it flips a `cancel` ref, at the idle prompt it raises an
  exception that exits cleanly. OCaml runs the handler when the blocking
  `select`/`read` returns `EINTR`, so the 50–100 ms poll loops in `http.ml`
  and `tool_bash.ml` pick the flag up without threads. A cancelled stream
  logs only the text that arrived (half-received tool calls are dropped), a
  cancelled tool still logs a result, so the next turn's history is valid.
- **Process groups.** `Unix.create_process` can't start a new group and OCaml
  5.2's `Unix` has no `setpgid`, but it has `setsid`. The bash tool now forks,
  calls `setsid ()` in the child, wires `/dev/null` / the pipe, and
  `execvp "bash" [| "bash"; "-c"; cmd |]` (was `bash -lc`). Timeout or cancel
  sends SIGTERM to `-pgid`, polls `kill(-pgid, 0)` for 2 s, then SIGKILL; a
  `(sleep 37 & sleep 37)` leaves nothing behind. Forking is fine because the
  program never spawns a domain. Gotcha: the agent ignores SIGPIPE, and an
  ignored disposition survives `exec`, so the child resets it first.
  The old code also appended ` 2>&1` to the command string, which only
  redirected the last command of a `;` chain; stdout and stderr are now the
  same fd. Results end in `exit=<n>` or `killed after <n>s timeout`.
- **No key on curl's command line.** The `-H "Authorization: …"` argv was
  visible in `ps`. URL and headers now go to `curl -K -` on stdin; the body is
  a 0600 temp file. Checked with `ps -axo args` during a request.
- **No `.meta.json`.** `Session.t` shrank to id, path, cwd, start agent and
  the latest usage; `--resume` reads `session_start` and folds the rest, and
  moves to the session's cwd. `tool_result` and `delegate_start` gained
  `agent` and `parent_call_id`, and reconstruction filters by the active
  agent.
- **Request repair** follows the spec's five rules: a dangling `tool_use` now
  gets a synthetic error result instead of being silently dropped, results
  are only kept right after their assistant turn, duplicates keep the first.
  Unit-tested in `test/test_safe_buffer.ml`, which now runs under a temp
  `HOME` instead of writing into the real `~/.tinyagent`.
- **Smaller fixes found by the audit:** tools run whenever a turn has calls,
  whatever `stop_reason` says; 50-round cap → `loop_cap`; key check for every
  resolved provider before the session file (interactive: before the first
  user message; the session file itself is now created lazily); Anthropic's
  `Stop` moved from `message_delta` to `message_stop`; `--debug-prompt` uses
  1024 output tokens; an empty `OPENAI_BASE_URL` no longer yields
  `/chat/completions`; the unknown-provider error names the variable; a
  2xx response cut off mid-stream (curl exit ≠ 0) is an error; timestamps
  have milliseconds; ULIDs are canonical (26 chars, uppercase Crockford,
  80 random bits from `/dev/urandom` instead of re-seeding `Random` per id);
  `~/.tinyagent/sessions` is 0700 and session files 0600; `replace_all` no
  longer goes through `Str.global_replace`, which treats `\1` in the
  replacement as a group reference. The safe-buffer walk also kept older
  messages after skipping one that didn't fit; it now stops at the first.
- `ppx_yojson_conv` left `lib/dune`: nothing used it.

Verified headless against both real APIs: `--debug-prompt` (OpenAI and
Anthropic), write+read, delegate, `read_history`, the same on
`claude-haiku-5-5`, explorer on Anthropic under an OpenAI coder, resuming an
OpenAI session on Anthropic, trailing-slash base URL, missing key (exit 2, no
session file), piped/`NO_COLOR` output with zero ESC bytes, the JSONL shape
via `jq`, a bash timeout that leaves no `sleep` behind, the piped REPL, and
SIGINT via a fifo-driven REPL (during a tool, during a stream, at idle).
Source LOC went from 2727 to 2603; `--help` cold start is 3 ms.

## 2026-11-30 — One agent per session, transcript contract

The spec (6e28cc9, 5771c3b, d689a08) fixed the transcript format, cut
in-session agent switching, and settled a dozen loose ends. This pass audits
the track against each point; the shared `scripts/smoke.sh … full` passes
23/23 against both real APIs.

- **One agent per session.** There was no `/agent` command to remove, but
  `--resume` without `--agent` continued as "the agent of the last user
  message" — a leftover from switching. `Session.t` now carries the
  `session_start` agent, `--resume` keeps it, and `--resume` plus a different
  `--agent` exits 2.
- **Requests are rebuilt from the log every round.** The runtime used to
  thread an in-memory message list through the turn and give a sub-agent only
  its brief. Now `Session.request_entries` selects the active agent's tagged
  entries plus any `delegate_start` addressed to it (the brief becomes a user
  turn), so a sub-agent remembers earlier delegations for free and there is
  one code path for fresh turns, resumed sessions and sub-agents. Each entry
  carries its log index and `ceil(bytes/4)` token estimate from the raw JSONL
  line, so the safe buffer walks entries exactly as specified and the
  manifest finally names real log indices (the old deviation is gone). Rule 0
  (start at a user turn) is a three-line recursion after the walk.
- **Transcript.** Rendering lives in `repl.ml` as two pure functions,
  `arg_summary` and `result_summary`, matching on the tool name; both are
  unit-tested. The `[agent] ` prefix used to be printed when an agent loop
  started, which left an empty `[coder] ` before a tool-only round. It now
  waits for the first non-blank text token of a round. `delegate` renders as
  `∘` lines instead of `⊙`/`→`, streamed `bash` output is indented, and
  errors print `error: …` on stdout.
- **Commands:** `/help`, `/exit`, `/quit`, everything else starting with `/`
  is `unknown command`. Replay on `--resume` was dropped so the status line is
  always the first line.
- **Status line** `<used>` is in+out of the active agent's latest assistant
  message, scanned from the log (it summed cache reads too, and a sub-agent's
  usage leaked into the caller's line).
- **Cancel logging:** a cancelled assistant message has no `usage`; a
  cancelled tool (running or not yet started) logs `[cancelled by user]`.
- **Self-delegation** returns an error result naming the agent, before any
  delegate entry is written.
- **`git_branch`** in `session_start` (`null` outside git; the prompt renders
  `no git branch`). `git rev-parse --abbrev-ref HEAD` fails in a repo with no
  commits, so it is `git symbolic-ref --short -q HEAD`, falling back to a short
  hash when detached.
- **Permissions:** `~/.tinyagent` and `sessions/` are chmodded to 0700 even
  when they already existed; task files are 0600 in 0700 dirs.
- OCaml installs a SIGINT handler even when the disposition was inherited as
  ignored, so the perl reset is not needed for this track (the tests use it
  anyway). Re-verified: fifo-driven REPL, `kill -INT` during `sleep 47` kills
  the group and returns to the prompt with `[cancelled]`; idle SIGINT exits 0;
  `--prompt` SIGINT during a tool exits 1; a mid-stream cancel keeps the
  partial text with `stop_reason: "cancelled"` and no usage.

Source LOC (lib + bin) 2481 → 2534.

## 2026-11-30 — Timeouts and the settled tool semantics

- **Timeouts.** curl gets `--connect-timeout 30`. The idle timeout lives in
  `Http.post`'s 50 ms select loop: when no byte has arrived for
  `TINYAGENT_IDLE_TIMEOUT` (default 120) seconds it SIGTERMs curl and flags
  the response; `Provider.error_message` turns that into `no data from
  <provider> for <n>s`, so the turn ends like any provider error (no assistant
  message, `--prompt` exit 1). Chosen over `--speed-limit 1 --speed-time N`,
  which curl evaluates on a windowed average. Verified with a local server that
  sends 200 + SSE headers + one chunk and stalls: `TINYAGENT_IDLE_TIMEOUT=3`
  exits 1 after 3.3 s, `[coder] partial` then `error: no data from openai for
  3s`, log = session_start + user message only.
- **Tools.** `read_history` was rewritten: `offset` is an entry index,
  filters run from there, `limit` caps results, lines are `[<i>] <ts> <type>
  <who>: <preview>` (who = agent/role, agent/tool name, or from→to), `query`
  is case-insensitive, `expand_index` returns the raw JSONL line. `task_list`
  marks are `[x] [ ] [~] [-]` with `t<n> text`; `task_get_active` returns the
  file verbatim or `null`; task files are named by a UUID v4. `bash` non-zero
  exit is no longer `is_error` (the old deviation is gone).
- **Manifest** is now always one line: `History: entries 0..N are all in
  context.` or the dropped/follow wording, N = newest log index.
- **Transcript.** Argument/result summaries clip to 79 chars + `…` (was 80 +
  `…`). Delegates: the REPL keeps one "sub-agent started" flag per open
  delegate call (set by a new `on_delegate_start` callback), so a refused
  delegate ends `    → error: …` and a started one `∘ delegate → <n> chars` /
  `cancelled` / `error: …`. Loop cap prints `error: stopped after 50 model
  round-trips`.
- smoke.sh full: 25 passed, 0 failed.

Source LOC (lib + bin) 2534 → 2608.

## 2026-11-30 — Prompt line editor and cell-exact rendering

- **Line editor** (`lib/line_editor.ml`, ~345 lines). Raw mode only inside
  `Line_editor.read`; bytes are read one at a time with `Unix.read` on fd 0,
  a pushback list for the byte that ends a malformed UTF-8 or CSI sequence,
  and `Unix.select` for the 50 ms lone-`ESC` window. Keys decode into a
  variant (`Insert of int list | Backspace | … | Ignored`) and one `apply`
  matches over it exhaustively; the buffer is an `int array` of codepoints.
  Paste reads until `ESC[201~` and maps CR/LF/Tab to spaces.
- **What `Unix` lacks.** `Unix.terminal_io` has no `IEXTEN` or `ECHOCTL`
  field, and `Unix.tcsetattr` only writes the fields it knows (it does a
  tcgetattr first), so those flags survive a "restore" untouched. There is no
  ioctl either, so no `TIOCGWINSZ`. `lib/term_stubs.c` (~30 lines, dune
  `foreign_stubs`) adds both; the alternative (`stty size` per keystroke) is
  a fork per key.
- **Mode lifecycle.** The user's settings are captured once, on the first
  raw entry. Before a turn: saved settings with `ECHOCTL` cleared (spec, as
  of b1497bd — otherwise the kernel echoes the cancelling Ctrl-C as `^C`
  into the streamed text). On exit: `at_exit` restores exactly, and
  SIGTERM/SIGHUP handlers restore and re-raise with the default disposition.
  Checked in a pty: both signals while editing leave ICANON/ECHO/ISIG/IEXTEN/
  ECHOCTL/ICRNL/IXON as they were and emit `ESC[?2004l`.
- **Rendering.** Colors per SPEC → Colors (status 90, bold prompt, agent
  prefixes, 33/90/31/35 tool lines). The status line now prints at startup and
  after each turn only, not before every prompt. `bash` output is no longer
  streamed to the screen (the `on_stream`/`on_tool_output` plumbing is gone).
  `read` and `bash` line counts use the spec's `\n` rule (the old `read`
  count was off by one for files ending in a newline). Provider errors print
  the body's `error.message` without the `HTTP <n>:` prefix. `human` uses
  integer tenths, so `1250 → 1.3k` without float rounding surprises.
  `--resume` replays the log through the same callbacks the live turn uses.
- **Harness.** The first run had 13/15: pyte names SGR 33 "brown", which the
  harness didn't map to `y`. That was fixed upstream (b1497bd).
  `scripts/tui-test`: 15 passed, 0 failed. smoke.sh full: 25 passed, 0 failed.
- **Brief as the sub-agent's user message** (spec fd782c5): `delegate` now logs `{role:"user", agent:<sub-agent>}` right after `delegate_start` and requests use that; `delegate_start` stands in only for old logs without it, and replay skips it. smoke 25/25, tui-test 15/15.

Source LOC (lib + bin, incl. the C stub) 2608 → 3048.
