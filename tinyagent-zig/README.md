# tinyagent-zig

Zig implementation of `tinyagent` conforming to [SPECIFICATION.md](SPECIFICATION.md) (steps 1–8).

Built with **Zig 0.16.0** (`aarch64-macos`), zero third-party Zig packages, linking libc (`-lc`) for POSIX terminal/process/signal primitives and shelling out to `curl` for streaming HTTP/SSE.

## Build & Run

Requires `zig` (0.16.0), `just`, `curl`, and optionally `rg` (ripgrep; falls back to `grep -Rn`).

```sh
just                 # list recipes (does not build)
just build           # debug build → ./tinyagent-zig
just build-release   # ReleaseFast build → ./tinyagent-zig
just dev [path]      # build and run interactively in [path]
just install         # release build → ~/.local/bin/tinyagent-zig
just uninstall       # remove installed binary
just clean           # remove zig-out/, .zig-cache/, ./tinyagent-zig
```

## Architecture

- `build.zig` — compiles `src/main.zig` with `-lc` and wires `prompts/{coder,planner,explorer}.md` as anonymous imports for comptime `@embedFile`.
- `src/c.zig` — thin `@cImport` / `std.c` wrapper for POSIX `termios`, `ioctl`, `poll`, `fork`/`execvp`/`setpgid`/`kill`/`waitpid`, `sigaction`, `mkstemp`, `arc4random_buf`, RFC 3339 UTC timestamps, 48-bit ULIDs, UUIDv4, and zero-fork `.git/HEAD` branch detection.
- `src/types.zig` — `AgentKind`, `ProviderKind`, `Config` env resolution, and `@embedFile` prompt constants.
- `src/render.zig` — cell-exact ANSI rendering, token formatting, and tool call/result summaries.
- `src/editor.zig` — raw-mode one-line prompt editor (UTF-8 display widths, horizontal scroll, history with draft preservation, bracketed paste, plain-line fallback when non-TTY).
- `src/session.zig` — lazy append-only JSONL log (`0700` dirs / `0600` files), `--resume` replay, per-agent safe-buffer & request repair, `read_history`, and `tasks-*.json` archiving.
- `src/tools.zig` — comptime tool registry (`bash`, `grep`, `read`, `write`, `read_history`, `task_*`, `delegate`) and process-group-managed subprocess execution.
- `src/provider.zig` — OpenAI Chat Completions and Anthropic Messages SSE streaming via `curl -sS -N -i --connect-timeout 30 -K -` with `0600` temp body file and per-chunk idle timeout.
- `src/agent.zig` — synchronous agent loop, prompt template rendering, 50 round-trip cap, and serial in-process `delegate`.
- `src/main.zig` — CLI flags (`--agent`, `--resume`, `--prompt`, `--debug-prompt`, `--help`) and REPL entrypoint.

## Notable deviations from SPEC

- **Optional `~/.tinyagent/config.toml` not implemented.** All configuration is read from environment variables (matching the v1 test contract).
- **HTTP transport via `curl -K -`.** Rather than bundling TLS/HTTP in Zig, requests shell out to `curl -sS -N -i --connect-timeout 30 -K -` with the API key passed on stdin and the JSON payload in a `0600` temp file unlinked immediately after exit. Idle timeouts are measured directly in the `poll()` loop on curl's stdout pipe.
- **No `thinking` block rendering.** Thinking deltas are not emitted to stdout (optional in SPEC).
- **Tool output is not echoed.** Matches SPEC §Terminal interaction ("the transcript shows the call line and the result line only").

## Measurements (`aarch64-macos`, Zig 0.16.0)

| Metric | Value |
| --- | --- |
| Source LOC (`src/*.zig`) | 5,060 (5,090 incl. `build.zig`) |
| Clean `just build-release` | 14.17 s |
| Release binary size (`ReleaseFast`) | 792 KiB (810,832 bytes) |
| Median cold start (`--help`, 20 runs) | 2.30 ms |
| `scripts/tui-test` | 15 passed, 0 failed |
| `scripts/smoke.sh full` | 25 passed, 0 failed |
