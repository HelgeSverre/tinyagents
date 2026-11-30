# tinyagent-dart — Journal

## Result

This port aims for a stdlib-first Dart implementation of the full tinyagent v1 contract: inline-footer TUI, OpenAI Chat Completions and Anthropic Messages streaming clients, JSONL sessions, serial delegation, safe-buffer history access, and the seven built-in tools.

## Design choices

- **Stdlib-only runtime.** `dart:io`, `dart:convert`, `dart:async`, and AOT compilation via `dart compile exe` were enough for the full stack, so there is no package dependency surface.
- **Prompt embedding via source constants.** The shared `prompts/*.md` files stay in the repo, while the compiled binary uses embedded raw-string copies from `embedded_prompts.dart`.
- **Evented TUI instead of isolates.** Raw stdin bytes and `SIGWINCH` updates feed a lightweight event stream; long-running provider streams run as futures while the terminal keeps accepting Esc for cancellation.
- **One registry, context-aware runners.** All tools share one registry and receive an execution context carrying the session path, task path, delegate callback, emitter, and cancellation token.

## Expected rough edges

- ANSI footer behavior depends on terminal emulator quirks; the implementation sticks to the same save/restore + scroll-region pattern as the rest of the repo.
- Dart does not expose process-group management directly, so `bash` uses `setsid` when available and falls back to a plain shell spawn if needed.
- Safe-buffer accounting is deliberately approximate and based on serialized message size rather than true tokenizer output.

## 2026-11-30 — two wire formats, per-agent providers

- **Groq client removed.** The spec now has exactly two wire formats, `openai` and `anthropic`. `Provider` is a sealed class with one subclass per format; each owns its endpoint, headers, body builder and SSE decoder, and the shared streaming loop lives on the base class. `Delta` and `ContentBlock` became sealed hierarchies too, so the stream loop and the OpenAI message converter are exhaustive `switch`es with record patterns instead of `kind` enums.
- **Resolution is a pure function of the environment.** `resolveAgent(kind, env)` walks `TINYAGENT_<AGENT>_*` then `TINYAGENT_*`; the default model comes from a `switch` over `(provider, agent)` records. The roster is a lazy top-level `final`, forced once at startup so an unknown provider is exit 2 before anything else runs.
- **The log stays Anthropic-shaped.** Only the OpenAI body builder converts: tool results become one `tool` message each, `tool_use.input` turns into a JSON string. A coder on `openai` delegating to an explorer on `anthropic` worked first try, and so did resuming an Anthropic session on `gpt-6-luna` (`toolu_…` ids are fine as `tool_call_id`).
- **OpenAI sends `finish_reason` before usage.** With `include_usage` the usage arrives in a final chunk with empty `choices`, so the decoder remembers the finish reason and stops at `[DONE]`. The old Anthropic decoder had the same bug in a different spot: it stopped at `message_delta`, before reading that event's own output-token count. It now stops at `message_stop`.
- **Missing keys throw, they don't stream.** `Provider.stream` reads the key before handing off to the `async*` body, so `MissingKeyError` reaches the caller as an exception (exit 2) instead of being caught and turned into an `ErrorDelta`.
- **`bash` was broken on macOS.** It spawned `/usr/bin/env setsid ...` and relied on a spawn failure to fall back, but `env` always exists and simply exits 127. It now looks for a `setsid` binary first. Without one, a timeout stops the shell, kills its children, then kills the shell.
- Headless output dropped its ANSI colors: they are only emitted when stdout is a terminal.

## 2026-11-30 — plain REPL, process groups, log repair

- **The footer TUI is gone.** `tui.dart` (raw stdin, scroll region, redrawn footer) is deleted; `term.dart` is 33 lines of color gating and a status line. The REPL prints the status line, writes `> `, and blocks on `stdin.readLineSync()`. The blocking read is not laziness: dart:io's async `stdin` never reports EOF when stdin is a FIFO on macOS (it does on a pipe), so a REPL fed from a fifo hung forever after the writer closed. `readLineSync` is a plain `read(2)` and sees EOF.
- **SIGINT is watched only while a turn runs.** `ProcessSignal.sigint.watch()` is subscribed per turn and cancels the turn's `CancelToken`, which closes the `HttpClient` and kills the `bash` group. Cancelling the subscription restores the default disposition, so Ctrl-C at the idle prompt simply ends the process. Testing this from a non-interactive shell has a trap: background jobs start with SIGINT *ignored*, so the idle-exit check needs a launcher that resets it to default first.
- **`stdout.hasTerminal` lies on a fresh pty.** It wants a window size, so under `script(1)` it says false and color never turned on. `stdioType(stdout) == StdioType.terminal` is the real isatty check.
- **Process groups without `setpgid`.** Dart has no API for it, and `ProcessStartMode.detached` double-forks and loses the exit code. The `bash` tool now runs a four-line wrapper: `set -m` turns on job control, so `bash -c "$1" </dev/null 2>&1 &` leads a new group; the wrapper prints `$!` (the pgid) on its stderr and `wait`s. The command's stderr is merged into stdout, so the wrapper's stderr carries only the pgid. `Process.killPid(-pgid, …)` passes the negative pid straight to `kill(2)`, so timeout and cancel send SIGTERM to the group and SIGKILL 2 s later if the output pipe is still open. Checked: `sleep 30` and `bash -c 'sleep 31 & sleep 32'` with a 2 s timeout leave nothing behind, a `trap '' TERM` command with a 1 s timeout dies at 3 s (SIGKILL), and Ctrl-C mid-`sleep 30` kills it.
- **Nothing is written before the key check.** `SessionLog` no longer touches the disk until the first entry; `session_start` is written lazily with it. `--prompt` checks the keys of every provider any agent resolves to before that, the REPL on the first submit. A missing key leaves `~/.tinyagent` absent on a fresh `HOME`.
- **No more `.meta.json`.** Resume reads `cwd`, the last top-level agent and the latest usage from the JSONL (a fold that tracks delegate depth so a sub-agent's entries don't count), and `chdir`s to `cwd`. `--resume <unknown id>` is exit 2 instead of silently starting a new file.
- **Requests are rebuilt and repaired.** `buildMessages` follows the spec's five rules: delegate spans are skipped unless they belong to the agent being built, every `tool_use` gets its result (or a synthetic "interrupted" one), stray results vanish, duplicate call ids keep the first, consecutive same-role messages merge. A tool call and its results enter and leave the safe buffer as one unit, and the history manifest now reports the entries actually dropped instead of "everything but the last 30".
- Smaller fixes: 50-round-trip cap with `loop_cap` (was 24, `loop_limit`); `parent_call_id` on `delegate_start`, `from`/`to` on `delegate_end`; `Error: ` prefix on OpenAI error results; `--debug-prompt` budget 1024; timestamps are RFC 3339 with milliseconds (Dart's `toIso8601String` gives microseconds); `~/.tinyagent/sessions` is created 0700 via `chmod` (no Dart API for modes); unknown flags exit 2; `--batch` removed.
- LOC: 2,885 → 2,606.
