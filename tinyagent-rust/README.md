# tinyagent-rust

Rust implementation of tinyagent — a minimal AI coding agent.
See [`../SPECIFICATION.md`](../SPECIFICATION.md) for the shared contract.

## Status

Steps 1–8 of the spec are implemented on the two-wire-format provider
contract (`openai` default, `anthropic`):

- Step 1 — single-binary REPL: the status line is the first thing printed (no
  banner), the prompt line editor (`src/editor.rs`) owns one row when stdin
  and stdout are TTYs, and plain line reads are used otherwise. Every exit
  path restores the saved termios settings; SIGTERM/SIGHUP and panics restore
  them too. `/help`, `/exit`, `/quit` and `unknown command: …  (try /help)`
  behave exactly as specified.
- Step 2 — `--debug-prompt` sends one non-streaming request with the coder's
  prompt/model/tools and dumps the raw response JSON to stderr. No session
  file.
- Step 3 — hand-rolled SSE parser (`src/provider/sse.rs`); text renders inline
  as it arrives. Ctrl-C cancels the stream (or a running tool) and returns to
  the prompt without exiting.
- Step 4 — append-only JSONL at `~/.tinyagent/sessions/<ulid>.jsonl`, no
  sidecar; `--resume <id|last>` reconstructs everything from the log and
  replays the transcript.
- Step 5 — `bash` (own process group, merged capture, 100 KB / 2000-line
  truncation), `read`, `write`, `grep` (rg with a `grep -R` fallback).
- Step 6 — agent loop: build request → stream → execute tool calls in order →
  append `tool_use`/`tool_result` → loop.
- Step 7 — `anthropic` Messages wire format, per-agent provider/model
  resolution, explorer, `delegate(agent, brief)` (self-delegation refused;
  a sub-agent sees its brief plus its own earlier entries).
- Step 8 — `read_history` previews + `expand_index`, the 30 % safe buffer over
  `ceil(bytes/4)` per JSONL line, the history manifest, planner and the
  `task_*` tools (with the archive move on `task_create`).

Verification on this machine:

```
tui-test: 15 passed, 0 failed
smoke:    see JOURNAL.md
```

## Toolchain

- Rust 1.99, edition 2021, Cargo.
- Crates: `serde_json` (JSON) and `libc` (termios, signals, pipes, process
  groups). Nothing else — no async runtime, no TUI crate, no HTTP crate.
- System: `curl` is the transport, `bash` runs commands, `rg` is preferred for
  `grep` (with `grep -R` fallback), `git` is optional (branch in prompts).
- The API key never touches curl's command line: URL and headers go in on
  stdin (`curl -K -`), the body through a 0600 temp file that is deleted.

## Build and run

```sh
just                 # list recipes
just build           # debug build → target/debug/tinyagent-rust
just dev [path]      # build + run
just build-release
just install         # → ~/.local/bin/tinyagent-rust
```

Keys come from the repo-root `.env` (loaded by the Justfile):

```sh
just dev
```

or, from the repo root:

```sh
scripts/track.sh bin rust
scripts/track.sh run rust "what is in this repo?"
```

## Layout

| File | Role |
| --- | --- |
| `src/app.rs` | CLI parsing, headless/interactive dispatch, resume replay |
| `src/editor.rs` | prompt line editor: keys, display width, horizontal scroll, paste, history |
| `src/term.rs` | termios raw/cooked mode, window width, exit guards |
| `src/signal.rs` | SIGINT → cancel flag; idle SIGINT behaviour |
| `src/ui.rs` | colors, status line, transcript + summary rendering |
| `src/session.rs` | JSONL entries, request-entry filtering, message conversion |
| `src/types.rs` | provider-neutral content blocks, deltas, stop reasons, tool results |
| `src/agent.rs` | per-agent spec, prompt rendering |
| `src/runtime.rs` | request build, safe buffer, agent loop, delegation |
| `src/provider/` | `curl` transport, SSE parser, `openai` + `anthropic` wires, repair |
| `src/tools/` | `bash`, `grep`, `read`, `write`, `read_history`, `task_*`, `delegate` |
| `src/util.rs` | ULID/UUID, RFC 3339, paths/permissions, string helpers |

Prompts are embedded at build time with `include_str!`; there is no runtime
disk read for them and `prompts/*.md` stays byte-identical to the other tracks.

## Notable deviations from SPEC

The spec wins where it speaks; these are the small places where an
implementation detail was underdetermined or a safety margin was added.

- **End-of-log repair.** Rule 2 (a `tool_use` with no result gets a synthetic
  error result) also applies when the log *ends* on such an assistant turn:
  the runtime appends a user message carrying the synthetic results rather
  than an empty user message. This keeps the next request valid on both
  providers.
- **Sub-agent provider errors.** The transcript prints the error exactly once,
  in the `∘ delegate → error: …` line, and ends the caller's turn without a
  second `error: …` line (SPEC → Transcript format).
- **`grep` exit status.** `rg`/`grep` exit code 2 (a real error: bad pattern,
  unreadable path) is returned as `is_error: true` with the first stderr line;
  exit 1 ("no matches") stays a successful empty result.
- **Idle timeout for `--debug-prompt`.** The 120 s no-bytes rule is applied to
  the non-streaming debug request too (nothing streams, so it behaves as a
  connect/response guard). `curl --connect-timeout 30` covers connecting.
- **SIGINT with piped stdin** exits `0` from the signal handler at an idle
  read (the spec permits `0` or `130`); during a turn it sets the cancel flag
  instead.
- **No extra debug flags.** `--tool-test`, `--stream-prompt` and friends are
  intentionally not implemented; `--debug-prompt` is the only debugging aid.
- **`1 entries`** for an expanded `read_history` entry mirrors the spec/other
  tracks rather than "fixing" the plural.
