# tinyagent-cobol — Build Journal

## Approach

GnuCOBOL 3.2.0 (`cobc -x -free`) compiles COBOL directly to C and links additional `.c` translation units into a single native binary (`cobc -x -free -O2 -I build -I src src/main.cob src/posix_shim.c -o tinyagent-cobol`). That made it straightforward to keep the entire agent harness in COBOL while delegating POSIX syscalls (`termios`, `poll`, `fork`/`exec`/`setpgid`, `curl -K -`), JSON/SSE streaming, and JSONL persistence to a self-contained C shim.

Prompts (`prompts/{coder,planner,explorer}.md`) are embedded at compile time as a generated COBOL copybook (`build/prompts_embedded.cpy`) using 64-byte `VALUE X"..."` hex literals and pulled into `WORKING-STORAGE` via `COPY "prompts_embedded.cpy".`.

## What worked surprisingly well

- **Iterative call-frame stack for `delegate`**: Standard COBOL paragraphs are not re-entrant — recursively `PERFORM`ing a paragraph corrupts the return stack. Representing the 4-deep delegation stack explicitly as an `OCCURS 4 TIMES` table (`WS-FRAME-STACK`) driven by a 3-state machine (`0` = stream round-trip, `1` = dispatch next tool call, `2` = resume after child delegation finishes) made nested `delegate` completely flat, deterministic, and immune to overwriting `g_st_calls` in C.
- **Pure-COBOL UTF-8 line editor**: Storing the input buffer as `PIC S9(9) COMP-5 OCCURS 4096 TIMES` (Unicode codepoints) made cursor movement, East Asian width calculation, horizontal scrolling, word-kill, and bracketed paste cleanly expressible in COBOL.
- **Build & startup speed**: `cobc -x -free -O2` builds a 202 KB native binary in 1.28 s with a 5.2 ms median cold start.

## Gotchas & fixes

1. **`-free` comment syntax**: Fixed-format column-7 `*` comments are syntax errors in `-free` mode; comments must use `*>`.
2. **COBOL `ELSE IF` scoping trap**: In COBOL, `ELSE IF` is not `elif` — it opens a nested `IF` that requires its own `END-IF`. A single `END-IF` in `RESOLVE-AGENT-CFG` left the entire rest of the paragraph inside the `ELSE` branch, causing `TINYAGENT_PROVIDER=anthropic` to skip reading `ANTHROPIC_API_KEY`! Switching to `EVALUATE TRUE` eliminated the ambiguity cleanly.
3. **`ta_getenv` unset return value**: Returning `-1` for unset env vars broke `IF WS-ENV-VAL-LEN = 0` checks in COBOL; returning `0` made unset and empty behave uniformly.
4. **ARM64 macOS stack ABI for 16-argument C calls**: Passing `use_color` as the 16th `BY VALUE` parameter alongside an `int64_t` `ctx_win` caused `use_color` to arrive as `0` in `ta_provider_stream`. Setting `g_use_color` once via `ta_set_use_color` and passing `ctx_win` and `idle_s` `BY REFERENCE` made the C ABI rock-solid.
5. **Horizontal scroll cursor cell**: Keeping `WS-ED-CUR-W < WS-ED-AVAIL` (reserving 1 column for the cursor at the right edge while rendering up to `WS-ED-AVAIL` columns) and printing the unwrapped line on Enter fixed `08-long-line` to match all 15 TUI goldens.
6. **`OPENAI_REASONING_EFFORT` default**: `gpt-6-luna` requires `"reasoning_effort": "none"` with function tools on `/v1/chat/completions`, so defaulting `WS-CFG-REAS` to `"none"` when `OPENAI_REASONING_EFFORT` is unset made all live OpenAI smoke tests pass.

## Final verification

- `scripts/tui-test cobol`: **15 passed, 0 failed**
- `just smoke cobol`: **25 passed, 0 failed**
