# tinyagent-v — Implementation Journal

## Measurements

- **Toolchain**: V 0.5.2 (`/opt/homebrew/bin/v`, arm64 macOS), stdlib-only (`x.json2`)
- **Source LOC**: **3,179** lines of V (`src/*.v`, 9 files) + **352** lines of C POSIX shim (`src/posix_shim.c`) = **3,531** total
  - `src/tools.v`: 751
  - `src/provider.v`: 712
  - `src/term.v`: 531
  - `src/session.v`: 302
  - `src/main.v`: 285
  - `src/agent.v`: 247
  - `src/util.v`: 246
  - `src/posix.v`: 88
  - `src/prompts.v`: 17
  - `src/posix_shim.c`: 352
- **Build time**: `6.69 s` (`just build-release`, `v -prod`)
- **Release binary size**: **628 KB** single native executable
- **Cold start**: **3.4 ms** median (`./tinyagent-v --help`, 20 runs; min 3.1 ms, max 136.1 ms)
- **Conformance**: **15/15** TUI golden scenarios (`scripts/tui-test v`), **25/25** live smoke checks (`just smoke v`) — both passed on the very first run!

## What was genuinely idiomatic in V

1. **Zero-ceremony compile-time prompt embedding (`src/prompts.v`)**: `$embed_file('../prompts/coder.md').to_string()` embeds all three prompts into the binary in 3 lines — the entire `prompts.v` module is 17 lines.
2. **Seamless `#flag` C interop (`src/posix.v`)**: Adding `#flag @VMODROOT/src/posix_shim.c` compiles and links the POSIX shim automatically as part of `v -o tinyagent-v src/`, with no Makefile or build script needed.
3. **Tiny binary + 3.4 ms cold start**: `v -prod` produced a 628 KB single binary that starts in 3.4 ms median and passed 15/15 TUI + 25/25 live smoke on the very first execution.

## What fought back

1. **V 0.5.2 C-codegen bug on `s.entries << entry.clone()`**: Inside `fn (mut s SessionState) append(mut entry map[string]json2.Any)`, calling `s.entries << entry.clone()` or `entry.move()` generated invalid C (`*builtin__map_clone(entry)` dereferencing a non-pointer struct). Copying into a fresh local map (`mut copy := map[string]json2.Any{}; for k, v in entry { copy[k] = v }; s.entries << copy`) worked around it cleanly.
2. **Pointer-valued map warnings**: Indexing `map[int]&PartialCall` emits warnings outside `unsafe` in V 0.5.2; switching to `map[int]int` indexing into `[]PartialCall` eliminated every warning and kept mutation clean.
