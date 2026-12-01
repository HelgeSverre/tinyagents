# JOURNAL — TypeScript on Bun

## Numbers

| | |
| --- | --- |
| Source | 3,636 lines across 18 `.ts` files (`src/`), no dependencies |
| Build | `bun build --compile` ~0.3 s; binary 62 MB (Bun runtime linked in) |
| Cold start | ~20 ms from exec to the prompt in a pty; ~9 ms for `--help` |
| Golden screens | `tui-test: 15 passed, 0 failed` |
| Smoke | `smoke: 25 passed, 0 failed` (OpenAI + Anthropic, mixed providers) |
| Real turn | "write notes.txt, read it back": 4.2 s wall, 3 round-trips, 914/953/983 in + 23/17/6 out |

## What was elegant

- **Two wire formats as `AsyncGenerator<Delta>`.** The agent loop is a
  `for await` over a discriminated union; the fold is a single `switch`.
  No channels, no worker threads — the only concurrency the spec actually
  needs (cancel an in-flight stream) is an `AbortController` that the SIGINT
  handler aborts.
- **`Bun.spawn(..., { detached: true })` really does start a new process
  group** on macOS (`ps -o pgid` == the child pid), so the spec's
  `kill(-pgid, SIGTERM)` is one line and the N5 orphan test passes without
  `posix_spawn`, FFI or `setsid` (which macOS does not have).
- **Bun text imports.** `import coder from "../prompts/coder.md" with {
  type: "text" }` embeds the markdown at build time and survives
  `--compile`; removed `prompts/`, re-ran all 15 screens, still green.
- **One `Tool` value per tool** (`name`, `description`, `input_schema`,
  `run(input, ctx)`). The request schemas and the dispatcher are generated
  from the same value, and `delegate` becomes a closure over the runtime —
  so it can run a sub-agent loop without a module cycle.
- **The whole edit buffer is `number[]` of codepoints.** Display width,
  horizontal scroll, cursor placement and delete-by-codepoint are then
  three small loops with no string-index arithmetic.
- **A tiny `Out` class** that remembers whether the cursor is at column 0
  keeps `error: …` and `[cancelled]` on a fresh line without threading a flag
  through the loop.

## What fought back

1. **No termios in Bun.** Modes are `stty -g` plus explicit flags, one child
   process per transition (measured ~5 ms). Works, but the code reads like
   shell in places — that is the honest shape of the constraint.
2. **The 50 ms lone-`ESC` window.** First attempt was `stty min 0 time 5`.
   Golden test 05 caught it: macOS interprets `time` in **100 ms** units, so
   a lone ESC blocked 500 ms and swallowed the next keystroke. Fixed with
   `min 0 time 0` (poll) plus a local 50 ms deadline; the terminal is back in
   `min 1 time 0` before the next ordinary read.
3. **`bun build --compile` is not a typechecker.** `import { type
   ToolRegistry, … }` compiled fine and then died at runtime with
   `ToolRegistry is not defined`, because the value was used in `new
   ToolRegistry(...)`. A reminder that the `type` modifier is a runtime
   erasure, not a hint.
4. **Circular imports** (`registry` ↔ `history`/`task`, `loop` ↔ `registry`)
   are survivable only if the cycle's uses are at call time; class
   declarations are not hoisted across modules. Restructured so that
   `history`/`task` import only the `fail` helper and types.
5. **Process-group kill details.** A signal-killed child reports
   `exitCode: null` and `signalCode: "SIGTERM"`, so the shell's
   `128 + signal` convention has to be reconstructed by hand.
6. **Verifying prompt embedding.** The compiled blob does not expose the
   markdown to `strings`, and the stub server ignores the system prompt, so
   neither the TUI suite nor `strings` proves anything. What proved it:
   deleting `prompts/` and re-running the screens, and inspecting the request
   body a local echo server received from `--debug-prompt`.

## Spec ambiguities resolved

- `read_history` renders `session_start` with `<who>` = `-`, as the spec's
  tool section says. (The Nim reference prints the agent name there; the
  spec wins.)
- `write` returns exactly `{"bytes_written": n}` — no extra `path` field,
  matching the tool table rather than the reference.
- A sub-agent cancel ends the caller's turn (per the transcript table) and
  the caller still prints `[cancelled]` after the `∘ delegate → cancelled`
  line, mirroring the reference track; the spec does not say whether both
  lines appear.
- `bash` merges stdout/stderr by concurrently draining both pipes and
  concatenating in arrival order. The spec sanctions `2>&1`; arrival-order
  concatenation is the same idea without re-quoting the user's command.
- Optional `~/.tinyagent/config.toml` is not implemented: the spec marks it
  optional and environment variables cover every setting.

## Would do next

Nothing for v1. The obvious extensions are the spec's own: `--tool-test`
style aids, a `--stream-prompt` debug flag, and folding the bash tool's
output live into the transcript (the transcript contract currently forbids
echoing it).
