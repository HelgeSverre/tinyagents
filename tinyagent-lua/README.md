# tinyagent-lua

A **Lua 5.5** implementation of `tinyagent` conforming to [`SPECIFICATION.md`](SPECIFICATION.md) (steps 1–8).

Ships as a **single 359 KB self-contained native executable** statically linking `liblua.a` (`Lua 5.5.1`) with only `/usr/lib/libSystem.B.dylib` as a dynamic dependency. All Lua modules and `prompts/*.md` are embedded at build time into `build/bundle.h` and registered via `package.preload` so `require("...")` works directly from memory with accurate chunk names and stack traces.

## Prerequisites

- **Lua 5.5** (`liblua.a` + headers, e.g. Homebrew `lua` at `/opt/homebrew/opt/lua`; override with `LUA_PREFIX=...`)
- **`clang`** (Apple Xcode Command Line Tools)
- **`python3`** (build-time asset bundler)
- **`curl`** on `PATH` (streaming HTTP/SSE)
- **`rg`** or **`grep`** on `PATH` (for the `grep` tool)

## Build & Run

```sh
just                 # list recipes (never builds)
just build           # debug build → ./tinyagent-lua
just build-release   # optimised build (-O2)
just dev [path]      # build and launch REPL in [path]
just install         # release build → $LOCAL_BIN/tinyagent-lua (default ~/.local/bin)
just uninstall       # remove installed binary
just clean           # remove build artefacts
```

## Status

- **Steps 1–8**: Complete
- **TUI golden suite** (`scripts/tui-test tinyagent-lua`): **15 passed, 0 failed**
- **Live conformance suite** (`scripts/smoke.sh tinyagent-lua full`): **25 passed, 0 failed**
- **Release binary**: **359.1 KB** (367,760 bytes), **0.45 s** clean release build, **4.30 ms** median cold start (`--help`, 20 runs)

## Architecture

| File | LOC | Role |
| ---- | ---: | ---- |
| `src/host.c` | 831 | Embeds `liblua.a` + `build/bundle.h`, registers `package.preload` modules, `ta.prompts`, `ta.args`, and `ta.*` POSIX primitives (`termios`, `ioctl TIOCGWINSZ`, `poll`, `sigaction`, `fork`/`execvp`/`setpgid`/`killpg`, `arc4random_buf`, `clock_gettime`, `0700`/`0600` file I/O) |
| `src/util.lua` | 257 | 48-bit ms + 80-bit CSPRNG ULID (native 64-bit integer bitwise ops), UUIDv4, `format_count`, `shorten_home`, UTF-8 codepoint & display-width helpers, `git_branch` |
| `src/json.lua` | 258 | RFC 8259 JSON parser & encoder with `json.null` sentinel, `json.array`/`json.object` metatables (for unambiguous `[]` vs `{}`), and UTF-16 surrogate pair decoding |
| `src/prompts.lua` | 15 | `{{key}}` template renderer over `ta.prompts` |
| `src/session.lua` | 299 | Append-only JSONL (`0700`/`0600`, no `.meta.json`), `--resume <id\|last>`, derived token usage, 30% safe buffer, Rules 0–4 history repair |
| `src/term.lua` | 500 | TTY detection, SGR styling, one-line UTF-8 prompt editor (horizontal scroll with termination guards, CSI/SS3/Alt/Ctrl, 50 ms lone-ESC timeout, bracketed paste, history + draft), piped line reader |
| `src/tools.lua` | 821 | Declarative tool catalog & per-agent toolsets, process-group `bash`/`grep`, `read`/`write`/`read_history`/`task_*` (archiving prior task files to `<session-dir>/archive/`), `--resume` transcript replay |
| `src/provider.lua` | 675 | OpenAI Chat Completions & Anthropic Messages request builders (Rule 5 same-role merging), `curl -K -` streaming (auth on stdin, body in `0600` temp file), 120 s idle timeout, SSE parsers, `--debug-prompt` |
| `src/agent.lua` | 289 | 50-round-trip streaming agent loop + serial `delegate` |
| `src/main.lua` | 330 | CLI parser, env config resolution, lazy key validation, `--debug-prompt` / `--prompt` / REPL |

**Total**: 4,275 LOC (3,444 Lua + 831 C).

## Notable deviations from SPEC

- **POSIX C host**: Standard Lua 5.5 intentionally omits POSIX terminal, process-group, and signal APIs (`termios`, `ioctl TIOCGWINSZ`, `poll`, `sigaction`, `fork`/`execvp`/`setpgid`/`killpg`), so `src/host.c` exposes those syscalls under the global `ta` table inside the single statically linked binary.
- **HTTP/SSE transport**: Streams via `curl -sS -N -i --connect-timeout 30 -K -` with auth headers piped on stdin (never visible in `ps`) and the JSON request body stored in a `0600` temp file removed immediately after completion. Idle timeout (`TINYAGENT_IDLE_TIMEOUT`, default `120s`) is measured directly per received chunk in Lua via `poll_read` + `now_ms`.
