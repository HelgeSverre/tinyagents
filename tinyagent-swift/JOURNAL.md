# tinyagent-swift — journal

## Tokens

## Wall clock

## LOC

## Startup

## Per-step notes

### Step 1: Hello TUI

**Approach.** Dep-free (Option A). `actor Terminal` owns the tty state, the input buffer, and the footer redraw. A detached `Task` reads raw bytes from `STDIN_FILENO` and calls `terminal.ingest(_:)`, which returns an optional `Event`; events feed an `AsyncStream<Event>` consumed by `main`. A second detached task reads a SIGWINCH pipe and yields `.resize`.

Raw mode via direct `termios` syscalls from `Darwin`: `ICANON | ECHO | ISIG | IEXTEN` cleared on `c_lflag`, `IXON | ICRNL | BRKINT | INPCK | ISTRIP` cleared on `c_iflag`, `OPOST` cleared on `c_oflag`, `VMIN=1 / VTIME=0`. Terminal size from `ioctl(TIOCGWINSZ)`, fallback `24x80`.

TauTUI was deliberately **not** added. Step 1 only needs a fixed footer + line-by-line scrollback — one `actor` + ~370 LOC covers it with no fetch/build surprise. TauTUI lands later (step 3/6) if the differential renderer pulls its weight.

**LOC.** `Sources/tinyagent-swift/main.swift` = 371 lines (includes comments and the `--smoke` / `--no-tui` test paths).

**Build time.** `swift build -c release`: **~3.0s** real (cold; subsequent noop builds <1s).

**Cold-start time.** `printf '\x04' | ./.build/release/tinyagent-swift --smoke > /dev/null` measured three times: **~130ms** on the first run (cold fs cache / dyld), **<10ms** warm. Well under the 300ms budget from SPEC axiom 7.

**Traps hit.**

1. **Swift 6 strict concurrency on a global `var`.** The SIGWINCH pipe fds are mutable global state, but the signal handler runs outside any actor; resolved with `nonisolated(unsafe)` + a comment explaining the benign race window (fds are written once at startup).
2. **macOS deployment target default is 10.13**, which doesn't have `Task`/`AsyncStream`. Set `platforms: [.macOS(.v13)]` in `Package.swift`.
3. **Raw-mode requires a TTY.** `tcgetattr` errors out when stdin is a pipe, which is exactly what the smoke test needs. Solved by adding a `--smoke` flag that runs the same `ingest`/`redrawFooter` path over a buffered input without touching termios. Documented in the README.
4. **Restoring the terminal on abnormal exit.** A full restore would need to save termios in a global and call `tcsetattr` from a signal handler. In practice the kernel resets the tty line discipline on process exit; we only bother with a `showCursor` + newline in `SIGTERM` to avoid a stuck-invisible cursor.
5. **Cursor parking.** The footer redraw ends with an explicit `goto` onto the input line so the terminal's blinking cursor sits where the user is typing. Without this, the cursor rode along with `escRestore` back to wherever the scrollback write left off.
6. **`@main` vs `main.swift` filename.** SwiftPM treats a file literally named `main.swift` as implicit top-level-code, which formally conflicts with `@main` on the entry struct — SourceKit flags it even though `swift build` tolerates it. Renamed `main.swift` → `App.swift`; SwiftPM picks files by extension, not name, so no other changes needed.

**Verification (manual, non-TTY).**

```
$ printf 'hi\x04' | ./.build/release/tinyagent-swift --smoke > /dev/null ; echo $?
0
```

Interactive verification (typing, backspace, Enter-into-scrollback, Ctrl-D / Ctrl-C restore) pending a human — the renderer emits the correct escape sequences (visible with `cat -v`).

**Deferred.**

- Cursor parking math breaks on wide (non-ASCII) input. Fine for step 1, revisit when we render actual agent output.
- Full `termios` restore on SIGINT/SIGTERM would need a saved-state global + async-signal-safe `tcsetattr`. Deferred.
- TauTUI adoption decision (step 3/6).

### Step 2: Provider client (Anthropic, non-streaming)

**Approach.** One POST to `https://api.anthropic.com/v1/messages` via stdlib `URLSession.shared.data(for:)` (async/await). No new deps — `swift-subprocess` / `SwiftAnthropic` / `async-http-client` were all skipped; a single round-trip doesn't earn them. `AnthropicClient` is a struct (not an actor) with one `async throws` function `debugPrompt(_:model:maxTokens:)` that returns the raw response `Data`; the caller (`runDebugPrompt` in `App.swift`) writes the bytes verbatim to stderr. `ProviderError` covers the three failure modes the spec cares about (missing key → exit 2, HTTP non-2xx → exit 1, transport → exit 1). The `--debug-prompt` branch is parsed by a tiny free function (`parseDebugPrompt`) and dispatched before the Terminal is constructed, so the TUI path stays byte-for-byte unchanged.

`Linux FoundationNetworking` guard added (`#if canImport(FoundationNetworking)`) even though the macOS-only `Package.swift` doesn't need it yet — keeps the source portable for a future Linux static build.

**LOC added.** `Provider.swift` = 92 lines (request types + one `async` function + error enum, all inclusive of comments). `App.swift` grew from 371 → 421 lines (+50: flag parser, runner, dispatch in `main`). Total new: **~142 LOC**.

**Build time.** `just build` (debug, incremental after step 1): **1.46s**.

**Verification round-trip.** `.build/debug/tinyagent-swift --debug-prompt "reply with the single word OK"` — exit 0, raw JSON to stderr:

```json
{
  "model": "claude-opus-4-5-20251101",
  "id": "msg_01VmVKp1c7nqsiwh6DP5LRhg",
  "type": "message",
  "role": "assistant",
  "content": [{ "type": "text", "text": "OK" }],
  "stop_reason": "end_turn",
  "stop_sequence": null,
  "stop_details": null,
  "usage": {
    "input_tokens": 13,
    "cache_creation_input_tokens": 0,
    "cache_read_input_tokens": 0,
    "cache_creation": {
      "ephemeral_5m_input_tokens": 0,
      "ephemeral_1h_input_tokens": 0
    },
    "output_tokens": 4,
    "service_tier": "standard",
    "inference_geo": "not_available"
  }
}
```

- **Wall clock:** 1.577s (real, via `time`; includes process spawn, TLS handshake, TCP, token round-trip).
- **Usage:** 13 input tokens / 4 output tokens. No cache activity (expected — first call).
- **Stop reason:** `end_turn`.

**Traps hit.**

1. **Encoding the response is wrong.** The spec says "print the raw response JSON (exactly as the server sent it)". Don't pipe it through `JSONEncoder` — that re-orders keys and would strip `stop_details` / `service_tier` if we under-modeled. We write the exact `Data` bytes to stderr and append a single newline byte (so tail-tools get a clean line).
2. **`FoundationNetworking` on Linux.** `URLSession` is split across Foundation (macOS) and FoundationNetworking (Linux). Guarded the import now so the first Linux build doesn't require a source edit.
3. **Error exit-code split.** Spec: missing key → 2, everything else → 1. Easy to conflate because both come from the same `do/catch` in the runner. Kept them as distinct arms (catch `ProviderError.missingApiKey` specifically before the generic catch).
4. **Conflict with `--smoke`.** Spec says `--debug-prompt` wins. Ordered the branches in `main` accordingly — `--debug-prompt` is checked first, TUI/smoke/no-tui follow. Verified: `--smoke --debug-prompt "…"` still exits 0 with the JSON on stderr.
5. **Not hitting the `tinyagent-fsharp` reference too hard.** The F# file has the full SSE streaming machinery too; easy to accidentally port the whole shape. Kept step 2 to literally the "send one POST, return bytes" subset.
6. **Split files vs one file.** The initial step-1 + step-2 landed as three files (`App.swift`, `Provider.swift`, `Entry.swift` after a rename). SourceKit in this workspace parses each `.swift` file in isolation and can't resolve cross-file declarations within the same SwiftPM target — even though `swift build` is happy. Consolidated into a single `main.swift` (419 LOC) with classic top-level code as the entry point. SwiftPM's `main.swift`-as-entry convention avoids `@main` entirely, and everything references fine from one file. Not a Swift bug per se; a tooling-stack mismatch. Note for step 3+: keep new code in `main.swift` unless a separate target is really warranted.

**Step-1 TUI still works.**

```
$ printf '\x04' | .build/debug/tinyagent-swift --smoke > /dev/null ; echo $?
0
$ .build/debug/tinyagent-swift --no-tui
[coder] tinyagent-swift · claude-opus-4-7 · step 1 scaffold
```

### Step 3: SSE streaming, Esc-cancel

**Approach.** Still one file. Added three pieces, all in `main.swift`:

1. **`sseDataLinesFrom(_:)`** — a ~35-line `AsyncThrowingStream<String, Error>` wrapper over `URLSession.AsyncBytes`. Accumulates bytes into a line buffer until `\n`, strips CR, filters comment lines (`:`) and bare `event:` lines, yields only the JSON payload of each `data:` line (with the single leading space stripped). Anthropic packs each event's payload on one `data:` line, so no multi-line buffer is needed. Cancellation-aware: `onTermination` cancels the inner read task.
2. **`AnthropicClient.streamPrompt`** — returns `AsyncThrowingStream<ProviderDelta, Error>`. Inside, a `Task` does `URLSession.shared.bytes(for: req)` with `"stream": true` in the body and `accept: text/event-stream`, then loops over `sseDataLinesFrom`. It switches on the JSON `type` field (no reliance on `event:` names), yielding `.text`, `.thinking`, `.usage`, or `.stop`; finishes on `message_stop` or body close. `message_start` → input tokens; `message_delta.usage.output_tokens` → output tokens.
3. **`ProviderDelta`** — tiny enum: `text`, `thinking`, `usage(in,out)`, `stop(reason)`. `tool_use` / `input_json_delta` intentionally skipped — step 6 land.

**TUI integration.** `Terminal` gained `beginStream()`, `appendChunk(_:)`, and `endStream(usageIn:usageOut:cancelled:)`. Status flips to `streaming` on begin and back to `idle` on end, with `tokensUsed += input + output`. The main loop captures the in-flight `Task` in a tiny `StreamHolder` actor; on `Event.cancel` (new case, emitted on Esc) it calls `.cancel()`. `URLSession.AsyncBytes` threads the cancellation through and the enclosing `for try await` unwinds; the `catch is CancellationError` branch flips the `cancelled` flag so `endStream` logs `[cancelled]`.

**Esc wiring.** The old `0x1B: return nil` became `0x1B: return .cancel`. The main `for await` on the Event stream now has three active cases (`submit`, `cancel`, `exit`) plus resize; `cancel` calls `streamHolder.cancel()` and is a safe no-op if nothing is in flight (idle-state Esc still does nothing visible).

**Headless verification.**

```
$ .build/debug/tinyagent-swift --stream-prompt "Count from 1 to 10, one number per line, no commentary"
[user] Count from 1 to 10, one number per line, no commentary
1
2
3
4
5
6
7
8
9
10
```

Stderr:

```
[ttfb] 1432ms
[usage] input=23 output=23
```

**Wall clock.** `/usr/bin/time` on the same invocation: **1.48s** real, 0.01s user, 0.00s sys. Time-to-first-token ≈ **1.43s** (printed by the runner on first chunk). TLS + Anthropic queueing dominates; once bytes start flowing, the 10 numbers stream in under 50ms.

**LOC.** `main.swift`: 421 → **817** lines (+396). Big chunk of that is the streaming client method (~120 lines incl. body struct + the JSON dispatch `switch`), the SSE byte-reader (~35 lines), the two runners (`runStreamPrompt` + the main-loop streaming task), and fresh `beginStream/appendChunk/endStream` methods on `Terminal`.

**Traps hit.**

1. **`URLSession.AsyncBytes` per-byte overhead.** The docs hand-wave this, but reading one byte at a time with `for try await byte in bytes` is fine for tokens (human-paced) but would be silly for binary. Kept it — the bottleneck is obviously the network, not the loop.
2. **Anthropic's `accept: text/event-stream` header.** Leaving it off works (you still get SSE when `stream=true`), but setting it is documented and costs nothing. Set it.
3. **Swift 6 strict concurrency + closure-captured client.** The streaming `AsyncThrowingStream { continuation in Task { … } }` initially failed to compile because `self` capture in an actor-spanning closure is suspect. Fixed by capturing `self.apiKey` into a local `let apiKey` before the closure, and leaving the `AnthropicClient` struct non-actor. The `Task { }` closure is `@Sendable` by default in Swift 6 — pure-value captures work, actor-method captures don't.
4. **`message_delta` usage shape.** Anthropic emits the usage counter on `message_delta` (the envelope-level `usage`, not inside `delta`). Easy to put it inside `delta` if you're half-reading the spec. Confirmed: `obj["usage"]` at root.
5. **Cancellation races.** The `continuation.onTermination` hook cancels the inner `Task`, but the `for try await delta in client.streamPrompt(text)` running in the main loop also has to notice cancellation. Swift's structured concurrency handles this: cancelling the outer task propagates, `URLSession.AsyncBytes` throws, the try-chain unwinds, we catch `CancellationError`. In practice, Esc-to-stream-end is visually instant (<50ms felt).
6. **Footer redraw vs mid-stream cursor.** Chunks arrive with embedded `\n` (the model writes `1\n2\n…`). Writing a literal `\n` inside the scrollback row next to the footer scrolls everything up, including the footer. Cheated: the inline chunk append uses `saveCursor` + `restoreCursor` around the write, so the visible effect is a stream landing on the current top-of-footer row. Not perfect for long multi-line streams — the newlines still push the footer once per newline on narrow windows. Good enough for step 3; step 5/6 (tool output) will need proper scrollback-region handling (`\x1b[r`).
7. **Status-line activity says `streaming`, not `streaming · claude-opus-4-5`.** Already encoded — the status line renders `agent · model · used/budget · activity`, so `"streaming"` lands in the last slot per spec.

**Regressions — still pass.**

```
$ printf '\x04' | .build/debug/tinyagent-swift --smoke > /dev/null ; echo $?
0
$ .build/debug/tinyagent-swift --no-tui
[coder] tinyagent-swift · claude-opus-4-5 · step 3 streaming
$ .build/debug/tinyagent-swift --debug-prompt "reply with OK" 2>&1 >/dev/null | head -c 80
{"model":"claude-opus-4-5-20251101","id":"msg_01L6CXaeaZo2hRR2Mg1rr4FV",
```

**Esc-cancel verification.** No automated TTY test; verified by inspection. Code path: raw-mode input loop reads `0x1B` → `Terminal.ingest` returns `.cancel` → main-loop `case .cancel` → `await streamHolder.cancel()` → `Task.cancel()` → `URLSession.AsyncBytes` throws → `catch is CancellationError` → `endStream(..., cancelled: true)` → `[cancelled]` printed + status returns to `idle`. Not tested against a real live stream yet, but the same pattern is well-trodden in Swift concurrency and the build enforces the types.

**Deferred to step 4+.**

- Newline handling in `appendChunk` is crude (relies on the footer's save/restore dance). Proper terminal scroll-region management belongs in step 5 when tool output lands.
- `input_json_delta` / `tool_use` content-block parsing — step 6.
- `thinking` block rendering — step 7 or whenever dimmed rendering matters.
- JSONL persistence — step 4.

### Step 4: JSONL session log + --resume

**Approach.** One new `actor SessionLog` owns both the append-only `FileHandle` and the in-memory `SessionMeta`. Every write goes through `append(_ entry: Entry)`, serialized by the actor so concurrent mid-stream chunk-driven appends and user-submit appends can't interleave bytes. `Entry` is a sealed enum with two cases for step 4 — `sessionStart` and `message` — each knowing how to render its own JSONL object. `tool_use` / `tool_result` / `delegate_*` are explicitly deferred to step 5+; the enum has room.

I bypassed `JSONEncoder` for the JSONL lines and write the object property-by-property via a small `jsonQuote` helper. Motivation: the SPEC's `§Data model` shows a specific key order (`type`, `id`, `ts`, …, then `usage`, then `stop_reason`) and `JSONEncoder` on Swift sorts or reorders keys unpredictably across platforms. Hand-rolled serialization is ~40 LOC and keeps on-disk diffs stable.

**ULID.** 30-ish-line generator in `enum ULID`. Crockford base32 alphabet, 48-bit ms timestamp → 10 chars, 80 random bits → 16 chars. Uses `Int.random(in:)` — not cryptographically ideal, but session IDs don't need attack resistance and `SystemRandomNumberGenerator` would add ceremony without winning anything here. One-second collision probability is negligible; intra-ms collisions within one process are possible but they'd still be well-ordered by the call site, which is all I need.

**Meta cadence.** The SessionLog flushes the meta file (a) on `close()` from the main exit path and (b) every 20 appends as a safety net so a hard kill mid-session doesn't lose all the token counters. `close()` uses an atomic rename (`.tmp` → final) so a crash mid-write can't leave a truncated meta file. `git_branch` is populated by shelling out to `git branch --show-current` via `Process`, silently nulling on failure (not a repo, git not installed, empty output).

**Resume.** `--resume last` walks `~/.tinyagent/sessions/` and picks the newest `*.jsonl` by mtime. `--resume <id>` uses the id directly. `readSessionEntries` parses line-by-line with `JSONSerialization` (lenient — unparseable lines are silently skipped). Only `type:"message"` entries are replayed into scrollback via a new `Terminal.replayLine(_:)` method; everything else is ignored for step 4. Replay happens after `enterRawMode` + `start()` so the footer is already drawn; each replay line emits above the footer the same way a fresh assistant turn would. A `--- resumed session <id> ---` separator goes last. No new `session_start` is written — verified empirically (see below).

**One-shot flags.** `--stream-prompt` writes a full session (session_start + user + assistant message) so `jq -c 'select(.type=="message")' <file>` smoke-tests the persistence path. `--debug-prompt` deliberately does NOT create a session file: its whole purpose is to dump the raw provider JSON for inspection, and polluting `~/.tinyagent/sessions/` per shell debug-call is exactly the noise I don't want. Documented in README.

**LOC.** `main.swift`: 817 → **1354** lines (+537). Major contributors: ~55 LOC for ULID + ISO-time + `jsonQuote`, ~110 LOC for `Entry` + `SessionMeta` + paths + git helper, ~75 LOC for the `SessionLog` actor, ~70 LOC for the resume branch + replay in main, ~50 LOC of session-writing glue in `runStreamPrompt`, and the rest is comments.

**Verification transcript.**

Generate a session:

```
$ .build/debug/tinyagent-swift --stream-prompt "say the single word OK"
[user] say the single word OK
[ttfb] 1282ms
OK
[usage] input=12 output=4
```

SPEC's `jq` filter:

```
$ LATEST=$(ls -t ~/.tinyagent/sessions/*.jsonl | head -1)
$ jq -c 'select(.type=="message")' "$LATEST"
{"type":"message","id":"01KPHTNQB01E0X3DT2C5RVVM30","ts":"2026-04-19T02:56:17.249Z","role":"user","agent":"coder","content":[{"type":"text","text":"say the single word OK"}]}
{"type":"message","id":"01KPHTNRRWNAX3TK6FWFWBTT6R","ts":"2026-04-19T02:56:18.716Z","role":"assistant","agent":"coder","content":[{"type":"text","text":"OK"}],"usage":{"in":12,"out":4,"cache_read":0},"stop_reason":"end_turn"}
$ jq -s '. | length' "$LATEST"
3
```

`meta.json`:

```
$ cat ~/.tinyagent/sessions/01KPHTNQAFX3CXB0JH28PKD4Y1.meta.json
{
  "id": "01KPHTNQAFX3CXB0JH28PKD4Y1",
  "created_at": "2026-04-19T02:56:17.234Z",
  "updated_at": "2026-04-19T02:56:18.716Z",
  "pwd": "/Users/helge/code/tinyagent/tinyagent-swift",
  "git_branch": "main",
  "last_agent": "coder",
  "last_model": "claude-opus-4-5",
  "entry_count": 3,
  "tokens": { "in": 12, "out": 4, "cache_read": 0 }
}
```

`--resume last` under a PTY (Python `pty.fork`; send Ctrl-D after 300ms):

```
[coder] tinyagent-swift · claude-opus-4-5 · step 4 session log
[ footer with "coder · claude-opus-4-5 · 0/1M · idle" ]
> say the single word OK
[coder] OK
--- resumed session 01KPHTNQAFX3CXB0JH28PKD4Y1 ---
```

Resuming then immediately quitting does not extend the JSONL (`wc -l` stays at 3) and does not add a second `session_start` (`grep -c session_start` = 1). The meta file's `updated_at` gets bumped on clean exit — the safety-net write-on-close is doing its job.

**Traps hit.**

1. **`FileHandle.write(contentsOf:)` is synchronous and can throw.** Wrapped in `do/try/catch` inside the actor — a mid-session write failure logs to stderr and keeps the TUI alive. Probably wrong long-term (users deserve a footer warning), but OK for step 4 since the failure mode is "disk full", which will bite everything else anyway.
2. **SwiftPM's `Process` launch path.** `Process.launchPath` is deprecated on macOS in favor of `executableURL`, but `/usr/bin/env git …` via `launchPath` still works and is more portable across the macOS versions I might hit. Leaving it as `launchPath` — revisit on a Linux port.
3. **ULID alphabet mistake risk.** Crockford base32 omits `I`, `L`, `O`, `U`. Easy to typo the literal. Spot-checked against the spec (`0123456789ABCDEFGHJKMNPQRSTVWXYZ`) and against the F# reference which uses NUlid.
4. **ISO timestamp formatter is not thread-safe in older Foundation.** On modern Darwin it is, but the `ISO8601DateFormatter` singleton is marked `nonisolated(unsafe)` and I only call it from actor-isolated or main-loop contexts. No known race in practice; strict-concurrency forced me to be explicit about the assumption.
5. **Race between exit and final meta write.** Swift structured concurrency: the main `for await event in stream` loop only exits after the stream's `.finish()` fires, which we only emit after a successful `.exit` case or EOF. The post-loop code then `await`s the still-pending stream task (if any) before `sessionLog.close()`. Result: the last assistant-message append lands before the meta flush every time. Verified by inspecting `entry_count` matches the JSONL line count.
6. **`--resume` argument consumption.** `valueForFlag` returns `""` when the flag has no value. I treat `""` as `last` for convenience — catches `tinyagent --resume` with no argument — but this means you can't resume a session whose id is `""`, which doesn't exist. Fine.
7. **Key order in SPEC output.** Initial draft used `JSONEncoder`. Output keys landed alphabetized (`agent`, `content`, `id`, `role`, `ts`, `type`) — technically valid JSON but visually noisy in diffs against the F# implementation. Switched to manual assembly.
8. **`git branch --show-current` was added in git 2.22 (2019).** Older git versions have `git rev-parse --abbrev-ref HEAD` but I'm not going to prop up pre-2020 environments. Silently null is fine.

**Regressions — still pass.**

```
$ printf 'hi\x04' | .build/debug/tinyagent-swift --smoke > /dev/null; echo $?
0
$ .build/debug/tinyagent-swift --no-tui
[coder] tinyagent-swift · claude-opus-4-5 · step 4 session log
$ .build/debug/tinyagent-swift --debug-prompt "reply with OK" 2>&1 >/dev/null | head -c 80
{"model":"claude-opus-4-5-20251101","id":"msg_01Lyhoq2zhF5BWqMfhiEW2c3","type":"
```

**Build time.** `swift build` incremental: **1.94s**. `swift build -c release`: 4.11s. Still well under budget.

**Deferred.**

- `tool_use` / `tool_result` entry variants — step 5 when real tools land.
- `delegate_start` / `delegate_end` — step 7.
- `read_history` (JSONL reader for the safe-buffer manifest) — step 8. The parser already exists in `readSessionEntries`; step 8 will wrap it with filtering + rendered-summary output.
- Footer counter does not visually reflect `meta.tokensOut` on resume. The accumulation happens on every assistant message append, so the running total is correct for new turns; visual only catches up once a new stream lands. Low-stakes cosmetic.
- Mid-session meta flush is every-20-entries unconditionally. A time-based trigger (flush if >30s since last flush) might catch more edge cases, but 20 entries = ~10 turns and a SIGKILL between flushes still only loses the token-delta between flushes, not the JSONL.

### Step 5: Tools: read / write / bash / grep

**Approach.** Tools are stateless transforms — no actor per tool, no protocol hierarchy. Four free functions (`runReadTool`, `runWriteTool`, `runBashTool`, `runGrepTool`) each returning a plain `struct ToolResult { content; isError; truncated; originalBytes }`. A single `dispatchTool(name:, input: [String:Any])` function selects by name and hands back the result. JSON schemas are `Encodable` structs in `ToolCatalog` — those will be serialized into the Anthropic `tools` request field in step 6; for now they're defined but not wired.

A new `--tool-test <name> '<json-args>'` flag is parsed before any session or TUI setup. It decodes the JSON arg object, calls `dispatchTool`, and prints the `ToolResult` as a single JSON line on stdout (hand-rolled for stable key order: `content`, `is_error`, `truncated`, `original_bytes`). Exit 0 on any successful tool invocation (even when `is_error:true` inside — that's a tool outcome, not a runner failure); exit 2 on parse errors.

**Tool-level details worth recording:**

- **`read`** uses `Data(contentsOf:)` + `String(data:encoding:.utf8)`. A decode failure is a deliberate signal: the content becomes `binary file: <path> (<N> bytes, failed UTF-8 decode)` with `is_error:true`. Line-based slicing via `split(separator: "\n", omittingEmptySubsequences: false)`; `truncated` is true iff returned line count < total line count.
- **`write`** is a straight `Data.write(to:, options:.atomic)` after `FileManager.createDirectory(withIntermediateDirectories: true)`. Returns the content `{"bytes_written":N}` as a JSON string literal inside the `content` field.
- **`bash`** uses `Process` with `/bin/bash -c`. stdout+stderr share a single `Pipe` for interleaved capture. Drain happens on a background `DispatchQueue` into a reference-typed `DataBox` (locking + `@unchecked Sendable`) so Swift 6's strict concurrency stops yelling at closure-captured `var`. On timeout: `kill(-pid, SIGTERM)` targets the whole process group (we call `setpgid(childPid, childPid)` post-launch to isolate the child's tree), then sleep 500ms, then `SIGKILL` if still alive. Output is truncated at 100KB / 2000 lines (whichever hits first) via `truncateBashOutput`. The content has an `exit=<N>` footer; a timeout prepends a `[bash: timed out after <s>s; process tree killed]` line. `is_error` iff exit ≠ 0 or timed out.
- **`grep`** prefers `rg` via a 15-line `whichBinary("rg")` PATH walker; falls back to `/usr/bin/grep -rn` if absent. Args: `rg --color=never --no-heading -n [--ignore-case] [--glob G] -- <pattern> [path]`. Exit 0 (matches) and exit 1 (no matches) are both success; anything else flips `is_error`. Same 100KB / 2000-line truncation as bash.

**LOC.** `main.swift`: 1354 → **1928** lines (+574). ~55 LOC ToolResult + schemas, ~45 for `read`, ~25 for `write`, ~95 for `bash` (incl. timeout/draining machinery), ~70 for `grep`, ~45 for dispatch/error types/`--tool-test` runner, the rest is comments.

**Verification transcript.**

```
$ .build/debug/tinyagent-swift --tool-test bash '{"command":"ls"}' | head -20
{"content":"JOURNAL.md\nJustfile\nPackage.swift\nprompts\nREADME.md\nSources\nSPEC.md\nexit=0","is_error":false,"truncated":false,"original_bytes":68}

$ .build/debug/tinyagent-swift --tool-test read '{"path":"README.md","limit":5}'
{"content":"# tinyagent-swift\n\nSwift implementation of tinyagent — a minimal AI coding agent.\n\nSee `../SPECIFICATION.md` for the shared architecture.","is_error":false,"truncated":true,"original_bytes":3223}

$ .build/debug/tinyagent-swift --tool-test write '{"path":"/tmp/tinyagent-swift-step5.txt","content":"hi"}'
{"content":"{\"bytes_written\":2}","is_error":false,"truncated":false,"original_bytes":2}

$ .build/debug/tinyagent-swift --tool-test grep '{"pattern":"tinyagent","path":"."}' | head -5
{"content":"./Package.swift:5:    name: \"tinyagent-swift\",\n./Package.swift:11:            name: \"tinyagent-swift\",\n… [57 more lines] …","is_error":false,"truncated":false,"original_bytes":6322}
```

**Timeout verification.**

```
$ time .build/debug/tinyagent-swift --tool-test bash '{"command":"sleep 5","timeout_s":1}'
{"content":"[bash: timed out after 1s; process tree killed]\nexit=15","is_error":true,"truncated":false,"original_bytes":0}
.build/debug/tinyagent-swift  0.00s user 0.01s system 0% cpu  1.061 total
```

Total ≈ 1.06s for a 5s-sleep with a 1s budget. `exit=15` = `SIGTERM` signal number (Darwin's `Process.terminationStatus` surfaces the raw signal rather than `128 + signum`). Well inside the "dies within ~2s" target.

**`rg` vs `grep` fallback.** `which rg` → `/opt/homebrew/bin/rg`, so `rg` was actually used. The fallback path exists and is covered by the `whichBinary` check, but wasn't exercised in verification (would need a PATH without rg to hit). The fallback is also slightly different: `grep` doesn't honor `.gitignore` and ignores the `glob` argument; both are documented in the schema.

**Traps hit.**

1. **Swift 6 strict concurrency on pipe draining.** Three `var` captures in concurrent closures (collected bash output, grep stdout/stderr) tripped the `#SendableClosureCaptures` warning. Fixed with a local `final class DataBox: @unchecked Sendable` with an `NSLock`-guarded append/snapshot pair, declared locally inside each tool function so it's clear why it exists. Idiomatic Swift-6 fix; avoids threading Dispatch bikeshedding through the file-level types.
2. **`Process` setpgid timing.** Setting the child's process group must happen *after* `Process.run()` returns (we have a pid) but *before* the child's work completes. Racier than it looks — if the child execs and writes before the parent's `setpgid(pid, pid)` returns, macOS returns `EACCES` ("cannot set pgid after exec"). We detect that case and silently fall back to single-pid signalling; a plain child still dies cleanly. The full tree-kill only matters for nested shells (`bash -c "cmd1 | cmd2"`) where setpgid usually wins because the bash parent hasn't yet forked the grandchildren.
3. **Timeout exit code on Darwin.** When `Process` is killed via SIGTERM, `terminationStatus` returns 15 (the raw signal number), not the conventional `128 + signum`. That's what shows up in `exit=15`. Not a bug — a Foundation quirk worth documenting.
4. **`FileHandle.availableData` loop termination.** `availableData` returns an empty `Data` on EOF — we rely on that to exit the drain loop. If the process is killed *very* fast, the pipe's write end may close before the drain task even starts reading; the loop simply exits immediately with empty data and the semaphore signals. Fine.
5. **Binary rejection message.** The SPEC says "Binary files rejected with a clear error". I originally returned just `"binary file: <path>"` as the content but added the byte count + "failed UTF-8 decode" context on a second pass because the LLM needs to know *why* it couldn't read. Result: `"binary file: <path> (<N> bytes, failed UTF-8 decode)"`.
6. **`--tool-test` parse-error vs. tool-error exit code.** Spec is explicit: parse errors → exit 2; tool errors (`is_error:true`) → still exit 0. Easy to conflate. Kept them distinct in `runToolTest` — the `catch let e as ToolDispatchError` arm is the only exit-2 path; successful dispatch always exits 0 regardless of the result's flag.
7. **`JSONSerialization` returning `NSNumber`.** When JSON `{"timeout_s": 1}` is parsed, `1` comes back as `NSNumber`, not `Int`. Cast with `as? Int` works because `NSNumber → Int` bridging handles it on Darwin. On Linux I'd want to double-check with `doubleValue` fallback; noted for a future Linux port.
8. **Schema `default` values for mixed types.** JSON Schema allows `default` to be any JSON type. Swift's `Encodable` doesn't have a `JSONValue`-ish type in stdlib. Wrote a tiny `PropertyDefault` enum with `.int` / `.bool` cases — enough for the four tools we ship. If step 6 needs more (string defaults, arrays), extend the enum.

**Regressions — still pass.**

```
$ printf 'hi\x04' | .build/debug/tinyagent-swift --smoke > /dev/null; echo $?
0
$ .build/debug/tinyagent-swift --no-tui
[coder] tinyagent-swift · claude-opus-4-5 · step 4 session log
$ .build/debug/tinyagent-swift --stream-prompt "say OK"
[user] say OK
[ttfb] 1592ms
OK
[usage] input=9 output=4
```

Session JSONL file still gets created per `--stream-prompt` invocation (verified via `ls -t ~/.tinyagent/sessions/*.jsonl`).

**Build time.** `swift build` incremental: **1.56s**.

**Deferred to step 6+.**

- Wiring tools into the agent loop (the whole point of step 6).
- Streaming tool output back to the TUI as it arrives. Currently `bash` buffers the entire output before returning; for long-running commands this loses the inline-stream UX. Step 6 will need either an `AsyncThrowingStream<String, Error>` variant of `runBashTool` or a callback-based progress hook.
- Tool input validation via the actual JSON schemas (right now dispatch does ad-hoc `as? String` casts). A `JSONDecoder`-driven decode per-tool would catch bad types earlier — punted because the step-6 agent loop will receive validated input from the provider anyway.
- `read_history`, `task_*`, `delegate` — not step 5.

### Step 6: Agent loop (tool_use → execute → continue)

See the 2026-11-30 "Steps 6–8" entry below.

### Step 7: Second wire format + delegate

The anthropic wire format landed with the provider realignment; `delegate` is in the "Steps 6–8" entry below.

### Step 8: read_history + safe buffer + planner

See the 2026-11-30 "Steps 6–8" entry below.

### 2026-11-30: Provider layer realigned with the new spec (openai + anthropic)

**What changed in the spec.** Two wire formats instead of Anthropic + Groq: `openai` (Chat Completions SSE, now the default, `gpt-6-luna` for every agent) and `anthropic` (Messages SSE, `claude-haiku-5-5` explorer / `claude-opus-5-5` planner+coder). Per-agent resolution `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` → `openai` (same chain for `_MODEL`), base URLs from env, keys read only at the first request. Steps 6–8 stay out of scope for this change.

**Shape.** The provider code moved out of `main.swift` into `Providers.swift` (683 lines). The old header claimed SourceKit can't see cross-file declarations; that's an editor problem, `swift build` never cared, and the split builds with zero warnings under Swift 6 strict concurrency.

- `enum AgentKind`, `enum ProviderKind` (key variable, base-URL variable, default base, path, `defaultModel(for:)` as one exhaustive `switch (self, agent)`), `struct ModelChoice` with `resolve(_:env:) throws(ConfigError)`. Typed throws earns its keep here: the caller knows the only failure is an unknown provider value.
- `protocol Provider: Sendable` has two requirements: `urlRequest(for:stream:)` and `decodeStream(_:into:)`. `stream(_:)` and `complete(_:)` live in a protocol extension, so the HTTP, status-check and error-drain code exists once. `OpenAIProvider` and `AnthropicProvider` are plain structs. `makeProvider(_:env:) throws(ProviderError) -> any Provider` is the only place a key is read.
- `ContentBlock` (`text | toolUse | toolResult`) replaces the old `Msg.contentJson` raw-string carrier and the `AssistantBlock` enum. Its `anthropicJSON` is both the on-disk JSONL block and the Anthropic wire block; `OpenAIProvider.wireMessages` converts the same values to Chat Completions (`tool_result` blocks → one `role:"tool"` message each, emitted before any text in that user turn; `tool_use` → `tool_calls` with `arguments` re-quoted as a JSON string).
- `ProviderDelta.usage` now carries a `TokenUsage` (in / out / cache_read), which also replaced `EntryUsage`. `cache_read` was hardcoded to 0 before.

**Resume across providers.** `conversation(from:agent:)` rebuilds `[Message]` from the parsed JSONL: it keeps only `message` entries for the agent, attaches `tool_result` entries to the open tool_use ids of the last assistant message, drops empty text blocks (a failed stream logs `""`, which Anthropic rejects), merges consecutive same-role messages, and gives any tool_use left without a result a synthetic error result. Both APIs 400 on an unanswered tool call. The TUI submit and `--stream-prompt --resume` both rebuild the request from the file every turn, so the JSONL really is the source of truth. Tool schemas go along only when the history contains tool blocks: Anthropic rejects `tool_use` history without `tools`, and the tool-less paths shouldn't invite calls nothing will run.

**OpenAI stream parsing.** Tool calls are keyed by `index`; only the first fragment carries `id` + `name`. `finish_reason` arrives one chunk *before* the usage-only chunk (empty `choices`), so the decoder runs until `data: [DONE]` and emits `toolUseStop` for each call in index order, then `stop`. A call without an `id` (some compatible servers) gets `call_<index>`. `reasoning_content` / `reasoning` deltas map to `.thinking` for compatible servers; OpenAI itself sends neither.

**Non-TTY resume replay.** `--resume` used to replay only after entering raw mode, so it couldn't be smoke-tested headless. Now `--resume … --smoke`, or a non-TTY stdin, prints the replay plainly and exits without touching the session file or needing a key.

**Smoke (real APIs, `HOME` pointed at a scratch dir so `--resume last` is deterministic).**

```
$ tinyagent-swift --debug-prompt "hello"            # exit 0
{ "id": "chatcmpl-…", "object": "chat.completion", "model": "gpt-6-luna", …
  "usage": { "prompt_tokens": 401, "completion_tokens": 12, … } }    # 401 = 4 tool schemas
$ OPENAI_BASE_URL=https://api.openai.com/v1/ tinyagent-swift --debug-prompt hi   # exit 0, same shape
$ env -u OPENAI_API_KEY tinyagent-swift --debug-prompt hi
error: OPENAI_API_KEY not set                       # exit 2
$ tinyagent-swift --stream-prompt "count to five"
[ttfb] 668ms
1, 2, 3, 4, 5.
[usage] input=9 output=17 cache_read=0
$ TINYAGENT_PROVIDER=anthropic TINYAGENT_MODEL=claude-haiku-5-5 tinyagent-swift --stream-prompt "count to five"
[ttfb] 466ms
1, 2, 3, 4, 5
[usage] input=11 output=15 cache_read=0
$ tinyagent-swift --resume last --smoke </dev/null
> count to five
[coder] 1, 2, 3, 4, 5
--- resumed session 01M8NXGEDE7NAZDE2H46FXD8SP ---
```

Cross-provider: the anthropic session resumed on openai and the openai one on anthropic ("now just the number after that" → `6` both ways). A hand-written session with a `toolu_…` tool_use + tool_result resumed on openai, and the same file with `call_…` ids on anthropic; both answered `` `echo hi` ``. The existing `--agent-prompt` harness on openai made a real streamed `bash` call (`call_iDSF…` logged as an Anthropic-shaped `tool_use` block) and finished in 2 turns. `TINYAGENT_CODER_PROVIDER=groq` → `error: TINYAGENT_CODER_PROVIDER=groq: unknown provider (expected openai | anthropic)`, exit 2. A bad model → `error: HTTP 404: The model \`no-such-model\` does not exist…`, exit 1. `OPENAI_REASONING_EFFORT=` (field omitted) reproduces the documented 400 ("Function tools with reasoning_effort are not supported for gpt-6-luna…").

**LOC.** `main.swift` 2649 → 2288; `Providers.swift` +683. Net **+322**.

**Spec ambiguities noted.**

1. Exit code for an unknown provider isn't specified; I used 2 (configuration error, same as a missing key).
2. Whether `--debug-prompt` should include the coder system prompt: the spec says "with tools" only, so it sends user text + tool schemas.
3. The spec doesn't say whether an empty `TINYAGENT_*` / `*_BASE_URL` counts as set. Empty is treated as unset there; only `OPENAI_REASONING_EFFORT` treats empty as meaningful ("omit"), as the spec says.
4. Chat Completions has no `is_error` on tool messages, so the flag is dropped when converting to openai (the error text is still in `content`).

### 2026-11-30: Spec tightening: plain REPL, embedded prompts, process groups, no meta.json

**Plain REPL.** The raw-mode `Terminal` actor (termios, DECSTBM-style footer redraw, SIGWINCH pipe, byte-at-a-time stdin task, `AsyncStream<Event>`) is gone. The loop now prints a status line, prints `> `, calls `readLine()`, and streams the reply with `fputs`. The reply runs in a `Task.detached` so the main actor is free while it streams. SIGINT is set to `SIG_IGN` and handled by a `DispatchSource.makeSignalSource` on its own queue. If a reply is in flight, the handler cancels that task. Cancelling the consumer of the provider's `AsyncThrowingStream` fires its `onTermination`, which cancels the inner task and with it the `URLSession` bytes request. With nothing in flight it exits 0, like Ctrl-D. `--smoke` and `--no-tui` only existed because raw mode needs a TTY. Piped stdin now just works, so both flags are gone. Color is SGR-only and only when stdout is a TTY and `NO_COLOR` is empty.

**Prompts embedded at build time.** A SwiftPM resource with `Bundle.module` ships as a `.bundle` directory beside the binary, which breaks the single-artifact rule. A build-tool plugin instead runs a 40-line `embed-prompts` executable target that turns `prompts/*.md` into `enum EmbeddedPrompts { static let coder = "…" }`. Every control character, quote and backslash is escaped, so no prompt text can end the literal. The plugin declares the `.md` files as inputs, so editing a prompt rebuilds only the generated file. `AgentKind.systemPrompt(model:)` renders `{{pwd}}`, `{{git_branch}}`, `{{date}}`, `{{model}}`, `{{tools}}` (from `ToolCatalog`), `{{task}}` (`none`) and `{{observations}}` (empty). `--debug-prompt`, `--stream-prompt` and the REPL all send it. Prompt tokens on `--debug-prompt hello` went 401 → 774.

**`bash` via `posix_spawn`.** The old code called `setpgid(child, child)` from the parent after `Process.run()`. That races the child's `exec` and silently did nothing on `EACCES`, so the "group kill" often only hit bash. Now `posix_spawn` gets `POSIX_SPAWN_SETPGROUP` (pgroup 0), `addopen(0, "/dev/null")`, stdout and stderr dup'd onto one pipe, `POSIX_SPAWN_CLOEXEC_DEFAULT` (the session log and sockets no longer leak into commands) and `SETSIGDEF` (an ignored SIGINT would otherwise survive `exec`). A single `poll` loop drains the merged pipe, reaps with `WNOHANG`, and runs the timeout: `kill(-pid, SIGTERM)`, then `SIGKILL` to the group after 2 s if anything in the group is still alive. Once the shell has exited, the loop stops reading even if a background job still holds the pipe. Timeouts report `killed after <n>s timeout`. Ctrl-C (REPL or `--tool-test`) goes through the same path and reports `cancelled: process group killed`.

**Data model.** `.meta.json` and `SessionMeta` are deleted. `session_start` now carries `git_branch`, `--resume` moves to the `cwd` recorded there, and the status line's usage is derived from the newest logged `usage`. `tool_result` entries carry `agent`, and `--agent-prompt` writes a standalone `tool_use` entry before each result. A provider error no longer logs an empty assistant message with `stop_reason:"error"` (the old `--stream-prompt` and REPL did, which poisons every later request). Keys for every provider any agent resolves to are checked before a session file is created or appended to. In the REPL that happens on the first submit, and the session file is created lazily then. `~/.tinyagent` and `sessions/` are 0700, session files 0600. "No session to resume" now exits 2. The request rebuild applies the full SPEC repair list: delegate ranges, agent filter on results, first-wins duplicate call ids, synthetic `[tool call interrupted: no result recorded]`. OpenAI tool results with `is_error` go out as `Error: <content>`. `rg` always gets a path, because with stdin not a TTY and no path it searches stdin.

**Smoke (real APIs, release binary copied alone into an empty dir, scratch `HOME`).**

```
$ tinyagent-swift --debug-prompt "what agent are you? one sentence"
I'm the coder agent, here to implement the approved plan and verify the work.   # prompt_tokens 780
$ tinyagent-swift --stream-prompt "count to five"                 # openai: 1, 2, 3, 4, 5  exit 0
$ TINYAGENT_PROVIDER=anthropic TINYAGENT_MODEL=claude-haiku-5-5 … # 1, 2, 3, 4, 5  exit 0
$ --resume <anthropic id> --stream-prompt "now just the number after that"   # openai: 6
$ --resume <openai id> (on anthropic)                                        # 6
$ env -u OPENAI_API_KEY tinyagent-swift --stream-prompt hi
error: OPENAI_API_KEY not set                                     # exit 2, session count unchanged
$ tinyagent-swift --tool-test bash '{"command":"sleep 30","timeout_s":2}'
{"content":"killed after 2s timeout","is_error":true,…}           # 2.1 s, no sleep left
$ … '{"command":"bash -c '\''sleep 31 & sleep 32'\''","timeout_s":2}'   # neither survives
$ … '{"command":"trap \"\" TERM; sleep 33","timeout_s":1}'              # SIGKILL after 2 s, 3.0 s total
$ printf 'say hi\n' | tinyagent-swift
<cwd> · coder · gpt-6-luna · 0/1M
> [coder] Hi!
<cwd> · coder · gpt-6-luna · 386/1M
>                                                                 # exit 0, no ESC bytes
```

SIGINT was driven through a fifo while the REPL streamed "numbers 1 to 400". The stream stopped at 23 and printed `[cancelled]`, the partial reply was logged with `stop_reason:"cancelled"`, the next turn ("still here") worked, and a second SIGINT at the idle prompt exited 0. Under `script` (a pty), only SGR sequences appear. With `NO_COLOR=1` there are none.

**LOC.** 2,986 → 2,034 (−952). The TUI renderer and `SessionMeta` account for most of it. Added `Session.swift` 246, `Tools.swift` 407, `Config.swift` 69, `AgentHarness.swift` 94, plugin + generator 62. `main.swift` is now 420.

**Spec notes.**

1. The spec puts `git_branch` in `session_start` (Session metadata section) but leaves it out of the example line. I write it when known and omit it otherwise.
2. "Entries are written in order: … one standalone `tool_use` entry per call → the matching `tool_result`" could mean all `tool_use` entries first or interleaved per call. I interleave them (`tool_use`, `tool_result`, `tool_use`, …).
3. Whether a *cancelled* reply may log its partial text isn't stated (only provider errors are excluded). I keep it when it is non-empty, with `stop_reason:"cancelled"` and no `usage`.

### 2026-11-30: Steps 6–8: agent loop, delegate, safe buffer, planner, `--prompt`

**Shape.** `Agent.swift` holds one `AgentRunner` per session (log, resolved providers, safe-buffer budget, cwd/branch captured once). `runLoop(agent)` rebuilds the request from the JSONL every round, streams it, logs the assistant message, then for each call writes the standalone `tool_use`, runs it, writes the `tool_result`, and loops until a round has no calls or 50 rounds pass (`loop_cap`). Tool calls run whatever the stop reason says. `delegate` is not a tool function: it re-enters `runLoop` for the target agent inline, inside the same task, between `delegate_start` and `delegate_end`. The sub-agent's brief is logged as a `user` message tagged with the sub-agent, so its next delegation rebuilds from its own entries and remembers earlier ones (verified: a resumed session's second delegation answered "Last time I listed one.txt and two.txt"). `delegate_end` is written on every path, cancellation included, because a missing end would make the caller's rebuild skip the rest of the log.

**Tools as one enum.** The seven tools are `enum ToolKind: String, CaseIterable`: `schema`, `description`, `argSummary(_:)` for the transcript, and `AgentKind.tools` for the per-agent subsets are all exhaustive switches, so adding a tool fails to compile until every table handles it. `{{tools}}` is rendered from the agent's subset. Results carry an unlogged `summary` (`exit=0 · 3 lines`, `2 bytes`, `no matches`, `4 entries`) and `transcriptSummary` applies the spec's precedence: cancelled, then the tool's own summary (so a timed-out `bash` shows `killed after 2s timeout`, not `error: …`), then `error: <first line>`.

**Cancellation is just task cancellation.** The REPL and `--prompt` run each turn in a `Task.detached` held by `InFlight`; the SIGINT dispatch source cancels it. That one flag reaches everything: the provider stream's `onTermination` cancels the `URLSession` task, and the synchronous `bash` poll loop checks `Task.isCancelled` (it runs on the task's thread), so it kills the process group, including when the `bash` belongs to a delegated explorer. `ActiveCommand` survives only for `--tool-test`. Before this, the REPL's handler cancelled the bash command *instead of* the turn, so the loop would have carried on to the next round.

**Safe buffer.** `History.swift` reads the log as `LogLine`s (index = line number, raw text, parsed object). `SafeBuffer` walks the active agent's lines newest-first, summing `ceil(utf8 bytes / 4)`, stops at the first that doesn't fit, then `window` drops to the first user message (rule 0) and hands the rest to `conversation(from:)` for the other repairs. The system prompt gets a `# History manifest` line naming the session's index range and how many of the agent's entries fell out. Checked with `TINYAGENT_CONTEXT_WINDOW=1000` (300-token buffer) over a 7-turn session: asked for "the very first color I asked about", the coder called `read_history(role:user)`, then `read_history(expand 4)`, and answered "Blue".

**Tasks.** `TaskStore` keeps `sessions/<ulid>/tasks-<uuid>.json`; `task_create` moves the old file to `sessions/<ulid>/tasks/archive/`, so the active list is simply the one `tasks-*.json` left at the top, with no `.active` pointer file. The file is written by hand in SPEC key order: `JSONEncoder` scrambled the keys. `{{task}}` renders the list as markdown (`- [>] t1: …`) or `none`.

**Invalid tool JSON.** A model can emit unparseable `arguments` (or get cut off by `max_tokens` mid-call). The log line embeds `input` raw, so writing that text would corrupt the line and every later rebuild. `Call` logs `{}` instead and the tool returns `invalid JSON arguments: …`.

**`--prompt`, `--agent`, `--resume`.** `--agent-prompt` and `--stream-prompt` are gone; `--prompt` is the headless path. `--resume` reads the session's agent from `session_start`; a different `--agent` exits 2 before any key check. `git_branch` is now written as `null` outside a repo, as the spec's data model says.

**Results.** `scripts/smoke.sh <bin> full`: 23 passed, 0 failed on the first run, and again on the release binary. Planner: `--agent planner --prompt "Plan adding a --version flag to a CLI in 3 tasks using task_create"` wrote a three-item tasks file; a resumed turn then ran `task_update(t1 in_progress)` and `task_create(Second)`, which archived the first file. SIGINT, with the binary started through `perl -e '$SIG{INT}="DEFAULT"; exec @ARGV'` and fed from a fifo, sent while a delegated explorer ran `sleep 4177`: the sleep was gone within 3 s, the transcript showed `    → cancelled`, `  ∘ delegate → 19 chars`, `[cancelled]`, and the next line ("Reply with the single word alive.") got `[coder] alive`. In `--prompt` mode the same signal exits 1 with no orphan.

**Testing trap.** Other tracks' agents share the scratchpad directory, and one of them `rm -rf`'d my `sig/` test dir mid-run. Separately, `pgrep -f "sleep 4127"` matched my own shell, whose command line contained the marker. Unique directory names, a script file, and anchored patterns (`^sleep N$`) fixed both.

**LOC.** Swift sources 1,945 → 2,607 (+662): `Agent.swift` +323, `History.swift` +149, `Tasks.swift` +153, `Tools.swift` +152, `AgentHarness.swift` −94, `main.swift` −33. Release binary 684 KB; `--help` and an idle REPL start-and-quit both measure under 10 ms of wall-clock time (`time -p` rounds them to `0.00`).

**Spec notes.**

1. "archives the prior to `tasks/archive/`": the base directory isn't stated. I used `sessions/<ulid>/tasks/archive/`; OCaml and F# use `sessions/<ulid>/archive/`, while Nim and Dart rename in place (`*.archive.json`).
2. The safe buffer's "stop at the first entry that doesn't fit" can drop the current user message when one turn exceeds the budget. I always keep the current turn.
3. The transcript table has no tool-call line for a `delegate` that never starts (self-delegation, unknown agent). I print `  ⊙ delegate(<agent>, "<brief>")` plus `    → error: …`; `∘` lines only appear around a delegation that actually runs.
4. Whether a non-zero `bash` exit is `is_error` isn't stated. It is here (as before), but the transcript still shows the `bash` summary (`exit=1 · 2 lines`), per the result table.

### 2026-11-30: Conformance pass: timeouts, tool semantics, manifest, transcript

**Idle timeout.** Requests go through one `httpSession` whose `timeoutIntervalForRequest` is the idle timeout (`120 s`, `TINYAGENT_IDLE_TIMEOUT` overrides) and whose `timeoutIntervalForResource` is a week; `URLRequest.timeoutInterval` is set to the same value so the 60 s request default can't win. A `URLError.timedOut` becomes `ProviderError.idleTimeout`, printed as `error: no data from openai for 3s`. Checked against a local server that sends `200`, SSE headers and one chunk, then stalls: exit 1 after 3.4 s, partial text on screen, no assistant message in the log. URLSession has no separate connect timeout, so connecting is bounded by the idle value too (README deviation).

**Tool semantics.** Task archives moved to `sessions/<ulid>/archive/`. `task_list` lines are `- [~] t3 text` (no colon; `[~]` for in_progress), `task_get_active` returns `null` with no list. `read_history` lines are `[<i>] <ts> <type> <agent/role or agent/name>: <preview>`, and `query` matches the rendered line instead of the raw JSON. A non-zero `bash` exit is `is_error: false` now; only a timeout is an error.

**Manifest and budget.** The manifest is the spec's single line (`History: entries 0..N are all in context.` / `… 0..K are not in context; call read_history to fetch them. Entries K+1..N follow.`). The budget skips standalone `tool_use` lines, which the request builder never sends.

**Transcript.** A refused delegate prints `  ∘ delegate(<agent>, "<brief>")`, then `    → error: …`. A delegation that ends in cancel or error prints `  ∘ delegate → cancelled` / `  ∘ delegate → error: <message>` instead of a char count, and the loop cap prints `error: stopped after 50 model round-trips`. Truncation keeps 79 characters + `…` (80 total). The brief keeps its first 60 + `…`.


### 2026-11-30: Prompt line editor and cell-exact rendering

**What changed.** The REPL no longer reads the prompt in cooked mode when stdin and stdout are TTYs. `LineEditor.swift` (~310 lines) holds a `KeyAction` enum with associated values (`.insert([Unicode.Scalar])` carries both a typed character and a normalised paste), a `KeyReader` that turns bytes into actions (UTF-8 continuation bytes and CSI/SS3 sequences block until complete, a lone Esc waits 50 ms through `poll`), and a `LineEditor` struct whose buffer is `[Unicode.Scalar]`, so Backspace and the cursor work in codepoints and the spec's width table is a computed property on `Unicode.Scalar`. `apply(_:)` is a pure buffer/history switch. Key reading, redraw, submit, Ctrl-C and Ctrl-L live in `read(statusLine:)`. `Terminal.swift` (~100 lines) is the only termios code: raw mode on entry, `defer { enterTurn() }` on every return from `read`, an `atexit` restore, and SIGTERM/SIGHUP dispatch sources that restore, reset the signal to `SIG_DFL` and re-raise it, so the parent sees the real signal.

**Rendering.** Colors per SPEC §Colors (status `90`, prompt bold, per-agent prefix colors, tool call `33`, result `90`/`31`, delegate `35`, error `31`, `[cancelled]` `33`). The status line is printed after every turn that reached a provider, not before every prompt. Tool output is no longer echoed. `read` counts lines from the returned content (`"alpha\n"` is 1 line, not 2). `error:` shows the provider's `error.message` only (the old `HTTP 500: ` prefix is gone). A sub-agent's provider error now prints once, in `∘ delegate → error: …`, and ends the caller's turn. `compactTokens` rounds half up in integer tenths instead of `%.1f` (banker's-ish on binary doubles).

**Traps.**
1. `TCSADRAIN` deadlocks on a pty whose master isn't being read: the SIGTERM path hung until the test reader drained the output. On SIGHUP, with the terminal gone, it could block forever. Both mode changes use `TCSANOW`. `TCSAFLUSH` would also have eaten keys typed between a `/command` and the next prompt.
2. The restore on the signal queue writes `ESC[?2004l` with `write(2)`, not `fputs`: the main thread may hold the stdio lock mid-`emit`.
3. With the saved settings back during a turn, `ECHOCTL` (on by default) made the kernel echo `^C` after the partial text, before `[cancelled]`. The spec now says to clear `ECHOCTL` for the turn (commit b1497bd), so `Terminal` has three modes (`saved`, `editing`, `turn`). The editor leaves the terminal in `turn` mode, and an `atexit` hook plus the signal sources put the saved settings back exactly. Commands also run in `turn` mode, which the spec allows.
4. pyte names SGR 33 `brown`. The harness first knew only `yellow`, so tool call lines and `[cancelled]` read as `?` until b1497bd mapped it. The harness also counted the delegate brief (logged as `role: user, agent: explorer`) as a user message. It now counts only coder-tagged ones.

**Tests.** `scripts/tui-test`: 15/15. `scripts/smoke.sh full`: 25/25. A pty check that sends SIGTERM and SIGHUP while editing found ICANON and ECHO back, `ESC[?2004l` sent, and the process dying by the signal. Ctrl-D and `/exit` leave termios byte-identical to the state before start.
