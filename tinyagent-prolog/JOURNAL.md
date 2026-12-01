# tinyagent-prolog — Implementation Journal

## Measurements

- **Toolchain**: SWI-Prolog 11.0.1 (`swipl`, Homebrew arm64 macOS)
- **Source LOC**: **3,426** lines across 8 pure-Prolog modules (`src/*.pl`), zero C/Python/awk helpers
  - `src/tools.pl`: 866
  - `src/provider.pl`: 682
  - `src/term.pl`: 650
  - `src/session.pl`: 377
  - `src/main.pl`: 352
  - `src/util.pl`: 255
  - `src/agent.pl`: 185
  - `src/prompts.pl`: 59
- **Build time**: `0.11 s` debug (`just build`), `0.10 s` release (`just build-release`, `-O`)
- **Release binary size**: **258 KB** (`qsave_program` standalone saved state)
- **Cold start**: **22.1 ms** median (`./tinyagent-prolog --help`, 20 runs; min 21.2 ms, max 146.0 ms)
- **Conformance**: **15/15** TUI golden scenarios (`scripts/tui-test prolog`), **25/25** live smoke checks (`just smoke prolog`)

## What was genuinely idiomatic in Prolog

1. **Compile-time prompt embedding via `term_expansion/2` (`src/prompts.pl`)**: A 10-line `term_expansion(embed_prompt(Name, Path), prompt_template(Name, Text))` directive reads `prompts/{coder,explorer,planner}.md` at consult/compile time and compiles them straight into static `prompt_template/2` facts inside the `qsave_program` saved state. Zero codegen scripts, zero runtime disk reads.
2. **DCGs for every grammar in the spec**:
   - `render_dcg//2` (`src/prompts.pl`) for `{{key}}` template substitution
   - `csi_action//1` (`src/term.pl`) for ANSI CSI escape sequence decoding (`"D"`, `"1;5D"`, `"200~"`, …)
   - `sse_line//1` (`src/provider.pl`) for Server-Sent Events line parsing (`event:`, `data:`, comments, blanks)
3. **Zipper line editor (`src/term.pl`)**: Representing the prompt buffer as `zip(LeftRev, Right)` of Unicode codepoints makes insertion, backspace, delete, left/right, word navigation, and `Ctrl-K`/`Ctrl-U`/`Ctrl-W` O(1) or linear-in-deleted-word pure structural transformations with zero index off-by-one bugs. All 15 TUI editor goldens (including UTF-8 multi-byte + wide CJK characters, horizontal scroll, bracketed paste, and history with drafts) passed on the very first working run.
4. **Declarative facts for agent/tool/model policy**:
   - `default_model(Provider, Agent, Model)` in `src/main.pl`
   - `agent_tool(Agent, ToolName)` and `tool_schema(ToolName, Desc, Params)` in `src/tools.pl`
   - `read_history` filtering via backtracking + `findall/3`
5. **Built-in batteries that actually fit**: SWI-Prolog's standard library ships `library(http/json)` (with native dicts), `library(crypto)` (`crypto_n_random_bytes/2` for CSPRNG ULID/UUIDv4), `library(process)` (with `detached(true)` for real POSIX process groups), `wait_for_input/3` (for 50 ms lone-ESC timeouts, SSE idle timeouts, and subprocess timeouts), and `on_signal/3` + `throw(ta_cancelled)` (for clean SIGINT unwinding during streaming or `bash`).

## What fought back

1. **`user_input` default `|:` prompt**: SWI-Prolog's interactive stream prints `|:` when reading from `user_input` on a TTY unless suppressed with `prompt(_, '')` at startup. Caught immediately by `01-startup` (`got '> |:'`).
2. **`read_pending_codes/3` requires `fill_buffer/1` first**: After `wait_for_input([Out], Ready, Timeout)` reports a pipe readable, `read_pending_codes(Out, Chunk, [])` returns `[]` on an empty Prolog stream buffer unless `fill_buffer(Out)` is called first. Fixing that in `provider.pl` and `tools.pl` took the TUI suite from 0/15 to 15/15 in one shot.
3. **`stderr(stdout)` is not a valid `process_create/3` option**: Unlike Python/Rust/Nim, SWI-Prolog's `library(process)` throws `domain_error(process_stream, stdout)` on `stderr(stdout)`. Switching `run_subproc_merged/4` to `stdout(pipe(Out)), stderr(pipe(Err))` and multiplexing `[Out, Err]` in `wait_for_input/3` fixed `bash` cleanly (taking live smoke from 23/25 to 25/25).
4. **Module filenames vs module names under `autoload(false)`**: `use_module(Foo)` resolves by filename (`util.pl`), not by the module declaration (`:- module(ta_util, ...)`), and `qsave_program(..., [autoload(false)])` requires explicit `:- use_module(library(lists)).` in every module that uses `member/2`, `append/3`, `reverse/2`, or `nth0/3`.
