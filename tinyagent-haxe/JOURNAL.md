# tinyagent-haxe — journal

Design notes, tradeoffs, and step-by-step metrics for the Haxe implementation.

## Tokens

_To be filled as steps complete._

## Wall clock

Clean debug build ~23 s wall (82 s CPU) on an M2; Haxe → C++ itself takes under a second, the rest is hxcpp's C++ compile.

## LOC

`wc -l src/*.hx` after step 6 (2026-11-30): 3265. After the SPEC-conformance pass the same day: 2426. After steps 7–8 (v1 complete, same day): 2995.

## Startup

`--tool-test read` end to end: ~4 ms. Binary 1.3 MB after dropping haxe-concurrent (2.4 MB before), links only system frameworks.

## Per-step notes

### Step 1: Hello TUI

**Status:** Code written, **not compiled, not run.** Haxe is not installed on
the dev box (`which haxe` → not found). Verification per SPEC §Verification
step 1 ("footer visible, typing works, Ctrl-D exits cleanly, terminal not
left in bad state") is blocked on a real Haxe install.

**LOC (`wc -l src/*.hx`):**

- `src/Main.hx`: 83
- `src/Tui.hx`: 231
- **Total: 314**

**Approach — main-thread only (not threaded yet).**
SPEC §Implementation spirit plus the plan's Haxe section both point at
`haxe-concurrent` + three threads (input / agent / render). That split only
pays for itself once streaming tokens arrive alongside keystrokes — i.e.
step 3. For step 1 the loop is input-blocks-render-blocks-input and there's
no real concurrency to buy. Consolidating onto the main thread drops a
haxelib dependency, cuts ~40 LOC of queue plumbing, and keeps the step-1
surface area honest. Thread split lands at step 3; `Event.hx` will come
back then as the queue payload type. `build.hxml` therefore has no `-lib`
lines yet — everything is stdlib.

**Architectural shape.**

- `Tui.hx` owns raw-mode lifecycle, ANSI primitives, scroll-region setup,
  footer render, terminal-size query, input buffer state.
- `Main.hx` is the blocking byte-at-a-time read loop that dispatches keys
  into `Tui` methods and returns an exit code. The `try` in `main()` is the
  single place that guarantees `tui.restore()` runs on any exit path,
  including an unexpected throw.
- Scroll region `ESC[top;bottomr` carves out rows `[1 .. rows - 4]` so
  `emitLine` writes above the footer without the footer scrolling off.
  DECSC/DECRC (`ESC 7` / `ESC 8`) for save/restore — better terminal
  coverage than SCO SCOSC/SCORC.

**Known step-1 simplifications (revisit later):**

- No SIGWINCH handling. Terminal resize doesn't redraw. `refreshSize()`
  exists on `Tui` but isn't wired to a signal handler; hxcpp gets us
  `cpp.vm.Signal` via interop, but that's step-3 territory.
- Arrow keys / CSI escape sequences aren't fully consumed. A bare `ESC`
  is a no-op (step-1 spec says so); follow-up bytes from a CSI arrow key
  leak into the next read iteration but are ignored by the default branch
  (`[` is printable, then the letter is also printable — so arrows will
  print `[A` etc. into the buffer). Acceptable for step 1; step 3 will
  parse CSI properly.
- UTF-8 input is not decoded. Only 0x20..0x7E bytes are treated as
  printable. Non-ASCII input is dropped.
- Status-line is fully hardcoded.

**Haxe-API uncertainty (would validate with a real `haxe build.hxml`):**

- `sys.io.Process("sh", ["-c", "stty size < /dev/tty"])` then
  `p.stdout.readLine()` — the shape of the constructor and `Input.readLine`
  is per the Haxe 4 stdlib docs, but I have not seen hxcpp spawn a
  subprocess under raw-mode stdin. If `readLine` blocks indefinitely or
  the process inherits the parent tty weirdly, swap to a pre-raw-mode
  query and cache the result. Currently we query ONCE in the `Tui`
  constructor (before `enterRawMode`), which should sidestep the tty
  inheritance question.
- `Sys.stdin().readByte()` — docs say it throws `haxe.io.Eof` on EOF.
  Confirmed typed-catch `catch (_:Eof)` is Haxe-4 valid syntax. Not 100%
  sure Ctrl-D on a raw-mode tty produces a clean EOF vs. returning `0x04`
  as a byte. The loop handles both (`b < 0` branch and `case 0x04`).
- `Sys.command("stty -icanon -echo < /dev/tty")` — relies on `/dev/tty`
  being available. Fine for interactive use; piped stdin (e.g. CI) will
  break, which is acceptable for a TUI app.
- `switch { case 0x0D | 0x0A: ... }` — Haxe 4 or-patterns in switch. Per
  the manual this is legal; unverified on a real compile.
- `"\x1B"` string-escape — Haxe accepts `\x` two-digit hex escapes in
  string literals. Confirmed by docs.
- `public static inline var FOOTER_HEIGHT = 4;` — `static inline var` on
  a class compiles to a constant. Standard Haxe.

**Plan items that held up:**

- Everything in the plan's "Tech picks" section for Haxe mapped cleanly.
- The plan suggests `haxe-concurrent` via `-lib` — deferred, as above.
- Justfile targets were already correct; no change needed for step 1.

**Plan items that needed a tweak when I actually wrote code:**

- None yet — we'll find out on first compile.

### Step 2: Provider client

**Status:** Code written, **not compiled, not run.** Haxe is still not
installed on the dev box. Verification per SPEC §Verification step 2
(`tinyagent --debug-prompt "hello"` prints raw provider response to stderr
and exits 0) is blocked on the toolchain.

**LOC (`wc -l src/*.hx`):**

- `src/Main.hx`: 83 → 135 (+52)
- `src/Provider.hx`: 0 → 76 (+76, new)
- `src/Tui.hx`: 231 (unchanged)
- **Total: 314 → 442 (+128)**

**Approach — haxe.Http primary, curl shell-out as compile-time fallback.**
Two paths behind `#if use_curl`. Default build uses stdlib `haxe.Http`
synchronously — matches SPEC §Implementation spirit (no Promises bolted on).
If hxcpp's bundled mbedTLS can't complete the TLS handshake to
`api.anthropic.com`, flip `-D use_curl` in `build.hxml` to route through
`sys.io.Process` and `/usr/bin/curl`. Curl is ubiquitous on dev machines
and removes the SSL-on-hxcpp question from the critical path for step 2.

The interface/type-class shape the plan called for (`Provider` trait) is
deferred until step 7 when Groq arrives. Premature for step 2 — the
second provider is what gives the interface its shape.

**APIs used:**

- `haxe.Json.stringify` — structural anon object → JSON. No escaping
  concerns since the prompt goes through the encoder.
- `haxe.Http.setPostData` + `request(true)` + `onData`/`onError` — the
  stdlib blocking HTTP client. The `true` argument means "POST".
- `Sys.getEnv`, `Sys.args`, `Sys.stderr().writeString` — unchanged from
  step 1's usage patterns.
- `sys.io.Process(cmd, args)` + `stdin.writeString`/`stdin.close` +
  `stdout.readAll().toString()` + `exitCode()` + `close()` — curl path.
- `StringTools.startsWith` — for the `--debug-prompt=<value>` form.
- Conditional compilation with `#if use_curl … #else … #end` and matching
  conditional `import` blocks — the canonical Haxe pattern.

**Specific concerns a real `haxe build.hxml` would validate:**

- **hxcpp HTTPS via `haxe.Http`** — the big unknown. mbedTLS _usually_
  ships with hxcpp on macOS and Linux, but validation requires an actual
  build + a live call to `api.anthropic.com`. If the handshake fails
  with "SSL not supported" or mbedTLS errors, the fix is `-D use_curl`
  (already wired) or `-lib hxssl` (which may not install cleanly on
  Haxe 4.3 — flagged in README).
- **`haxe.Http` error body exposure** — on error, hxcpp _sometimes_
  populates `http.responseData` with the server's error body and
  _sometimes_ leaves it null (this is target-dependent; on neko it's
  populated, on hxcpp it varies by version). The code surfaces both
  `onError` message and `responseData` when present.
- **`Sys.getEnv` return type** — docs say `String` (not `Null<String>`
  explicitly), but the runtime does return `null` for unset variables
  on hxcpp. `key == null || key == ""` handles both.
- **`Sys.args()` on hxcpp** — per docs, returns program args excluding
  argv[0]. Confirmed by reading the Haxe std source.
- **Anon object field order in `Json.stringify`** — Haxe preserves
  declaration order for structurally-typed objects on hxcpp; field names
  are emitted as bare identifiers which is valid JSON (quoted).
- **Process.close() semantics** — calling `close()` after `exitCode()`
  is the documented sequence; `exitCode()` blocks until the child exits.
- **Conditional compilation import scoping** — `#if` around `import`
  statements is the recommended pattern per the Haxe manual; only the
  matching branch's imports are evaluated.

**Tech-picks items that held up when writing code:**

- `haxe.Http` with `setPostData` + `request(true)` matched docs 1:1.
- `haxe.Json.stringify` with anon objects — clean.
- `Sys.getEnv` + `Sys.args` — straightforward.

**Tech-picks items that needed a tweak:**

- Plan said "stdlib `haxe.Http` (sync) driven from a worker thread."
  For step 2 there's no worker thread — we're blocking the main thread
  on purpose because the TUI isn't in play on the `--debug-prompt` path.
  Thread split arrives at step 3 (streaming) when a background reader
  is actually needed.
- Plan didn't anticipate the hxcpp-HTTPS question; the `-D use_curl`
  escape hatch was added in response to re-reading the tech picks and
  noting hxcpp SSL has a spotty reputation across Haxe versions.

### Step 3: Streaming

**Status:** Code written, **not compiled, not run.** Haxe is still not
installed on the dev box (`which haxe` → not found). Verification per
SPEC §Verification step 3 ("tokens appear character-by-character for
5-second prompts; Esc cancels the stream without crashing") is blocked
on the toolchain. `--stream-prompt` is the cleanest first thing to try
on a real box — it exercises the reader thread + curl + SSE parser
without the TUI layer.

**LOC (`wc -l src/*.hx`):**

- `src/Main.hx`: 135 → 285 (+150)
- `src/Provider.hx`: 76 → 292 (+216)
- `src/Tui.hx`: 231 → 347 (+116)
- **Total: 442 → 924 (+482)**

**Libs added:** `haxe-concurrent` via `-lib haxe-concurrent` in
`build.hxml`. (Ended up using only `sys.thread.Mutex` and
`sys.thread.Thread` from the stdlib — `sys.thread` has been stdlib
since Haxe 4.0 and is the part of the concurrency story we actually
touched. The `-lib` line stays for forward compatibility with step 4+
which may want `hx.concurrent.collection.Queue` or similar; can be
dropped if the next step also gets by on stdlib alone.)

**Architecture — "monitor Tui" over actor-with-queue.**
Considered two shapes for the render path:

1. **Shared Tui + per-method Mutex** (chosen). Every public method of
   `Tui` takes a single lock, does its work, releases. The reader
   thread and the input thread both call `Tui.appendChunk` / `emitLine`
   / `drawFooter` directly.
2. Dedicated render thread fed by a `ConcurrentQueue<Event>`. More
   "correct" per the SPEC's three-loops sketch, but requires an `Event`
   sum type, a queue impl, and another thread. About +80 LOC for zero
   visible benefit at step 3 — tokens come in at human reading speed,
   contention is nil.

Went with (1). Revisiting at step 6 when tool output also competes for
the render path is cheap because the method boundary is already the
synchronization boundary.

**Provider.streamPrompt shape.**
Callbacks, not iterators. The F# reference yields a `Delta` via
`IAsyncEnumerable`; the natural Haxe translation is either a callback
set or a message queue. Callbacks won on two counts: (a) no allocation
per delta, (b) the reader thread is already the "loop" — we don't need
another layer.

Signature:

```haxe
streamPrompt(prompt, apiKey, {onChunk, onStop, onError},
             stopFlag, onProcess)
```

`onProcess` is a "process-captured" hook so Main can save the
`Process` handle and kill it from the input thread on Esc. Keeps
Provider from having to know about ProcessHandle.

**Cancellation belt-and-braces.**

1. `stopFlag.get()` checked before every `readLine()`.
2. `process.kill()` from the input thread when Esc lands — this EOFs
   the pipe and releases any blocked `readLine()`.
3. `catch (_:haxe.io.Eof)` in the reader → break out.

Why both: the reader is blocked inside `readLine()` waiting for the
next `\n`. Anthropic's SSE stream emits `event: ping` keepalive about
every 15 seconds, which would be our only unblock without the kill.
With kill(), Esc is effectively instant.

**SSE parser.** Line-splitter only. Accumulate `data:` lines into a
buffer, blank line → feed to `haxe.Json.parse`, dispatch on `type`.
40 LOC (the F# impl is larger because it returns an
`IAsyncEnumerable`). We don't even look at `event:` prefixes — the
JSON body always carries the `type` field, so that's authoritative.

**Haxe APIs a real `haxe build.hxml` would validate** (biggest → smallest):

1. **`sys.thread.Mutex` API** — `new Mutex()`, `acquire()`, `release()`.
   This is documented as stdlib since Haxe 4.0 on sys targets
   (hxcpp/neko/hashlink/java/python). If the class moved or the method
   names differ on the installed version, the fallback is
   `hx.concurrent.lock.RLock` from haxe-concurrent (`execute(() -> ...)`
   pattern). Documented but not verified against a real compile.
2. **`sys.thread.Thread.create(fn)`** — signature documented as
   `static function create(job:Void->Void):Thread`. No interrupt /
   cancel API on the thread itself, which is why we use a stopFlag +
   process kill for cancellation.
3. **`sys.io.Process.stdout.readLine()` semantics on hxcpp under a
   live streaming socket** — `haxe.io.Input.readLine()` is documented
   as "reads until `\n` or EOF". Unknown whether hxcpp's pipe buffering
   delivers SSE chunks line-by-line in practice, or whether we'd need
   `readByte` + hand-rolled line framing. If `readLine()` buffers too
   aggressively and blocks until several lines are available, tokens
   will appear in bursts instead of inline. Fix: replace with a
   byte-by-byte loop + `\n` split.
4. **`sys.io.Process.kill()`** — documented to exist on sys targets.
   On hxcpp it SIGTERMs the child. Haven't verified it's a no-op on
   an already-exited child vs. throwing.
5. **`#if !use_curl` at file scope around `import haxe.Http`** — standard
   conditional compilation; confirmed by the Haxe manual.
6. **`typedef StopFlag = { function get():Bool; }`** — structural
   subtyping via anonymous-with-method typedef. Valid Haxe, but I've
   only seen it spelled `{ var get : Void -> Bool; }` before; compiler
   should accept both. If not, switch to the field-var form.
7. **`process.stdin.writeString` / `process.stdin.close()`** — used in
   step 2 without concerns; reused here unchanged.

**haxe-concurrent specifically:**
I deliberately avoided naming any `hx.concurrent.*` class in the code
because the package has had a few name churns across releases (the
haxelib page lists `hx.concurrent.atomic.AtomicBool`, older posts
reference `hxconcurrent.*`, and the class existence / method names
were unverifiable without a live `haxelib install`). The Mutex-wrapped
Bool in Main.hx (`StopFlag` class) does the same job with sys.thread
primitives only. The `-lib` line is in `build.hxml` for future steps
that may need the collections, but nothing in step 3 actually imports
from it. **Drop the line if a real haxelib install fails on
`haxe-concurrent`.**

**Plan items that held up:**

- curl-via-`sys.io.Process` for streaming. Exactly what the plan said.
- Mutex-guarded shared Tui. Called out explicitly as an option; picked it.
- stopFlag + process.kill for cancellation. Exactly what the plan said.
- SSE line-splitter is trivial. Confirmed: ~40 LOC.

**Plan items that needed a tweak when writing the code:**

- **Event.hx.** The plan allowed for a separate file if we went the
  actor route. We didn't — `StopFlag` and `ProcessHandle` are small
  enough to live inline in Main.hx. No Event sum type was needed for
  step 3; tokens flow through direct method calls. `Event.hx` lands
  at step 6 or 7 when there are more signal types (ToolStart, ToolEnd,
  DelegateStart, …).
- **`haxe-concurrent` naming.** The plan said "verify against docs;
  alternates include hxConcurrent". Couldn't verify without a
  toolchain; kept the `-lib` reference but didn't depend on any of
  its types. Risk: low — stdlib `sys.thread` covers step 3's needs.
- **Non-reentrant Mutex.** First draft had `drawFooter()` call itself
  from inside the lock via nested calls; had to split into a public
  `drawFooter()` and a private `drawFooterLocked()` to avoid re-
  acquiring from the same thread. hxcpp's `sys.thread.Mutex` is not
  documented as reentrant — assumed non-reentrant to be safe.
- **`streamingLineOpen` state.** The plan talked about "tokens render
  inline above the footer" but didn't address what happens when a
  stream and a subsequent `[user]` line coexist in scrollback. Added
  a small state flag so `emitLine` closes a mid-write stream line
  before starting a new one. Keeps scrollback tidy.

**Does the step-2 code still compile alongside step 3?**
By inspection, yes. `debugPrompt` is unchanged line-for-line — only
new code was added to `Provider.hx`. The `#if use_curl` / `#else`
split around `import haxe.Http` was tightened to `#if !use_curl`
so the unconditional `import sys.io.Process` at the top isn't
duplicated; both branches of `debugPrompt` still compile the same
way. `Main.runDebugPrompt` is byte-identical to step 2; the
`parseDebugPrompt` helper was generalized to `parseFlag(args, name)`
but the call site behaves the same. `Tui` gained a `lock` field and
`lock.acquire()/release()` wraps around every public method that
previously ran unguarded — single-threaded step-1 and step-2 code
paths acquire an uncontested mutex, which is a few nanoseconds of
overhead. No behavioural change.

### Step 4: JSONL session log

**Approach.** New `Session.hx` owns the `sys.io.FileOutput` (opened with `sys.io.File.append`) + in-memory `Meta` struct, guarded by a `sys.thread.Mutex` — same monitor pattern as `Tui`. Entries are plain Haxe anon-objects (`{type: "message", id: ulid, ts: iso, ...}`), _not_ an enum ADT — hxcpp's `haxe.Json.stringify` serializes anon-structs in declaration order and an enum-with-args would have needed a hand-rolled per-variant encoder. Trade-off: no compile-time exhaustiveness on entry shape. Revisit at step 5 if tool_use / tool_result growth gets hairy.

**LOC delta (by inspection).** Main.hx 285 → 497 (+212), Provider.hx unchanged, Tui.hx unchanged, **new** Session.hx 568. Total impl +780.

**Meta cadence.** Rewritten on clean exit and every N=20 entries. JSONL flushed after every append; at most 19 entries' aggregated meta can lag on a hard kill.

**`--resume`**. Hand-rolled `last` resolver scans `~/.tinyagent/sessions/` for the most-recently-modified `*.jsonl`. Replay reads the file line-by-line, parses each with `haxe.Json.parse`, and pushes user + assistant messages into the scrollback via `Tui.emitLine` before returning to the input loop appending to the same file.

**Directory creation.** `sys.FileSystem.createDirectory` on Haxe 4.3 is documented as `mkdir -p`-equivalent, but to stay portable with older toolchains we walk parents manually (`~` → `~/.tinyagent` → `~/.tinyagent/sessions`).

**APIs a real build would most need to validate.** Risk-ordered:

1. `sys.io.File.append(path, false)` returning `FileOutput` — semantics on macOS / Linux hxcpp.
2. `FileOutput.writeString` + `.flush()` vs. kernel buffering.
3. `haxe.Json.stringify` preserving anon-struct declaration order on hxcpp (same assumption as step 2 already relies on).
4. `sys.FileSystem.createDirectory` recursion behavior.
5. `Sys.getEnv("HOME")` → `null` handling.
6. `haxe.Json.parse` round-trip with `usage` nested map + `content` array.

**Verification gap.** Haxe still not installed on this dev box. Nothing compiled or run. Steps 1–4 code paths are written but unverified. First real build should run:

```
haxelib install haxe-concurrent && haxe build.hxml && \
  ./bin/Main --stream-prompt "say OK" && \
  jq -c 'select(.type=="message")' ~/.tinyagent/sessions/*.jsonl
```

### Step 5: Tools

**Status.** Code written, **not compiled, not run.** Haxe still not installed on the dev box (`which haxe` → not found). Verification per SPEC §Verification step 5 ("LLM-driven `bash("ls")`, `read("README.md")`, `write("/tmp/x","hi")`, `grep("foo","src/")` all succeed end-to-end") is blocked on both toolchain install AND step 6 agent-loop wiring. `--tool-test` provides a proxy verification path: single-shot tool invocation with JSON args, no LLM in the loop.

**LOC delta** (`wc -l src/*.hx`):
- `src/Main.hx`: 497 → 538 (+41, just the `--tool-test` dispatch + `findToolTest` helper)
- `src/Tool.hx`: 0 → 893 (+893, new — includes ~250 lines of commentary)
- Provider/Session/Tui: unchanged
- **Total: 1704 → 2638 (+934)**

**Shape.**
- `typedef Tool = {name, description, inputSchema, run}`. Anon-struct, structural typing — no class hierarchy. `inputSchema` is a tree of `haxe.DynamicAccess<Dynamic>` + nested Arrays which `haxe.Json.stringify` serializes to the JSON Schema shape providers expect in their `tools: [...]` field.
- `typedef ToolResult = {content, isError, truncated, originalBytes}`. Anon-struct, matches SPEC §Architectural contracts. The CLI harness emits snake_case (`is_error`, `original_bytes`) on the wire per SPEC.
- `class Registry` — lazy-init `Map<String, Tool>` with `get`, `names`, `all`, `schemaJson`. Four entries. Could be a macro if the list grew; not worth it at n=4.
- `class ToolTest` — step-5 CLI harness. `ToolTest.run(name, jsonArgs)` is the single entry point; also what step 6 will reuse from the agent loop without Main in the way.

**Per-tool notes.**
- **`read`**. Binary detection via NUL-byte sniff on the first 8 KiB (same rule `git` uses). `originalBytes` comes from `sys.FileSystem.stat(path).size`. Trailing-empty-line handling so a 3-line file with terminator `\n` reports as 3 entries, not 4.
- **`write`**. Inline `mkdir -p` (dup of Session.Paths.mkdirP — kept Tool.hx standalone instead of importing the whole session module). `bytes_written` uses `Bytes.ofString(content).length` so it's true UTF-8 byte count, not code-unit count.
- **`bash`**. Three-thread shape per invocation: main thread reads stdout, one spawned thread drains stderr (prevents the classic pipe-buffer deadlock when a command writes 70 KB of errors and the kernel pipe buffer is 64 KB), one watchdog thread sleeps `timeout_s` and `Process.kill()`s on expiry. Cap: 100 KiB OR 2000 lines, whichever first; we still count `originalBytes` on discarded output. `Process.kill()` only SIGTERMs the direct child — **true process-tree kill needs `kill -- -PID` on the pgid, which Haxe's stdlib does not expose**. Documented as a trap.
- **`grep`**. `RgProbe.available()` caches the result of a one-shot `rg --version` spawn. On fallback, we map `glob?` to `--include=<glob>` for POSIX grep. Exit-code policy: 1 = empty result (not an error — both `rg` and `grep` exit 1 on no match), ≥2 = real error.

**Schema-building idiom.** Nested `DynamicAccess<Dynamic>` trees via a tiny `Schema` helper class (`prop`, `propWithDefault`, `obj`). Considered anon-object literals; JSON Schema's `additionalProperties: false` + `required: [...]` arrays + per-field `default` made the anon form noisy. DynamicAccess won on readability.

**APIs a real `haxe build.hxml` would most need to validate** (risk-ordered):

1. **`sys.io.Process.kill()`** on hxcpp — docs say SIGTERM to direct child, but I haven't watched it run. Error behaviour on an already-exited child is untested; `try/catch` wraps it.
2. **Watchdog thread seeing outer-scope `self.timedOut` mutation** — relies on closure-captures-by-reference on sys targets. The same pattern is already used in Provider.hx step 3 for `stopFlag`, so confidence is moderate.
3. **`sys.FileSystem.stat(path).size` field** — docs describe `FileStat.size: Int` but hxcpp's per-version adherence is untested. If missing, fall back to reading the file and counting bytes.
4. **`sys.io.File.read(path, true)` + `.read(n)` returning Bytes** — used for the NUL-byte binary probe. Standard stdlib, unverified on hxcpp here.
5. **`haxe.Json.stringify` on a `DynamicAccess<Dynamic>` tree with nested Arrays** — should serialize fields as if they were anon-struct fields via Reflect. Same assumption step 2 + step 4 already rely on.
6. **`Process.stdout.readLine()` / `Process.stderr.readLine()` lifecycle under `Process.kill()`** — expected EOF on kill; the `catch (_:Eof) break` path handles it.
7. **`Sys.sleep(timeoutS:Int)` accepting an Int where the signature is `Float`** — Haxe auto-promotes Int to Float in arithmetic contexts but the param rule is stricter. If the compiler balks, cast: `Sys.sleep(cast timeoutS)`.
8. **`sys.thread.Thread.create` from inside a `ToolTest.run` call on the main thread** — spawned threads should live at least until the main thread exits. hxcpp's default is detached-ish; if the process exits while threads are running the OS cleans them up.

**Non-goals addressed.**
- **No process-tree kill.** SPEC says "Kill process tree on timeout"; we kill the direct child only. Children that `setsid` into their own pgroup will outlive the kill. Documented as a step-5 compromise.
- **Not wired into agent loop.** SPEC verification step 5 calls for LLM-driven tool calls; that's step 6's job. `--tool-test` is the step-5 smoke harness.

**By-inspection check of prior-step code.** Main.hx's new `findToolTest` helper lives above `parseFlag` and does not touch existing flag parsing. Everything after `if (tt != null) return ToolTest.run(...)` is byte-identical to step 4. `ToolTest` is a new import-free top-level name — no collision with existing `Entries` / `Ulid` / `Time` / `Paths` / `Git`. `src/Tool.hx` only imports stdlib (`haxe.Json`, `haxe.io.*`, `sys.*`) — no haxelib deps added. `build.hxml` unchanged. Steps 1–4 should still compile.

**Verification gap.** Same as previous steps — Haxe not installed, nothing compiled or run. First real build should run:

```
haxe build.hxml && \
  ./bin/Main --tool-test read  '{"path":"README.md","limit":5}' && \
  ./bin/Main --tool-test write '{"path":"/tmp/ta-step5","content":"hi\n"}' && \
  ./bin/Main --tool-test bash  '{"command":"echo hello"}' && \
  ./bin/Main --tool-test grep  '{"pattern":"Tool","path":"src"}'
```

### Step 6: Agent loop

### Step 7: Second agent + delegate

### Step 8: read_history + safe buffer + planner

## 2026-11-30 — First real build, two wire formats, step 6 finished

**Build before.** `just build` failed. Haxe → C++ generation was fine (which is why `bin/include/*.h` existed and the README's "never compiled" claim looked wrong), but the C++ side never got past the precompiled header: the top-level class `Time` became `bin/include/Time.h`, and on the case-insensitive APFS volume the SDK's `#include <time.h>` resolved to it. Renamed `Time` → `Clock`, and `Paths` → `SessionPaths` pre-emptively (`<paths.h>`). Second break: `-D static_link` makes hxcpp emit `libMain.a`, not an executable — removed. The third bug only showed at runtime: `Math.floor` returns a 32-bit `Int`, so the ULID timestamp wrapped (`0008…` instead of `01M8…`); `Math.ffloor` fixes it. After those three, the step 1–5 code compiled unchanged, which says something for the by-inspection writing.

**Spec change: Providers.** `openai` (Chat Completions) is the new default wire format, `anthropic` stays. Resolution per agent: `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` → `openai`, model likewise down to a provider default table. Shape in Haxe:

- `enum Wire { OpenAI; Anthropic; }` plus `typedef ModelSpec = {agent, wire, provider, model}`. `Providers.defaultModel` is a `switch [wire, agent]` array pattern, which reads like the SPEC table.
- `MissingKey` is a tiny class thrown from `Providers.apiKey` and caught by type (`catch (e:MissingKey)`) where exit code 2 is decided. Typed catch is the cheapest sum type Haxe offers for "this error means something different".
- One SSE framing loop; `interface SseDecoder` with `OpenAiDecoder` (tool calls keyed by `index`, argument fragments concatenated, emitted at `[DONE]`) and `AnthropicDecoder` (content-block indices). Both emit the same callbacks, so `AgentLoop` has no wire-format branches at all.
- History stays Anthropic-shaped; `OpenAiCodec.messages` converts on request build (assistant `tool_use` blocks → `tool_calls` with stringified `arguments`, each `tool_result` → its own `role:"tool"` message).

**Step 6 was mostly written already.** `AgentLoop.hx` (from April) had the stream → tools → re-request loop and a headless `--agent-prompt`, but it held its own `messages` array that started fresh every user turn, so neither the TUI nor `--resume` carried context. Now the loop rebuilds history from the session JSONL (`History.fromEntries`: pairs each `tool_use` block with its `tool_result` entry by `call_id`, drops unanswered ones, merges same-role neighbours), which is also what makes cross-provider resume work. `--agent-prompt` became the SPEC's `--prompt` with `session: <path>` on stderr; `--agent` and `--resume` combine with it. Prompts are now the real `prompts/*.md`, embedded via `-resource` and read with `haxe.Resource` — the "budget time for the prompt-embedding macro" trap from step 3 turned out to need no macro.

**Transport.** Everything is curl now; the `haxe.Http` `--debug-prompt` path is gone (never validated, and one transport is simpler). The old code put `x-api-key: …` in curl's argv, visible to `ps`. Requests now go to curl as a config file on stdin (`curl -K -`, body as a quoted `data-binary` value with `\\ \" \n \r \t` escaped), so the key is in neither argv nor any file.

**Surprise.** hxcpp's `Json.stringify` does not keep anon-struct field order (the request body came out `messages, max_completion_tokens, reasoning_effort, …`). Steps 2 and 4 had assumed it did. Nothing depends on it.

**Smoke (real APIs, headless).**

| Check | Result |
| --- | --- |
| `--debug-prompt "hello"` (defaults) | exit 0, raw `chat.completion` JSON, `"model": "gpt-6-luna"` |
| `--stream-prompt "count to five"` openai | `1, 2, 3, 4, 5`, `[usage] input=9 output=16` |
| same, `anthropic` / `claude-haiku-5-5` | `1, 2, 3, 4, 5`, `[usage] input=11 output=15` |
| `--tool-test read … limit 3` | exit 0, `truncated: true` |
| `--prompt` hello.txt, openai | write → read → "Created `hello.txt` containing exactly `hi`…", 2 round-trips, exit 0 |
| same, anthropic/haiku | write + read in one turn, then a `bash od -c` check, exit 0 |
| `--resume <openai session> --prompt …` on anthropic | "write, then read." exit 0 |
| `--resume <anthropic session> --prompt …` on openai | answered correctly from history, exit 0 |
| `OPENAI_BASE_URL=…/v1/` | exit 0 |
| `env -u OPENAI_API_KEY … --debug-prompt hi` | `OPENAI_API_KEY not set`, exit 2 |
| `TINYAGENT_PROVIDER=bogus` | startup error, exit 2 |
| `TINYAGENT_MODEL=no-such-model --prompt hi` | API `error.message` shown, exit 1 (both formats) |

Request bodies were also checked offline (dummy key, `nc -l` listener): `reasoning_effort: "none"` by default, absent with `OPENAI_REASONING_EFFORT=`, `max_completion_tokens` and `stream_options.include_usage` present.

**LOC delta** (`wc -l src/*.hx`): 3473 → 3265 (−208). Provider.hx 577 → 542 with two formats instead of one (the two near-identical Anthropic stream loops became one shared loop plus decoders); AgentLoop.hx 429 → 306; Main.hx 657 → 607.

**Left alone.** The TUI is still the step-1 raw-mode footer design, which the current SPEC no longer asks for. Steps 7–8 not started.

## 2026-11-30 — SPEC conformance: plain REPL, SIGINT cancel, process groups, request repair

**Spec change.** The SPEC tightened (3c5472d): plain line REPL, SIGINT cancel, `agent` on every entry, request-repair rules, no `.meta.json`, exit codes, the 50-round-trip `loop_cap`, keys checked before anything is written, and a Platform notes section. This pass brings steps 1–6 in line.

**The big surprise: `sys.io.Process.kill()` is a no-op.** In hxcpp 4.3.2, `_hx_std_process_kill` has a Windows branch and an `#elif defined(APPLETV) && !defined(HX_APPLEWATCH)` branch, and nothing else. On macOS and Linux it compiles to an empty function. The step-3 Esc-cancel ("kill the curl child so a blocked readLine returns") and the step-5 `bash` watchdog both relied on it. Neither ever killed anything; the watchdog's `timedOut` flag was set, then the tool waited for the command to finish on its own. It surfaced in the first mid-stream SIGINT test, where output stopped (the stop flag worked) but the agent hung in `exitCode()` with curl still alive.

**Native calls without a binding library.** hxcpp lets a class carry C++ (`@:cppFileCode` for includes and a C signal handler, `untyped __cpp__("::kill({0}, {1})", pid, sig)` for calls), so `src/Posix.hx` is the whole FFI layer in 150 lines: `kill`, `setpgid`, `sigaction` with `SA_RESTART`, `isatty`, `chmod`, `_exit` and `execlp`. Two traps: a Haxe constant named `SIGTERM` becomes a C++ member that `<signal.h>`'s macro rewrites into a syntax error, and hxcpp's process reads return 0 on `EINTR`, so a handler without `SA_RESTART` makes a Ctrl-C look like EOF from curl.

**Process groups.** `sys.io.Process` forks and execs with no hook in between, so there is no way to call `setpgid` in the child. Options considered: `bash -c 'set -m; …'` (job control puts *background* jobs in new groups, not the shell itself, and needs quoting gymnastics), and looking up the pgid with `ps` after the fact (the child is still in our group, so that pgid is ours). Instead, the `bash` tool re-executes this binary with a hidden `--internal-bash-in-own-group <cmd>` flag. That mode does `setpgid(0, 0)`, `dup2(open("/dev/null"), 0)` and `execlp("bash", "bash", "-c", cmd)` before any Haxe code runs, so the child's pid is its pgid. The parent also calls `setpgid(pid, pid)`, the classic shell double-set, so the group exists whichever side runs first. Cost: ~4 ms of process start per `bash` call. The watchdog polls every 50 ms for the deadline or a cancel, sends `SIGTERM` to `-pgid`, then `SIGKILL` after 2 s if output has not reached EOF, and never signals after the tool finished, so a recycled pid can't be hit.

**SIGINT.** A C handler sets a `sig_atomic_t`, and a Haxe thread polls it every 50 ms. While a turn is running it marks the turn cancelled and `SIGTERM`s the registered curl pid; the bash watchdog sees the same flag. At the idle prompt it calls `_exit(0)` (exiting from a non-main thread without running static destructors). One object, `Interrupt.shared`, is both the stop flag and the curl handle that `AgentLoop` and `Provider` take, structurally typed, so nothing had to learn a new interface.

**Plain REPL.** `Tui.hx` (347 lines: raw mode, a redrawn footer, a mutex around every write, Esc-vs-arrow-key guessing) is gone. The loop is now status line, `> `, `readLine`, then the turn on the main thread. That also removed the reader thread, the shared `activeStream` statics and `haxe-concurrent`. The library was declared in `build.hxml` but nothing imported it, and dropping it took the binary from 2.4 MB to 1.3 MB.

**History repair.** `History.build` used to pair `tool_use` blocks with results by `call_id` across the whole file and silently drop unanswered calls. It now filters by `agent` and applies the SPEC rules in one pass. A delegate span is skipped for the caller. A dangling call gets a synthetic `[tool call interrupted: no result recorded]` result. Orphaned and duplicate results are dropped, and so are duplicate `call_id`s. The results for one assistant turn go in one user message, ahead of any user text that arrived first (a cancelled turn followed by a new prompt), and same-role neighbours merge. The request is rebuilt from the log before every round-trip, so the log and the request can't drift. Checked against a deliberately broken log (dangling call, duplicated id, orphan result, an explorer-tagged call) on both providers: no 400s.

**Smaller fixes.** No `.meta.json` (`SessionLog` lost its `Meta` class; the status line's token count comes from the last assistant `usage` in the file). `tool_use`/`tool_result` entries carry `agent`. Tool calls run whenever a turn carries them, whatever the `stop_reason`. A provider error writes no assistant message, and neither does a turn with no content. The cap stops with `loop_cap`. `--debug-prompt` writes no session and sends `max_tokens` 1024. OpenAI error results are prefixed `Error: `. Unknown flags and stray arguments exit 2, and an unknown provider names its variable. Timestamps were local time stamped `Z` and now use `getUTC*`. The sessions dir is created 0700. `bash` results end with `exit=<n>` or `killed after <n>s timeout`. Entry ids are ULIDs.

**Smoke (real APIs, headless, scratch `HOME`).**

| Check | Result |
| --- | --- |
| A `--debug-prompt hello` openai / anthropic haiku | exit 0, raw `chat.completion` / `message` JSON; no file under `HOME` |
| B hello.txt via `--prompt`, openai (piped through `cat`) | `⊙ write` → `⊙ read`, "Created `hello.txt` containing exactly `hi`…", exit 0, 0 ESC bytes |
| B same, `anthropic`/`claude-haiku-5-5`, `NO_COLOR=1` | write, read, `bash od -c`, exit 0, 0 ESC bytes |
| N2 `env -u OPENAI_API_KEY --prompt` / `--debug-prompt` / `OPENAI_API_KEY=` | `OPENAI_API_KEY not set`, exit 2, 0 files under `HOME` |
| N3 `--resume last --prompt` with no `.meta.json` anywhere | "resumed", exit 0 |
| cross-provider `--resume <id> --prompt`, both directions | correct tool history recalled; resumed session ran `pwd` in its original cwd though started from `/` |
| N4 `jq` over both sessions | every message/tool_use/tool_result has `agent`; `ts` like `2026-11-30T10:07:04.348Z` |
| G `OPENAI_BASE_URL=…/v1/` | exit 0 |
| N5 `sleep 30`, `timeout_s` 2 | `killed after 2s timeout` after 2 s; `pgrep` 0 |
| N5 `bash -c 'sleep 31 & sleep 32'` | both gone |
| `trap '' TERM; sleep 33`, `timeout_s` 1 | SIGKILL at 3 s; gone |
| N6 `printf 'say hi\n' \| bin/Main` | status line, `> [coder] Hi!`, second status line, exit 0, no ESC |
| N7 REPL from a fifo, `sleep 30` running, `kill -INT` | sleep gone in ~200 ms, `→ cancelled: process group killed`, `[cancelled]`, next prompt answered |
| SIGINT mid-stream | output stops, curl reaped, `[cancelled]`, next turn works (partial text logged as `stop_reason: cancelled`) |
| SIGINT at idle prompt | exit 0 |
| `ps` key check during openai and anthropic streams | 0 command lines containing either key prefix |
| fake SSE server: tool call with `finish_reason: "stop"`, forever | tools run every time; 50 round-trips, `stop=loop_cap`, exit 1 |
| unknown flag / stray arg / bad provider / no session | exit 2 |

**LOC delta** (`wc -l src/*.hx`): 3265 → 2426 (−839). `Tui.hx` −347, `Session.hx` 568 → 196, `Main.hx` 607 → 401; `Posix.hx` +154.

## 2026-11-30 — Steps 7 and 8: delegate, safe buffer, read_history, planner + tasks

The track is now v1-complete. `scripts/smoke.sh bin/Main full` passes 23/23 on the first run against the real APIs (A–U, N1–N6, T1–T6, C, D, F).

**Delegation is one recursive call.** `AgentLoop.run` already rebuilt its request from the log every round-trip, so a sub-agent needed no new machinery: when the model calls `delegate`, the loop writes `delegate_start` (with `parent_call_id` = the caller's `call_id`) and the brief as a user message tagged with the target, calls `run` again with the target's `ModelSpec` on the same `SessionLog`, then writes `delegate_end` and returns the sub-agent's last non-empty text as the tool result. The sub-agent gets its own 50-round-trip cap because it is its own call. Cancel needs nothing extra either. The SIGINT flag and the bash watchdog are process-wide (`Interrupt.shared`), so a Ctrl-C during a delegated explorer's `bash` kills that process group. The explorer then stops `cancelled`, the delegate returns `[cancelled by user]`, and the caller stops on its next check. Self-delegation and unknown targets are refused before anything is logged, so T6 sees an `is_error` result and no `delegate_start`. The explorer may run on another provider than its caller (smoke F: coder on openai, explorer on anthropic, `toolu_` ids inside the span). This worked unchanged because the log is provider-neutral and each loop converts its own request.

**The transcript is the sink's job.** `AgentSink` grew `onDelegateStart` / `onDelegateEnd` and `forAgent(agent)`, which hands the sub-agent a sink that prints `[explorer]` for its text blocks. Tool results now carry an optional `summary` (`exit=0 · 4 lines`, `2 bytes`, `no matches`, `3 entries`, `ok`), so each tool states its own SPEC summary line instead of `Output` guessing from content. A cancelled result always prints `cancelled`, and an error without a summary prints `error: <first line>`. The call and its result are now on separate lines (`  ⊙ write(hello.txt)` / `    → 2 bytes`); they used to share one. `bash` no longer marks a non-zero exit as an error, which matches Nim and keeps `exit=1 · 3 lines` from becoming an `error:` line.

**Safe buffer.** `History.build` now makes two passes. Pass 1 picks the agent's entries: messages and tool results with its tag, minus the delegate spans it started (rule 1). Pass 2 walks those from newest to oldest, adding `ceil(line bytes / 4)` until the next entry doesn't fit, and always keeps the newest. Rule 0 then trims the front to a user turn. The byte counts come from the raw JSONL lines (`SessionLog.readLog` returns `{entries, bytes}`), not from re-stringifying. hxcpp's `Json.stringify` reorders keys, so re-stringifying would not reproduce the line's length. An unparseable line becomes an `unreadable` placeholder, so the entry index always equals the line number. The manifest goes at the end of the system prompt. It either says all of this agent's history is in the request, or `Entries 0..K-1 exist but are outside the safe buffer`. Checked with `TINYAGENT_CONTEXT_WINDOW=4000` (1200-token buffer): a secret word in turn 1, three ~2 KB filler turns, then "what did I tell you first?" The coder called `read_history(0+10)` and answered `PELICAN-7`.

**Tasks.** `TaskBoard.hx` keeps one `tasks-<uuid>.json` in `sessions/<ulid>/`. `task_create` moves any existing one into `sessions/<ulid>/archive/` first, so the active list is just the single `tasks-*.json` in the directory, with no pointer file. Directories are created 0700 and files 0600. `{{task}}` renders the active list as markdown (`- [x] t1 (done): …`) on every round-trip, so a list created mid-turn is in the next request's system prompt. The planner smoke (`--agent planner --prompt "Plan adding a --version flag to a CLI in 3 tasks using task_create"`) wrote three pending items. A resumed turn quoted them from its system prompt verbatim. `task_update t1 in_progress` and then a second `task_create` archived the first file.

**Re-audit fixes in the same pass.** `--resume` without `--agent` continues with the session's own agent; naming a different one exits 2. The status line's `<used>` is the active agent's latest reply, found by scanning, so an explorer turn inside a delegate doesn't inflate it. On resume the status line comes first, then the replay. `/quit` and `/help` exist, and any other `/…` prints `unknown command: /…  (try /help)`. Provider errors print `error: <message>` in the transcript (stdout). `git_branch` is `null` outside a repository, and `{{git_branch}}` then renders `no git branch`. `~/.tinyagent/` is 0700, and session files are chmodded 0600 when created; `File.append` creates them with the umask's 0644. The bash tool's cancelled content is the SPEC's `[cancelled by user]`.

**Results.**

| Check | Result |
| --- | --- |
| `scripts/smoke.sh bin/Main full` | 23 passed, 0 failed |
| planner `--prompt` with `task_create` | `tasks-<uuid>.json`, 3 pending items, 0600 in a 0700 dir |
| second `task_create` | first list moved to `archive/` |
| SIGINT (fifo REPL, `perl` reset) during a delegated explorer's `sleep 4128` | the sleep's own group gone within 1 s; `→ cancelled`, `∘ delegate → cancelled`, `[cancelled]`; the next prompt answered `pong`, exit 0 at EOF |
| SIGINT at the idle prompt with SIGINT inherited as ignored | exit 0 (`sigaction` replaces `SIG_IGN`) |
| safe buffer with a 4000-token window | old turn dropped from the request, recovered with `read_history` |

**Class names.** The new modules are `Recall` (read_history, budget, manifest) and `TaskBoard`. Both were checked against the SDK's top-level headers, since hxcpp writes `include/Recall.h` and `include/TaskBoard.h` on a case-insensitive filesystem.

## 2026-11-30 — Spec conformance: timeouts, tool semantics, manifest, transcript

Applied the SPEC changes since `0f07b62`.

- **Timeouts.** curl gets `connect-timeout = 30` in its stdin config. The idle timeout (`TINYAGENT_IDLE_TIMEOUT`, default 120 s) is an `IdleWatch` thread that SIGTERMs curl when no SSE line has arrived for the window. I tried curl's `speed-limit = 1` / `speed-time = <n>` first; it averages speed over a ~5 s window and fired after 9.5 s with a 3 s setting. It stays as a backstop, and exit 28 "too slow" maps to the same line. Stall fixture (200 + SSE headers + one chunk, then silence), `TINYAGENT_IDLE_TIMEOUT=3`: `error: no data from openai for 3s`, exit 1 after 3.3 s, no assistant entry in the log.
- **`read_history`.** `offset` is now the entry index where the scan starts (it used to skip that many matches). `query` matches the rendered line, the header line is gone, `who` is the entry's `agent/role/name` joined by `/`, and the preview is 200 chars including the `…`. `expand_index` returns the raw JSONL line; `LogLines` now carries `lines`.
- **Tasks.** `task_list` prints `- [x] t1 text` lines (no title or status words) or `no active task list`. `task_get_active` returns the file verbatim or `null`. The archive path was already `sessions/<ulid>/archive/`.
- **Manifest.** One line in the SPEC's wording. The safe buffer always keeps the agent's newest user message and everything after it; before, it only kept the newest entry.
- **Transcript.** A refused delegate prints `    → error: <msg>` under its start line. The loop cap prints `error: stopped after 50 model round-trips`. Cancelled and errored delegate end lines and the 79 + `…` clip already matched.
- **Smoke.** `scripts/smoke.sh bin/Main full`: 24 passed, 1 failed. T3 fails because of the script, not this binary. T8 was inserted between N6 and T3 and reassigns `$d`, so T3's `head -1 "$d/out"` reads T8's `--prompt` transcript, which has no status line. N6's actual first line, `…/N6 · coder · gpt-6-luna · 0/1M`, matches T3's regex. Every track will hit this until T3 moves back above T8 or saves N6's dir.

## 2026-11-30 — Terminal UI contract: prompt line editor, cell-exact rendering

The old REPL read the prompt in the kernel's cooked mode. Backspace over `ø` left half a character, arrows arrived as `^[[D`, and one escape sequence in the line broke the reads after it. The SPEC now requires a line editor and a transcript that matches `tests/tui/*.screen` cell for cell.

**Shim.** `Posix.hx` gained `tcgetattr`/`tcsetattr` (save, raw, turn mode, restore), `ioctl(TIOCGWINSZ)` and a one-byte `read(2)` with an optional `poll(2)` timeout, all as inline C++. Saving the settings also registers `atexit` and a SIGTERM/SIGHUP handler. The handler restores termios, writes `ESC[?2004l` with `write(2)`, resets the disposition and re-raises, so the exit status still says "killed by signal". Checked in a pty: raw while editing; after SIGTERM and after SIGHUP, ICANON, ECHO, ISIG and ICRNL are back and bracketed paste is off.

**Editor.** `LineEditor.hx` splits into `KeyReader` (bytes → `EditKey` enum: UTF-8 decoding that blocks for continuation bytes, CSI/SS3 parsing that consumes unknown sequences whole, 50 ms lone-ESC timeout, bracketed paste up to `ESC[201~`) and `LineEditor.read`, one `switch` over `EditKey` with guards (`case EndOfInput if (buf.length == 0)`, `case HistoryPrev if (histIndex > 0)`). The buffer is an `Array<Int>` of codepoints. The horizontal-scroll loop and the display-width table are transcribed from the SPEC. The width is re-read on every redraw.

**Traps.**
- hxcpp's `Sys.stdin()` is stdio-buffered, so it cannot be mixed with `poll`. The editor reads fd 0 with `read(2)` directly.
- A blocking native call has to sit inside `hx::EnterGCFreeZone()`, or a GC started by another thread deadlocks against the main thread.
- Ctrl-C during a stream kills curl too, because it shares the terminal's process group. The stream then ended cleanly before the 50 ms watcher noticed the flag, so the turn printed nothing and the *idle* handler exited the REPL. `Interrupt.get()` now takes the pending flag itself.
- The cooked-mode kernel echoes `^C` at the cursor, which the golden for 13-cancel-stream does not show. The turn runs with the saved settings minus `ECHOCTL`; the SPEC adopted this in b1497bd.

**Rendering.** Status line SGR 90 after every turn that reached the provider, and only then. Agent prefixes 1;36/1;33/1;35. The tool call line is yellow from `⊙`, the result line bright black (red for `→ error:`), all delegate lines magenta, with the indentation outside the span. `/help` prints the three bare command names. Token counts are rounded with float math on tenths (`floor((n*10 + unit/2) / unit)`), so 1150 → `1.2k` instead of the `1.1k` that `Math.round(1.15 * 10)` gave. Provider errors now go through `AgentRunResult.error` and are printed once by `Output.endTurn`. A sub-agent's provider error ends the caller's turn as a `DelegateOutcome.Failed` and is printed only in `∘ delegate → error: <message>`. Resume replays the earlier turns in the transcript format instead of the old dimmed `~` lines.

**Delegate brief.** The brief is no longer logged as a second user message. `History.build` turns a `delegate_start` addressed to the agent into that agent's user turn, and skips an identical user message right after it in older logs.

**Delegate brief, again (SPEC fd782c5).** The brief is now also logged as the sub-agent's tagged user message right after `delegate_start`, and requests use that message; `delegate_start` is the user turn only in older Haxe sessions with no such message after it.

**Results.**

| Check | Result |
| --- | --- |
| `scripts/tui-test bin/Main` (before b1497bd) | 13 passed, 2 failed (10, 13: harness color map, see below) |
| `scripts/tui-test bin/Main` (after b1497bd) | 15 passed |
| SIGTERM / SIGHUP while editing | terminal restored, `ESC[?2004l` written |
| `scripts/smoke.sh bin/Main full` | 25 passed, 0 failed (real `openai` + `anthropic`) |

**Harness problem.** pyte 0.8.2 names SGR 33 `brown`, not `yellow` (`FG_ANSI[33] == "brown"`). The harness's style map only has `("yellow", False)` → `y`, so the SPEC's `33` for the tool call line and `[cancelled]` always renders as `?`, and 10-tool-render and 13-cancel-stream fail on color for any SPEC-conforming track. Fixed in `scripts/tui-test` in b1497bd, which also counts only coder-tagged user messages; logging the brief only in `delegate_start` is kept anyway, since it avoids storing it twice.

**LOC** (`wc -l src/*.hx`): 3082 → 3639. `LineEditor.hx` is new (~330), `Posix.hx` +80, `Main.hx` +90 (replay in transcript format, `loggedSummary`).
