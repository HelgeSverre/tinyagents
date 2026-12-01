# tinyagent — TypeScript on Bun

One implementation of [tinyagent](../SPECIFICATION.md): a minimal AI coding
agent shipped as a single compiled binary. Bun's `--compile` produces a
self-contained executable; the prompts are embedded at build time, so the
binary needs nothing at runtime.

## Build & run

```sh
just                 # list recipes (never builds)
just dev [path]      # build + run, optionally starting in <path>
just build           # debug build → build/tinyagent-bun
just build-release   # minified build
just clean
just install         # release build → ~/.local/bin/tinyagent-bun
just uninstall
```

From the repo root:

```sh
scripts/track.sh run bun "hi"        # one headless turn
scripts/track.sh run bun             # interactive REPL
scripts/tui-test bun                 # 15 golden screen scenarios
scripts/smoke.sh "$(scripts/track.sh bin bun)" full
```

Configuration is environment-only; every `Justfile` loads the repo-root
`.env` (see [`.env.example`](../.env.example)).

```
TINYAGENT_PROVIDER / TINYAGENT_MODEL                 default: openai / gpt-6-luna
TINYAGENT_<AGENT>_PROVIDER / _MODEL                  per-agent override (EXPLORER, PLANNER, CODER)
OPENAI_API_KEY / OPENAI_BASE_URL                     Chat Completions
ANTHROPIC_API_KEY / ANTHROPIC_BASE_URL               Messages
OPENAI_REASONING_EFFORT                              default "none"; empty omits the field
TINYAGENT_IDLE_TIMEOUT                               seconds, default 120
TINYAGENT_CONTEXT_WINDOW                             tokens, default 1000000
```

Flags: `--agent coder|planner|explorer`, `--resume <id|last>`,
`--prompt "<text>"`, `--debug-prompt "<text>"`, `--help`. Exit codes: `0`
success, `1` runtime failure, `2` usage/config/missing key.

## Status

Implementation steps 1–8 are complete and both acceptance gates pass:

- `scripts/tui-test bun` → **15 passed, 0 failed** — including the prompts
  directory removed before the run (the prompt markdown is embedded).
- `scripts/smoke.sh <bin> full` → **25 passed, 0 failed** against the real
  OpenAI endpoint, including the Anthropic half (both wire formats, mixed
  providers, delegate, `read_history`, task archive, bash process-group
  timeout).

## Layout

```
src/
  main.ts            argument parsing, session resolution, the three modes
  editor.ts          the prompt line editor: stty modes, byte decoder, keys
  repl.ts            status line, commands, resume replay, plain-line REPL
  transcript.ts      colours + the exact one-line renderings
  agentloop.ts       build → stream → tool → append → repeat, delegate, cap
  request.ts         log → neutral messages: safe buffer + the repair rules
  session.ts         append-only JSONL log, tasks, derived metadata
  agents.ts          prompt/toolset specs, provider+model resolution
  core.ts            ulid, time, paths, token formatting, display width
  providers/         types + SSE reader + openai + anthropic wire formats
  tools/             registry (schemas + dispatch), read/write/bash/grep,
                     read_history, task_*, delegate schema
```

TypeScript shapes do the work the spec asks for: `ContentBlock` and
`Delta` are discriminated unions, the tool registry is one `Tool` value per
tool (`name`/`description`/`input_schema`/`run`), provider streams are
`AsyncGenerator<Delta>`, and cancellation is an `AbortController` plus a
cancel flag polled by long-running tools.

## Notable deviations from SPEC

Everything below is a deliberate, documented difference; the observable
behaviour (screens, transcript, JSONL) matches the contract.

1. **VMIN/VTIME for the lone-ESC window.** Bun exposes no termios API, so
   modes are set with `stty`. `VMIN=1, VTIME=0` is used for normal editing,
   but macOS reports `time` in 100 ms units, so the spec's 50 ms lone-`ESC`
   window cannot be expressed as `VTIME=5`. Instead the editor switches to
   `VMIN=0, VTIME=0` (a polling read) for the duration of an escape sequence
   and enforces the 50 ms gap itself with a deadline. The terminal is back in
   `VMIN=1, VTIME=0` before the next ordinary read.
2. **Terminal size.** `process.stdout.getWindowSize()` (a live
   `TIOCGWINSZ` ioctl) is read on every redraw; Bun has no `ioctl` binding.
3. **Idle timeout covers connecting.** Native `fetch` gives no separate
   connect timeout, so `TINYAGENT_IDLE_TIMEOUT` covers connect + headers +
   body, as the spec permits for runtimes that cannot time connect
   separately.
4. **`bash` output interleaving.** `stdout`/`stderr` are drained
   concurrently and concatenated in arrival order instead of being merged
   with `2>&1` inside the child; the tool result content is therefore not
   byte-identical to a shell's merged stream when a command interleaves the
   two heavily.
5. **Resume replay is abbreviated.** A resumed session reprints the status
   line, user turns, assistant text, tool *call* lines and delegate lines.
   Tool result lines are not replayed: the JSONL stores the result content
   but not the transcript summary, and recomputing `bash`'s summary from a
   truncated result would be wrong. (The reference tracks do the same.)
6. **SIGINT on the piped (non-TTY) idle read** cannot be handled while
   `readSync` is blocked; the handler prints a newline and exits `0` as soon
   as the read returns, which is the spec's documented fallback for runtimes
   that cannot run a handler during a blocking read.
7. **Ctrl-C at a TTY prompt** arrives as a key, never as a signal (raw mode
   clears `ISIG`), so the SIGINT handler only cancels during a turn.
8. **SIGINT is not re-checked for "ignored union"** at startup: Bun installs
   its own handler for `SIGINT`, which is enough for interactive and
   `--prompt` cancellation.
9. **Binary size** is ~62 MB: the Bun runtime is linked into the executable.
   Cold start to the prompt is ~20 ms, far inside the 300 ms budget.
