# tinyagent-janet — Implementation Journal

## Measurements

- **Toolchain**: Janet 1.42.1 (`libjanet.a`, Homebrew arm64 macOS) + Apple Clang
- **Source LOC**: **1,888** lines of Janet (`src/*.janet`, 9 files) + **535** lines of C host/POSIX bridge (`src/host.c`) = **2,423** total
  - `src/provider.janet`: 385
  - `src/tools.janet`: 382
  - `src/term.janet`: 300
  - `src/session.janet`: 209
  - `src/util.janet`: 186
  - `src/main.janet`: 166
  - `src/agent.janet`: 130
  - `src/json.janet`: 120
  - `src/prompts.janet`: 10
  - `src/host.c`: 535
- **Build time**: `0.43 s` (`just build-release`, `-O2`)
- **Release binary size**: **844 KB** (true single self-contained native binary, statically linked against `libjanet.a`)
- **Cold start**: **8.7 ms** median (`./tinyagent-janet --help`, 20 runs; min 8.4 ms, max 137.2 ms)
- **Conformance**: **15/15** TUI golden scenarios (`scripts/tui-test janet`), **25/25** live smoke checks (`just smoke janet`)

## What was genuinely idiomatic in Janet

1. **PEGs (`peg/compile` / `peg/match`) everywhere**:
   - A complete RFC 8259 JSON parser (with UTF-16 surrogate pairs, numbers, booleans, `:null`, arrays, and tables) took **55 lines** in `src/json.janet`.
   - `{{key}}` system prompt rendering took **10 lines** in `src/prompts.janet`.
   - ANSI CSI escape decoding (`csi-peg`) and SSE line classification (`sse-line-peg`) each fit in ~10 lines of declarative grammar.
2. **Embedding `libjanet.a` into a true single binary**: Linking `src/host.c` + `build/bundle.h` + `libjanet.a` produced an **844 KB** standalone executable in **0.43 s** with an **8.7 ms** cold start — faster and smaller than most compiled languages, while keeping all application logic in a Lisp.
3. **First-run cleanliness**: All 15 TUI golden scenarios passed on the very first run with zero edits, and 23/25 live smoke checks passed on the first run.

## What fought back

1. **Octal literal syntax**: Janet uses radix literals (`8r600`, `8r644`) rather than `0o600`/`0o644` — caught at parse time on the first run.
2. **`(while ...)` ignores `(break val)`**: Unlike `(loop ...)`, Janet's `(while ...)` special form always evaluates to `nil` even when exited with `(break value)`. That caused `prompt-read-plain` to return `nil` on piped stdin (the only two failures on the first live smoke run: `N6` and `T4`), fixed cleanly by assigning a `var` before `(break)`.
