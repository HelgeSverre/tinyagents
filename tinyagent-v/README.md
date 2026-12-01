# tinyagent-v

A **V (Vlang)** implementation of `tinyagent` conforming to [`SPECIFICATION.md`](../SPECIFICATION.md) (steps 1–8).

Ships as a **single 628 KB native executable** compiled with `v -prod` (zero external VPM packages), using V's compile-time `$embed_file` for `prompts/*.md`, `x.json2` for JSON, and direct C interop (`#flag @VMODROOT/src/posix_shim.c`) for POSIX terminal/process-group syscalls.

## Prerequisites

- **V 0.5.2+** (`brew install vlang`)
- **`curl`** on `PATH` (streaming HTTP/SSE)
- **`rg`** or **`grep`** on `PATH` (for the `grep` tool)

## Build & Run

```sh
just                 # list recipes (never builds)
just build           # debug build → ./tinyagent-v
just build-release   # optimised build (v -prod)
just dev [path]      # build and launch REPL in [path]
just install         # release build → $LOCAL_BIN/tinyagent-v (default ~/.local/bin)
just uninstall       # remove installed binary
just clean           # remove build artefacts
```

From the repo root:

```sh
just v                          # interactive REPL in cwd
just v "summarize this repo"    # one headless --prompt turn
just tui v                      # 15/15 TUI golden scenarios
just smoke v                    # 25/25 live OpenAI + Anthropic checks
```

## Status

- **Steps 1–8**: ✅ Complete
- **TUI golden suite** (`scripts/tui-test v`): **15 passed, 0 failed**
- **Live conformance suite** (`just smoke v`): **25 passed, 0 failed**

## Architecture

| File | Role |
| ---- | ---- |
| `src/posix_shim.c` & `src/posix.v` | Minimal C POSIX bridge linked via `#flag @VMODROOT/src/posix_shim.c` (`termios`, `TIOCGWINSZ`, `poll`, `sigaction`, `fork`/`execvp`/`setpgid`/`killpg`, `arc4random_buf`, `0700`/`0600` file I/O) |
| `src/util.v` | 48-bit ms + 80-bit CSPRNG ULID, UUIDv4, `format_count`, `shorten_home`, UTF-8 rune display-width table, `x.json2` safe accessors |
| `src/prompts.v` | Compile-time `$embed_file('../prompts/{coder,planner,explorer}.md')` + `{{key}}` template renderer |
| `src/session.v` | Append-only JSONL (`0700`/`0600`, no `.meta.json`), `--resume <id\|last>`, derived token count, 30% safe buffer, Rules 0–4 repair |
| `src/term.v` | TTY detection, SGR styling, one-line UTF-8 prompt editor (horizontal scroll with termination guards, CSI/SS3/Alt/Ctrl, 50 ms lone-ESC timeout, bracketed paste, history + draft) |
| `src/tools.v` | Declarative tool catalog, per-agent permissions, process-group `bash`/`grep`, `read`/`write`/`read_history`/`task_*` (archiving to `<session-dir>/archive/tasks-<ulid>.json`), `--resume` replay |
| `src/provider.v` | OpenAI Chat Completions & Anthropic Messages builders (Rule 5 same-role merging), `curl -K -` streaming (auth on stdin, body in `0600` temp file), SSE parser, `--debug-prompt` |
| `src/agent.v` | 50-round-trip streaming agent loop + serial `delegate` |
| `src/main.v` | CLI parser, env config resolution, lazy key validation, `--debug-prompt` / `--prompt` / REPL |

## Notable deviations from SPEC

- **POSIX C shim**: V's `os` module omits `termios`, `poll`, `sigaction`, and `setpgid`/`killpg`, so `src/posix_shim.c` provides those syscalls directly via V's `#flag` C interop.
- **HTTP/SSE transport**: Uses `curl -sS -N -i --connect-timeout 30 -K -` with auth headers piped on stdin and request JSON in a `0600` temp file deleted immediately after use.
