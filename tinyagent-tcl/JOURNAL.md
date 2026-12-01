# tinyagent-tcl — Implementation Journal

## Measurements

- **Toolchain**: macOS `Tcl.framework` (Tcl 8.5.9) + Apple Clang (zero Homebrew deps)
- **Source LOC**: **2,336** lines of Tcl (`src/*.tcl`, 9 files) + **583** lines of C host (`src/host.c`) = **2,919** total
  - `src/tools.tcl`: 468
  - `src/provider.tcl`: 458
  - `src/term.tcl`: 382
  - `src/session.tcl`: 251
  - `src/json.tcl`: 219
  - `src/util.tcl`: 213
  - `src/main.tcl`: 199
  - `src/agent.tcl`: 133
  - `src/prompts.tcl`: 13
  - `src/host.c`: 583
- **Build time**: `0.65 s` (`just build-release`, `-O2`)
- **Release binary size**: **134 KB** (single native binary linking system `-framework Tcl`)
- **Cold start**: **7.5 ms** median (`./tinyagent-tcl --help`, 20 runs; min 6.8 ms, max 147.2 ms)
- **Conformance**: **15/15** TUI golden scenarios (`scripts/tui-test tcl`), **25/25** live smoke checks (`just smoke tcl`)

## What was genuinely idiomatic in Tcl

1. **Everything-is-a-string meets typed JSON (`src/json.tcl`)**: Representing parsed JSON as tagged 2-element lists (`{null ""} {bool 1} {num 42} {str "hi"} {arr ...} {obj ...}`) kept Tcl's stringly-typed `dict` and `list` ergonomics while never confusing `"true"`, `1`, `""`, and `null` during round-trips.
2. **13-line `string map` prompt renderer (`src/prompts.tcl`)**: Tcl's built-in `string map` renders all `{{key}}` substitutions in a single pass, and hex-encoding `prompts/*.md` (`binary format H*` + `encoding convertfrom utf-8`) avoided every Tcl brace/bracket/dollar quoting edge case.
3. **Tiny binary + instant cold start**: Embedding `Tcl.framework` into a **134 KB** binary with **7.5 ms** cold start made it one of the smallest and fastest tracks in the repo, and all 15 TUI goldens passed on the very first run.

## What fought back

1. **Empty list on error in `lassign`**: When the explorer model called `read(".")` on a directory in smoke test `F`, `::ta::read_file_bytes` returned `{}` instead of `{0 ""}`, leaving `ok` as `""` and tripping `if {!$ok}` with `can't use empty string as operand of "!"`. Returning `{0 ""}` fixed it cleanly (taking live smoke from 24/25 to 25/25).
2. **UTF-8 bytes vs Tcl internal Unicode strings**: Tcl's `string length` counts UTF-16/Unicode characters rather than UTF-8 bytes, so all POSIX `write(2)` / `read(2)` / file-size / byte-truncation boundaries explicitly convert via `encoding convertto utf-8` / `encoding convertfrom utf-8`.
