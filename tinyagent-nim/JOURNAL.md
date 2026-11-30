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

## 2026-11-30 — One agent per session, transcript contract, spec catch-up

The spec settled axiom 1 (one agent per session), a byte-exact transcript
format, interactive commands and a pile of edge cases. It moved twice more
while this round was in flight (c97494b: tool semantics, manifest wording,
delegate-end lines), so this entry covers all of it.

- `/agent` is gone. The REPL knows `/help`, `/exit`, `/quit`; anything else
  starting with `/` prints `unknown command: …  (try /help)` and sends
  nothing. `--resume` reads the agent from `session_start` and refuses a
  different `--agent` with exit 2; it also chdirs into the logged `cwd` (or
  warns and stays put).
- Transcript lines now come from two small tables in `app.nim`
  (`argSummary` by tool name, `ToolResult.summary` set by each tool).
  `summary` is a new in-memory field on `ToolResult`, never logged; that
  keeps per-tool knowledge (`exit=0 · 4 lines`, `2 bytes`, `no matches`) in
  the tool modules instead of re-parsing content in the printer. The
  delegate wiring uses the same field to tell "the sub-agent ran"
  (`∘ delegate → 74 chars | cancelled | error: …`) from "refused" (start
  line, then `→ error: …`, no delegate entries). Self-delegation is refused
  in the closure, which already knows the calling agent.
- `bash`: a non-zero exit is no longer `is_error`; the content ends
  `exit=<n>` (signal deaths report `128+sig`). Only timeout, cancel and
  spawn failure are errors. Streamed output is indented four spaces per
  line by a tiny stateful echo.
- Spelling: `cancelled` everywhere (stop reason, `[cancelled]`,
  `[cancelled by user]`). A cancelled turn logs its partial text with no
  `usage`; nothing for a turn cancelled before the first token. The status
  line's `<used>` is now derived from the log (the session agent's latest
  assistant message with usage), so delegations and cancels don't move it.
- Safe buffer: the agent's own `message`/`tool_result` entries, newest
  first, `ceil(len($entry)/4)` tokens each (Nim strings are UTF-8 bytes, and
  `$` reproduces the logged line), stopping at the first misfit, then
  sliding forward to a user message. The newest user turn always survives.
  The manifest is the spec's one line (`History: entries 0..N are all in
  context.`), so the model is no longer invited to call `read_history`
  every turn.
- `read_history`: `offset` is now an entry index (was "skip n matches"),
  lines are `[i] <ts> <type> <who>: <preview>`, the query matches the
  rendered line, `expand_index` returns the raw JSON line. `task_list` is
  `- [x] t1 text` markdown, `task_get_active` the file verbatim or `null`,
  archives go to `sessions/<ulid>/archive/`.
- Lazy session file: `SessionLog` queues `session_start` and opens the file
  (mode 0600) on the first real entry. A REPL that hits a missing key exits
  2 and leaves nothing behind; so does a REPL that only ran `/help`.
  `session_start` gained `git_branch` (walks up to the nearest `.git`, also
  worktree `.git` files; JSON `null` outside git, `no git branch` in
  prompts). Task files are 0600 too.
- Trap: `for x in node{"missing"}` segfaults — `{}` returns nil and the
  `items` iterator does not check. Only the smoke test's `read_history`
  call without `types` found it. Guard every optional array field.
- First printed line is the status line, also on resume (the replay comes
  after it, the "[resumed session]" banner is gone).

Smoke (`scripts/smoke.sh … full`, wrapped in `timeout 1500`): 25/25 after
the idle-timeout fix below (an earlier 24/25 was T3 reading T8's output,
since fixed in the script). SIGINT
re-verified with a fifo-driven REPL: `sleep 47` killed, `[cancelled by
user]` logged, the REPL keeps going, idle SIGINT exits 0; `--prompt` cancel
mid-stream keeps 203 chars with `stop_reason: "cancelled"` and exits 1.

Source went from 2246 to 2465 lines (with the idle timeout). Release binary 915 KB, cold start
4.0 ms.

### Follow-up — stalled streams hung the agent

A smoke run sat 85 minutes in case B: the worker was blocked on an
`ESTABLISHED` TLS socket to OpenAI that had stopped sending, and nothing
bounded the wait. `settle` (the loop that drives the worker's dispatcher in
50 ms slices) already had a cancel exit; it now also has an idle deadline.
Every `bodyStream.read()` is its own future, so "this future has been
pending for N seconds" is exactly "no bytes for N seconds", with no
timestamp bookkeeping in the SSE parser. On a stall `SseResponse.stalled`
is set, the client is closed (dropping the socket), and both wire modules
send `error: no data from <provider> for <n>s` + `Stop("error")`, which the
agent loop already treats as "log no assistant message, end the turn".
`SseResponse` became a `ref object` so the iterator can record the stall.
`TINYAGENT_IDLE_TIMEOUT` overrides 120 s; the sync `--debug-prompt` client
uses the same value as its per-operation timeout.

Verified against a 20-line Python server that sends headers and one SSE
chunk then sleeps: with `TINYAGENT_IDLE_TIMEOUT=3` both wire formats print
`[coder] partial`, then the error line, exit 1 after 3.0–3.2 s, and the log
holds only `session_start` + the user message. A server that accepts and
never answers also fails at 3 s. The spec's separate 30 s connect timeout
is not implemented (see README deviations).

## 2026-11-30 — Prompt line editor, cell-exact rendering

The spec replaced "plain `readLine` REPL" with a built-in prompt line editor
and a transcript that has to match the other tracks cell for cell
(`scripts/tui-test`, 15 pty scenarios against golden screens). Nim went
from 0/15 to 15/15.

- `lineedit.nim` (~360 lines) is the only raw-mode code. Bytes are decoded
  into a `Key` variant object (`kkInsert` carries a `Rune`, `kkPaste` a
  `seq[Rune]`, the rest carry nothing) and one `case` in `readLine` applies
  it to a `seq[Rune]` buffer. ESC handling: `poll` with a 50 ms window for a
  lone ESC, CSI read as params + final byte and looked up in a small
  `case`, so every unknown sequence is consumed whole. `std/termios` has no
  `ECHOCTL`; one `importc` line fixes that. `raise` is a Nim keyword, so the
  SIGTERM/SIGHUP handler re-raises with `kill(getpid(), sig)`.
- Terminal restore runs on every path: `defer` in `readLine` (back to
  cooked, ECHOCTL cleared, before the turn), `addExitProc` (every `quit`),
  and an async-signal-safe SIGTERM/SIGHUP handler (`tcsetattr` + bracketed
  paste off, then die by the signal). Checked in a pty: raw while editing,
  ICANON/ECHO/ECHOCTL back after SIGTERM and SIGHUP.
- Trap: the kernel echoes `^C` in cooked mode (ECHOCTL is in the default
  pty flags), so a cancelled stream rendered `[coder] partial^C`. The spec
  now says to clear ECHOCTL while a turn runs; done in `turnMode`.
- Trap: the stub provider answers with `Connection: close` and neither
  length nor chunking. `AsyncHttpClient` reads such a body with
  `recvFull(4000)`, so nothing reached the screen until the server closed,
  and the "cancel a stalled stream" scenario never saw `partial`. Real
  providers use chunked encoding, which is why the smoke test never
  noticed. The streaming path is now a small HTTP/1.1 client over an
  unbuffered `AsyncSocket` (`recv` returns what the OS has) with chunked,
  Content-Length and close framing, TLS via `wrapConnectedSocket` with
  SNI. The sync `HttpClient` stays for `--debug-prompt`. The binary shrank
  from 915 KB to 747 KB.
- Transcript fixes: `error: <message>` shows the provider's `error.message`
  only (no `http 500:` prefix); tool output is no longer echoed; `read` and
  `bash` count lines by the spec's rule (`"alpha\n"` is 1 line, it was 2,
  and `read` also stopped appending a phantom empty last line to the
  content); `/help` is exactly three lines; status numbers round half up
  in integer arithmetic (`1.2k`, `1M`). A sub-agent's provider error is
  printed once, in `∘ delegate → error: <message>`, and ends the caller's
  turn; a sub-agent loop cap is an error result and the caller continues.
- Colors are now named by role in `term.nim` (`gray` 90, `yellow` 33,
  `red` 31, `magenta` 35, `agentTag` for the bold prefixes); `dim` (SGR 2)
  is gone.
- Harness/spec issues found on the way, fixed upstream (b1497bd): pyte
  calls SGR 33 "brown", so no output could match the golden's yellow; the
  ECHOCTL gap above; the harness counted the sub-agent's brief (logged as
  an explorer-tagged user message, as before) as a coder user message.

Source 2465 → 2973 lines. Cold start 4.5 ms (release, `--help`), well
under the 300 ms budget.
