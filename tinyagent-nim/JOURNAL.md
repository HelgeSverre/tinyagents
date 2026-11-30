# tinyagent-nim — Journal

Notes, tradeoffs, and surprises from implementing the tinyagent spec in Nim 2.2.

## Result

All eight steps of the spec are implemented end-to-end.

- `just build` green, no warnings.
- `just build-release` produces a **580 KB** single binary (arm64 macOS).
- Cold start: **~4.5 ms** (`tinyagent --help`). The spec targets <300 ms; we're 70× under.
- Stdlib-only. Zero nimble dependencies after step 1.

## Lines of code

```
app.nim                   502   orchestration + agent loop + batch mode
providers/anthropic.nim   244   messages.create + SSE delta translation
providers/groq.nim        259   OpenAI-compatible adapter (to/from our format)
session/log.nim           223   JSONL writer + meta + loader + lastSessionId
tui.nim                   190   raw termios + scroll region + footer
core.nim                  177   sum types, ULID, content blocks, truncation
tools/task.nim            165   task_create/update/list/get_active + render
tools/read_history.nim    131   paged summaries + expand + manifest builder
tinyagent.nim              88   CLI entrypoint
tools/registry.nim         80   tool registry + mini JSON-Schema validator
tools/bash.nim             73   streamed osproc + timeout + truncation
tools/{read,grep,write}  151   straightforward wrappers
tools/delegate.nim         48   callback tool + schema
agents/spec.nim            57   AgentSpec + promptRender + staticRead
total                   2388
```

## Design choices

- **Sync HTTP via `std/httpclient`.** The project notes suggested `chronos` for
  async streaming. In practice, `std/httpclient` with `-d:ssl` drives both
  `api.anthropic.com` and `api.groq.com` just fine, and `resp.bodyStream.readLine`
  delivers SSE lines promptly on macOS. Adding chronos would have meant pulling
  in `nim-chronos`, `nim-http-utils`, and their transitive tree, plus wrestling
  with OpenSSL linkage on macOS Sonnet. Sync + a worker thread per call is
  strictly less complexity.

- **Thread per provider call with a shared-memory channel.** `Channel[T]` in
  Nim 2 _must_ live in shared memory when the sender isn't global. I learned
  this the hard way — a stack-local channel compiles and partially runs but
  faults inside the thread trampoline. Fix: `allocShared0(sizeof(Channel[T]))`,
  `deallocShared` after `joinThread`. Noted in `app.nim` above the allocation.

- **Variant objects everywhere.** `ContentBlock`, `Delta`, `Event` are all
  tagged unions with a `case kind` discriminator. Nim's exhaustiveness on
  `case d.kind` in the stream loop caught two missing branches during
  development before running the code. Clean fit for this shape.

- **Compile-time embed of prompt templates** via `staticRead("../../../prompts/...")`.
  The released binary has no runtime filesystem dependency beyond
  `~/.tinyagent/sessions/`. Matches the "single binary" design axiom.

- **No external JSON library.** `std/json` is verbose but complete.
  `jsony` would have been prettier for the tagged variants, but sticking to
  stdlib kept the dep list at zero.

- **CLI: hand-rolled.** Nim's `parseopt` doesn't consume `val` after a
  space-separated flag unless you use `shortNoVal`/`longNoVal` whitelists.
  A 20-line hand-rolled loop is clearer and accepts positional args as the
  batch prompt. No `cligen` needed for five flags.

## Traps I hit

- **`Thread[T]` cannot be returned by value.** Copying the `Thread` handle
  breaks the internal pthread state. My first pass had
  `proc streamAnthropic(...): Thread[Job]` — it segfaulted with a nil dataFn
  inside `threadProcWrapDispatch`. Fix: callers pre-declare `var thr: Thread[Job]`
  and pass it by `var` to a `start*` proc. Spec's known-trap note about `osproc`
  applies here in spirit: Nim threading primitives want exactly one stack slot
  per handle.

- **`std/osproc.readLine` / `errorStream` deadlocks.** Honored the warning —
  bash tool uses `poStdErrToStdOut` (merge streams) + `readData` with an 8 KB
  buffer, polling `p.running`. No `readLine` anywhere near a child process.

- **Channels on the stack.** See above. The compiler doesn't warn.

- **`$` on enum recursion.** I defined
  `proc `$`*(a: AgentKind): string = ($a)`as a "helper" — that's an unbounded
recursion. Nim's generated`$`for`enum = "string-literal"` members already
  returns the string-literal form. Removed. Classic foot-gun; no runtime error,
  just a stack overflow with no traceback.

- **Anthropic message invariants.** I initially dumped tool_use JSONL entries
  back into the `messages` array when building the provider request, in
  addition to the assistant message's inline tool_use blocks. Anthropic rejects
  this with `tool_use ids must be unique`. Also: any sub-agent entries (from
  `delegate`) interleaved between a tool_use and its tool_result cause a
  different 400: `tool_use ... without tool_result blocks immediately after`.
  Fix: filter entries by `agent` field when reconstructing, so each agent sees
  only its own turns plus the delegate tool_result.

- **Esc cancel during streaming.** Fixed-mode `tcGetAttr` / `tcSetAttr` state
  machine: while streaming we flip to `VMIN=0 VTIME=0`, poll stdin in the
  consume loop, set a shared `ptr bool` cancel flag, and the HTTP thread
  checks it between SSE lines. On end of turn we flip back to `VMIN=1`.

## What felt elegant

- Embedding prompts at compile time with `staticRead` — the binary really is
  standalone, no path logic at runtime.
- Variant objects for `ContentBlock` + Anthropic's on-the-wire `{"type":...}`
  shape — `case kind` matches the spec's ADT sketch almost line-for-line.
- `truncateOutput` in `core.nim` applies the 100 KB / 2000-line rule in one
  place; every tool calls it and gets the same `(body, truncated, bytes)`
  triple. No ceremony.
- SSE parsing is ~30 lines. Line-per-line reads from the HTTP body stream,
  accumulate `data:` prefixes, dispatch on empty-line boundary. Nothing exotic.
- The history manifest + `read_history` contract: counts + range + "call
  read_history with …" — fits in 4 lines of string, and the model uses it
  correctly without any additional fine-tuning.

## What fought me

- **Subprocess streaming.** The spec was right: `std/osproc` feels like a
  loaded foot-gun. I ended up with merge-stdout+stderr + raw `readData` + a
  deadline-loop + explicit SIGKILL on timeout. It works but it's the least
  elegant module in the tree. If I rewrote it I'd spawn via `posix.pipe` +
  `fork` + `execvp` directly and cut `osproc` entirely.

- **Nim thread ergonomics.** Threads need `{.thread, nimcall.}`, handles can't
  cross stack frames, channels need shared allocation, the compiler lets all
  of that compile clean. The failure modes are silent segfaults with no
  traceback. Once I internalized "every thread handle lives exactly where
  it's joined, every channel comes from `allocShared0`," things stabilized.

- **Unused-import warnings.** Nim 2.2 is noisy about imports; kept me honest
  but required several cleanup passes. Not a real problem.

## Deviations from spec

- No interactive "re-expand collapsed tool output" keybind. Output streams
  inline during execution (head + tail summary at end); you can `jq` the
  JSONL for the full body. Could add a `/expand <callid>` command in a later
  pass.
- `/` slash commands are minimal — only `/agent <kind>` and `/exit`. Nothing
  else on the roadmap for v1.
- Context-window display (`ctxUsed/ctxBudget`) shows a constant 200 000 as the
  budget. A per-model budget map would be trivial to add (`anthropic` models
  are ~200 k; `llama-4-scout` ~128 k).
- Safe-buffer budget is measured in characters (chars/4 ≈ tokens) rather than
  doing a real tokenizer round-trip. Keeps the dependency list at zero.

## End-to-end smoke results

- `--debug-prompt "hello"` → raw JSON to stderr, text to stdout, exit 0.
- `--batch "create /tmp/tinyagent-nim-test.txt with 'ok'"` → file created,
  coder confirms, exit 0.
- `--batch "describe codebase; delegate to explorer"` → coder calls
  `delegate(explorer, …)` → explorer uses `bash` (tree), returns a summary →
  coder incorporates and finishes.
- 60-entry synthetic session + `--resume` + `read_history({query:"turn 3"})`
  → model retrieves exact entries including older-than-buffer items.

## Perf snapshot

```
binary       549 KB (release -d:lto --opt:speed)
cold start     4.5 ms
first token  ~350 ms (Anthropic Opus, not our latency)
```

## 2026-11-30 — Two wire formats, per-agent resolution

The spec dropped provider-specific clients: there are now exactly two wire
formats, `openai` (Chat Completions) and `anthropic` (Messages), each with a
base URL, and every agent resolves its own provider and model from the
environment. Default is `openai` / `gpt-6-luna` everywhere.

- `providers/groq.nim` is gone. Its OpenAI converter lived on as
  `providers/openai.nim`; the shared types (`ProviderKind`, `ProviderRequest`,
  `Delta`, the `sseData` iterator) moved out of `anthropic.nim` into
  `providers/wire.nim`, and `providers.nim` is the one `case` on the provider.
  `app.nim` lost its two thread trampolines and two request builders: one
  `Thread[StreamJob]`, one `createThread(thr, providers.runStream, job)`.
- The request carries the session's Anthropic-shaped messages untouched; each
  wire module converts on the way out. That is what makes mixed providers and
  cross-provider `--resume` free: the log never learns who produced a block.
  Verified both directions (openai session resumed on haiku and vice versa).
- Trap: OpenAI sends `finish_reason` in a chunk *before* the usage chunk. The
  old loop stopped at the first Stop delta and dropped usage. Both streams
  now remember the stop reason and send a single Stop at `[DONE]` / EOF.
- `gpt-6-luna` needs `reasoning_effort: "none"` and `max_completion_tokens`
  or it 400s on function tools. `OPENAI_REASONING_EFFORT=` (empty) omits the
  field; `existsEnv` tells empty from unset.
- Keys are read in the main thread when the request is built and travel in
  `ProviderRequest`, so the first request raises `MissingKeyError` for every
  provider any agent resolves to — before a delegate could swallow it as a
  tool error.
- The safe buffer is sized from `TINYAGENT_CONTEXT_WINDOW` (default 1M) and
  the manifest is now derived from the actual cut instead of a fixed
  "last 30 entries". The cut also slides forward to a real user turn, so the
  buffer never opens on an orphaned `tool_result` (400 on both APIs).
- `--batch` became the spec's `--prompt`, with exit codes 0/1/2 and
  `session: <path>` on stderr. It also combines with `--resume`.
- `read_history` now appends the session's total entry count; with
  `limit: 1` the model otherwise answered "1 entry".

Source went from 2388 to 2243 lines. Release binary 580 KB, cold start still
~4.5 ms.

## 2026-11-30 — Plain REPL, real streaming, process groups

The spec tightened (plain line REPL, platform notes, request repair rules,
no sidecar metadata). This round brings the track in line.

- `tui.nim` is gone: no termios, no scroll region, no redrawn footer. The
  REPL is `stdout.write(status & "\n> ")` + `stdin.readLine`, which also
  makes it work with piped stdin. The new `term.nim` is 40 lines: color
  helpers that are no-ops unless stdout is a TTY and `NO_COLOR` is empty,
  and a `sigaction` SIGINT handler. While a turn runs it sets `gCancel`
  and SIGTERMs the running command's process group; at the idle prompt it
  `_exit`s (the log is flushed after every line, so nothing is lost).
- Surprise: the track never streamed. Sync `HttpClient.request` downloads
  the whole body before returning, so `bodyStream` was a `StringStream`
  and the reply landed in one burst after ~5 s. The worker thread now uses
  `AsyncHttpClient`, whose `bodyStream` is a `FutureStream`, and drives its
  own dispatcher with `poll(50)` until each read settles. That gives first
  token at ~0.75 s and makes cancel land mid-read, so the main thread can
  always join the worker. Cost: ~300 KB of binary (880 KB release).
- `bash` moved off `std/osproc`, which can't create a process group.
  `posix_spawn` with `POSIX_SPAWN_SETPGROUP`, stdin opened on `/dev/null`,
  stdout and stderr dup'd onto one pipe read with `poll`, SIGPIPE/SIGINT
  reset to default in the child. Timeout and cancel send SIGTERM to `-pgid`,
  SIGKILL after 2 s. `sleep 30` with `timeout_s: 2` returns in 2 s with no
  stray `sleep`.
- Request repair (`repair` in `app.nim`): every tool_use gets its result or
  a synthetic "interrupted" one, orphan results go, duplicate call ids keep
  the first, same-role neighbours merge with results first. Rule 1 tracks a
  stack of open `delegate_start.from` values and skips everything inside a
  span the requesting agent opened. Checked against a hand-made broken log
  (duplicate id, orphan use and result, untagged entries in a span) on both
  providers: no 400.
- No more `.meta.json`. `--resume` needs only the `.jsonl`, takes `cwd` from
  `session_start` and exits 2 when the session does not exist. Keys are
  checked before the session file is created, so a missing key leaves no
  file behind. `~/.tinyagent` and `sessions/` are created mode 0700; the
  task directory appears only when a task list is created.
- Smaller fixes: loop cap 24 → 50 with `stop_reason: "loop_cap"`; a provider
  error never logs an assistant message, and a cancel logs only the text
  already streamed; `delegate_start` always carries `parent_call_id` and
  `delegate_end` gained `from`/`to`; openai error results get `Error: `;
  the anthropic stream stops at `message_stop`; `--debug-prompt` uses 1024
  output tokens; an unknown provider names its variable.

Source went from 2243 to 2246 lines. Cold start 4.2 ms.
