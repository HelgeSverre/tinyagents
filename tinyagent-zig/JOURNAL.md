# tinyagent-zig — Implementation Journal

## Summary

Implemented the complete Zig track (`tinyagent-zig/`) in Zig 0.16.0 (`aarch64-macos`) covering steps 1–8 of `SPECIFICATION.md`. Both conformance suites passed 100% on the first run (`scripts/tui-test`: 15/15; `scripts/smoke.sh full`: 25/25).

## Toolchain & Zig 0.16.0 Notes

Zig 0.16.0 introduced several notable standard library shifts that shaped the implementation:

- **Entrypoint & allocators**: `pub fn main(init: std.process.Init) !void` supplies `init.gpa` and `init.minimal.args` directly without manually setting up a `GeneralPurposeAllocator`.
- **Unmanaged `ArrayList` & `std.Io.Writer.Allocating`**: `std.ArrayList(T) = .empty` with explicit `alloc` passed to mutating methods, and `std.Io.Writer.Allocating` paired with `{f}` and `std.json.fmt(value, .{})` for clean JSON string/value escaping.
- **`std.mem.trimRight` → `std.mem.trimEnd`**: renamed in 0.16.
- **Comptime prompt embedding**: `build.zig` registers `prompts/{coder,planner,explorer}.md` via `root_mod.addAnonymousImport(...)`, allowing `src/types.zig` to use `@embedFile("prompts/coder.md")` directly with zero runtime disk reads.
- **Signals on `aarch64-macos`**: `@cImport` cannot translate macOS's `SIG_IGN` macro (`((void (*)(int))1)`), and `aarch64` rejects `@ptrFromInt(1)` for aligned function pointers. Using `std.c.sigaction`, `std.c.SIG` (typed enum), and `std.c.SIG.IGN` solved this cleanly.
- **Recursive inferred error sets**: `agent.runAgentLoop` ↔ `agent.handleDelegate` form a mutual recursion cycle; annotating `runAgentLoop` with `anyerror!LoopResult` broke the inference loop cleanly.

## Design Choices & Tradeoffs

- **Linking libc (`-lc`)**: Using `@cImport` for `termios`, `ioctl(TIOCGWINSZ)`, `poll`, `fork`/`execvp`/`setpgid`/`kill`/`waitpid`, `mkstemp`, and `arc4random_buf` kept POSIX process-group cleanup, raw-mode editing, and non-blocking stream cancellation concise and rock-solid.
- **`curl -K -` + `0600` temp file**: Avoids TLS/HTTP2 complexity and keeps API keys out of `ps`. Running `curl` in its own process group (`setpgid`) and polling its stdout pipe gives exact per-chunk idle timeout enforcement (`TINYAGENT_IDLE_TIMEOUT`) and immediate Ctrl-C cancellation.
- **Zero-fork git branch detection**: Walking up parent directories to read `.git/HEAD` avoids spawning `git` at startup, keeping median cold start at **2.30 ms**.

## Metrics

- **LOC**: 5,060 (`src/*.zig`), 5,090 including `build.zig`
  - `src/session.zig`: 1,270
  - `src/provider.zig`: 1,001
  - `src/tools.zig`: 562
  - `src/editor.zig`: 539
  - `src/c.zig`: 438
  - `src/render.zig`: 362
  - `src/agent.zig`: 353
  - `src/main.zig`: 271
  - `src/types.zig`: 264
  - `build.zig`: 30
- **Clean release build (`just build-release`, `ReleaseFast`)**: 14.17 s
- **Release binary size**: 792 KiB (810,832 bytes)
- **Cold start (`./tinyagent-zig --help`, 20 runs)**: median 2.30 ms (min 2.21 ms, max 2.77 ms)
- **Verification**:
  - `scripts/tui-test`: **15 passed, 0 failed**
  - `scripts/smoke.sh full`: **25 passed, 0 failed**
