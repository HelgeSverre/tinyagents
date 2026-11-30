# tinyagent-sema — journal

## Tokens

## Wall clock

## LOC

Expect 30–40% of Rust baseline — agent primitives are native.

## Startup

## Per-step notes

### Step 1: Hello TUI

**Mode shipped: degraded (line-buffered).** Full raw-mode TUI is blocked on upstream.

**What works**

- Welcome banner printed via plain `display`/`newline` + ANSI escapes.
- A "footer" block (separator / status / input prompt / hint / separator) drawn after every Enter so the status stays visible as you scroll. It's a _repeating_ block, not pinned to the last N rows of the terminal.
- Slash commands: `/exit`, `/quit`, `/help`, `/<anything>` echoes "unknown command".
- Empty line (incl. EOF from piped input / Ctrl-D at the shell) exits cleanly with code 0.
- `(sys/interactive?)` is probed but we don't actually branch on it yet — noted for future work.

**Builtins / forms used**

- Core: `def`, `defn` (Lisp-style param lists: `(defn f (x) ...)` — `[x]` param vectors _do not_ parse here, the error is `defun: expected a list`), `let`, `cond`, `if`, `begin`.
- IO: `io/read-line`, `display`, `newline`.
- Strings: `str`, `string/split`, `string/trim`, `string/repeat`, `string/to-number`, `string/starts-with?`.
- Collections: `get` (on maps), `nth`, `length`, `list`.
- System: `shell` (for `tput cols; tput lines`), `sys/interactive?`, `exit`.
- Escapes: `\u00HH` for unicode (ESC = `\u001b`, middle-dot = `\u00b7`, box-drawing = `\u2500`).

**What's missing from the language for full Step 1**

1. **Per-keystroke stdin read.** No `read-char`, no `read-byte`, no `io/stdin` bytestream, no termios/stty wrapper. `io/read-line` always blocks until newline regardless of the terminal's cooked/raw state. Without this, we can't:
   - redraw the `> <buffer>` line as the user types
   - handle Ctrl-D / Ctrl-C / Esc as distinct events inside the program (Ctrl-C currently just kills the process; we never get a chance to restore terminal state)
   - pin the footer to the bottom rows (any user typing would clobber it)
2. **EOF detection.** `io/read-line` returns `""` for both "user hit enter on empty line" and "stdin closed". Users need at least one of: return `nil` on EOF, expose `io/eof?`, or raise a distinct error.
3. **Signal handling.** No hook for SIGWINCH (window resize) or SIGINT. We can't implement the SPEC "re-query terminal size + redraw footer" without it.
4. **Flush control.** `display` appears to flush line-by-line; no `io/flush` surfaced. Probably fine for now but would matter for smooth token streaming in step 3.

**Suggested upstream API shape (for sema itself)**

```lisp
;; --- raw-mode stdin ---
(io/tty-raw!)            ; put the controlling TTY into raw mode; returns a
                         ; restore-token or nil if stdin isn't a tty
(io/tty-restore! token)  ; undo the above (also called automatically on exit)
(io/read-key)            ; blocking; returns one of
                         ;   {:kind :char :char "a"}
                         ;   {:kind :ctrl :char "d"}   ; Ctrl-D
                         ;   {:kind :key  :name :esc}  ; :enter :backspace :tab :up ...
                         ;   nil on EOF
(io/read-key-timeout ms) ; non-blocking variant; returns nil on timeout

;; --- eof + flush ---
(io/read-line)           ; change: return nil on EOF (breaking; gate behind a version flag)
(io/eof?)                ; non-breaking alternative
(io/flush)               ; flush stdout

;; --- signals ---
(sys/on-signal :winch (fn [] ...))   ; hooks SIGWINCH / SIGINT / SIGTERM
(sys/term-size)                      ; (rows . cols), or nil if not a tty
```

The two must-haves for the full Step 1 TUI are `io/read-key` and a fix for `io/read-line` EOF. `sys/term-size` + `sys/on-signal :winch` are nice-to-haves (we can shell out to `tput` and poll for size, at some cost).

**Upstream issue**

Flagging to the user (sema's author) in the final report rather than filing on the repo, per task instructions.

**Surprises about the language**

- `defn` exists (Clojure-ish) but params must be a Lisp-style list `(x)`, not a vector `[x]`. Error message "defun: expected a list" is a hint that `defun` is the canonical form and `defn` is an alias.
- `\xHH;` hex string escape outputs the terminating semicolon as a literal character — but `\u00HH` consumes its terminator cleanly. First pass of the implementation had visible `;` after every `·` and `─`.
- `print` is quote-wrapping (repr-like); `display` is the raw/`puts` form. Opposite of Racket convention.
- `shell` returns `{:exit-code :stdout :stderr}`, not a bare string — the README/plan was wrong about this.
- `sema build` is fast (~80ms for this 148-line file) but produces a 17.9MB binary (the whole VM is bundled). Cold-start of the built binary is ~130ms end-to-end.

**Metrics**

- LOC: 148 (`src/main.sema`).
- Build time: 0.08s (cold `just build`).
- Binary size: 17.9 MB.
- Cold start → exit on `/exit`: ~0.13s.
- Smoke test passed: `printf 'hi\n' | ./tinyagent-sema` prints welcome + footer + echoed `> hi` + footer + `(eof) bye.` and exits 0.

### Step 2: Provider client (Anthropic, non-streaming)

**Shipped.** `--debug-prompt "<text>"` POSTs to `https://api.anthropic.com/v1/messages`, writes the raw JSON response to stderr, and exits 0 (1 on non-2xx, 2 on missing key). Step-1 TUI is preserved when the flag is absent.

**Builtins used**

| need        | sema builtin                                   | notes                                                                                                                                                          |
| ----------- | ---------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| HTTP POST   | `(http/post url body-string {:headers {...}})` | 3-arg form where the 3rd arg is a _full options map_. The obvious-looking 3-arg form `(http/post url body headers)` silently drops headers — see gap #1 below. |
| JSON encode | `(json/encode m)`                              | Returns a JSON string. Straightforward.                                                                                                                        |
| JSON decode | `(json/decode s)`                              | Unused in step 2 (we don't parse the response — SPEC wants the raw blob) but confirmed working.                                                                |
| Env read    | `(env "NAME")`                                 | Returns a string, or `""` / `nil` when unset. Neither `env/get` nor `sys/env` exists.                                                                          |
| argv        | `(sys/args)`                                   | Returns a list including the binary path at index 0. Neither `sys/argv` nor `*command-line-args*` exists.                                                      |
| stderr      | `(io/println-error s)` / `(io/print-error s)`  | `io/eprintln`, `eprintln`, `io/write-stderr`, `io/stderr`, `print-err`, `*stderr*` — none exist.                                                               |

**Native `(llm/chat ...)` / `(llm/complete ...)`**

Found and probed. `(llm/complete "prompt")` returned `"OK"` in ~1.3s for the same prompt — but it returns the _text string_, not the raw provider envelope. For step-2's verification (`{...usage..., content:[{type:"text",text:"OK"}]...}` on stderr) we need the raw JSON, so we dropped to manual HTTP. If step-6's agent-loop ends up only needing the parsed content, `llm/complete` could shave ~15 LOC off the provider layer — but we'd lose `usage` (needed for the status-line token counter) and `stop_reason` (needed for the tool-use loop). `llm/chat` exists too but its calling convention ("list of messages or prompt") errored on every shape I tried (`[{:role ... :content ...}]`, `(list {...})`, `{:messages [...]}`) — treating this as another language gap rather than blocking on it when raw HTTP already works.

Net: sema's LLM primitives are real and fast, but in their 1.13 shape they hide exactly the metadata the SPEC leans on. Went with raw HTTP; kept the code <30 LOC anyway.

**Verification call**

- Command: `./tinyagent-sema --debug-prompt "reply with the single word OK"`
- Wall clock: **1.65s** total (cold binary start + network round-trip + JSON serialize).
- Usage: `input_tokens=13, output_tokens=4, cache_creation=0, cache_read=0`.
- Model echoed back as `claude-opus-4-5-20251101` (alias resolved).
- Response body (verbatim, as printed to stderr):

  ```json
  {
    "model": "claude-opus-4-5-20251101",
    "id": "msg_014ZZ1NLHqX9NJvJ54769n4S",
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

**New language gaps discovered (augment the Step-1 upstream issue)**

1. **`http/post` has two incompatible 3-arg shapes and the wrong one is silent.**
   `(http/post url body-map headers-map)` _parses_ and returns 200 but the `headers-map` is silently dropped — requests go out without any custom headers. The form that actually works is `(http/post url body {:headers headers-map})`. Discovered by testing against `httpbin.org/anything` where `X-Test: yes` never appeared in the echoed headers. `http/request "POST" url headers body` has the same silent-drop bug. Suggest either (a) erroring on the ambiguous arity or (b) treating a 3rd-arg map whose keys are all strings as headers, which is the intuitive shape.
2. **No stderr in the standard print family.** `display`, `print`, `println`, `newline` all go to stdout. Stderr is reachable only through `io/print-error` / `io/println-error` — which don't follow the `io/*` naming of the rest of the IO family (`io/read-line`). Suggest adding `io/eprint` / `io/eprintln` as aliases.
3. **`sys/args` includes the binary path at index 0.** Fine — matches C `argv` — but sema's docstring-less surface means the first user argument is at `(nth (sys/args) 1)`, which took a build + test round-trip to confirm. A `(sys/script-args)` that returns just the user's args would be friendlier.
4. **`llm/chat` rejects every message-list shape I tried.** `[{:role ... :content ...}]` gives "expected message, got map"; `(list {...})` same; `{:messages [...]}` gives "expected list of messages or prompt, got map". Either the message shape is undocumented or there's a `(message ...)` constructor not exposed. Low-priority since `llm/complete` works and raw HTTP is straightforward.
5. **No `doc` / `apropos` / `describe` for introspection.** All five attempts (`(doc http/post)`, `(apropos "http")`, `(describe ...)`, etc.) hit "Unbound variable". Compounds #1 and #4 — we can't interrogate the language from the REPL to find the right shape; we have to guess and test.

**Metrics**

- LOC: 224 (`src/main.sema`) — up from 148 at end of step 1 (+76 for arg parsing + provider + expanded header comment).
- Build time: 0.08s (cold `just build`, unchanged).
- Binary size: 17.9 MB (unchanged; VM dominates).
- New files: none (provider stayed inline; <30 LOC).

### Step 3: SSE streaming, Esc-cancel

**Shipped (hybrid, partially degraded).** Two streaming facilities wired:

- **Headless `--stream-prompt "<text>"`** — POSTs to `/v1/messages` with `"stream": true`, walks the SSE response with a hand-rolled parser, emits each `text_delta` to stdout inline, prints `\n[usage] input=N output=M` to stderr on `message_stop`, exits 0. Non-2xx → exit 1, missing key → exit 2. SSE parse is real; the network side is **not** (see gap #6 below) — `http/post` returns the full body before the parser gets to run, so the "streaming" render is simulated with a 20 ms `(sleep)` between emitted deltas. Called out loudly in the source header.
- **TUI path** — on Enter, the submitted line is now streamed through `(llm/stream prompt {:model ...} on-chunk)`. This IS real incremental streaming (chunks arrive every ~300–500 ms as the provider emits them). Footer redraws after the stream finishes. Esc-cancel: documented as blocked on upstream raw-stdin — the user has to wait.

**sema streaming surface (probed at length)**

| builtin       | streams?               | notes                                                                                                                                                                                                                                                                                                                         |
| ------------- | ---------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `llm/stream`  | **yes**, via callback  | 3-arg form `(llm/stream prompt {:model ...} (fn (chunk) ...))` delivers real per-chunk output. Confirmed with a 200-word prompt — 15 callbacks, ~100-char chunks, 400 ms cadence. Returns only the final text string; no `usage`, no `stop_reason`.                                                                           |
| `llm/chat`    | ?                      | Same message-shape mystery as step 2 — every list/vector/map I tried errored with "expected message, got map" / "got string". Whatever constructor builds a message isn't exposed under any of the names I guessed (`llm/message`, `msg`, `user`, `message`).                                                                 |
| `http/stream` | **no (broken wiring)** | `(http/stream (fn (c) ...))` returns a valid-looking handler `{:__stream true :__stream_handler <native-fn>}`. Passing it as `:stream <handler>` to `http/post`, `http/get`, or `http/request` does not fire the callback — the body is always buffered. Tried `:stream`, `:on-chunk`, `:callback` as option keys; none work. |
| `http/post`   | no                     | Always buffers. For Anthropic SSE this means we get the whole ~500-byte event-stream blob back at once and parse it offline.                                                                                                                                                                                                  |

**Net for step 3**: `llm/stream` is sema's one real streaming primitive and the TUI uses it. The headless `--stream-prompt` path needs `usage`, so it goes through `http/post` — buffered — and simulates per-delta emission. Together they cover both axes the SPEC cares about (SSE parser logic + inline token render).

**Verification (headless, 2026-04-19)**

```
$ time ./tinyagent-sema --stream-prompt "Count from 1 to 10, one number per line, no commentary"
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
# wall clock: 1.33s
# time-to-first-chunk: ~1.18s (1180 ms from process start to first "1")
# inter-token delta after that: 16–20 ms (dominated by our 20 ms simulate-sleep)
```

Regression checks passed:

- `./tinyagent-sema --debug-prompt "OK"` — still prints the raw JSON envelope to stderr, exit 0.
- `printf 'hi\n' | ./tinyagent-sema` — still emits welcome, user-line, streams "Hi there! How are you doing today? Is there something I can help you with?" from Anthropic via `llm/stream`, redraws footer, exits 0 on EOF.
- `/help` still shows the command list.

**New language gaps (compound with steps 1 + 2)**

6. **`http/stream` handler not wired into `http/post` / `http/request` / `http/get`.** The builtin itself works — `(http/stream callback)` returns `{:__stream #t :__stream_handler <...>}` — but there's no documented option key that causes an HTTP verb to invoke the handler. Tried `:stream`, `:on-chunk`, `:callback` on the options map for all three verbs. Requests succeed but the callback never fires. This is the biggest streaming gap: the SPEC-canonical path (POST with `stream: true` → incremental SSE render) is blocked on this.
7. **`llm/stream` discards the provider envelope.** The callback receives text chunks; the return value is the final text string; there's no way to observe `usage.output_tokens`, `stop_reason`, `message_start` input tokens, or the raw event stream. For an "inline scrollback + footer token counter" TUI we'd want at least `usage`. Possible fixes: a 2-arity form that returns `{:text :usage :stop-reason}`, or an `:on-event` option that sees the structured event stream the same way the SSE parser would.
8. **No `io/flush`.** `display` appears to line-buffer in practice, which is fine for streaming integer output, but any delta that doesn't contain a newline may sit in the libc buffer. Didn't cause visible problems in the verification run, but we're relying on implementation-defined behavior.
9. **No `string/substring` (it's `string/slice`).** Not a real gap, just naming — `string/slice` works identically to Clojure's `subs`. Noted for muscle memory.
10. **No sleep in fractional seconds, no `(sleep/ns ...)`.** `(sleep ms)` takes integer milliseconds. Works fine here. The only friction is that you can't ask for "20 microseconds" — which matters zero at the per-token render cadence we need.

**Follow-up candidates for upstream issue #35 (raw-mode) consolidation**

- Gap #6 (HTTP streaming wiring) is probably a separate issue — it's about the HTTP layer, not the TTY. Worth filing standalone once we confirm the intended API shape.
- Gap #7 (`llm/stream` metadata) is the highest-leverage for an agent runtime — we'll need `usage` for the safe-buffer accounting in Step 8 regardless.

**Metrics**

- LOC: 417 (`src/main.sema`) — up from 224 at end of step 2 (+193 for SSE parser + streaming flag + TUI wiring + expanded header comment).
- Build time: 0.08s (unchanged).
- Binary size: 17.86 MB (unchanged; VM dominates).
- Wall-clock for `--stream-prompt "count to 10"`: **1.33s**.
- Time-to-first-chunk: **~1.18s** (dominated by provider round-trip; parser runs after that).
- Interactive TUI wall-clock per 10-token response: ~1.2s (via `llm/stream`, real streaming).
- New files: none.

### Step 4: JSONL session log + `--resume`

**Approach.** `src/main.sema` grew 417 → 772 LOC (+355). Added: ULID generator (Crockford base32 over millisecond epoch — used for session/file id; entry ids use sema's shorter 16-char `(random/id)` to save space), ISO8601 timestamp via `(shell "date -u ...")` (sema 1.13 has no `time/iso8601` builtin), file-append helper, session-start emission, user/assistant message emission, meta builder + writer, and `--resume <id>|last`. Entries are plain maps dispatched on `:type` — plays to sema's Lisp shape instead of pretending to be an ADT language. `(defn render-entry [e] (cond ...))` does the replay.

**Sema builtins used (confirmed against docs at https://sema-lang.com/docs/stdlib/):**

- `(file/write path content)` — overwrite.
- `(file/append path content)` — append. No handle API; every call reopens.
- `(file/exists? path)`, `(file/read path)`, `(file/list path)`, `(file/info path)` — `file/info` returns a map with `:size`, `:modified`, etc.; we use `:modified` for `--resume last`.
- `(file/mkdir path)` — single-level only, no `-p`.
- `(time/now)` → float epoch-seconds with fractional ms. Combined with `(time/format secs "%Y-%m-%dT%H:%M:%S")` + manual `.sss` splicing to get full ISO8601 millisecond precision.
- `(sys/home-dir)` — cleaner than `(env "HOME")` but either works.
- Directory creation: hand-rolled parent walk using `file/mkdir` + `file/exists?` (no `file/mkdir-p`).

**Meta cadence.** Written only on clean exit. Mid-session crash would lose aggregated token counts; JSONL entries themselves survive every append because `file/append` is atomic per call.

**New language gaps (beyond issue #35), after doc cross-check:**

- ~~#11 No `time/now` / `time/iso8601`~~ — **RETRACTED.** `time/now` exists (float sec with ms fraction); `time/format` does strftime. Initial probing missed the `Date & Time` stdlib page. First impl shelled out to `/usr/bin/date`, replaced with native calls.
- **#12 No `file/mkdir-p`** — CONFIRMED. Only single-level `file/mkdir`. Minor paper-cut; hand-roll with `path/dirname` + recursion.
- **#13 JSON encoder sorts keys alphabetically, not insertion order** — CONFIRMED. Docs don't expose a key-order option on `json/encode`. Semantically equivalent for `jq`-filter workflows; could confuse diff-friendly review flows.
- ~~#14 File I/O is per-call, not stream/handle-based~~ — **PARTIALLY RETRACTED.** No handle API is true; but `file/for-each-line` and `file/fold-lines` do stream reads with a 256KB buffer. Append is still per-call, which is fine for JSONL.

**Lesson learned.** The initial "gaps" list (#1–#14) was compiled from empirical probing without a doc cross-check. After auditing against https://sema-lang.com/docs/stdlib/ + /llm/ at the end of step 4:

**Retractions / corrections** (false gaps):

- ~~#4 `llm/chat` rejects every message-list shape~~ → **WRONG.** Docs show the canonical shape is `(llm/chat (list (message :system "...") (message :user "...")) {:max-tokens 100})`. The probing missed the `(message :role content)` constructor. Fixable at step 6 when the agent loop actually uses `llm/chat`.
- ~~#5 No `doc` / `apropos` / `describe`~~ → **PARTIAL.** REPL has `,doc NAME`, `,builtins`, `,type EXPR`, `,help`. Docs don't say whether any of these are available programmatically.
- ~~#11 No `time/now` / `time/iso8601`~~ → **WRONG.** `time/now` returns float seconds with fractional ms; `time/format` is strftime. Stdlib `Date & Time` page was skipped during probing.
- ~~#14 File I/O per-call, not stream/handle-based~~ → **PARTIAL.** No handle API, but `file/for-each-line` / `file/fold-lines` stream with 256KB buffers.
- Also: `sys/home-dir` is cleaner than `(env "HOME")`; `file/info` returns a map with `:modified` for mtime. Neither was gap-level missing; just better primitives the probing missed.

**Confirmed real gaps** (after docs audit):

- **#1 Per-keystroke stdin** — no `read-char`/`read-byte`/termios. Terminal Styling is output-only.
- **#2 No stderr variant in display/print family** — `io/print-error` / `io/println-error` fill the role but break the `io/*` naming.
- **#3 `sys/args` includes binary path at index 0** — docs don't confirm or deny; needs a `sys/script-args` for just user args.
- **#6 `http/stream` not wired** — builtin exists (empirical) but docs don't mention it, and no HTTP verb consumes the handler.
- **#7 `llm/stream` discards `usage` / `stop_reason`** — docs describe only `(fn (chunk) ...)` callback; no envelope access.
- **#8 No `io/flush`** — not in file-io or any stdlib page.
- **#10 `sleep` takes integer ms only** — confirmed in datetime.html; trivial.
- **#12 No `file/mkdir-p`** — confirmed; hand-roll with parent walk + `file/mkdir`.
- **#13 JSON encoder sorts keys alphabetically** — docs don't expose a key-order option on `json/encode`.

Takeaway: spend 5 minutes on https://sema-lang.com/docs/stdlib/ and https://sema-lang.com/docs/llm/ before claiming an API is missing. Four of the original fourteen "gaps" were user error, not language gaps.

**Verification.**

```sh
$ ./tinyagent-sema --stream-prompt "say OK"
[user] say OK
OK
[usage] input=9 output=4

$ ls ~/.tinyagent/sessions/
01KPHV618AZAXB0CBVMN43GDZ6.jsonl  01KPHV618AZAXB0CBVMN43GDZ6.meta.json

$ jq -c 'select(.type=="message")' ~/.tinyagent/sessions/01KPHV618AZAXB0CBVMN43GDZ6.jsonl
# two lines: user + assistant, keys in alphabetical order
```

`expect`-driven resume test showed the full flow: `== replaying session <ULID> ==` header → `> say OK` + `[coder] OK` replayed → `== end of replay ==` → live TUI with `session: <ULID>` in the footer area.

**Deferred.** Tool entries (step 5+), delegate entries (step 7), bumping to millisecond-precision timestamps once sema grows a time builtin.

### Step 5: Tools — read / write / bash / grep

**Shipped.** Four tools live standalone; `--tool-test <name> <json-args>` exercises each in isolation. Schemas live as sema maps in `TOOL-SCHEMAS` (a list of four `{:name :description :input_schema}` records) so step 6 can `json/encode` them directly into the `tools: [...]` array. Not wired into the agent loop yet.

Each tool returns the shape `{:content :is_error :truncated :original_bytes}` — keywords with underscores so `json/encode` emits `is_error` / `original_bytes` / `bytes_written` directly. Empirically `{:is-error …}` encodes as `"is-error"` (dash preserved in the JSON key), which would break Anthropic's tool-result envelope.

**What each tool does**

- `read` — `file/read` inside `try/catch`; sema raises `{:type :io :message "… stream did not contain valid UTF-8 …"}` on binary files, which we catch and surface as a clear tool error. UTF-8 path splits on `\n`, `(drop offset)` + `(take limit)` over the line list, then `string/join`. Original byte count via `(file/info path) :size`.
- `write` — one `file/mkdir` on `(path/dirname path)` (creates all missing ancestors — see correction below). `file/write`. Returns `{"bytes_written":N}` as a JSON string in `:content`.
- `bash` — wraps with `timeout N bash -c <json/encoded cmd>`. `shell` is synchronous and has no signal-control API, so coreutils `timeout` is the only way to bound runtime. Concatenates `:stdout ++ :stderr`. Two-stage cap: 2000 lines first, then 100KB of chars. Timeout exits (124) annotate the content with `\n[tool:bash timed out after Ns]`.
- `grep` — `(sys/which "rg")` → prefer `rg -n --no-heading`, else fall back to `grep -R -n`. Both take a `--glob` / `--include` optional filter, case-insensitive via `-i`. `rg`/`grep` exit 1 means "no matches" — mapped to `is_error=false` with empty content, which is what a calling agent wants.

**Verification output (2026-04-19, fresh `just build`).**

```
$ ./tinyagent-sema --tool-test bash '{"command":"ls"}' | head -10
{"content":"assets\nJOURNAL.md\nJustfile\nprompts\nREADME.md\nsema.toml\nSPEC.md\nsrc\ntinyagent-sema\n","is_error":false,"original_bytes":82,"truncated":false}

$ ./tinyagent-sema --tool-test read '{"path":"README.md","limit":5}'
{"content":"# tinyagent-sema\n\nSema implementation of tinyagent — a minimal AI coding agent.\n\nSee `../SPECIFICATION.md` for the shared architecture.","is_error":false,"original_bytes":5581,"truncated":true}

$ ./tinyagent-sema --tool-test write '{"path":"/tmp/tinyagent-sema-step5.txt","content":"hi"}'
{"content":"{\"bytes_written\":2}","is_error":false,"original_bytes":2,"truncated":false}

$ ./tinyagent-sema --tool-test grep '{"pattern":"tinyagent","path":"."}' | head -2
{"content":"./src/main.sema:1:;; tinyagent-sema — Steps 1 + 2 + 3 + 4 + 5\n …(truncated for brevity)… ","is_error":false,"original_bytes":3853,"truncated":false}
```

Timeout test:

```
$ time ./tinyagent-sema --tool-test bash '{"command":"sleep 5","timeout_s":1}'
{"content":"\n[tool:bash timed out after 1s]","is_error":true,"original_bytes":0,"truncated":false}
./tinyagent-sema … 0.04s user 0.02s system 5% cpu  1.132 total
```

Regression: `--stream-prompt "say OK"` still prints `[user] say OK\nOK\n[usage] input=9 output=4` — step 3 untouched. `printf '/exit\n' | ./tinyagent-sema` still draws the welcome + footer. `--debug-prompt` / `--resume` flag dispatch unchanged.

**Corrections to the running gaps list (compounds steps 1–4).**

- ~~#12 No `file/mkdir-p`~~ — **RETRACTED.** `file/mkdir` IS recursive in sema 1.13. Empirically: `(file/mkdir "/tmp/a/b/c")` on a fresh `/tmp/a` creates all three levels. The step-4 JOURNAL said "single-level only" at line 219; that was wrong. Line 56 of `src/main.sema` had it right. Step 4 worked only because two `file/mkdir` calls over a 2-level path happen to succeed regardless. Step-5 `write` uses a single call; step-4's `ensure-sessions-dir` could be collapsed to one call too but the current shape is harmless.

**New empirical findings (not gaps, just things worth writing down).**

- `json/encode` of a map emits keys alphabetically (confirmed again at step 5). Downstream: our `:is_error :original_bytes :truncated :content` envelope sorts to `content → is_error → original_bytes → truncated`. Fine — Anthropic parses maps, not strings.
- Keywords with dashes (`:is-error`) survive the encode as `"is-error"`. Underscore keywords (`:is_error`) encode as `"is_error"`. Use underscore for anything crossing a wire boundary.
- `json/decode` returns maps keyed by **keywords**, not strings. `(get decoded "path")` returns nil; `(get decoded :path)` works. Matters for the `--tool-test` dispatch — we decode once, hand the map straight to `(get args :path)`.
- `try/catch` payload shape: `{:type :io :message "…"}` for I/O errors, `{:type :eval :message "…"}` for eval errors. `(get e :message)` is the portable extractor.
- `string/slice` with `end > length` **errors** ("substring: index out of bounds"); `string/take n` is the safe variant for "at most N chars". Used for the 100KB cap where the string might be shorter than the cap.
- `shell` `:exit-code` for `timeout` is **124** on SIGTERM from the timeout program — we annotate that case.
- **Byte vs. char semantics.** `string/length` and `count` both return character count (both report 5 for `"héllo"`). No `string/bytes-length` surfaced. Using char count as a proxy for the 100KB cap — off by up to 4× for pure-multibyte text, accurate for ASCII which is what `bash`/`grep` produce in practice.
- **`file/info` throws on missing files** (not nil-returning). Matches `file/read`. `file/exists?` is the safe guard.

**Traps / gotchas hit during the step.**

- First pass used `:is-error`; the JSON encode produced `"is-error"` with the dash and Anthropic's schema would have rejected it on the wire. Caught early via a probe round — cheap fix to migrate to underscore keywords.
- The task checklist said "walk parents with `path/dirname` + `file/mkdir` + `file/exists?`"; the actual code just calls `file/mkdir` on the dirname and relies on its recursion. Left a comment in `src/main.sema` explaining why.
- `find-flag-value` assumes 1 arg per flag; `--tool-test` needs 2. Added `find-flag-two-values` — tiny recursive twin of the first. Watch for this pattern growing if step 6 adds multi-arg flags (`--agent <name>` is still single-arg).

**Metrics**

- LOC: 1110 (`src/main.sema`) — up from 772 at end of step 4 (**+338 for tools + schemas + dispatcher + `--tool-test` branch**).
- Build time: 0.08s (unchanged).
- Binary size: 17.86 MB (unchanged).
- Tool overhead: one bash tool call ≈ shell fork + `timeout` + `bash` = ~5 ms ambient on this machine; wall-clock `--tool-test bash '{"command":"ls"}'` is ~0.10s end-to-end (dominated by cold binary start).
- New files: none.

### Step 6: Agent loop (tool_use → execute → continue)

### Step 7: Second wire format + delegate

### Step 8: read_history + safe buffer + planner

### 2026-11-30: Providers rework (spec: two wire formats, `--prompt`)

The spec replaced the Anthropic-coder / Groq-explorer split with two wire formats, `openai` (default) and `anthropic`, resolved per agent from the environment. The track spoke only Anthropic, so this was mostly a rewrite of the provider half of `src/main.sema`. Steps 7–8 (delegate, explorer, planner, `read_history`) stay out of scope.

**What changed**

- `PROVIDERS` is a two-row table (key var, base-URL var + default, path, per-agent default models). `agent-spec` resolves `{:agent :provider :model}`; `validate-providers` rejects an unknown provider for any of the three agents at startup (exit 2). `provider-key` reads the key only at the first request (exit 2, names the variable).
- One request builder and one SSE walker per format. Both walkers fold into the same neutral turn record (`:content` as Anthropic-shaped blocks, `:stop-reason`, `:usage {:in :out :cache_read}`), so the loop has no provider branches except picking the walker.
- **The JSONL log is now the conversation.** Before, the loop kept messages in memory, and the REPL started each Enter with a fresh one-message conversation, so the model forgot earlier turns. `--resume` replayed scrollback without giving the model any history. Now every step re-reads the session file, keeps the active agent's entries, merges consecutive same-role messages and converts them to the active wire format. Resume works, across providers in both directions. Tool results are logged in full instead of the old 2048-char head, because the log is now what the next request is built from.
- `--prompt` replaces `--agent-prompt` (kept as an alias). `--resume <id> --prompt "<text>"` runs one headless turn on an existing session. Tool markers moved from stderr to stdout (`  ∘ name(args)`), `session: <path>` goes to stderr.
- Provider errors in the loop return a result instead of calling `exit`, so the REPL prints `error: HTTP 404: <error.message>` and returns to the prompt. Headless maps the result to exit 0/1.
- Removed: `--stream-prompt` (Anthropic-only step-3 path, now covered by `--prompt`), the dead `llm/stream` REPL path, the hardcoded `claude-opus-4-*` constants, the `GROQ_API_KEY` mention. Max turns per user turn went from 10 to 50.
- The status line is now derived on each redraw: `<cwd> · <agent> · <model> · <used>/<budget>`, budget from `TINYAGENT_CONTEXT_WINDOW`.

**Why not sema's `llm/chat`** (sema 2.0's `sema-llm` OpenAI client, read in source): it does know `reasoning_effort` and `max_completion_tokens`, but chooses them by sniffing the base URL. Only `api.openai.com` / Azure URLs get `max_completion_tokens`, everything else gets `max_tokens`, and it retries with a different `reasoning_effort` when it sees certain 400s. It also owns the tool loop and its own message shape. The spec wants a fixed body (`max_completion_tokens` always, `reasoning_effort` exactly as configured) and a provider-neutral log the loop can rebuild requests from. Raw `http/post` + `json/encode` is about 100 lines per format and does exactly that.

**Sema 2.0 surprises**

- The toolchain on this machine is now sema 2.0.0. The 1.13 code built unchanged.
- `io/read-line` now returns `nil` on EOF (1.13 returned `""`). The REPL crashed on `string/starts-with?` with `nil` until the EOF check accepted both.
- `http/post` still buffers the whole body. `json/decode` still raises on non-JSON (`data: [DONE]` is filtered before decoding).
- Lists from `json/decode` work with `map` / `filter` / `foldl` / `first` / `empty?`, so this rewrite uses them instead of the hand-rolled recursive loops from steps 3–6.

**Smoke test (real APIs, headless, fresh dirs under the session scratchpad)**

```
A  --debug-prompt "hello"                                  exit 0
   {"model":"gpt-6-luna","object":"chat.completion","finish":"stop","content":"Hello! What can I help you with?","usage":525}
B  --prompt "Create hello.txt containing exactly: hi. Then read it back and confirm."   exit 0
     ∘ write({"content":"hi","path":"hello.txt"})
     ∘ read({"path":"hello.txt"})
   [usage] openai/gpt-6-luna input=1683 output=58 turns=3 tool_calls=2      hello.txt == "hi"
E  B with TINYAGENT_PROVIDER=anthropic TINYAGENT_MODEL=claude-haiku-5-5     exit 0
   [usage] anthropic/claude-haiku-5-5 input=3834 output=168 turns=3 tool_calls=2   hello.txt == "hi"
   tool_use call_ids: toolu_01DF…, toolu_01Fp…
G  A with OPENAI_BASE_URL=https://api.openai.com/v1/       exit 0, same gpt-6-luna JSON
H  env -u OPENAI_API_KEY … --prompt hi                     exit 2
   error: OPENAI_API_KEY is not set (needed by provider openai)
R1 --resume <B session> --prompt "which two tools…?" on anthropic/claude-haiku-5-5   "write, then read."  exit 0
R2 --resume <E session> --prompt "which two tools…?" on openai/gpt-6-luna            "write, then read."  exit 0
```

`OPENAI_REASONING_EFFORT= --debug-prompt hi` returns OpenAI's 400 ("Function tools with reasoning_effort are not supported for gpt-6-luna…"), which confirms the field is omitted when the variable is empty. A bogus `TINYAGENT_MODEL` in the REPL prints `error: HTTP 404: The model … does not exist…` and returns to the prompt.

**Metrics**

- LOC: 1413 (`src/main.sema`), down from 1522 (−109; 766 lines removed, 657 added).
- Build: 0.2s. Binary: 32.9 MB (sema 2.0 runtime; was 17.9 MB on 1.13).
- `--tool-test bash '{"command":"true"}'`: 0.016s wall.


### 2026-11-30: Spec tightening (repair rules, no meta.json, streaming, cancel, process groups)

The spec (commit 3c5472d) turned several of this track's documented deviations into requirements. This pass fixes all of them within steps 1–6 and rewrites most of `src/main.sema` around two sema 2.0 primitives the track had not used: `proc/spawn` and `sys/on-signal`.

**What changed**

- **Real streaming.** Sema 2.0's stdlib has no streaming HTTP client: `http/post` / `http/request` buffer, and `http/stream` is the *server* side of SSE. Agent turns now run `curl -sS -N -K -` under `proc/spawn`. The whole curl config (URL, headers with the key, body, a `write-out` that prints the status on stderr behind a marker) goes to curl's stdin, so nothing secret is on argv. The loop polls `proc/read-stdout` every 5 ms and folds each complete SSE frame into the turn, so text renders as it arrives. The SSE folds didn't change; they now take frames one batch at a time instead of one buffered body. `--debug-prompt` keeps `http/post`, since it is non-streaming by contract.
- **Cancel.** `sys/on-signal :int` installs a `SA_RESTART` handler that only raises a flag, and the callback runs when you call `sys/check-signals`. The curl poll and the `bash` poll both check it between reads. On Ctrl-C the stream is killed, nothing is logged for the partial reply, and the REPL returns to the prompt. A cancelled tool gets a `cancelled by user (SIGINT)` result. `--prompt` exits 1.
- **Idle Ctrl-C.** Because of `SA_RESTART`, a blocked `io/read-line` ignores SIGINT until Enter. On a TTY the REPL therefore reads each line with a child `bash -c 'read -r'` through `proc/run`, which gives the child the terminal. Ctrl-C kills the child, and the REPL treats that like Ctrl-D. Piped stdin still uses `io/read-line`. Side effect: an empty line no longer exits the REPL.
- **`bash` tool.** Replaced `shell "timeout N bash -c …"` (GNU coreutils `timeout`, not on stock macOS) with `proc/spawn ["bash" "-c" WRAPPER "tinyagent-bash" cmd]`. `proc/spawn` already puts the child in its own process group. The wrapper prints `$$` on stderr and then `exec bash -c "$1" </dev/null`, which gives the pgid (sema has no pid accessor, and `proc/kill` only sends SIGKILL) and makes stdin `/dev/null`. Timeout or cancel: `kill -TERM -- -<pgid>`, wait up to 2 s, then `proc/kill` (SIGKILL to the group). Output streams to stdout while the command runs. The result ends with `exit=<n>` or `killed after <n>s timeout`.
- **Prompts from `prompts/coder.md`.** `sema build --include prompts` bundles the directory into the binary's VFS, and `file/read "prompts/coder.md"` reads it from there (VFS first, then disk). Verified from a directory with no `prompts/`. Rendered per request: `{{pwd}}`, `{{git_branch}}`, `{{date}}`, `{{model}}`, `{{tools}}` (from `TOOL-SCHEMAS`), `{{task}}` → `none`.
- **Request rebuild with repair.** One fold over the log, per agent: skip delegate ranges, skip standalone `tool_use` entries, dedupe `call_id`s, collect results per assistant turn, and flush them as one user message in call order, with a synthetic `[tool call interrupted: no result recorded]` for any call without a result. Orphaned results are dropped. Same-role messages merge. The SIGINT test exercises this: the next turn after a cancelled tool goes through cleanly.
- **No `.meta.json`.** Removed with the token globals. The status line derives `<used>` from the last assistant `usage` in the log, and `--resume` reads `cwd` from `session_start`. Sema has no `chdir`, so the session cwd is passed to tools as `:cwd`, used to resolve relative paths, and fills `{{pwd}}`. `session_start` now also carries `git_branch`.
- **Keys before writes.** `--prompt` checks every provider any agent resolves to before creating the session file. The REPL creates its session lazily on the first submit, after the same check. Missing key: exit 2, no file.
- **Smaller fixes.** `Error: ` prefix on OpenAI error tool results. `--debug-prompt` uses 1024 output tokens. A `loop_cap` stop reason replaces "hit max turns". No assistant message is written on an error or an empty reply. Entry ids are full ULIDs. `~/.tinyagent/sessions` is chmod 700 (sema has no chmod builtin). Unknown flags, stray arguments, unknown agents and "no session to resume" exit 2. Added `--help`. Byte counts use `string/byte-length`. Removed the `tput` call per prompt, the redrawn separator footer and the input echo.
- **Color.** Color is used only when stdout is a TTY and `NO_COLOR` is unset or empty. Sema only answers `sys/interactive?` for stdin. `sys/term-size` falls back to stderr and stdin, so it says yes for `--prompt … | cat` in a terminal. stdout is probed with `proc/run ["sh" "-c" "[ -t 1 ]"]`, which only runs with a TTY on stdin. With stdin redirected, output is always plain.

**Sema 2.0 limits found (reported, worked around)**

- No streaming HTTP client in the stdlib. Using curl adds a runtime dependency, which ships with macOS and common Linux distributions.
- `proc/kill` is SIGKILL-only, and there is no `proc/pid` and no `kill`/`killpg` builtin.
- `proc/wait` joins the pipe reader threads, so a background job that holds stdout blocks it. The `bash` tool polls `proc/exit-code` and drains instead. `proc/close` SIGKILLs the whole group, so `cmd &` inside a tool call dies when the call returns.
- `sys/on-signal` has no unregister, and its handler is `SA_RESTART`: it can't interrupt a blocking `io/read-line`.
- There is no stdout-TTY predicate, no `chdir` and no `chmod`.
- `proc/run` refuses to run when stdin is not a TTY.

**Smoke test (real APIs, headless, scratch `HOME`, fresh dirs)**

```
A   --debug-prompt hello                                   exit 0, gpt-6-luna JSON on stderr, 0 session files
B   --prompt "Create hello.txt … read it back"  openai     exit 0  ∘ bash(printf 'hi' > hello.txt && cat …)  hello.txt == hi
B'  same, anthropic/claude-haiku-5-5                       exit 0  ∘ write(…) ∘ read(…)  hello.txt == hi
G   OPENAI_BASE_URL=…/v1/ --debug-prompt hello             exit 0
H   env -u OPENAI_API_KEY --prompt hi                      exit 2 "OPENAI_API_KEY is not set (needed by provider openai)"
N2  same with OPENAI_API_KEY= (empty), and REPL first submit   exit 2, 0 new session files
P   "what agent are you and what is your working directory?"   "I am the coder, working in `…/fix-sema/p`."
N3  find ~/.tinyagent -name '*.meta.json'                  0;  --resume last --prompt …  exit 0 ("2" user messages)
R   openai session resumed on anthropic, and anthropic session (parallel toolu_ calls) on openai: both exit 0, correct recall
N4  jq over every session: message / tool_use / tool_result all carry agent=coder
N1  --prompt … | cat  and  NO_COLOR=1:  0 ESC bytes
N5  --tool-test bash sleep 30 & sleep 30, timeout_s 2      "killed after 2s timeout", 2.02 s wall, pgrep '^sleep 30$' empty
N6  printf 'say hi\n' | tinyagent-sema                     status line, "[coder] Hi!", status line, exit 0, 0 ESC bytes
S   200-word reply piped through a chunk timer             openai 264 chunks 0.77 s → 3.15 s; anthropic 117 chunks 0.68 s → 3.07 s
TTY under `script` (pty): colored output; ^C during bash "sleep 30" → "^C cancelled", sleep gone, next turn "still here";
    ^C mid-stream → partial text, "^C cancelled", no assistant entry logged, next turn fine; idle ^C → exit 0
Fake local SSE server (always a bash tool call, finish_reason "stop"): 50 requests, "loop cap", exit 1, stop=loop_cap;
    request 2 carries {"role":"tool","content":"Error: exit=1"}; agent turns send max_completion_tokens 32000, --debug-prompt 1024
```

**Metrics**

- LOC: 1240 (`src/main.sema`), down from 1413.
- Build: 0.3 s. Binary: 32.9 MB with 4 bundled files.
- `--tool-test bash '{"command":"true"}'`: 0.04 s wall (was 0.016 s via `shell`; the wrapper exec and a 15 ms drain after exit cost the difference).

## 2026-11-30 — steps 7–8: explorer, planner, delegate, safe buffer, read_history, tasks

The track is complete: `scripts/smoke.sh ./tinyagent-sema full` passes 23/23 on the first run against real OpenAI and Anthropic (delegate, read_history, mixed providers, self-delegation, transcript lines, commands).

**What changed**

- **Split into five files.** `sema build` follows `(load "x.sema")` relative to the loading file and bundles every loaded file (verified on a two-file probe first, also when run unbuilt from another cwd). Definitions are global and late-bound, so the split is a plain cut along the old section markers: `session`, `tools`, `providers`, `agents`, `main`. The only ordering constraint is a `def` whose value calls another file's function at load time (`text-block?` → `block-type?`), which lives in the same file.
- **Delegation is a recursive call.** `tool-delegate` logs `delegate_start`, logs the brief as a user message tagged with the target, calls `run-agent` for the target and logs `delegate_end`. The caller's loop is just paused on the stack; the stack the spec sketches is the call stack. The `[agent] ` text prefix is set at the start of every round-trip, so the caller's prefix comes back on its own after the sub-agent returns.
- **Request building got a selection stage.** `select-entries` (agent filter + skip spans this agent opened) → `safe-buffer` (newest first, `ceil(bytes/4)`, stop at the first misfit) → the existing repair fold → rule 0 (drop to the first user message that has text). Token counts re-encode each decoded entry; since the log was written with the same `json/encode` (sorted keys), the byte count equals the line's. If not even the newest user turn fits, the buffer falls back to "from the last user turn" so a request is never empty.
- **One summary function for live output and replay.** `result-summary` works from the logged `content` / `is_error` alone (bash's last line is `exit=N` or `killed after…`), so `--resume` replays the same `⊙` / `→` lines the live turn printed.
- **Cancel follows the spec now.** A cancelled tool logs `[cancelled by user]` (was `…cancelled by user (SIGINT)`), the transcript prints `    → cancelled` and `[cancelled]`, and a stream cancelled after its first token keeps its partial text with `stop_reason: "cancelled"` and no `usage` key. Cancel inside a delegated explorer unwinds both loops: the sub-agent stops, `delegate_end` carries `[cancelled by user]`, the caller logs the same as its delegate result and stops.
- **Spec re-audit fixes.** `⊙ tool(<arg summary>)` and `    → <result summary>` instead of `∘ tool({json})` with no result line; bash output indented four spaces; no session path in the REPL; `/help` lists the commands and other `/…` prints `unknown command: /…  (try /help)`; `--resume` keeps the session's agent and a different `--agent` exits 2; `git_branch` is `null` outside git and renders as `no git branch`; `~/.tinyagent` and the session directories are 0700 and session/task files 0600; provider errors print `error: <message>` on stdout as part of the transcript.
- **Found a status-line bug on the way.** `(/ 12345 100)` is the rational `2469/20` in sema, so any `k` value would have printed as a fraction. Only `0/1M` had ever been tested. `fmt-count` now divides by floats and drops a `.0`.
- Tool error contents lost their `error: ` prefix: OpenAI results are sent as `"Error: " + content`, which read `Error: error: …`.

**Verification beyond the smoke test**

```
planner  --agent planner --prompt "Plan adding a --version flag to a CLI in 3 tasks using task_create"
         exit 0; ⊙ read_history(0+2) ⊙ task_create(Add CLI --version flag) → ok; tasks-<uuid>.json with t1..t3 pending
resume   --resume last --prompt "status of t2 without tools? then task_update t1 done, task_create 'second'"
         answered "t2 is pending" from {{task}}; old file in tasks/archive/ with [done, pending, pending]
buffer   TINYAGENT_CONTEXT_WINDOW=2000, 8 piped REPL turns, last asks for the codeword from turn 1
         ⊙ read_history(0+10) → 8 entries; "[coder] PELICAN-42"; status line 1.6k/2k
SIGINT   fifo REPL via perl $SIG{INT}=DEFAULT; coder → explorer → bash "sleep 4128 & sleep 4128"; kill -INT <agent>
         2 sleepers → 0; "→ cancelled", "∘ delegate → 19 chars", "[cancelled]"; next turn "pong"; /exit → 0
SIGINT   --prompt with bash "sleep 4129": exit 1, no orphan; --resume last replays "⊙ bash(sleep 4129)" / "→ cancelled"
```

Testing trap: `pgrep -f <binary path>` matched the backgrounded `( … ) &` subshell, whose argv is the whole test script, so the first SIGINT went to the subshell. Anchor the pattern (`^/path/to/bin$`).

**Metrics**

- LOC: 1686 across five files (session 344, tools 517, providers 391, agents 168, main 266), up from 1240.
- Build: 0.4 s. Binary: 33.0 MB with 8 bundled files (5 sources + 3 prompts).

## 2026-11-30 — spec conformance pass: timeouts, tool semantics, manifest, transcript

- **Timeouts.** curl config gained `connect-timeout = 30`, `speed-limit = 1`, `speed-time = <idle>` (`TINYAGENT_IDLE_TIMEOUT`, default 120). Against a local server that sends `200` + SSE headers + one chunk and stalls, curl alone needed 9.5 s for a 3 s setting: its speed is averaged over a ~5 s window, so the burst has to age out first. `stream-pump` now records the `sys/elapsed` of the last chunk and kills curl after exactly `<idle>` s (3.07 s measured); curl exit 28 outside the connect phase maps to the same `error: no data from <provider> for <n>s`. No assistant message is logged, `--prompt` exits 1. `--debug-prompt` passes `:timeout` to `http/post`; reqwest's body-timeout text is "error decoding response body", so a failure at or past the deadline is reported as the timeout.
- **Tools.** Task archive moved to `sessions/<ulid>/archive/`. `read_history` lines are `[<index>] <ts> <type> <who>: <preview>` (who = agent/role, agent/tool, from→to), `query` matches the rendered line, `expand_index` returns the compact JSON line. `task_list` is `# title` + `- [x] t1 text` lines or `no active task list`; `task_get_active` is the file verbatim or `null`. bash non-zero exit is `is_error: false`.
- **Manifest** is the spec's one line; "dropped" means the safe-buffer budget left out some of the active agent's own entries (the fallback that keeps the newest user turn counts as dropping). A cut buffer now starts at its first user turn before the cutoff is computed, so the manifest's range matches what is sent.
- **Transcript.** Refused delegate prints `  ∘ delegate(…)` (was `⊙`) + `    → error: …`; a delegate ended by cancel prints `∘ delegate → cancelled` (was `→ 19 chars`) and by error `∘ delegate → error: <first line, 80>`, live and in `--resume` replay (both derive it from the logged summary); a sub-agent provider error is now part of that summary. Loop cap prints `error: stopped after 50 model round-trips`.

## 2026-11-30 — terminal-UI contract: line editor, cell-exact rendering

`scripts/tui-test ./tinyagent-sema` passes 15/15; `scripts/smoke.sh ./tinyagent-sema full` passes 25/25.

The old REPL read each TTY line through a child `bash read -r` in cooked mode, so Backspace over UTF-8 left half a character and arrows arrived as `ESC[…`. The step-1 note above ("no per-keystroke stdin read") is long out of date: Sema 2.0 has `io/tty-raw!`, `io/read-key(-timeout)`, `stream/read *stdin*`, `sys/term-size` and async tasks with channels. `../sema/sema-coder` (a raw-mode TUI agent in Sema) showed them in use.

**What I took from sema-coder:** the reader-task shape from `terminal_input.sema` (one `async/spawn` task owns stdin, `stream/read` up to N bytes, chunks over a channel, the consumer keeps a byte buffer so UTF-8 and escape sequences split across reads just wait, and a lone ESC is timed with `time-ms` against 50 ms), its framing rules (CSI ends at a byte in 0x40–0x7E, bracketed paste is one event up to `ESC[201~`), and `io/tty-raw!` / restore as the raw-mode primitive. Not taken: its alt screen, kitty keys, mouse, frame diffing and keymap layer; the spec allows exactly one raw row.

**Why not `io/read-key`:** it returns decoded maps, and the spec needs the bytes. `ESC[97u` (kitty) comes back as the key `a`, invalid UTF-8 as `?`, `ESC[1;1D` as plain Left; all three must be swallowed. The decoder in `editor.sema` is ~100 lines and follows the key table literally.

**Traps found on the way**

- `stream/available?` is always `#f` on `*stdin*` (it looks at a userspace buffer, not the fd), and `stream/read-byte` cannot time out. Hence the reader task. A `read` that started in canonical mode during a turn wakes as soon as raw mode returns, so nothing waits for a newline (probed before relying on it); a line typed during a turn arrives at the next prompt.
- `proc/run` wraps its child in a "cooked mode" guard that saves and restores the termios, so `stty -echoctl` / `stty opost` under `proc/run` exit 0 and change nothing. Under `shell` the child is in a background process group and `stty <setting>` stops on SIGTTOU: the first tui-test run hung there. `trap '' TTOU; stty … </dev/tty` works. Reading (`stty -g`) is fine from the background.
- `exit` is `std::process::exit`: no interpreter teardown, so the raw-mode guard never runs. Every exit path calls `restore-terminal!` itself (Ctrl-D, `/exit`, `fail`, a caught fatal error, the SIGTERM handler).
- Rebuilding while a previous test run still had the binary open got the new binary SIGKILLed at exec (exit 137, no output) — macOS's cached code signature. `rm` first.
- `round` is half-to-even, so `1250` printed `1.2k`; the status line now rounds integer tenths half up.

**Terminal modes.** First prompt: one `shell` reads `stty -g` and sets `-echoctl` (the turn mode). Each prompt: `io/tty-raw!` from the turn mode (its token returns there) + `stty opost` + `ESC[?2004h`. Leaving: `ESC[?2004l` + restore token. Exit: also `stty <saved>`. Measured in a pty: the termios after Ctrl-D and after SIGTERM while editing equal the ones the process started with; SIGTERM exits 143. Startup to the raw prompt: ~30 ms (status line at ~19 ms).

**Other conformance fixes in this pass:** status line printed after every provider turn (not after commands, empty lines or Ctrl-C) and before the `--resume` replay; colors per the spec table (agent prefixes, `⊙` yellow, `→` bright black or red, `∘` magenta, `error:` red, `[cancelled]` yellow); bash output no longer echoed; `error: <message>` uses the provider's `error.message` only; a sub-agent's provider error is printed once (in the `∘ delegate → error:` line) and ends the caller's turn; `[cancelled]` / `error:` start on a fresh line even when the streamed text already ended with a newline; `/help` prints exactly `/help`, `/exit`, `/quit`; commands and empty lines are matched on the trimmed line.

**Left open:** no SIGHUP handler (`sys/on-signal` has `:winch`, `:int`, `:term` only); raw mode is cfmakeraw, which clears a few more input/control flags than the spec lists.

**Metrics.** LOC 2209 across six files (editor 429, new). Binary 33.0 MB.
