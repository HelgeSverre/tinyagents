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
