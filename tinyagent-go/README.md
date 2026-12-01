# tinyagent-go

A single-binary, zero-dependency **Go** implementation of [tinyagent](SPECIFICATION.md) (steps 1–8), built solely on the Go standard library (`go 1.27.1`, `darwin/arm64`).

## Prerequisites

- Go 1.27+ (`go version`)
- `just` (optional, for the standard recipe contract)
- `rg` (optional; `grep` tool falls back to `grep -R` if `rg` is missing)

No external Go modules are required (`go.mod` has zero dependencies).

## Build & Run

```bash
# List recipes (does not build)
just

# Debug build
just build

# Release build (-trimpath -ldflags="-s -w") -> ./tinyagent-go
just build-release

# Build and run in the current directory (or a target path)
just dev
just dev /path/to/repo

# Install to ~/.local/bin/tinyagent-go (or $LOCAL_BIN)
just install

# Uninstall
just uninstall

# Clean built binary
just clean
```

## Usage

```bash
# Interactive REPL (default agent: coder)
./tinyagent-go

# Start with a specific agent
./tinyagent-go --agent explorer
./tinyagent-go --agent planner

# Resume a session by ID, prefix, or 'last'
./tinyagent-go --resume last
./tinyagent-go --resume <ulid>

# Headless single turn (prints session path to stderr)
./tinyagent-go --prompt "Summarize this repo"

# Non-streaming debug prompt (prints raw JSON response to stderr, writes no session)
./tinyagent-go --debug-prompt "say ok"
```

## Architecture

Flat `package main` layout with 11 focused files:

| File | Responsibility |
| --- | --- |
| `main.go` | CLI flags, signal lifecycle, interactive REPL & `--prompt`/`--debug-prompt` entrypoints |
| `config.go` | Environment-variable resolution per agent, base URL normalization, lazy key validation |
| `prompts.go` | `//go:embed prompts/*.md` and template variable substitution |
| `ulid.go` | 48-bit ms ULID, UUIDv4 (`crypto/rand`), RFC 3339 UTC millisecond timestamps |
| `session.go` | Lazy JSONL persistence (`0700`/`0600`), resume loading, safe buffer + repair, `read_history` |
| `tasks.go` | Active task list (`sessions/<ulid>/tasks-<uuid>.json`), archiving, markdown rendering |
| `tools.go` | `Tool` registry, `bash` (process group isolation + timeout/cancel), `grep`, `read`, `write`, `read_history`, `task_*`, `delegate` |
| `provider.go` | `net/http` SSE streaming with 30s dial timeout + idle-timeout reader for `openai` & `anthropic` wire formats |
| `agent.go` | Synchronous agent loop, 50-round cap, in-process serial `delegate`, cancel/error semantics |
| `render.go` | TTY/NO_COLOR SGR formatting, status line, transcript summaries, resume replay |
| `editor.go` | Raw-mode one-line editor (`TIOCGETA`/`TIOCSETA`/`TIOCGWINSZ`/`Select`), UTF-8, horizontal scroll, bracketed paste, history |

## Notable deviations from SPEC

- **Platform target (`syscall` termios constants)**: `editor.go` uses Darwin `syscall.TIOCGETA`, `syscall.TIOCSETA`, `syscall.TIOCGWINSZ`, and `syscall.Select` directly to stay 100% stdlib-only with zero `golang.org/x/term` or cgo dependencies. Porting to Linux would only require swapping the ioctl constants (`TCGETS`/`TCSETS`) in a build-tagged file.
- **Optional `~/.tinyagent/config.toml`**: Not implemented in v1; all configuration is resolved from environment variables as specified in the core contract.
- **Startup warning when SIGINT is ignored on a TTY**: Go's `os/signal` handles `SIGINT` disposition transparently on interactive terminals without a separate startup warning.

## Metrics & Verification

Measured on `darwin/arm64` (`go 1.27.1`):

- **LOC (`*.go`)**: 4,323 lines across 11 files
- **Release build (`just build-release`)**: ~0.76 s
- **Release binary size**: 6.41 MB (6,725,362 bytes)
- **Cold start (`./tinyagent-go --help`, median of 20 runs)**: 4.38 ms
- **TUI suite (`scripts/tui-test`)**: 15 passed, 0 failed
- **Live smoke suite (`scripts/smoke.sh ... full`)**: 25 passed, 0 failed
