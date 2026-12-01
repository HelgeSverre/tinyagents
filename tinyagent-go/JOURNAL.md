# tinyagent-go — Implementation Journal

## Overview

`tinyagent-go` implements the full `tinyagent` specification (steps 1–8) in pure Go (`go 1.27.1`, `darwin/arm64`) with **zero external dependencies** in `go.mod`. Both verification suites passed 100% on the first run (`tui-test`: 15/15, `smoke.sh full`: 25/25).

## Key Design Decisions

### 1. Zero-Dependency Stdlib Everything
Go's standard library covered every requirement cleanly without pulling in third-party packages:
- `//go:embed prompts/*.md` embeds the three agent system prompts directly into the binary at compile time.
- `net/http` + `net.Dialer{Timeout: 30 * time.Second}` handles TLS and connection timeouts natively without shelling out to `curl` or risking API keys in `ps`.
- `crypto/rand` drives both 48-bit-timestamp Crockford Base32 ULIDs and RFC 4122 UUIDv4s.
- `syscall` (`TIOCGETA`, `TIOCSETA`, `TIOCGWINSZ`, `Select`, `Setpgid`, `Kill(-pgid, ...)`) handles both the raw-mode terminal editor and process-group teardown for `bash` without cgo or `x/term`.

### 2. Idle-Timeout Streaming & Instant Cancellation
Streaming SSE responses wrap `resp.Body` in an `idleTimeoutReader` backed by `time.AfterFunc`:
- Every `Read` returning `n > 0` resets the idle timer (`TINYAGENT_IDLE_TIMEOUT`, default `120s`).
- If the server stalls mid-stream, the timer flips an `atomic.Bool`, cancels the request context, and closes `resp.Body`, surfacing `error: no data from <provider> for <N>s`.
- `context.AfterFunc(ctx, func() { _ = resp.Body.Close() })` guarantees that Ctrl-C (`SIGINT`) unblocks `bufio.Scanner.Scan()` immediately without waiting for the next TCP packet.

### 3. Process-Group Isolation for `bash`
Each `bash -c <command>` invocation runs with `Stdin = nil` (Go binds `/dev/null`), `SysProcAttr{Setpgid: true}`, and a single shared pipe for stdout+stderr drained by a dedicated goroutine so child processes can never deadlock on a full 64 KB pipe buffer. On timeout or `SIGINT`, the entire process group receives `SIGTERM`, followed by `SIGKILL` after 2 seconds if still alive.

### 4. Polymorphic JSONL Entries
Because `message.content` is an array of `ContentBlock` objects while `tool_result.content` is a string — and `session_start.git_branch` must serialize explicitly as `null` outside a git repository — `Entry` implements custom `MarshalJSON` and `UnmarshalEntry` functions while keeping the rest of the codebase strongly typed.

### 5. Raw-Mode Line Editor Without Goroutine Leaks
To handle the 50 ms lone-`ESC` timeout without leaving a background goroutine blocked on `os.Stdin` when switching back to cooked mode for a turn, `LineEditor.readByteTimeout` uses `syscall.Select` directly on fd 0. Switching between raw mode (prompt) and cooked mode with `ECHOCTL` cleared (active turn) is completely synchronous and deterministic.

## Benchmarks & Measurements

Environment: `darwin/arm64`, `go version go1.27.1`.

| Metric | Result |
| --- | --- |
| Source LOC (`*.go`) | 4,323 lines (11 files) |
| External dependencies | 0 |
| `just build-release` | 0.761 s |
| Release binary size (`-trimpath -ldflags="-s -w"`) | 6,725,362 bytes (6.41 MB) |
| Cold start (`./tinyagent-go --help`, 20 runs) | 4.38 ms median (4.03 ms min) |
| `scripts/tui-test` | 15 passed, 0 failed |
| `scripts/smoke.sh ... full` | 25 passed, 0 failed |

## Tradeoffs & Reflections

- **Binary size vs. zero-dep ergonomics**: At 6.41 MB stripped, the Go binary is larger than C/Nim/Zig tracks because it statically links Go's runtime, GC, and full `crypto/tls` + `net/http` stack. In return, release builds take ~0.76 s, cold start is 4.4 ms, and there are zero runtime or shared-library dependencies (not even OpenSSL).
- **Concurrency ergonomics**: Go's `context.Context` + `os/signal.Notify` + goroutines made streaming cancellation, idle-timeout aborts, and `bash` stdout/stderr draining + process-group timeout handling remarkably clean and race-free.
