# tinyagent-fortran — Journal

Notes from implementing `tinyagent` in **modern Fortran (2018/2023)** with `gfortran 16.2.0` against `SPECIFICATION.md`.

## Measurements

| Metric | Value |
| --- | --- |
| Fortran source LOC (`src/*.f90`, excl. generated prompts) | 5,727 total / 5,218 non-blank non-comment |
| POSIX C ABI shim (`src/posix_shim.c`) | 492 total / 443 non-blank non-comment |
| Third-party dependencies | 0 (`gfortran` + system `curl` + `rg`/`grep`) |
| Debug build (`gfortran -g -O0`) | 3.16 s |
| Release build (`gfortran -O2`) | 5.93 s |
| Release binary size (arm64 macOS) | **338 KB** |
| Cold start (`--help`, 20 runs) | **3.16 ms** median (2.96 ms min) |
| TUI golden suite (`scripts/tui-test`) | **15/15** passed on first run |
| Live conformance (`scripts/smoke.sh full`) | **25/25** passed on first run |

### LOC by file

| File | Total lines | Code lines | Role |
| --- | ---: | ---: | --- |
| `src/mod_tools.f90` | 1,125 | 1,030 | 2D `TOOL_ALLOWED` matrix, prompt rendering, replay, subprocesses, all 7 tools |
| `src/mod_provider.f90` | 858 | 790 | OpenAI + Anthropic payload builders, `curl -K -` pipe runner, SSE parsers |
| `src/mod_session.f90` | 789 | 730 | Append-only JSONL log, `--resume` discovery, 30% safe buffer, request repair |
| `src/mod_term.f90` | 691 | 629 | SGR rendering + array-sliced UTF-8 raw-mode prompt editor |
| `src/mod_util.f90` | 599 | 560 | `str_buf`, `elemental rune_width`, UTF-8 codec, 64-bit ULID/UUID, RFC3339 |
| `src/mod_json.f90` | 530 | 506 | Flat index-arena recursive-descent JSON parser & serializer |
| `src/posix_shim.c` | 492 | 443 | Portable POSIX ABI bridge (`termios`, `ioctl`, `sigaction`, `fork`/`pipe`/`poll`, `stat`) |
| `src/main.f90` | 337 | 296 | CLI flags, env config, lazy key validation, REPL / `--prompt` / `--debug-prompt` |
| `src/mod_posix.f90` | 318 | 271 | `iso_c_binding` interfaces + Fortran string/file/env wrappers |
| `src/mod_agent.f90` | 244 | 207 | 50-round-trip streaming agent loop + serial `delegate` |
| `src/mod_types.f90` | 236 | 199 | Derived types & integer-indexed agent/provider enums |

## What was surprisingly idiomatic in Fortran

- **`elemental` display width + whole-array `sum()`.** Making `rune_width(cp)` an `elemental integer function` meant the spec's horizontal-scroll width calculation literally became one expression:
  ```fortran
  do while (start_i < pos)
    if (p_w + sum(rune_width(buf(start_i+1:pos))) < cols) exit
    start_i = start_i + 1
  end do
  ```
- **Array slicing for line editing.** Holding the active prompt buffer as `integer(int32), allocatable :: buf(:)` made insertion (`buf = [buf(1:pos), cp, buf(pos+1:n)]`), Backspace (`buf = [buf(1:pos-1), buf(pos+1:n)]`), Ctrl-U (`buf = buf(pos+1:n)`), and Ctrl-K (`buf = buf(1:pos)`) one-liners with automatic reallocation on assignment.
- **Flat index-arena JSON parser (`type(json_doc)`).** Instead of fighting Fortran pointers for recursive JSON trees, `mod_json.f90` allocates all nodes in a single flat `nodes(:)` array linked by integer indices (`first_child`, `next_sibling`). When a `type(json_doc)` leaves scope, Fortran 2003+ automatically deallocates every allocatable component — zero manual `destroy_json` calls, zero leaks.
- **2D logical tool capability matrix.** `logical, parameter :: TOOL_ALLOWED(N_TOOLS, 3) = reshape([...], [N_TOOLS, 3])` replaces a pile of `if/else` allowlists with a compile-time 2D boolean matrix indexed directly by `(tool_idx, agent_kind)`.
- **Tiny binary & fast startup.** At **338 KB** (`-O2`) and **3.16 ms** cold start, Fortran produced a smaller executable than Odin (473 KB) while clearing every single axiom.
- **Zero-bug first run.** All 11 `.f90` modules compiled on the first pass with zero warnings and passed 15/15 TUI goldens and 25/25 live OpenAI + Anthropic smoke checks immediately.

## What fought back

1. **Variadic C ABI on Apple Silicon arm64.** Calling variadic POSIX functions like `ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws)` or 3-argument `open()` directly through non-variadic `bind(c)` Fortran interfaces is unsafe on arm64 macOS (variadic arguments pass on the stack, not in registers), and `struct termios`/`struct stat`/`struct sigaction` layouts vary across OSes. A ~490-line `src/posix_shim.c` (compiled by `gfortran` itself) solved this cleanly and portably.
2. **macOS header feature-test macros.** Defining `_POSIX_C_SOURCE 200809L` on macOS hid `st_mtimespec` and `arc4random_buf` until switched to `#ifdef __APPLE__ #define _DARWIN_C_SOURCE`.
3. **No built-in dynamic hash map or string builder.** Fortran has no stdlib `dict`/`HashMap` or `StringBuilder`, so we wrote a 60-line doubling `str_buf` type and used small parallel arrays for `call_id` maps (fast and cache-friendly for `<64` tool calls per turn, though verbose).
4. **Deferred-length string allocation boilerplate.** Checking `allocated(s)` before `len(s)` on optional derived-type string fields and avoiding `trim()` on strings that intentionally end with whitespace (`"> "`, streaming tokens) requires discipline everywhere.
5. **132-column free-form limit.** Required `-ffree-line-length-none` for inline JSON Schema strings in `mod_tools.f90`.
6. **Build-time prompt embedding.** Fortran has no `#load`/`include_str!` directive for arbitrary UTF-8 files, so `Justfile` generates `src/mod_prompts_data.f90` using `achar(byte)` for non-ASCII UTF-8 bytes so the prompts compile directly into the binary with zero source-encoding issues.
