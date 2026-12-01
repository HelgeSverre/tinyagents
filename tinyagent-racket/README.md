# tinyagent-racket

Racket v9.3 (Chez Scheme / CS) implementation of `tinyagent` conforming to [SPECIFICATION.md](SPECIFICATION.md) (steps 1–8).

## Highlights

- **Zero external runtime dependencies**: built strictly on `#lang racket/base` and Racket's bundled collections (`json`, `ffi/unsafe`, `racket/random`, `racket/date`, `racket/port`, etc.).
- **Compile-time prompt embedding**: `src/prompts.rkt` defines a `define-syntax` macro (`embed-prompt`) that reads `prompts/{coder,planner,explorer}.md` at compile time and expands directly into string literals in the bytecode — zero runtime disk reads.
- **Native POSIX FFI + Racket ports**:
  - `ffi/unsafe` bindings for `isatty`, `kill` (process-group `SIGTERM`/`SIGKILL`), and variadic `ioctl` (`TIOCGWINSZ` with `#:varargs-after 2` for Apple Silicon ARM64 ABI correctness).
  - `sync/timeout` on input ports for both the 50 ms lone-ESC disambiguation in the raw-mode line editor and exact chunk-gap SSE idle timeouts.
  - `with-handlers ([exn:break? ...])` for clean SIGINT cancellation of in-flight streams and tool subprocesses.
  - `(parameterize ([subprocess-group-enabled #t]) ...)` for isolated process groups in the `bash` tool.

## Prerequisites

- **Racket v9.3 [cs]** (`racket`, `raco`).
  - If using Homebrew `minimal-racket`, install `compiler-lib` once so `raco exe` is available:
    ```bash
    raco pkg install --auto --batch compiler-lib
    ```
- `curl` (for HTTPS/SSE transport; API keys are passed via `-K -` stdin and never appear on the command line).
- `just` (optional, for the standard recipe contract).

## Build & Run

```bash
# List available recipes
just

# Build standalone binary (./tinyagent-racket)
just build-release

# Run interactively in current directory
./tinyagent-racket

# Install to ~/.local/bin/tinyagent-racket
just install
```

## CLI

```
tinyagent-racket [--agent <coder|planner|explorer>] [--resume <id|last>] [--prompt <text>] [--debug-prompt <text>] [-h|--help]
```

## Source Layout

| File | LOC | Responsibility |
| --- | ---: | --- |
| `src/main.rkt` | 243 | CLI parsing, TTY/piped REPL loops, commands |
| `src/agent.rkt` | 289 | Agent loop (50-round cap), delegation, transcript rendering & replay |
| `src/provider.rkt` | 501 | OpenAI & Anthropic wire formats, `curl -K -`, chunk-gap SSE parser |
| `src/tools.rkt` | 490 | Tool registry (`tool-def` struct), `bash`/`grep`/`read`/`write`/`read_history`/`task_*`/`delegate` |
| `src/terminal.rkt` | 471 | Raw-mode line editor, UTF-8 width, horizontal scroll, history, paste |
| `src/session.rkt` | 455 | Append-only JSONL log, history repair, safe buffer, provider conversion |
| `src/util.rkt` | 201 | FFI `isatty`/`kill`, ULID/UUID, RFC 3339 timestamps, token formatting, SGR |
| `src/tasks.rkt` | 123 | Session task files & archiving |
| `src/config.rkt` | 113 | Agent/provider/model resolution, key validation |
| `src/prompts.rkt` | 59 | Compile-time `embed-prompt` macro and template rendering |
| **Total** | **2,945** | |

## Measurements

Measured on macOS (Apple Silicon, Racket v9.3 [cs]):

- **LOC**: 2,945 (`src/*.rkt`)
- **Clean `just build-release` time**: 13.25 s
- **Binary size**: 12,121,885 bytes (~11.6 MiB)
- **Median cold start (`./tinyagent-racket --help`, 20 runs)**: 154.1 ms (min 145.9 ms, max 355.2 ms)
- **TUI suite (`scripts/tui-test`)**: 15 passed, 0 failed
- **Smoke suite (`scripts/smoke.sh ... full`)**: 25 passed, 0 failed

## Notable deviations from SPEC

- **No `~/.tinyagent/config.toml` parser**: all configuration is read from environment variables (optional in v1).
- **Standalone binary links against system `curl` and `stty`**: `curl -K -` provides TLS/HTTP2/SSE transport (with a `0600` temp file for the JSON body deleted in `dynamic-wind`, never putting keys on argv) and `stty -g` handles portable termios save/restore without platform-specific C struct layouts.
- **No startup warning when SIGINT is ignored**: Racket's runtime manages `SIGINT` as `exn:break`; automated tests reset SIGINT disposition as documented in the spec.
