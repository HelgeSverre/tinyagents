# tinyagent-forth — Implementation Journal

## Measurements

- **Toolchain**: Gforth 0.7.3 (`gforth-fast`, Homebrew arm64 macOS)
- **Source LOC**: **4,105** lines of Forth (`src/*.fs`, 11 files) + **537** lines of C POSIX bridge (`src/posix_shim.c`) = **4,642** total
  - `src/tools.fs`: 796
  - `src/provider.fs`: 742
  - `src/term.fs`: 515
  - `src/session.fs`: 506
  - `src/json.fs`: 396
  - `src/agent.fs`: 311
  - `src/main.fs`: 292
  - `src/util.fs`: 248
  - `src/buf.fs`: 120
  - `src/prompts.fs`: 96
  - `src/ffi.fs`: 83
  - `src/posix_shim.c`: 537
- **Build time**: `2.73 s` (`just build-release`, including `libtool` compiling `c-library ta_posix` into `build/libcc/`)
- **Cold start**: **77.1 ms** median (`./tinyagent-forth --help`, 20 runs; min 55.9 ms, max 393.0 ms)
- **Conformance**: **15/15** TUI golden scenarios (`scripts/tui-test forth`), **25/25** live smoke checks (`just smoke forth`)

## What was genuinely idiomatic in Forth

1. **Embedded prompts as `create ... c,` byte tables (`build/prompts_embedded.fs`)**: Compiling `prompts/{coder,planner,explorer}.md` into raw Forth dictionary byte arrays (`create prompt-coder-data 89 c, 111 c, ...`) makes each prompt a zero-overhead `( addr len )` pair in the dictionary.
2. **Bitmask tool permissions (`src/tools.fs`)**: Representing each agent's allowed tool set as a 9-bit integer (`$1FF` coder, `$1F6` planner, `$016` explorer) makes permission checks (`1 swap lshift swap agent-tool-mask and 0<>`) and OpenAI/Anthropic tool-schema emission a single 9-iteration `do ... loop`.
3. **Flat cell-aligned JSON arena (`src/json.fs`)**: Every JSON value is an 8-cell (64-byte) record in a single contiguous `RESIZE`able array plus one shared unescaped-string byte pool — no heap fragmentation, O(1) reset between parses (`0 to j-ncount`), and raw source slices (`j-raw-slice`) for zero-copy passthrough of canonical message blocks.
4. **Native `c-library` FFI (`src/ffi.fs`)**: Gforth's built-in `c-library ... end-c-library` compiles `src/posix_shim.c` directly into a cached shared library and maps C calls straight onto the Forth data stack (`c-function ta-poll-read ta_poll_read n a n n -- n`).

## What fought back

1. **`[char]  ` skips whitespace**: Writing `[char]  cmd buf-push` to push ASCII space (32) parsed `cmd` as `'c'` (99) and dropped `cmd` off the stack, crashing `exec-tool-grep` with `Invalid memory address` the moment the agent called `grep`! Switching to Forth's standard `bl` word fixed all 3 occurrences immediately.
2. **`leave` is only for `do ... loop`, not `begin ... while ... repeat`**: Using `leave` inside a `begin ... while ... repeat` loop popped the return stack into outer frames (`Invalid memory address`). Replacing those with loop-control flags fixed `parse-cli` and `provider.fs` cleanly.
3. **Stack-effect leak in `buf-new`**: Writing `dup 64 max { cap }` left the extra original `cap` cell on the stack, silently shifting every caller's stack until `j-parse` dereferenced a string length as a pointer.
4. **Gforth 0.7.3 locals dictionary cap**: Large colon definitions with 20+ locals hit `Dictionary overflow` in `create-local`; factoring `session-build-request`, `run-stream-once`, and `run-agent-loop-impl` into smaller Forth words solved it and improved readability. Also declaring `{ ec }` inside an `else` branch tripped local-scope tracking until hoisted before the `if` chain.
5. **`libcc-path` and custom `$HOME`**: Both `scripts/tui-test` and `scripts/smoke.sh` override `HOME` to a temp directory. Without `libcc-path clear-path` before `s" .../build/libcc" save-mem libcc-path also-path`, Gforth either loaded a stale `~/.gforth/libcc-named/ta_posix.la` at build time or tried to recompile `ta_posix.c` at runtime without `CPATH=/opt/homebrew/include`.
6. **C symbol collision with `libcc.h`**: Gforth's `<gforth/0.7.3/libcc.h>` exports `cstr(char*, Cell, int)`, colliding with our static helper `cstr(const char*, long)` in `posix_shim.c` (renamed to `ta_cstr`).
