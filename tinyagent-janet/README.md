# tinyagent-janet

A **Janet** implementation of `tinyagent` conforming to [`SPECIFICATION.md`](../SPECIFICATION.md) (steps 1–8).

Ships as a **single 844 KB self-contained native executable** statically linked against `libjanet.a` (`clang` + `src/host.c`), with all Janet source files and `prompts/*.md` bundled at build time into `build/bundle.h`. Built-in **PEGs** (`peg/compile` / `peg/match`) handle JSON parsing, SSE line framing, ANSI CSI escape decoding, and `{{key}}` prompt rendering.

## Prerequisites

- **Janet 1.42+** (`brew install janet`, providing `/opt/homebrew/opt/janet/lib/libjanet.a` and `janet.h`)
- **`clang`** (Apple Clang / LLVM)
- **`curl`** on `PATH` (streaming HTTP/SSE)
- **`rg`** or **`grep`** on `PATH` (for the `grep` tool)

## Build & Run

```sh
just                 # list recipes (never builds)
just build           # debug build → ./tinyagent-janet
just build-release   # optimised build (-O2)
just dev [path]      # build and launch REPL in [path]
just install         # release build → $LOCAL_BIN/tinyagent-janet (default ~/.local/bin)
just uninstall       # remove installed binary
just clean           # remove build artefacts
```

From the repo root:

```sh
just janet                          # interactive REPL in cwd
just janet "summarize this repo"    # one headless --prompt turn
just tui janet                      # 15/15 TUI golden scenarios
just smoke janet                    # 25/25 live OpenAI + Anthropic checks
```

## Status

- **Steps 1–8**: ✅ Complete
- **TUI golden suite** (`scripts/tui-test janet`): **15 passed, 0 failed**
- **Live conformance suite** (`just smoke janet`): **25 passed, 0 failed**

## Architecture

| File | Role |
| ---- | ---- |
| `src/host.c` | Embeds `libjanet.a` + `build/bundle.h` and registers `ta/*` POSIX C functions (`termios`, `ioctl TIOCGWINSZ`, `poll`, `sigaction`, `fork`/`exec`/`setpgid`/`killpg`, `arc4random_buf`, `0700`/`0600` file I/O) |
| `src/util.janet` | 48-bit ms + 80-bit CSPRNG ULID, UUIDv4, `format-count`, `shorten-home`, UTF-8 decode/encode & spec display-width table |
| `src/json.janet` | Full JSON parser written as a single Janet PEG (`peg/compile`, with UTF-16 surrogate pairs) + recursive JSON encoder (`:null` distinct from `nil`) |
| `src/prompts.janet` | 10-line PEG `{{key}}` template renderer over build-time `embedded-prompts` |
| `src/session.janet` | Append-only JSONL (`0700`/`0600`, no `.meta.json`), `--resume <id\|last>`, derived token count, 30% safe buffer, Rules 0–4 repair |
| `src/term.janet` | TTY detection, SGR styling, one-line UTF-8 prompt editor with PEG CSI escape decoding, horizontal scroll with termination guards, 50 ms lone-ESC timeout, bracketed paste, history + draft |
| `src/tools.janet` | Declarative tool catalog, per-agent permissions, process-group `bash`/`grep`, `read`/`write`/`read_history`/`task_*` (archiving to `<session-dir>/archive/tasks-<ulid>.json`), `--resume` replay |
| `src/provider.janet` | OpenAI Chat Completions & Anthropic Messages builders (Rule 5 same-role merging), `curl -K -` streaming (auth on stdin, body in `0600` temp file), PEG SSE line classifier, `--debug-prompt` |
| `src/agent.janet` | 50-round-trip streaming agent loop + serial `delegate` |
| `src/main.janet` | CLI parser, env config resolution, lazy key validation, `--debug-prompt` / `--prompt` / REPL |

## Notable deviations from SPEC

- **POSIX C host**: Janet's core stdlib omits `termios`, `poll`, `sigaction`, and `setpgid`/`killpg`, so `src/host.c` registers those syscalls as `ta/*` C functions directly in the embedded `libjanet.a` binary.
- **HTTP/SSE transport**: Uses `curl -sS -N -i --connect-timeout 30 -K -` with auth headers piped on stdin and request JSON in a `0600` temp file deleted immediately after use.
