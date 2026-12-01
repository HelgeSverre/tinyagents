# tinyagent-tcl

A **Tcl** implementation of `tinyagent` conforming to [`SPECIFICATION.md`](../SPECIFICATION.md) (steps 1–8).

Ships as a **single 134 KB native executable** linking macOS's built-in `-framework Tcl` (`Tcl 8.5`), with all Tcl source files and `prompts/*.md` bundled at build time into `build/bundle.h`. Zero third-party packages, zero Homebrew dependencies.

## Prerequisites

- **macOS `Tcl.framework`** + **`clang`** (Xcode Command Line Tools)
- **`curl`** on `PATH` (streaming HTTP/SSE)
- **`rg`** or **`grep`** on `PATH` (for the `grep` tool)

## Build & Run

```sh
just                 # list recipes (never builds)
just build           # debug build → ./tinyagent-tcl
just build-release   # optimised build (-O2)
just dev [path]      # build and launch REPL in [path]
just install         # release build → $LOCAL_BIN/tinyagent-tcl (default ~/.local/bin)
just uninstall       # remove installed binary
just clean           # remove build artefacts
```

From the repo root:

```sh
just tcl                          # interactive REPL in cwd
just tcl "summarize this repo"    # one headless --prompt turn
just tui tcl                      # 15/15 TUI golden scenarios
just smoke tcl                    # 25/25 live OpenAI + Anthropic checks
```

## Status

- **Steps 1–8**: ✅ Complete
- **TUI golden suite** (`scripts/tui-test tcl`): **15 passed, 0 failed**
- **Live conformance suite** (`just smoke tcl`): **25 passed, 0 failed**

## Architecture

| File | Role |
| ---- | ---- |
| `src/host.c` | Embeds `-framework Tcl` + `build/bundle.h` and registers `::ta::*` POSIX commands (`termios`, `ioctl TIOCGWINSZ`, `poll`, `sigaction`, `fork`/`exec`/`setpgid`/`killpg`, `arc4random_buf`, `0700`/`0600` file I/O) |
| `src/util.tcl` | 48-bit ms + 80-bit CSPRNG ULID, UUIDv4, `format_count`, `shorten_home`, UTF-8 byte/codepoint helpers & spec display-width table |
| `src/json.tcl` | Typed recursive-descent JSON parser & encoder using tagged `[list type value]` pairs (`null`/`bool`/`num`/`str`/`arr`/`obj`) so JSON types stay distinct in "everything is a string" Tcl |
| `src/prompts.tcl` | 13-line `string map` `{{key}}` template renderer over hex-embedded `::ta::embedded_prompts` |
| `src/session.tcl` | Append-only JSONL (`0700`/`0600`, no `.meta.json`), `--resume <id\|last>`, derived token count, 30% safe buffer, Rules 0–4 repair |
| `src/term.tcl` | TTY detection, SGR styling, one-line UTF-8 prompt editor (horizontal scroll with termination guards, CSI/SS3/Alt/Ctrl, 50 ms lone-ESC timeout, bracketed paste, history + draft) |
| `src/tools.tcl` | Declarative tool catalog, per-agent permissions, process-group `bash`/`grep`, `read`/`write`/`read_history`/`task_*` (archiving to `<session-dir>/archive/tasks-<ulid>.json`), `--resume` replay |
| `src/provider.tcl` | OpenAI Chat Completions & Anthropic Messages builders (Rule 5 same-role merging), `curl -K -` streaming (auth on stdin, body in `0600` temp file), SSE parser, `--debug-prompt` |
| `src/agent.tcl` | 50-round-trip streaming agent loop + serial `delegate` |
| `src/main.tcl` | CLI parser, env config resolution, lazy key validation, `--debug-prompt` / `--prompt` / REPL |

## Notable deviations from SPEC

- **POSIX C host**: Tcl's core omits `termios`, `poll`, `sigaction`, and `setpgid`/`killpg`, so `src/host.c` registers those syscalls as `::ta::*` commands directly in the embedded `-framework Tcl` binary.
- **HTTP/SSE transport**: Uses `curl -sS -N -i --connect-timeout 30 -K -` with auth headers piped on stdin and request JSON in a `0600` temp file deleted immediately after use.
