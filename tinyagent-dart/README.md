# tinyagent-dart

Dart 3.11 implementation of tinyagent — a minimal AI coding agent.

See `../SPECIFICATION.md` for the shared architecture.

## Status

Complete: steps 1–8, and the shared smoke test (`scripts/smoke.sh <bin> full`) passes 25/25 against real OpenAI and Anthropic; `scripts/tui-test` passes 12/15 (the other three are harness/golden problems, see JOURNAL 2026-11-30).

| Step | Feature                                    | Status |
| ---- | ------------------------------------------ | ------ |
| 1    | Hello REPL (line editor + status line)     | done   |
| 2    | Provider client (`openai`, non-streaming)  | done   |
| 3    | SSE streaming, Ctrl-C (SIGINT) cancel      | done   |
| 4    | JSONL session log + `--resume`             | done   |
| 5    | Tools: `read` / `write` / `bash` / `grep`  | done   |
| 6    | Agent loop (tool_use → execute → continue) | done   |
| 7    | `anthropic` wire format + `delegate`       | done   |
| 8    | `read_history` + safe buffer + planner     | done   |

## Toolchain

- Dart SDK 3.11+
- No third-party package dependencies
- `rg` on `$PATH` for the `grep` tool; falls back to `grep -R`

## Build

```sh
just build          # debug AOT binary at ./build/debug/tinyagent-dart
just build-release  # optimized AOT binary at ./build/release/tinyagent-dart
just install        # copy to ~/.local/bin/tinyagent-dart
```

## Run

```sh
tinyagent-dart
tinyagent-dart --agent planner          # the session's agent, for its whole life
tinyagent-dart --resume last
tinyagent-dart --resume 01K...Z
tinyagent-dart --debug-prompt "hello"
tinyagent-dart --prompt "create /tmp/x with hi" [--agent explorer]
tinyagent-dart --resume last --prompt "what file did you create?"
```

Unknown flags and stray arguments exit 2, as does `--resume` with no matching session and `--resume` with an `--agent` other than the session's own. `--resume` continues with the session's agent and `chdir`s into its `session_start.cwd` (warning and staying put when that directory is gone). `--prompt` exits 0 on `end_turn`, 1 on any other ending (provider error, `max_tokens`, `loop_cap` after 50 round-trips, cancel), 2 on a missing key.

### Interactive

The status line (`cwd · agent · model · used/budget`, `used` = in+out of the session agent's latest reply) is the first line printed, then the `> ` prompt. Output follows SPECIFICATION.md → Terminal interaction cell for cell: transcript lines, SGR colors (only when stdout is a TTY and `NO_COLOR` is unset or empty), a status line after every turn that reached a provider. Tool output is not echoed; `--resume` replays the log in the same format.

When stdin and stdout are both terminals, input goes through the built-in prompt line editor (`lib/src/line_editor.dart`): UTF-8 aware editing on one horizontally scrolled row, the spec's key table (arrows, Home/End, word moves, Ctrl-U/K/W, history on Up/Down, bracketed paste, Ctrl-L), Ctrl-C clears the line, Ctrl-D on an empty line exits 0. Otherwise (pipes, the smoke test) lines are read plainly with a blocking `readLineSync`.

Raw mode is set with `stty -f /dev/tty` (`-F` on Linux): `stty -g` saves the settings, then `-icanon -echo -isig -iexten -ixon -icrnl -brkint opost min 1 time 0`. dart:io's `stdin.lineMode` / `echoMode` cannot clear ISIG, IXON or ICRNL. The saved settings come back, with bracketed paste off, before every turn, on Ctrl-D, `/exit`, `/quit`, a fatal error (zone guard), SIGTERM (exit 143) and SIGHUP (exit 129).

- Ctrl-C while a request or tool runs (cooked mode, SIGINT): cancel it, kill the `bash` process group, print `[cancelled]`
- Ctrl-C at the prompt: a key; discards the line (`^C`), never exits. Without a TTY, SIGINT at the idle read exits 0
- Ctrl-D on an empty line, `/exit`, `/quit`: exit 0
- `/help` prints `/help`, `/exit`, `/quit`; any other `/…` prints `unknown command: /…  (try /help)` and sends nothing

## Environment

Two wire formats, `openai` (Chat Completions, default) and `anthropic` (Messages). Anything else that speaks one of them (Groq, OpenRouter, Ollama, ...) is reached through its base URL.

| Variable                                     | Default                     |
| -------------------------------------------- | --------------------------- |
| `TINYAGENT_PROVIDER`                         | `openai`                    |
| `TINYAGENT_MODEL`                            | provider default per agent  |
| `TINYAGENT_<EXPLORER\|PLANNER\|CODER>_PROVIDER` | `TINYAGENT_PROVIDER`        |
| `TINYAGENT_<EXPLORER\|PLANNER\|CODER>_MODEL`    | `TINYAGENT_MODEL`           |
| `OPENAI_API_KEY` / `ANTHROPIC_API_KEY`       | none; checked for every resolved provider before the first request and before anything is written, exit 2 if missing |
| `OPENAI_BASE_URL`                            | `https://api.openai.com/v1` |
| `ANTHROPIC_BASE_URL`                         | `https://api.anthropic.com` |
| `OPENAI_REASONING_EFFORT`                    | `none`; set empty to omit the field |
| `TINYAGENT_CONTEXT_WINDOW`                   | `1000000`                   |
| `TINYAGENT_IDLE_TIMEOUT`                     | `120` (seconds with no stream bytes before the request is aborted) |

Provider defaults: `openai` runs `gpt-6-luna` for all three agents; `anthropic` runs `claude-haiku-5-5` for explorer and `claude-opus-5-5` for planner and coder. `just` recipes load the repo-root `.env`.

## Layout

```text
bin/tinyagent.dart     sealed Cli parse, --prompt / --debug-prompt, REPL (editor or plain input)
lib/src/loop.dart      request rebuild + repair, safe buffer, stream loop, agent turn
lib/src/transcript.dart transcript lines: tool call/result summaries, line counting
lib/src/core.dart      core types, content blocks, ULID, timestamps, truncation
lib/src/session.dart   JSONL session log (lazy create, resume derived from the log)
lib/src/providers.dart sealed Provider (openai / anthropic), Delta, SSE decoders
lib/src/tools.dart     tool registry + all seven tools (bash in its own process group)
lib/src/term.dart      SGR styles, status line, Console (fresh-line tracking), stty raw mode
lib/src/line_editor.dart sealed KeyAction, byte decoder, display width, prompt line editor
lib/src/agents.dart    per-agent provider/model resolution, key check, prompt rendering
lib/src/embedded_prompts.dart  GENERATED from prompts/*.md by tool/embed_prompts.dart
tool/embed_prompts.dart regenerates the embedded prompts; `just build` runs it first
prompts/*.md           shared prompt sources
```

## Notable deviations from SPEC

- Repair rule 5 (merge consecutive same-role messages, results first) runs for both providers, not only Anthropic; the OpenAI converter then splits the merged message back into `tool` messages followed by user text, so the wire result is the same.
- No startup warning when SIGINT is inherited as ignored: dart:io cannot query a signal's disposition.
- Submitting an empty line or a command (`/help`, unknown `/…`) keeps the terminal raw instead of restoring it and re-entering raw mode: with `stty` costing a process spawn each way, keys typed in that gap would be echoed and line-buffered by the kernel. Turns and every exit path restore it as specified; nothing visible differs.
- Raw mode goes through the `stty` binary (two spawns per prompt, a few ms each), not `tcsetattr`: dart:io has no termios API, and `dart:ffi` would need per-OS struct layouts.
- A `kill -INT` that arrives while the editor is active acts as the Ctrl-C key (with ISIG off, the terminal itself never sends one).
- The idle timeout also covers the wait for response headers, not only the gap between body bytes: both are "no bytes received".
- `task_list` output starts with a `# <title>` line before the `- [ ] t1 text` items; the same text is the system prompt's task snapshot.
- `bash` logs written before 2026-11-30 end in `[exit=N]`; the transcript replay still reads that form.
