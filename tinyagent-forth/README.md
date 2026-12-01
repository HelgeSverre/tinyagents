# tinyagent-forth

A **Forth (`gforth`)** implementation of `tinyagent` conforming to [`SPECIFICATION.md`](../SPECIFICATION.md) (steps 1–8).

All application logic — dynamic byte buffers, hand-rolled JSON arena parser & emitter, ULID/UUIDv4 generator, UTF-8 display-width table, one-line terminal prompt editor with horizontal scroll & bracketed paste, append-only JSONL session store with Rules 0–4 repair, bitmask tool registry, OpenAI + Anthropic SSE streaming, 50-round-trip agent loop, and serial delegation — is written in **Gforth** (`src/*.fs`), bridged to OS syscalls via Gforth's `c-library` FFI (`src/posix_shim.c`). Prompts are embedded at build time as Forth `create ... c,` byte tables (`build/prompts_embedded.fs`).

## Prerequisites

- **Gforth 0.7.3+** (`brew install gforth`, with headers under `/opt/homebrew/include`)
- **`curl`** on `PATH` (streaming HTTP/SSE)
- **`rg`** or **`grep`** on `PATH` (for the `grep` tool)

## Build & Run

```sh
just                 # list recipes (never builds)
just build           # compile c-library shim, embed prompts, generate ./tinyagent-forth
just build-release   # release build
just dev [path]      # build and launch REPL in [path]
just install         # release build → $LOCAL_BIN/tinyagent-forth (default ~/.local/bin)
just uninstall       # remove installed binary
just clean           # remove build artefacts
```

From the repo root:

```sh
just forth                          # interactive REPL in cwd
just forth "summarize this repo"    # one headless --prompt turn
just tui forth                      # 15/15 TUI golden scenarios
just smoke forth                    # 25/25 live OpenAI + Anthropic checks
```

## Status

- **Steps 1–8**: ✅ Complete
- **TUI golden suite** (`scripts/tui-test forth`): **15 passed, 0 failed**
- **Live conformance suite** (`just smoke forth`): **25 passed, 0 failed**

## Architecture

| File | Role |
| ---- | ---- |
| `src/posix_shim.c` | Minimal POSIX C bridge (`termios`, `ioctl TIOCGWINSZ`, `poll`, `sigaction`, `fork`/`exec`/`setpgid`/`killpg`, `arc4random_buf`, `clock_gettime`, `0700`/`0600` file I/O) |
| `src/ffi.fs` | Gforth `c-library ta_posix` bindings compiled into `build/libcc/` (`libcc-path clear-path` so runtime is independent of `$HOME`) |
| `src/buf.fs` | Growable byte buffers (`ALLOCATE`/`RESIZE`/`FREE`) and string helpers |
| `src/util.fs` | 48-bit ms + 80-bit CSPRNG ULID, UUIDv4, `format-count`, `shorten-home`, UTF-8 decoder/encoder & spec display-width table |
| `src/json.fs` | Hand-rolled arena JSON parser (with UTF-16 surrogate pairs) and JSON string/object emitter |
| `src/prompts.fs` | Loads build-time `create ... c,` prompt byte tables (`build/prompts_embedded.fs`) + `{{key}}` template renderer |
| `src/session.fs` | Append-only JSONL (`0700`/`0600`, no `.meta.json`), `--resume <id\|last>`, derived token count, 30% safe buffer, Rules 0–4 repair |
| `src/term.fs` | TTY detection, SGR styling, one-line UTF-8 prompt editor (horizontal scroll with termination guards, CSI/SS3/Alt/Ctrl, 50 ms lone-ESC timeout, bracketed paste, history + draft) |
| `src/tools.fs` | Bitmask tool permission registry (`MASK_CODER`/`MASK_PLANNER`/`MASK_EXPLORER`), OpenAI/Anthropic schemas, process-group `bash`/`grep`, `read`/`write`/`read_history`/`task_*` with archiving, `--resume` replay |
| `src/provider.fs` | OpenAI Chat Completions & Anthropic Messages builders (with Rule 5 same-role merging), `curl -K -` streaming (auth on stdin, body in `0600` temp file), hand-rolled SSE parser, `--debug-prompt` |
| `src/agent.fs` | 50-round-trip streaming agent loop + serial `delegate` (with parent tool-call snapshotting) |
| `src/main.fs` | CLI parser, env config resolution, lazy key validation, `--debug-prompt` / `--prompt` / REPL |

## Notable deviations from SPEC

- **Single binary axiom**: Gforth 0.7.3's `gforth-fast` loads compiled `.fs` sources + the precompiled `build/libcc/ta_posix` shared library via a 2-line `tinyagent-forth` launcher script (`exec gforth-fast -m 64M .../src/main.fs -- "$@"`). Prompts are still embedded at build time as Forth `create ... c,` byte tables (zero runtime disk reads for `prompts/*.md`), and cold start is ~77 ms.
- **POSIX C bridge**: Gforth 0.7.3 has no stdlib `termios`, `poll`, `sigaction`, or `setpgid`/`killpg`, so OS syscalls live in `src/posix_shim.c` and are bound via Gforth's native `c-library` FFI (analogous to the Fortran and Haxe tracks' POSIX shims).
- **HTTP/SSE transport**: Uses `curl -sS -N -i --connect-timeout 30 -K -` with auth headers piped on stdin and request JSON in a `0600` temp file deleted immediately after use.
