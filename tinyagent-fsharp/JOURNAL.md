# tinyagent-fsharp — implementation journal

## LOC per module

```
  284 App.fs
  232 Tui.fs
  410 Agents/Loop.fs             ← the heaviest module by design
   89 Agents/Spec.fs
  293 Providers/Anthropic.fs     ← streaming + non-streaming
  261 Providers/Groq.fs          ← OpenAI-compat, pending-queue pattern
   68 Providers/Json.fs
   57 Providers/Sse.fs
  210 Session/Log.fs
   89 Session/Meta.fs
  113 Tools/Bash.fs
   63 Tools/Read.fs
   38 Tools/Write.fs
   94 Tools/Grep.fs
  232 Tools/Task.fs
  169 Tools/ReadHistory.fs
   36 Tools/Delegate.fs
   23 Tools/Registry.fs
   66 Tools/Types.fs
  111 Common.fs
   19 Resources.fs
   10 Program.fs
----
 2967 total
```

## Startup / binary

- `dotnet tinyagent.dll --debug-prompt hi` warm: ~80 ms local overhead (+ network).
- Self-contained single-file publish: 78 MB (framework + deps bundled).
- NativeAOT: **blocked** on macOS arm64 — `ld: library 'ssl' not found`. Homebrew OpenSSL path isn't on the default linker search path; doable but adds a fragile build dep. Fell back to `-p:PublishSingleFile=true` without AOT.

## What felt elegant

- **Discriminated union for provider deltas.** `Delta = TextDelta | ToolUseStart | ToolUseDelta | ToolUseStop | Thinking | MessageStop | StreamError` cleanly spans both providers; Groq reuses Anthropic's DU (`type Delta = Anthropic.Delta`). The agent loop consumes one DU regardless of which provider is live.
- **Entry DU for JSONL.** Each SPEC shape is one constructor: `SessionStart`, `Message`, `ToolUse`, `ToolResult`, `DelegateStart`, `DelegateEnd`. Pattern-matching exhaustiveness made filtering, rendering, and manifest-counting all feel like simple folds.
- **Tool record.** `{ Name; Description; InputSchema; Run }` — no classes, no interfaces. A registry is just a `Map<string, Tool>`. `delegate` is a Tool whose `Run` fails loud if it escapes the loop; in practice the loop intercepts it via an `OverrideTool` hook on `LoopCtx`.
- **MailboxProcessor for the TUI.** All emit/render/status updates funnel through a single actor, so the agent-loop thread can write chunks concurrently with the input-read thread without explicit locks.

## What fought me

- **FSharp.SystemTextJson + a namespace starting with `Tinyagent`.** Adding the package caused the F# compiler to refuse to resolve `Tinyagent.Providers.Json` from downstream files with a terse "The namespace 'Providers' is not defined." Removing the dep fixed it instantly. Lost ~20 minutes before I realised the package was the culprit. We never actually needed it — working with `JsonElement` is fine.
- **Compile order in `fsproj`.** F# is single-pass; `Session/Log.fs` was listed before `Providers/Json.fs`, giving misleading "namespace not defined" errors. Easy to miss when the files live in different folders. Moved `Providers/Json.fs` + `Sse.fs` up, done.
- **`task { }` with `match` returning `bool` on one branch and `()` on the other.** The F# computation-expression machinery can't unify `TaskCode<bool, unit>` with `TaskCode<bool, bool>` across arms. Restructured both provider enumerators to set a `mutable earlyReturn : bool option` and do one `return` at the end.
- **Groq stream doesn't emit block_stop.** Anthropic streams content blocks with `content_block_stop` events; OpenAI-compat streams all tool-call arguments inside `delta.tool_calls` chunks and only signals end via `finish_reason`. Solved by adding a `Queue<Delta>` per stream — a single SSE chunk can enqueue several deltas, including synthesised `ToolUseStop`s before the final `MessageStop`.
- **Delegation vs. conversation filtering.** Without filtering, the coder's next round-trip sends Anthropic the explorer's user/assistant messages interleaved between the coder's `tool_use(delegate)` and its `tool_result`. Anthropic rejects with "tool_use ids were found without tool_result blocks immediately after". Fix: `filterForAgent` keeps only entries tagged with the current agent + their tool_results. Sub-agents each get their own filtered view.

## Tradeoffs

- **No typed provider JSON.** `JsonElement` plus a handful of helpers (`getString`, `getInt`, `tryGet`) beat threading DUs through every request/response. The JSONL entries are typed (via the `Entry` DU); the HTTP bodies stay as `JsonElement` until we need to read a specific field.
- **Manifest is agent-scoped.** Because we filter per-agent, the manifest numbers are "evicted coder entries" rather than "global". Good enough for the model; arguably more honest.
- **TUI is still stdlib + ANSI.** Opted not to pull Spectre.Console / Terminal.Gui. The fixed-footer + scroll-region pattern is ~60 lines of ANSI and plays well with terminal scrollback per the spec's "inline, not alt-buffer" axiom.
- **Cancel via Esc.** In-TUI mode we poll `Console.KeyAvailable` on a 40 ms tick while the agent runs. A real `Channel<InputEvent>` would be cleaner but this works and stays lock-free.

## Design notes per step

### Step 2 — non-streaming

One call to `POST /v1/messages`, read body as string, return to caller. Used for `--debug-prompt`. Shape validation is deferred to whatever consumes the body.

### Step 3 — streaming

`HttpCompletionOption.ResponseHeadersRead` + our `Sse.readEvents` yields `SseEvent { EventName; Data }`. The provider adapter maps SSE-event JSON to `Delta`. `IAsyncEnumerable<Delta>` is what the agent loop consumes.

### Step 4 — JSONL

`Log.Writer` keeps an open `FileStream` with `FileShare.Read` so `jq -f - /path/file.jsonl` works while the session is live. Each `Append` writes one line + flushes.

### Step 5 — tools

Uniform `Tool` record. Bash streams via `Process.OutputDataReceived`; grep shells out to `rg` (preferred) or `grep -R`. Each tool returns a `ToolResult` with `Truncated` / `OriginalBytes` for the JSONL shape.

### Step 6 — loop

`runOneStream` consumes deltas, accumulates `assistantBlocks`, returns `(blocks, stopReason)` when `MessageStop` arrives. `runAgent` keeps looping: log the assistant message, execute any tool_use blocks inline, append `tool_result` entries, and re-invoke `runOneStream` from the updated history. Exits when an assistant turn contains no tool_uses.

### Step 7 — delegate

`OverrideTool` on `LoopCtx` is the interception point. `delegate` input is parsed, the target agent spec is selected, its loop runs to completion, its final text becomes the `ToolResult.Content`. `delegate_start` / `delegate_end` JSONL entries bracket the sub-agent run for `jq` visibility.

### Step 8 — safe buffer + read_history + planner

- `sliceBufferByBudget` walks entries newest-first until approximate char-count exceeds `ContextWindow * 0.30`. Everything older becomes "evicted".
- `ReadHistory.buildManifest` counts evicted entries by type/agent; `manifestText` renders a one-liner appended to the system prompt.
- `read_history` supports `offset/limit/types/role/query/expand_index`. Query match is case-insensitive substring over the entry preview.
- Planner's tool set contains `task_*`; each task list lives at `~/.tinyagent/sessions/<ulid>/tasks-<uuid>.json` and creating a new one archives the prior into `archive/`.

## Surprises

- .NET 10's BCL ships `System.Net.ServerSentEvents` — nice, but `IAsyncEnumerable` over a `StreamReader` is already so small it wasn't worth the extra type gymnastics.
- F# `use` bindings in a task-builder need care: `use` inside `task {}` is fine; `use` at the top of an object-expression enumerator is not. I disposed via `DisposeAsync`.
- The linter/auto-formatter aggressively touched files as I worked (the `sed` replace-all even renamed the JsonX type back to Json) — something to remember: edit files one at a time.

## Things I would do next (v1.1-ish)

- Generate `System.Text.Json` source-generated converters and flip `PublishAot=true` on. The two IL2026/IL3050 warnings are the only true blockers.
- Push the stop_reason / usage numbers from the stream into the footer status line in real time.
- Reuse the `Sse.readEvents` sink directly in the provider adapters rather than through a separate `IAsyncEnumerator<SseEvent>` — one fewer layer of allocations.
- Real `Channel<InputEvent>` for the Esc-to-cancel path; poll-every-40ms works but is ugly.

## 2026-11-30 — two wire formats, per-agent resolution

The spec dropped provider-specific clients: there is `openai` (Chat Completions) and `anthropic` (Messages), and Groq is just an `OPENAI_BASE_URL`. `Groq.fs` is gone. Each agent now resolves its own provider and model from `TINYAGENT_<AGENT>_*` → `TINYAGENT_*` → defaults (`openai` / `gpt-6-luna`), and `TINYAGENT_DEBUG_MODEL` went with it: `--debug-prompt` uses the coder's resolution.

- **`Wire.Format = OpenAI | Anthropic`** replaces `ProviderKind = Anthropic | Groq`. `Provider.fs` is the one `match` on it; `Spec.defaultModel` matches on `(format, kind)`, so a third format would fail to compile in exactly two places.
- **A neutral `Turn` DU** (`User | Assistant | ToolOutput`) sits between the JSONL entries and the wire. The log keeps Anthropic-shaped blocks; `Anthropic.fs` merges consecutive same-role turns, `OpenAI.fs` turns `tool_use` blocks into `tool_calls` with string `arguments` and tool outputs into `role: "tool"` messages. Mixed providers (coder on openai, explorer on anthropic) and `--resume` from an openai session onto anthropic both worked first try, because `call_…` and `toolu_…` ids are both valid on either side.
- **Push instead of pull.** Both old clients were ~150-line hand-written `IAsyncEnumerator`s with a pending queue. The new ones are an `onEvent: SseEvent -> bool` closure over a shared `Wire.streamSse`, pushing `Delta`s into the loop's sink. Providers went from 679 to 620 lines including JSON/SSE helpers, with usage, base URLs and error-body parsing added.
- **gpt-6-luna is strict.** Without `reasoning_effort: "none"` it rejects function tools ("Function tools with reasoning_effort are not supported for gpt-6-luna in /v1/chat/completions"); with `max_tokens` instead of `max_completion_tokens` it 400s too. With `include_usage`, usage arrives in a chunk *after* `finish_reason`, so `MessageStop` is now emitted at `[DONE]`, not at the finish chunk as the Groq client did.
- **Anthropic `message_delta.usage.output_tokens` is cumulative.** The old client added it to the `message_start` count; it now overwrites.
- **`--prompt` is its own entrypoint.** It always uses the headless UI (no footer, ANSI stripped), prints `session: <path>` to stderr, and maps a `TurnOutcome` DU (`Finished | Cancelled | Failed | KeyMissing`) to exit 0/1/2. `MissingKey` is an F# exception raised when a request is built, so it escapes `delegate`'s catch-all and aborts the turn with exit 2 instead of becoming a tool error.
- **Repairing tool pairs.** The request builder drops tool results whose call fell out of the safe buffer and stubs a result for calls that never got one. Neither had bitten yet, but both wire formats 400 on them and they would make a crashed session unresumable.

LOC: 2989 → 2906 (App 316, Loop 328, Spec 109, Wire 157, OpenAI 179, Anthropic 143, Provider 16).

## 2026-11-30 — plain REPL, derived metadata, repair rules, platform notes

The spec was tightened (root commit 3c5472d): the interactive loop is a plain line REPL, `.meta.json` is gone, request repair is spelled out, and process/HTTP/filesystem traps became requirements. Most of the work was deleting the footer TUI and auditing the rest against the new text.

- **`Tui.fs` (scroll region + 4-line footer, `Console.ReadKey` polling) is deleted.** It was hand-rolled ANSI, not Spectre.Console, so there was no package to drop. `Term.fs` (104 lines) replaces it: write a string, start a line, read a line, a color gate (`stdout` is a TTY and `NO_COLOR` empty) and the status-line formatter. `--no-tui` went with it; it only ever meant "headless UI with no input".
- **System.Console is avoided on purpose.** On Unix the first use of `Console.Out`/`Console.In` on a terminal initialises it: .NET writes terminfo's keypad-transmit sequence and reads lines through its own echo-and-edit reader in non-canonical mode. That is raw mode by another name. Stdin is a `FileStream` over fd 0, so the kernel's canonical line discipline does echo and editing, Ctrl-D is EOF and Ctrl-C is a plain SIGINT. Under `script` (a real pty) the output now holds only SGR color codes and the kernel's echo.
- **Output goes through `write(2)`, not a `FileStream`.** The first version wrapped fds 1 and 2 in `FileStream`s, and with `> log 2>&1` the `session:` line vanished: a `FileStream` over a regular file keeps its own offset and writes at it, so the two streams overwrote each other. A 25-line `Stream` over a `libc write` P/Invoke fixed it.
- **SIGINT through `PosixSignalRegistration`.** While a turn runs the handler cancels its `CancellationTokenSource`: the SSE read aborts, or bash's `WaitForExitAsync` throws and the process tree is killed. Otherwise it exits 0. Testing it from a script needed `perl -e '$SIG{INT}="DEFAULT"; exec …'`: a non-interactive shell starts `&` jobs with SIGINT ignored, and the runtime keeps an inherited ignore, so the first attempt looked like the handler was broken.
- **Log shape.** `tool_result` now carries `agent`, both delegate entries carry `from`/`to`/`parent_call_id`, and `delegate_end` is written even when the sub-agent throws or is cancelled. Without that, rule 1 (drop everything inside an open delegate) would hide all of the caller's later entries. Session files also started with a UTF-8 BOM (`Encoding.UTF8` writes a preamble), which breaks `jq` over several files; `UTF8Encoding(false)` fixed it.
- **Repair is one function, `Loop.repair`**, over the neutral `Turn[]`: start at the first user turn, drop duplicate `tool_use` ids and empty text blocks, stub `[tool call interrupted: no result recorded]` for a call with no result, drop orphan and duplicate results. Anthropic's `toMessages` puts tool results ahead of text in a merged user message. A hand-made broken log (orphan result, duplicate call id, lost call, untagged entry inside a delegate) resumed on `claude-haiku-5-5` and on `gpt-6-luna` without a 400.
- **Agent step.** A reply's tool calls run whatever its `stop_reason` says; a provider error writes no assistant message; 50 round-trips end the turn with `loop_cap`. The loop is now synchronous (`GetAwaiter().GetResult()` on the provider task) instead of `async {}` plus `Async.RunSynchronously` at each call site.
- **Providers.** Anthropic emits `Stop` at `message_stop` (it was `message_delta`). `--debug-prompt` uses `max_tokens` 1024. OpenAI error results get the `Error: ` prefix. Keys for every provider any agent resolves to are checked before the session file exists in `--prompt` mode and before the user message in the REPL. The writer is created lazily, so a failed check leaves no file.
- **Smaller fixes.** bash runs `bash -c` (was `-lc`), stdin closed, `exit=<n>` / `killed after <n>s timeout`. grep drains stderr concurrently. `~/.tinyagent/sessions` is created 0700. `--resume` takes `cwd` from `session_start`, and a missing session exits 2, as does an unknown flag (unknown arguments used to be ignored silently).

Verified headless against real APIs: debug-prompt, write/read, delegate, read_history, Anthropic, mixed providers, trailing-slash base URL, missing key (exit 2, no file), resume from the jsonl alone, JSONL shape, bash timeout (no `sleep` left behind), piped REPL, SIGINT during a tool, during a stream and at the idle prompt. The 50-trip cap was not exercised live.

LOC: 2906 → 2709 (App 324, Term 104, Loop 306, Bash 109, Log 218; Tui 232 and Meta 89 deleted).

## 2026-11-30 — one agent per session, transcript contract

The spec's axiom 1 changed: a session runs one agent for its whole life, and the transcript, the command set and several log details became exact contracts that `scripts/smoke.sh` now checks line by line.

- **Agent switching is gone.** `/coder`, `/planner`, `/explorer` and the mutable `active` binding went with it; `ParsedArgs.Agent` became an `AgentKind option` so `openSession` can tell "no `--agent`" from "`--agent coder`". A resumed session takes its agent from `session_start`, and `--agent` naming a different one is an `Error` (exit 2) before anything else runs. `--resume` now warns when the recorded cwd is gone instead of falling back silently.
- **Transcript format.** The banner and the resume replay are deleted, so the status line is the first line. Per-tool argument and result summaries are two pure functions in `Loop.fs` (`argSummary`, `resultSummary`) keyed on the tool name, reading the summary off the result text the tools already produce (`exit=<n>` header, numbered lines, `(no matches)`, the read_history header) instead of adding a summary field to `ToolResult`. Delegate calls print `∘ delegate(<agent>, "<brief 60>")` and `∘ delegate → <n> chars`; errors print `→ error: …`; provider failures print `error: …`. Thinking deltas are no longer echoed (not part of the contract). A text block after a tool call in the same reply gets its own `[agent]` prefix.
- **Commands** are matched exactly (no `Trim`) against `/help`, `/exit`, `/quit`; anything else starting with `/` prints `unknown command: …  (try /help)`.
- **Cancel logging.** `streamOnce` gained a `StreamCancelled` case: partial text blocks (half-received tool calls dropped) are written with `stop_reason: "cancelled"` and no usage, then the loop raises. A tool interrupted by SIGINT — bash, or a whole delegated sub-agent — is logged as `is_error: true`, `[cancelled by user]` and printed `→ cancelled`. `isCancel` moved from `App` to `Loop` so the tool runner can use it.
- **Safe buffer** counts `ceil(utf8_bytes(entry JSON line)/4)` using the same `Log.entryToJsonLine` the writer uses, so the estimate is over the exact bytes on disk. The newest entry is still always kept (documented as a deviation).
- **Self-delegation** now has its own message (`delegate: planner cannot delegate to itself`); it was already rejected before any delegate entry is written.
- **`git_branch`** in `session_start` (`null` outside git). `Git.currentBranch` returns an option and walks up to the nearest `.git` (directory or `gitdir:` file); the old version only looked in the cwd itself, so a session started in a subdirectory said `(no git)`. `{{git_branch}}` renders `no git branch`.
- **Permissions.** `~/.tinyagent`, `sessions/` and the task directories are forced to 0700 (also when they already exist); session files are created 0600 through `FileStreamOptions.UnixCreateMode`, task files through a small `Paths.writeOwnerFile`.
- Already conforming, verified only: per-call interleaving of standalone tool entries, repair rule 0, 50 round-trips per agent loop (each sub-agent gets its own), sub-agent requests built from the brief plus its own earlier entries, idle SIGINT exit 0, missing key in the REPL exit 2 with no file.

Verified: `scripts/smoke.sh … full` 23/23 on real OpenAI + Anthropic. SIGINT through a fifo-driven REPL under `perl -e '$SIG{INT}="DEFAULT"; exec …'`: cancelling `sleep 4417` printed `→ cancelled` / `[cancelled]`, killed the sleep, logged `[cancelled by user]`, and the next turn worked; SIGINT at the idle prompt exited 0. `--prompt` cancel mid-stream exited 1 with the partial essay logged as `stop_reason: "cancelled"`, no usage.

LOC: 2709 → 2795 (App 313, Loop 368, Common 140). Loop grew by the summary tables; App shrank by the replay, banner and switching.

## 2026-11-30 — timeouts, shared tool semantics, manifest wording

Spec changes since 0595f61: provider timeouts, tool semantics every track must agree on, an exact manifest line, and a few more transcript rows.

- **Timeouts.** `HttpClient.Timeout` was 10 minutes, an overall limit that both killed legitimately long streams and let a stalled one hang for ten minutes. Now the client is built on a `SocketsHttpHandler` with `ConnectTimeout = 30 s` and `Timeout = InfiniteTimeSpan`. The idle timeout is a small `IdleStream` wrapper around the response stream: every `ReadAsync` gets a linked `CancellationTokenSource` with `CancelAfter(idle)`, so the deadline restarts on each chunk, and a cancellation that is not the user's turns into an `IdleTimeout` exception. `streamOnce` maps it to `error: no data from <provider> for <n>s`; as with any provider failure, no assistant message is written and `--prompt` exits 1. The same deadline covers the wait for response headers. Checked against a 15-line Python server that sends `200`, SSE headers and one chunk, then sleeps: with `TINYAGENT_IDLE_TIMEOUT=3` the run exited 1 after 4.35 s wall clock (startup included), and the log held only `session_start` and the user message.
- **read_history** was rewritten to the shared contract. `offset` is now a log index rather than a position in the filtered list, filters apply from there, and `expand_index` takes a log index. Lines read `[<i>] <ts> <type> <agent/role|agent/tool|from→to>: <200-char preview>`, followed by a footer with the entry count. The transcript summary counts the `[`-prefixed lines.
- **Tasks.** `task_list` returns `- [x] t1 text` markdown or `no active task list`, and `task_get_active` returns the file's bytes verbatim (it used to re-serialise them). The archive was already at `sessions/<ulid>/archive/`.
- **bash.** A non-zero exit is no longer `is_error`. The status line (`exit=<n>`, `killed after <n>s timeout`) now comes after the output instead of before it, and the summary reads it from the last line.
- **Manifest and budget.** `ReadHistory.Manifest` (type and agent counts) is gone, replaced by the spec's one line in log indices: `History: entries 0..N are all in context.` or `… 0..K are not in context; call read_history … Entries K+1..N follow.` The budget walk runs over the active agent's entries minus standalone `tool_use` entries, which never reach the request. The buffer then starts at a user turn, and the newest user turn is kept even when it alone is over budget. That replaces the old "newest entry" rule, so the README deviation is gone.
- **Transcript.** A refused delegate prints its start line, then `    → error: …`. A delegate that started and then failed or was cancelled prints `  ∘ delegate → error: …` / `  ∘ delegate → cancelled`. The `Delegate` callback now returns `ToolResult * started` so the loop can tell the two cases apart. The loop cap prints `error: stopped after 50 model round-trips`. Truncation was already 79 chars + `…`. A resumed session already printed the status line first, with no replay.

Smoke `full`: 24/25. T3 fails by construction: since dfb7b69 the T8 block sits between N6 and T3 and reassigns `d`, so T3 reads T8's `--prompt` transcript, and `--prompt` prints no status line. The interactive N6 output does start with the status line, and T3's regex matches it.

LOC: 2795 → 2830 (Loop 402, Wire 224, ReadHistory 113).

## 2026-11-30 — terminal UI contract: prompt line editor, cell-exact rendering

The spec replaced the plain cooked-mode REPL with a built-in prompt line editor and a rendering contract checked cell for cell by `scripts/tui-test` (pty + pyte, stub provider). Before this change the track failed all 15 scenarios: cooked-mode input put `ESC[D` and half-deleted UTF-8 into messages, and colors, `/help`, line counts and error text were all off.

- **`LineEditor.fs` (new).** A `Key` DU (`Insert of Rune | Paste of string | Backspace | … | Submit | Ignored`). `readKey` turns bytes into keys: UTF-8 lead bytes wait for their continuation bytes, CSI sequences are collected up to their final byte and anything not in the table becomes `Ignored`, `ESC[200~`…`ESC[201~` becomes one `Paste`, and a lone ESC times out after 50 ms. Editing is a pure `edit : Key -> Line -> Line` over `{ Text: Rune[]; Pos }`, and history is an immutable `{ Entries; Index; Draft }` record, so recalled entries are copies for free. Only `Editor.Read` touches the terminal, and raw mode lasts exactly as long as that call. The horizontal-scroll and display-width rules are transcribed straight from the spec.
- **termios without System.Console.** `Console.ReadKey` and friends do their own echo, keypad mode and termios save/restore, so `Term.fs` P/Invokes `tcgetattr`/`tcsetattr` on a 256-byte buffer, with the flag offsets and constants picked per OS (macOS uses 64-bit `tcflag_t`, Linux 32-bit plus `c_line`; the macOS values were checked against a small C program). Input comes from `read(2)`, with `poll(2)` for the ESC timeout. `isatty` replaced `Console.IsInputRedirected`.
- **The variadic `ioctl` trap.** `TIOCGWINSZ` goes through `ioctl`, which is variadic. On Apple arm64, variadic arguments are passed on the stack, but P/Invoke puts the third argument in `x2`, so the kernel would read garbage. The fix declares a second entry point with six dummy `nativeint` arguments, which fill `x2`–`x7` and push the winsize pointer onto the stack where the callee looks for it.
- **Restore on every path.** `Term.leaveRaw` runs before a turn: the saved settings with `ECHOCTL` cleared (spec b1497bd), so the Ctrl-C that cancels a stream is not echoed as `^C`. `Term.restore` puts back the exact saved settings and runs on Ctrl-D, `/exit`, in a `finally` around the REPL loop, and from `PosixSignalRegistration` handlers for SIGTERM (exit 143) and SIGHUP (exit 129). Both write `ESC[?2004l` only if raw mode was on. A pty test that sends SIGTERM/SIGHUP mid-edit confirmed `ICANON` and `ECHO` were back and paste mode was turned off.
- **Rendering.** Status line in SGR 90, with `compact` rewritten to integer tenths (half up, `.0` dropped: `1.2k`, `1M`). Each agent prefix gets its own color (`1;36`/`1;33`/`1;35`) on the bracketed word only. Tool call lines are yellow from `⊙`, result lines bright black from `→` (red only for `→ error:`), and all delegate lines magenta. The leading spaces stay outside the SGR span. Tool output is no longer echoed (`Emit = ignore`). `/help` prints exactly three lines. The status line now follows each turn instead of each prompt, so commands, empty lines and Ctrl-C bring back only the prompt.
- **Errors.** `streamSse` reports the provider's `error.message` alone; it used to print `HTTP 500: boom`, and now prints plain `HTTP <n>` only when the body has no message. Provider failures became a `ProviderError` exception, which the top level prints. A sub-agent's provider error raises `DelegateFailed`, which the caller prints once in `∘ delegate → error: …`, logs as the tool result, and then ends the turn with `TurnAborted`. The caller used to continue.
- **Line counts.** `read` used to report `"alpha\n"` as 2 lines because the split produced a phantom empty line 2. The read tool now treats a final `\n` as a line terminator, and `lineCount` counts `\n`s plus one for an unterminated tail. The bash summary counts the output before the `exit=` line the same way.
- **Delegate brief.** Per spec fd782c5 the brief is logged twice: in `delegate_start` and, right after it, as a user `message` tagged with the sub-agent (`runAgent` now always logs its prompt, the brief for a sub-agent). Request building uses that message and no longer turns `delegate_start` into a user turn, except in old F# logs where no such message follows it; resume replay skips user messages inside a delegate span.
- **Resume replay is back.** The spec now says a resumed session prints its earlier turns. `Loop.replay` walks the log and reuses the live transcript printers (`callLine`, `resultLine`, `delegateLine`, `argSummary`, `resultSummary`).

Harness: before b1497bd, tui-test's style table expected pyte's color name `yellow`, but pyte 0.8.2 calls SGR 33 `brown`. Scenarios 10 and 13 failed on color alone until that fix.

Verified: `scripts/tui-test <bin>` 15/15, `scripts/smoke.sh <bin> full` 25/25, SIGTERM/SIGHUP mid-edit restores the tty, and a resume replay renders correctly from a hand-written log.

LOC: 2830 → 3401 (LineEditor 307 new, Term 104 → 259, Loop 402 → 479, App 313 → 339).
