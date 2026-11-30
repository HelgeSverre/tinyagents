# tinyagent-kotlin — journal

## Tokens

_tbd_

## Wall clock

_tbd_

## LOC

| Step | Kotlin LOC | Build config LOC |
| ---- | ---------- | ---------------- |
| 1    | 369        | 39               |
| 2    | 493        | 46               |
| 3    | 875        | 54               |
| 4    | 1674       | 54               |
| 5    | 2216       | 54               |
| 6    | 2883       | 54               |
| 6 (2026-11-30 spec tightening) | 1901 | 76 |
| 8 (2026-11-30, complete) | 2428 | 76 |

## Startup

| Step | Plain JVM (fat jar) | GraalVM native | Axiom (<300ms) |
| ---- | ------------------- | -------------- | -------------- |
| 1    | ~110ms              | not yet wired  | passes on JVM  |

Plain JVM startup passing the 300ms axiom at step 1 is a red herring — the
binary has almost no deps. Expect it to regress past 300ms once Ktor +
kotlinx.serialization + Mordant are added (step 2+). GraalVM
`nativeCompile` lands to bring it back under.

## Per-step notes

### Step 1: Hello TUI

**Approach.** Coroutines + `Channel<Event>` split the TUI into two cooperating
loops: a blocking byte-at-a-time `inputLoop()` on `Dispatchers.IO` producing
`Event`s, and a `when (e)`-driven render loop consuming them. A sealed
`Event` ADT (`Char`, `Backspace`, `Enter`, `EscapeKey`, `Resize`,
`ExitRequested`, `Interrupt`) gets exhaustiveness-checked at the `when`,
which is the whole reason to pick Kotlin for this shape.

Raw mode on the JVM has no standard termios API, so we shell out to `stty`
(tried `-F /dev/tty` then `-f /dev/tty` then no flag — covers GNU and
BSD stty). `stty sane` on exit, driven by both a Java shutdown hook _and_
a `try/finally` around `main`, so the terminal is restored on normal exit,
`exitProcess`, crash, and SIGTERM.

ANSI sequences for the footer redraw are hand-rolled (SAVE → HIDE → move →
clear + write per line → SHOW → RESTORE). Mordant is deferred to step 3 —
for a 4-line static footer it didn't earn its dep slot yet.

SIGWINCH is caught via `sun.misc.Signal` (best-effort, wrapped in a
try/catch — some sandboxes disallow it), sets a `@Volatile` flag the
render loop drains before the next event.

**Files** (all under `src/main/kotlin/`):

- `Event.kt` — sealed class ADT (11 LOC)
- `Terminal.kt` — stty wrapper + ANSI helpers + size query (103 LOC)
- `Tui.kt` — `Status` data class + footer renderer (92 LOC)
- `Main.kt` — shutdown hook, SIGWINCH, channel wiring, `when (event)` dispatch (163 LOC)
- `build.gradle.kts` — added `kotlinx-coroutines-core:1.8.1`, made the jar runnable (fat-jar-ish: bundles coroutines)
- Kotlin LOC total: 369.

**Wall-clock build time.** `gradle -q assemble` from a warm daemon: ~0.7s user / 3.7s total wall. From a cold daemon: ~8-10s. Incremental edit-and-rebuild with a warm daemon is sub-second.

**Cold-start time (plain JVM, fat jar).** `printf '\x04' | java -jar build/libs/tinyagent-kotlin.jar`:

- Run 1: 0.12s
- Run 2: 0.11s
- Run 3: 0.11s
- Run 4: 0.13s
- Run 5: 0.11s

Median ~0.11s. Surprisingly under the 300ms axiom even on plain JVM — the step 1 binary is tiny (coroutines-core + no other deps) and we don't load Ktor / serialization / Mordant yet. Expect this to balloon past 300ms once steps 2-5 add those deps; GraalVM `nativeCompile` lands post-step-1 to claw it back.

**Jar-run overhead.** `gradle run` takes multiple seconds because of daemon handoff + task graph traversal; `java -jar` is the right call for benchmarking and for CI smoke tests.

**Traps hit.**

- **`stty` flag portability.** GNU stty wants `-F /dev/tty`, BSD stty wants `-f /dev/tty`. Coded a try-three-variants cascade.
- **`sun.misc.Signal` is not on Java's happy path.** Wrapped in a try/catch — SIGWINCH handling is best-effort. Resize will still repaint on the next key event via a `stty size` re-query.
- **Fat-jar duplicates.** Bundling `kotlinx-coroutines-core` into the jar makes `java -jar` work without a classpath, but Gradle's default jar task fails on duplicate `module-info.class` — set `duplicatesStrategy = EXCLUDE`.
- **Test mode for agents.** Neither `gradle run` nor `java -jar` over a closed stdin behaves like a real tty, so I added a `--smoke` flag that writes one render pass to stdout and exits 0 for CI and non-interactive agents.
- **JDK 25 + Kotlin 2.1.0 parse bug** — already solved in the scaffold (pinned to 2.1.21), no additional work here.

**Smoke test output.**

```
$ java -jar build/libs/tinyagent-kotlin.jar --smoke
[coder] tinyagent-kotlin · claude-opus-4-7 · step 1 scaffold
smoke: footer render OK — agent=coder model=claude-opus-4-7
smoke: input-buffer empty, hints shown, clean exit
```

**Piped-stdin smoke (`printf 'hi\nworld\x04' | java -jar ...`).** Welcome line plus the submitted `> hi` line made it into scrollback, `world` was still in the buffer when Ctrl-D exited cleanly. Ctrl-C path exits 130 as specified.

### Step 2: Provider client (non-streaming)

**Approach.** One-shot `suspend fun debugPrompt(prompt: String, model: String = "claude-opus-4-5"): String` on a new `AnthropicClient` class, called from `Main.kt` inside a `runBlocking` from the `--debug-prompt` branch. No `Channel`, no sealed `Delta` ADT — those land at step 3 where SSE deltas actually want pattern matching. Over-engineering step 2 just to rehearse step 3's shape would buy nothing (the one-shot path is 80 lines and reads top-to-bottom).

Response body is returned raw (`bodyAsText()`) — the spec says "dump raw JSON to stderr" so decoding would be wasted work. Only the **request** body uses `@Serializable` data classes (`AnthropicRequest`, `AnthropicMessage`) with kotlinx.serialization. On non-2xx we throw a `ProviderHttpError(status, body)` and Main prints the body to stderr, exit 1.

Exit codes: 0 on 2xx, 1 on non-2xx or transport error, 2 on missing `ANTHROPIC_API_KEY`.

**Deps added.**

- `io.ktor:ktor-client-core:3.3.0`
- `io.ktor:ktor-client-cio:3.3.0`
- `org.jetbrains.kotlinx:kotlinx-serialization-json:1.7.3`
- `kotlin("plugin.serialization") version "2.1.21"` (Gradle plugin)

**Ktor engine choice: CIO vs OkHttp.** Picked CIO (pure-Kotlin, coroutine-native) over OkHttp. Rationale: (1) no extra native deps — helps the eventual GraalVM `nativeCompile` story since OkHttp pulls a lot of reflective Java interop, (2) CIO is multiplatform, which keeps the door open for Kotlin/Native later, (3) one engine across step 2 (POST) and step 3 (SSE) — Ktor's SSE plugin runs on CIO fine. OkHttp's main draw (connection pool, H2 maturity) is not worth paying for a one-shot debug call.

**LOC delta.** Step-1 Kotlin was 369 LOC; step 2 adds 80 LOC for `Provider.kt` + ~44 LOC to `Main.kt` (debug-prompt flag + `runDebugPrompt`). Total Kotlin 493. Build config 39 → 46 LOC.

**Build.** Cold build with new deps: **~13.5s** (Gradle resolves + downloads Ktor + kotlinx.serialization). Warm rebuild: **~1.0s**. Fat jar size grew from ~1.7 MB (step 1 scaffold) to **~6.7 MB** — Ktor + CIO + serialization.

**Verification call.**

```
$ java -jar build/libs/tinyagent-kotlin.jar --debug-prompt "reply with the single word OK"
```

→ exit 0, raw JSON on stderr:

```json
{
  "model": "claude-opus-4-5-20251101",
  "id": "msg_01CA9d899Bq8VLvmWsUocZG9",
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

- **Wall clock** (user time + JVM startup + TLS + API round-trip): **~2.28s total** (0.84s user). Pure API round-trip (from Ktor request to response body complete) is a big chunk of that; can be instrumented further in step 3.
- **Usage.** 13 input tokens, 4 output tokens. Model served as `claude-opus-4-5-20251101`.
- `ANTHROPIC_API_KEY=""` → `error: ANTHROPIC_API_KEY not set` to stderr, exit 2.
- Step-1 `--smoke` path still prints the welcome + footer smoke lines unchanged.

**Traps hit.**

- **SLF4J noise on stderr.** Ktor 3.3 pulls in SLF4J API. Without a provider on the classpath, it prints three `SLF4J(W)` lines to stderr before our JSON. Harmless — the JSON is a clearly separable single line — but mildly ugly. Deferred fix: add `slf4j-nop` at step 3 (one extra dep, trivial).
- **`kotlin("plugin.serialization")` version must match the Kotlin version.** Pinned to `2.1.21` to match the `kotlin("jvm")` plugin. Mismatch would produce confusing codegen errors.
- **`Json.encodeToString` with a reified type parameter** blew up on the serializer lookup when called through `runBlocking` — the explicit `AnthropicRequest.serializer()` form sidesteps it and survives GraalVM native-image without extra reflect-config.
- **Fat-jar `DuplicatesStrategy`** (already set at step 1) handled the Ktor + coroutines `META-INF/*` overlap. No regression.
- **No TLS surprise.** CIO's CIO engine picked up the JVM's default trust store cleanly on macOS; no extra config needed.

**Sanity check.** Ran `--smoke` after the new deps landed — unchanged output, exit 0. The provider branch short-circuits before `Terminal.enterRawMode()`, so no TUI state is touched on the debug-prompt path.

### Step 3: SSE streaming, Esc-cancel

**Approach.** Streaming reuses the step-2 CIO `HttpClient` instead of adding
Ktor's SSE plugin — we get coroutine-cancellable streams, line-based SSE
parsing, and one engine across steps 2/3 without an extra dep. The shape is
`client.prepareRequest { ... }.execute { response -> ... }`: Ktor hands us
the response inside a `suspend` block, we take `response.bodyAsChannel()`
(a `ByteReadChannel`), loop on `channel.readUTF8Line()`, and assemble SSE
events on blank-line boundaries. Cancellation of the enclosing coroutine
tears the socket and exits the block cleanly — exactly what Esc needs.

The provider surface is a cold `Flow<Delta>` (`fun streamPrompt(prompt,
model): Flow<Delta>`), collected either by the headless `--stream-prompt`
path or by a `launch { ... }` child coroutine in the TUI path whose `Job`
Esc cancels. A sealed `Delta` hierarchy lives in `Delta.kt`:
`TextDelta(text)`, `ToolUseStart(callId, name)`, `ToolUseDelta(callId,
partialJson)`, `Thinking(text)`, `Stop(reason, inputTokens, outputTokens)`,
`Ignore`. Step 3 only exercises `TextDelta` + `Stop` on the happy path;
the rest is scaffolding for steps 5-6.

SSE parse is deliberately stupid: a hand-rolled line loop keying on
`event:` / `data:` / blank-line, then a `json.parseToJsonElement(data)`
dispatched on the outer `type` field. `content_block_delta` requires a
second-level dispatch on `delta.type` (`text_delta` / `input_json_delta` /
`thinking_delta`). Cross-line state (tool-use index → id/name map + running
`input_tokens` / `output_tokens`) lives as local captures inside the
`flow { ... }` block — kotlinx.coroutines guarantees the same collector
drives it, so no thread safety needed.

Cancellation plumbing: a new `Event.Cancel` is added to the sealed ADT for
completeness (an agent-loop may want to raise it later), but the actual
wire is simpler — the render loop holds a `var streamJob: Job?`, `Enter`
sets it via `launch { streamInTui(...) }`, `EscapeKey` does
`streamJob?.cancel()`. `streamInTui`'s `finally` block flips status back
to `idle` and bumps `tokensUsed` by the final `output_tokens` from
`message_delta.usage` — so Esc and natural completion share the same
cleanup path.

TUI rendering: `Tui.appendChunk(text)` writes naked bytes at the current
cursor position without redrawing the footer — otherwise 50+ redraws/sec
would flicker. The footer is only redrawn on stream boundaries (start /
cancel / stop), which is enough to flip the `streaming` → `idle`
activity marker.

**Files.**

- `src/main/kotlin/Delta.kt` (new, 29 LOC) — sealed `Delta` hierarchy.
- `src/main/kotlin/Event.kt` — added `Event.Cancel` (18 LOC total).
- `src/main/kotlin/Provider.kt` — added `streamPrompt` + SSE parser (269 LOC total).
- `src/main/kotlin/Tui.kt` — added `appendChunk` (110 LOC total).
- `src/main/kotlin/Main.kt` — added `--stream-prompt`, TUI streaming path, Esc-cancel wiring (346 LOC total).
- `build.gradle.kts` — added `org.slf4j:slf4j-nop:2.0.16` to silence Ktor's SLF4J warnings on stderr (54 LOC total).
- Terminal.kt — unchanged.

**Deps added.** `org.slf4j:slf4j-nop:2.0.16` (1 dep). No Ktor SSE plugin,
no extra content-negotiation — the step-2 deps cover it.

**LOC delta.** Kotlin 493 → 875 (+382). Build config 46 → 54 (+8).
Fat jar 6.7 MB → 7.0 MB.

**Headless verification.**

```
$ /usr/bin/time -p java -jar build/libs/tinyagent-kotlin.jar \
    --stream-prompt "Count from 1 to 10, one number per line, no commentary"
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
[usage] input=23 output=23
real 1.52
user 0.70
sys  0.04
```

stdout: the `[user]` line + the 10 numbers (one per line). stderr: a
single `[usage] input=23 output=23` line — no SLF4J noise. exit 0.

**Wall clock + TTFT.** Measured via a Python harness that reads one byte
at a time off stdout and timestamps the first post-`[user]` byte:

- Wall clock (cold JVM → final newline): **~1.9s**
- Time-to-first-token (post `[user]` line to first streamed character):
  **~1.6s**

The 1.6s TTFT is dominated by JVM startup (~110ms at step 1 but ~400ms
with Ktor/serialization/SLF4J-nop loaded) + TLS handshake + Anthropic's
first-token latency. The spec's `<1s` TTFT axiom will need GraalVM
`nativeCompile` to land (deferred post-step-3).

**TUI verification.** `(printf 'count to 20\n'; sleep 2; printf '\x1b';
sleep 1; printf '\x04')` piped into the TUI: footer flips `idle → streaming`
on Enter, mid-stream numbers render inline above the footer, `\x1b` (Esc)
interrupts, an `[cancelled]` marker is written, footer flips back to
`idle`. No crash, no stuck tty. `(printf 'say OK\n'; sleep 6; printf '\x04')`
exercises the natural-completion path: status flips back to `idle` with
`4/1M` tokens visible in the status line.

**Regressions.** `--smoke`, `--no-tui`, and `--debug-prompt "..."` all
produce byte-identical output to step 2. `--debug-prompt` stderr is now
clean (no more three SLF4J warning lines — that was the step-2 trap
deferred to step 3).

**Traps hit.**

- **Ktor SSE plugin vs. raw byte channel.** Ktor 3.3 has a first-party
  `install(SSE)` + `client.sse { ... }` surface, but (a) the API shape
  for _client-initiated_ SSE with a JSON body is awkward (you build the
  request inside the `sse` lambda, separate from the normal
  `post/prepareRequest` paths), (b) you still end up parsing Anthropic's
  JSON payloads by hand anyway, and (c) it ships a transitive HTTP/2
  flow-control dep we don't want. `prepareRequest { ... }.execute { }`
  - `readUTF8Line()` was ~30 lines of parser — simpler than wiring the
    plugin for a one-shot provider integration.
- **`url("...")` overload ambiguity.** Without the explicit
  `io.ktor.client.request.url` import, the compiler resolves the string
  overload to the block form (`url { ... }`) and yells about
  `Function2<URLBuilder, URLBuilder, Unit>`. One extra import, fixed.
- **`throw` without expression.** Kotlin doesn't have F#'s bare
  `reraise()` — `catch (_: CancellationException) { ... throw }` is a
  parse error. Named the binding `ce` and wrote `throw ce`.
- **SLF4J binding placement.** `slf4j-nop` needs to be on the runtime
  classpath _and_ bundled into the fat jar. The existing
  `DuplicatesStrategy.EXCLUDE` on the jar task handled the overlap
  silently.
- **Status update cadence.** Initially called `redrawFooter()` on every
  `TextDelta` — the cursor-restore dance corrupted mid-stream text. Moved
  to redraw only on start/stop/cancel.
- **`Flow<Delta>` + `collect { }` vs. a raw channel.** The spec's
  F# reference uses `IAsyncEnumerable<Delta>`; in Kotlin a cold `Flow`
  is the idiomatic equivalent and lets the consumer `catch` mid-collect
  to distinguish cancellation from provider errors.

### Step 4: JSONL session log + `--resume`

**Approach.** A `SessionLog` class owns the `FileOutputStream` (opened in append mode) + in-memory `SessionMeta`. `Entry` is a kotlinx-serialization sealed class with polymorphic discriminator on `type`; subtypes `SessionStart`, `Message`, `ToolUse`, `ToolResult`, `DelegateStart`, `DelegateEnd`. Step 4 only emits the first two — the rest are pre-placed to avoid a schema refactor at steps 5/7. `Ulid.kt` is a ~50-line Crockford base32 ULID generator (timestamp-prefixed, no deps).

**LOC delta.** 875 → 1146 (+271 Kotlin) across two new files (`Session.kt` 517, `Ulid.kt` 50) plus `Main.kt` wiring.

**Meta cadence.** Written on clean exit + every 20 entries. JSONL itself is flushed after every append so conversation content survives a hard kill; only the aggregated meta (tokens, entry_count) can lag by ≤19 entries.

**Resume shape.** `--resume last` scans `~/.tinyagent/sessions/*.jsonl` by mtime; `--resume <id>` resolves a specific file. The reader deserializes each line with `Json.decodeFromString<Entry>(line)`, pushes user + assistant messages onto a replay list, then opens the live TUI. Replay happens after `Terminal.enterRawMode()` — a `--smoke`-compatible resume path for non-TTY smoke testing is deferred.

**Verification.**

```sh
$ java -jar build/libs/tinyagent-kotlin.jar --stream-prompt "say OK"
[user] say OK
OK
[usage] input=9 output=4

$ jq -c 'select(.type=="message")' ~/.tinyagent/sessions/01KPHV5B8VHJ9270WW1W55CWJW.jsonl
{"type":"message","id":"01KPHV5BADG97VS9SRMB62EFWP","ts":"2026-04-19T03:04:49.229810Z","role":"user",...}
{"type":"message","id":"01KPHV5C6PA7SDSQV594T23EAA","ts":"2026-04-19T03:04:50.134905Z","role":"assistant",...,"usage":{"in":9,"out":4,"cache_read":0},"stop_reason":"end_turn"}

$ cat ~/.tinyagent/sessions/01KPHV5B8VHJ9270WW1W55CWJW.meta.json
# entry_count: 3, tokens.in: 9, tokens.out: 4
```

`expect`-driven PTY resume test: both `> say OK` and `[coder] OK` appear in the replay before the TUI opens for new input.

**Traps.** None novel. The JVM ISO8601 timestamp format (`Instant.toString()`) uses microsecond precision, not millisecond — fine, still ISO-compliant.

**Deferred.** Tool entries (step 5+), delegate entries (step 7), resume path that renders into `--smoke` for CI.

### Step 5: Tools — `read` / `write` / `bash` / `grep`

**Approach.** Sealed `Tool` ADT + `when`-dispatched `suspend fun runTool(name, args): ToolResult`, plus a `--tool-test <name> <json-args>` flag that parses JSON args, invokes the tool, pretty-prints the `ToolResult` to stdout. No session log touched, no TUI — step 5 is just the function surface; step 6 wires `tool_use` → `runTool` → `tool_result` into the agent loop.

Schema builders live on each tool object (`Tool.Read.schema()` etc.) and fold into `Tool.catalogJson()` for the Messages API `tools` field later. Keeping the schemas next to the implementations means adding a fifth tool won't spread across files.

**Files.**

- `src/main/kotlin/Tool.kt` (new, 193 LOC) — sealed ADT, `ToolResult`, per-tool JSON schemas, `Tool.catalogJson()`.
- `src/main/kotlin/ToolRunner.kt` (new, 302 LOC) — `runTool` dispatcher + the four implementations.
- `src/main/kotlin/Main.kt` — added `--tool-test` flag + `runToolTest` (578 → 625 LOC).
- `README.md` + `JOURNAL.md` updates.

**LOC delta.** Kotlin 1674 → 2216 (+542). Build config unchanged (54). Fat jar unchanged at ~7.0 MB — no new deps.

**Tool-test output.**

```
$ java -jar build/libs/tinyagent-kotlin.jar --tool-test bash '{"command":"ls"}' | head -20
{
    "content": "build\nbuild.gradle.kts\nJOURNAL.md\nJustfile\nprompts\nREADME.md\nsettings.gradle.kts\nSPEC.md\nsrc\n",
    "is_error": false,
    "truncated": false,
    "original_bytes": 93
}

$ java -jar build/libs/tinyagent-kotlin.jar --tool-test read '{"path":"README.md","limit":5}'
{
    "content": "# tinyagent-kotlin\n\nKotlin 2.1 / JVM implementation of tinyagent — a minimal AI coding agent.\n\nSee `../SPECIFICATION.md` for the shared architecture.",
    "is_error": false,
    "truncated": true,
    "original_bytes": 4413
}

$ java -jar build/libs/tinyagent-kotlin.jar --tool-test write '{"path":"/tmp/tinyagent-kotlin-step5.txt","content":"hi"}'
{
    "content": "{\"bytes_written\":2}",
    "is_error": false,
    "truncated": false,
    "original_bytes": 2
}

$ java -jar build/libs/tinyagent-kotlin.jar --tool-test grep '{"pattern":"tinyagent","path":"."}' | head -20
{
    "content": "./Justfile:3:bin_name := \"tinyagent-kotlin\"\n...",
    ...
}
```

**Binary-file rejection.** `--tool-test read '{"path":"build/libs/tinyagent-kotlin.jar"}'` yields `{"content":"binary file: build/libs/tinyagent-kotlin.jar (7112930 bytes)","is_error":true,...}`. The `MalformedInputException` path triggers under `Files.readString` when UTF-8 decoding fails.

**Timeout test.**

```
$ /usr/bin/time -p java -jar build/libs/tinyagent-kotlin.jar --tool-test bash '{"command":"sleep 5","timeout_s":1}'
{
    "content": "\n[bash: timed out after 1s — killed]",
    "is_error": true,
    ...
}
real 1.14
```

Dead at **~1.14 s** (spec bound: "within ~2s") — `waitFor(timeout, SECONDS)` returns false, we walk `process.descendants()` with `destroy()`, wait 500 ms, then `destroyForcibly()` on the tree. JVM startup is the lion's share of the 1.14 s; the kill itself is sub-50 ms.

**`rg` vs `grep` fallback.** `rg` is the happy path (on this box: `/opt/homebrew/bin/rg` v15.1.0). `ProcessBuilder` throws `java.io.IOException` when the binary isn't on `PATH` — the `runSearchProcess` helper catches that, returns `null`, and the top-level `runGrep` falls through to `grep -rn ...`. `.gitignore` is respected automatically via `rg`'s defaults; no `--no-ignore` flag is plumbed (agent can pass arbitrary patterns but not flip that switch yet). Exit codes 0 (matches) and 1 (no matches) both count as success; exit ≥2 flips `is_error`.

**Output cap.** 100 KB / 2000 lines for both `bash` and the `grep` subprocess path. Tracked with a char-level byte counter + newline counter; once the cap is hit we stop appending to the output `StringBuilder` but keep draining the pipe (otherwise the subprocess would block on a full stdout buffer and we'd never get `waitFor` to return). `truncated=true` flag + a `[truncated at 100KB/2000 lines]` suffix tell the agent what happened.

**`--stream-prompt "say OK"` regression check.** Runs clean:

```
[user] say OK
OK
[usage] input=9 output=4
```

exit 0. `--smoke` also unchanged (welcome line now shows "step 5" — only intentional change).

**Traps hit.**

- **`JsonArrayBuilder.add(String)` extension.** `buildJsonArray { add("path") }` needs the `kotlinx.serialization.json.add` extension imported — without it, the only `add` in scope is the `JsonElement`-typed `MutableList.add` and Kotlin yells "actual type is String, but JsonElement was expected". One-line import fix.
- **Process tree kill.** `Process.destroy()` alone leaves grandchildren alive (`bash -c "sleep 5"` spawns `sleep` as a child of `bash`); walked `process.descendants()` to `destroy()` + fall through to `destroyForcibly()` after a 500 ms grace. Wrapped in try/catch because `ProcessHandle` can be unavailable on stripped-down JDKs.
- **Closing stdin.** Commands that try to read (e.g. `cat` with no args) would park forever without closing `process.outputStream` — done unconditionally at spawn.
- **Background pump thread.** The output reader is a `Thread` rather than a coroutine on `Dispatchers.IO` because we want `join(2000)` semantics when the process is killed and don't want to hold a coroutine slot during the drain. Daemonized so it can't keep the JVM alive on its own.
- **UTF-8 byte counting.** `originalBytes` for `bash` is an approximation over a `CharArray` read (ASCII chars count as 1 byte, non-ASCII round-trips through `toString().toByteArray`). Accurate enough for the UI status "produced X KB before truncation" signal; not a forensic audit.
- **`MalformedInputException` vs generic `CharacterCodingException`.** Caught both — the JDK's default UTF-8 decoder throws the former for invalid byte sequences, but `java.nio.charset.CharacterCodingException` is the declared type on `Files.readString`. Belt + suspenders.

**Deferred.** Wiring `runTool` into the `streamInTui` loop (step 6). Any `tool_use` / `tool_result` entry shape in `Session.kt` is already modeled from step 4; step 6 just adds the emitters and the tool-execution branch in the streaming collector.

### Step 6: Agent loop (tool_use → execute → continue)

Finished as part of the 2026-11-30 provider change below. `AgentLoop.kt` already had the turn loop; it gained `tool_use` JSONL entries, history seeded from the log, and a `Provider` parameter instead of the Anthropic client. Spec-named `--prompt` entrypoint added (`--agent-prompt` kept as alias).

### Step 7: Second wire format + `delegate`

_tbd_

### Step 8: read_history + safe buffer + planner

_tbd_

## 2026-11-30 — Spec change: two wire formats, `openai` default

The spec moved from "Anthropic + Groq" to two wire formats (`openai` Chat Completions, `anthropic` Messages) with per-agent `TINYAGENT_*` resolution and `gpt-6-luna` as the default everywhere.

**Shape.** `Provider` became a sealed class with `OpenAi` and `Anthropic` nested inside. The base class owns the Ktor client, the POST, and the SSE line reader; each subclass supplies `buildBody`, a `FlowCollector<Delta>.parse(channel)` extension, and `extractReply`. Kotlin's member extension functions (`HeadersBuilder.auth()`, `FlowCollector<Delta>.parse`) let each subclass `emit` straight into the outer `flow { }` without passing callbacks around. `Config.kt` holds two enums (`AgentKind`, `ProviderKind`) and an exhaustive `when` for the defaults table, so a third provider fails to compile until its defaults exist.

**Neutral history.** The loop keeps Anthropic-shaped `{role, content:[blocks]}` objects. `OpenAi.toWire` splits a user message into one `role:"tool"` message per `tool_result` followed by the text, and folds an assistant's `tool_use` blocks into `tool_calls` with `arguments` as a JSON string. `Anthropic.toWire` only drops empty text blocks and thinking blocks. `historyFor(entries, agent)` rebuilds the list from the JSONL: `tool_result` entries after an assistant turn fold back into one user message, and a `tool_use` with no logged result gets a synthetic error result so a cancelled turn can't poison the next request.

**OpenAI stream quirks.** Tool calls are keyed by `index`; only the first chunk carries `id` + `name`. `usage` arrives in a separate final chunk with empty `choices` after `finish_reason`, so `ToolUseStop`s and `Stop` are emitted at `[DONE]`, not when `finish_reason` appears. `finish_reason` maps to `end_turn` / `tool_use` / `max_tokens` so the loop stays provider-blind.

**Smoke (real APIs, headless, scratch dir):**

```
A  --debug-prompt "hello"                        exit 0  "model": "gpt-6-luna", content "Hello! How can I help?"
G  OPENAI_BASE_URL=…/v1/ --debug-prompt hello    exit 0  same shape
H  env -u OPENAI_API_KEY --debug-prompt hi       exit 2  error: OPENAI_API_KEY not set (coder resolves to provider 'openai')
   TINYAGENT_PROVIDER=foo                        exit 2  error: unknown provider 'foo' in TINYAGENT_PROVIDER
S  --stream-prompt "count to five" (openai)      1, 2, 3, 4, 5 / [usage] input=9 output=16
S  … anthropic / claude-haiku-5-5                1, 2, 3, 4, 5 / [usage] input=11 output=15
B  --prompt "Create hello.txt …" (openai)        exit 0, write → read, turns=3 tool_calls=2, file = "hi"
B  … anthropic / claude-haiku-5-5                exit 0, write → read, turns=3 tool_calls=2, file = "hi"
R  --resume <openai session> on anthropic        exit 0, "I created `hello.txt` using the write tool, then checked it with the read tool."
R  --resume <anthropic session> on openai        exit 0, "I created `hello.txt` and used the write and read tools."
```

Cross-provider resume works in both directions: Anthropic accepts `call_…` ids in `tool_use.id`, and OpenAI accepts `toolu_…` as `tool_call_id`.

**LOC.** Kotlin sources 2708 → 2883 (+175). `Provider.kt` 332 → 446 with two wire formats; `Main.kt` 758 → 677 after deleting the dead step-3 `streamInTui` and the hand-parsed Anthropic reply.

## 2026-11-30 — Spec tightening: plain REPL, embedded prompts, log repair

The spec (commit 3c5472d) dropped the inline footer TUI for a plain line REPL and pinned down the log format, request repair, key checks and platform traps. This track was still on the step-1 raw-mode footer and sent no system prompt at all.

**Prompts.** A Gradle task (`generatePrompts`) turns each `prompts/*.md` into a `const val` on a generated `EmbeddedPrompts` object under `build/generated/prompts`, registered as a Kotlin source dir. That beats JVM resources here: there is no runtime lookup, and nothing for native-image to configure later. `renderSystemPrompt` folds the template variables over the text; `{{tools}}` is one bullet per tool from the sealed `Tool` catalog, `{{task}}` is "none" until step 8.

**REPL.** `Tui.kt`, `Terminal.kt` (the `stty` wrapper) and `Event.kt` are gone. `Repl.kt` prints a status line, reads a line, and runs the turn as an `async` inside `runBlocking`. A `sun.misc.Signal` handler for INT cancels that Job when one is in flight and exits otherwise. Cancellation then does the rest: the cold `Flow` closes its socket, and `bash` waits with `withTimeoutOrNull { process.onExit().await() }`, so its `finally` kills the process tree when the Job dies. The same `Renderer` (a `TurnObserver`) writes both the REPL and `--prompt` output. Mordant was never actually in the build; the README just claimed it.

**Log and request building.** `runTurn` no longer keeps a running message list. Every round trip rebuilds the request from the JSONL with `buildHistory`, which applies repair rules 1–4 (delegate spans dropped, synthetic results for unanswered calls, orphan results dropped, first `call_id` wins), and `Anthropic.toWire` does rule 5 (merge same-role messages, tool results first). Because the log is the only state, a cancelled turn, a crash and a cross-provider resume all go through the same code. `tool_result` gained `agent`; `.meta.json` is gone; `session_start` carries `git_branch`; timestamps are fixed-width milliseconds; `~/.tinyagent/sessions` is 0700. No assistant message is written on a provider error or when a turn produced nothing.

**JVM-specific traps.**

- `user.home` on macOS comes from the password database, not `$HOME`. The old code ignored a scratch `HOME`, so earlier smoke runs wrote to the real `~/.tinyagent`.
- The JVM cannot chdir, so resuming in a session's `cwd` means every tool takes a `cwd: Path` and resolves against it.
- Children of a killed `bash` re-parent to launchd and drop out of `descendants()`, so the tree is snapshotted before the first `destroy()`.
- JDK 18+ encodes `System.out` per locale; a pipe without `LANG` gets US-ASCII. Output goes through an explicit UTF-8 `PrintStream`.
- `sh -c 'cmd &'` starts the JVM with SIGINT ignored, and HotSpot then refuses `Signal.handle`. The first automated cancel test "passed" with the handler silently missing; the test now resets the disposition with a perl `exec` wrapper, and the REPL warns.

**Smoke (real APIs, headless, scratch `HOME`):**

```
A   --debug-prompt hello                               exit 0  gpt-6-luna "Hello! How can I help?", prompt_tokens 794 (system prompt + tools)
P   TINYAGENT_DEBUG_REQUEST=1 --debug-prompt "what agent are you?"
                                                       request has messages[0].role=system "# Identity\n\nYou are the coder…", reply "coder"
P'  same on anthropic / claude-haiku-5-5               max_tokens 1024, system "# Identity…", reply "Coder"
G   OPENAI_BASE_URL=https://api.openai.com/v1/         exit 0
H   OPENAI_API_KEY= --prompt hi                        exit 2  error: OPENAI_API_KEY not set (explorer, planner, coder resolves to provider 'openai')
N2  … and TINYAGENT_EXPLORER_PROVIDER=anthropic ANTHROPIC_API_KEY=   exit 2, session count 0 → 0
B   --prompt "create hello.txt … read it back" openai  exit 0  write → read, round_trips=3 tool_calls=2, file "hi"
B   … anthropic / claude-haiku-5-5                     exit 0  same
R   --resume <openai session> --prompt on anthropic    exit 0  "I used the `write` tool … and the `read` tool"
R   --resume <anthropic session> --prompt on openai    exit 0  same
N3  --resume last --prompt "cat hello.txt" from another dir
                                                       exit 0  bash ran in session_start's cwd → "hi"; 0 .meta.json files
N4  jq: message/tool_use/tool_result without agent     0
N1  --prompt … > file, | cat                           0 ESC bytes; under script(1): 2 SGR sequences, with NO_COLOR=1: 0
N5  --tool-test bash sleep 30, timeout_s 2             "start\nkilled after 2s timeout", 2.5 s wall, pgrep empty
N5  LLM-driven, same                                   tool_result "killed after 2s timeout", model saw "Error: killed…", pgrep empty
N6  printf 'say hi\n' | tinyagent-kotlin               status line, "[coder] Hi!", second status line, exit 0, 0 ESC bytes
N7  REPL on a fifo, bash "/bin/sleep 30", SIGINT       sleep gone within 1 s, "[cancelled]", tool_result "[cancelled by user]", next prompt "pong"
N7  SIGINT mid-stream (counting to 400)                "[cancelled]", partial text logged with stop_reason "cancelled"
N7  SIGINT at the idle prompt                          exit 0
Rep hand-written log: unanswered call, duplicate result, orphan result, delegate span, duplicate call_id
                                                       anthropic + openai both exit 0; request shows synthetic result, orphan/dup/delegate dropped
```

**Startup.** `printf '' | tinyagent-kotlin` (JVM, status line + EOF): ~110 ms.

**LOC.** Kotlin sources 2883 → 1901 (−982): `Main.kt` 677 → 133, `Session.kt` 517 → 296, the TUI files (−231) deleted. `build.gradle.kts` 54 → 76 for the prompt generator.

## 2026-11-30 — Steps 7 and 8: delegate, safe buffer, read_history, planner + tasks

**Delegation is a recursive suspend call.** `AgentRuntime.runAgent(kind, text)` is the whole agent loop; the `delegate` tool gets a callback in its `ToolContext` that logs `delegate_start`, calls `runAgent(target, brief)`, and logs `delegate_end` in a `finally` under `NonCancellable`. The spec's "push the agent, run, pop" is just the coroutine stack. Cancellation needed nothing new: SIGINT cancels the turn Job, the explorer's `bash` kills its tree in its own `finally`, the explorer logs `[cancelled by user]`, the span closes, and the coder logs `[cancelled by user]` for its `delegate` call, in that order. Providers are opened lazily per kind (`Providers`, an `EnumMap`), so an explorer on Anthropic under an OpenAI coder shares nothing but the log.

**The request is a pure function of the log.** `buildRequest(indexedLog, agent, budget)` filters to the agent's entries with a stack of open delegate spans (rule 1: inside a span only the span's target counts, so nested coder → planner → explorer works), walks back from the newest entry summing `ceil(bytes/4)` of the raw JSONL line, applies rule 0, then the old repair pass. `IndexedEntry` keeps the raw line, so token estimates and `read_history`'s `query` and `expand_index` use the bytes on disk, not a re-encoding. The system prompt is re-rendered every round trip, so a `task_create` mid-turn shows up in `{{task}}` on the next request.

**Tasks.** `TaskFile` / `TaskItem` / `TaskStatus` are `@Serializable` data classes. This is the one place kotlinx.serialization's derived codecs pay off: the shape is fixed and has no tagged unions. The active list is the only `tasks-*.json` in `sessions/<ulid>/`, so no pointer file is needed. Saves go to a temp file and an atomic move.

**Transcript audit.** Result lines were `  → <last line>` (two spaces, raw output) and failures `  ✗ …`. They are now the spec's four-space `→ <summary>`, built from a `summary` field each tool fills in (`exit=0 · 7 lines`, `2 bytes`, `3 matches`, `4 entries`, `ok`), with `error: <first line>` as the fallback. Also new: `/help` and `/quit`, `unknown command: …  (try /help)`, `--resume` with a different `--agent` → exit 2, a resumed session takes its own agent, status line first on replay, `git_branch: null`, session files 0600, and a SIGINT handler in `--prompt` mode (exit 1, tree killed). Before this change, Ctrl-C in `--prompt` hit the JVM default and left the `bash` child running.

**Prompt nudge.** The first manifest said "call read_history to read any entry" even when nothing had been dropped, and gpt-6-luna started every planner turn with a pointless `read_history(0+20)`. The no-drop manifest now only states the range.

**Smoke (`scripts/smoke.sh … full`, real OpenAI + Anthropic):** 23 passed, 0 failed on the first run.

**Manual checks:**

```
planner  --agent planner --prompt "Plan adding a --version flag … 3 tasks using task_create"
         exit 0; sessions/<ulid>/tasks-<uuid>.json with t1..t3 pending, files 0600 / dirs 0700
         --resume last (no --agent → planner) "mark t1 in_progress, replace with a 2-item list"
         old list moved to sessions/<ulid>/archive/, new list active; --resume last --agent coder → exit 2
buffer   TINYAGENT_CONTEXT_WINDOW=3000 --resume last "first task list title? not in your context"
         manifest "entries 0..19 are not in this conversation"; model called read_history(0+20) → correct title
SIGINT   fifo REPL via perl wrapper; coder → explorer → bash -c 'sleep N & sleep N'; kill -INT
         both sleeps gone, "→ cancelled" ×2, "[cancelled]", REPL alive, /exit → 0;
         log: explorer tool_result [cancelled by user] → delegate_end → coder tool_result [cancelled by user]
SIGINT   --prompt "run sleep N"; kill -INT → exit 1, sleep gone
mixed    TINYAGENT_PROVIDER=anthropic (haiku) coder → explorer delegate, exit 0
```

**LOC.** Kotlin sources 1901 → 2428 (+527): new `History.kt` (182) and `Tasks.kt` (118); `Tool.kt` stayed at ~180 lines despite six more tools because the schemas now come from a small `Props` builder instead of hand-nested `putJsonObject` calls.

## 2026-11-30 — Conformance pass: timeouts, tool semantics, manifest, transcript

**Timeouts.** The shared `HttpClient(CIO)` installs `HttpTimeout` with `connectTimeoutMillis = 30_000`, `socketTimeoutMillis = TINYAGENT_IDLE_TIMEOUT × 1000` (default 120 s; Ktor's "max time between two packets" is the spec's idle timeout) and `requestTimeoutMillis = INFINITE`. Two Ktor traps. CIO does not throw `SocketTimeoutException` from the body read: it closes the channel, and the reader sees a `ClosedByteChannelException` with the timeout three causes down. So `Provider.timeouts {}` walks the cause chain and rethrows `ProviderIdleTimeout` ("no data from openai for 3s"). Second, the chunked-decoder coroutine fails too and its trace went to stderr through the uncaught-exception handler. `main` now drops uncaught exceptions whose chain is a socket timeout. The half-streamed text is never logged, since only the cancel path logs partial text.

**Latent crash found on the way.** `runPrompt` and the REPL ran the turn as `async {}` inside `runBlocking`. A failing child also fails its parent, so after the `catch` printed `error: …`, `runBlocking` rethrew and the JVM died with a stack trace (in the REPL that ended the session). Both now use `async(SupervisorJob())`. The `catch` handles the error and the turn's Job is still cancellable from SIGINT.

**Tool semantics.** `bash` exit ≠ 0 is `is_error: false` (content still ends `exit=<n>`). `task_list` items are `- [x] t1 text` (the ` (status)` infix is gone, the `## title` heading stays). `task_get_active` returns the file bytes verbatim, or `null`. `read_history` lines are `[i] ts type agent/role: preview` (`agent/tool` for tool entries, `from→to` for delegate spans), and `query` matches the rendered line instead of the raw JSON.

**Manifest + budget.** Exact spec wording, one line, no `# History` heading. The budget walk now runs over the entries repair would actually send: messages plus the first result for a known call. Standalone `tool_use` entries had been counted on top of the assistant message that already carries the call, so tool-heavy logs used about twice their real budget.

**Transcript.** A delegate that ran prints its own end line from `AgentRuntime.delegate` via a new `TurnObserver.delegateEnd`: `<n> chars`, `cancelled` or `error: <msg>`. The loop skips `toolDone` for it. A refused delegate never reaches the callback and still gets the start line plus `    → error: …`. The loop cap prints `error: stopped after 50 model round-trips` (and `--prompt` no longer adds its own stderr line for it). Argument and first-line clipping is 79 chars + `…`. Delegate briefs are the first 60 chars with no ellipsis.

**Checks.** Stalling SSE fixture (200 + headers + one chunk, then sleep) with `TINYAGENT_IDLE_TIMEOUT=3`: `[coder] Hel` / `error: no data from openai for 3s`, exit 1 after 3.35 s. The log holds `session_start` + the user message only, and stderr has no trace. The piped REPL survives the same error and accepts the next line.

## 2026-11-30 — Terminal-UI contract: prompt line editor, cell-exact rendering

**No termios, so `stty`.** The JVM has no `tcsetattr`, `isatty` or `TIOCGWINSZ`, and JLine would be a dependency for one widget. `Terminal` runs `stty` with stdin redirected from `/dev/tty`: `-g` once to save, the raw flag set to enter, and the saved string to restore. Each costs one short child (a few ms), so a prompt costs two and a submit one. Nothing spawns per key. `isatty` is one `sh -c '[ -t 0 ] … [ -t 1 ]'` child at startup that inherits both fds and reports through its exit code. The old color check (`Console.isTerminal()`) needed stdin to be a terminal as well. Color now follows stdout alone, as the spec says. The width is cached: it is read when a line starts and again after `SIGWINCH` (`sun.misc.Signal("WINCH")` works on HotSpot). Restoring is idempotent and `@Synchronized`, and a shutdown hook covers Ctrl-D, `/exit`, fatal errors, SIGTERM and SIGHUP. In a pty harness both signals left ICANON/ECHO/ISIG on and printed `ESC[?2004l` (exit 143 / 129).

**Editor shape.** `KeyReader` turns bytes into a sealed `KeyAction` (24 cases, matched exhaustively in `LineEditor.readLine`). It reads `FileInputStream(FileDescriptor.in)` straight into its own buffer, so a later `available()` sees what is really pending. The 50 ms lone-Esc wait polls `available()` (FIONREAD on a tty), because a blocking `read` can't time out. A CSI is consumed whole up to its final byte, then matched as a string (`"1;5D"`, `"200~"`, …). Paste reads up to the `ESC[201~` suffix and decodes the body once. The buffer is a `MutableList<Int>` of codepoints, and the scroll algorithm is the spec's two loops, verbatim.

**The `^C` echo.** Ctrl-C during a turn arrives in cooked mode. The kernel echoes `^C` (ECHOCTL) at the cursor before SIGINT reaches the JVM, so the transcript read `[coder] partial^C`, and golden 13 wants `[coder] partial`. A first attempt rubbed the echo out with `\b\b ESC[0K`. The spec was then changed (b1497bd) so that a turn runs on the saved settings with ECHOCTL cleared. `Terminal` now has three modes, original, raw and turn: `enterTurn()` runs `stty <saved> -echoctl`, and `restore()` runs `stty <saved>` exactly. Commands stay raw, as the spec now allows, so a `/help` costs no `stty` child at all.

**Transcript changes.** Tool output is no longer echoed (the `toolOutput` observer callback is gone). The tool call line is yellow from `⊙`, the result is bright-black (red for `→ error:`), delegate lines are magenta, agent prefixes are colored per agent on the bracketed word only, and the status line is SGR 90 with an integer-math `compactCount` (`1.2k`, `12.3k`, `1M`, half up). `/help` prints exactly three lines. The status line now prints after each turn instead of before each prompt, so commands, empty lines and Ctrl-C don't repeat it. A sub-agent's provider error now ends the caller's turn (`DelegateFailed`, printed once in the delegate line). Before, the caller carried on with an error result.

**Harness results.** The first run gave `scripts/tui-test` 12/15. All three failures were harness problems. pyte 0.8.2 names SGR 33 `brown`, so yellow cells read `?` in 10 and 13. The `user` check in 11 counted the explorer-tagged delegate brief. Both were fixed in b1497bd, and with the ECHOCTL change the run is 15/15. SIGTERM and SIGHUP while editing (pty harness) still leave ICANON/ECHO/ISIG on and print `ESC[?2004l`.

**Checks.** `scripts/smoke.sh … full`: 25 passed, 0 failed. Startup (`printf '' |`, piped) is still ~100 ms: the `sh` tty probe adds a few ms.

**LOC.** Kotlin sources 2548 → 3053 (+505): `LineEditor.kt` 332, `Terminal.kt` 106. `Repl.kt` stayed at about the same size, because dropping tool-output echo paid for `Style`.
