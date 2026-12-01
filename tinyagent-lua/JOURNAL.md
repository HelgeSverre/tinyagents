# tinyagent-lua — Build Journal

## Approach

Lua 5.5 is designed to be embedded, and that made the single-binary architecture unusually clean:

- **Static `liblua.a` + `package.preload` embedding**: Instead of concatenating Lua files into a giant global script, `build/bundle.h` emits each `src/*.lua` file and `prompts/*.md` as a C byte array (`TaAsset`). `src/host.c` registers each Lua module in `package.preload[name]` using `luaL_loadbufferx(..., "@src/<name>.lua", "t")`, so normal `local json = require("json")` calls load directly from memory with accurate source filenames and line numbers in tracebacks.
- **Zero external dynamic dependencies**: Linking `/opt/homebrew/opt/lua/lib/liblua.a` statically yields a 359.1 KB binary whose only `otool -L` entry is `/usr/lib/libSystem.B.dylib`.
- **Native 64-bit integers + bitwise ops + `utf8`**: Lua 5.5's 64-bit `lua_Integer` and bitwise operators (`&`, `|`, `<<`, `>>`, `//`) made 48-bit ULID timestamps, UUIDv4 bit-twiddling, exact half-up integer rounding in `format_count`, and UTF-8 / surrogate-pair decoding straightforward without any workarounds.
- **Metatable-tagged JSON**: Because Lua tables unify arrays and maps, `src/json.lua` uses `json.null` plus lightweight `ARRAY_MT`/`OBJECT_MT` metatables (`json.array({})`, `json.object({})`) so empty JSON arrays (`[]`) and empty objects (`{}`) round-trip unambiguously for OpenAI/Anthropic schemas and tool inputs.

## Issues hit & resolved

1. **`Justfile` double-brace interpolation**: Using `{{` inside an embedded Python f-string in `Justfile` triggered `just` template interpolation. Switching to string concatenation (`+ "{\n"`) resolved it cleanly.
2. **Bold prompt space in pyte golden (`10-tool-render`)**: Styling `"> "` as a single bold SGR span (`\x1b[1m> \x1b[0m`) marks the trailing space bold (`B2`), whereas the spec/golden expects only `>` bold (`B1`). Styling `sgr("1", ">") .. " "` matched cell for cell.
3. **`ECHOCTL` not cleared on first turn (`13-cancel-stream`)**: Lazy API key validation initially called `term.leave_raw_restore(ed)` before `term.leave_raw_for_turn(ed)`, which cleared `ed.in_raw` and skipped `ta.term_cooked_turn()`. Since `ta.exit(2)` already restores `g_saved_term` on exit, removing that premature restore and always calling `ta.term_cooked_turn()` in `leave_raw_for_turn` fixed `13-cancel-stream` immediately (`15/15` passing).

## Verification & measurements

- **TUI golden suite**: `scripts/tui-test tinyagent-lua` → **15 passed, 0 failed**
- **Live smoke suite**: `scripts/smoke.sh tinyagent-lua full` → **25 passed, 0 failed** (OpenAI `gpt-6-luna`, Anthropic `claude-haiku-5-5`, cross-provider resume, mixed-provider delegation, process-group timeout cleanup, task archiving, `read_history`)
- **LOC**: 4,275 total (3,444 Lua + 831 C)
- **Clean release build (`just build-release`)**: 0.45 s
- **Release binary size**: 359.1 KB (367,760 bytes)
- **Cold start (`./tinyagent-lua --help`, median of 20 runs)**: 4.30 ms (min 3.96 ms)
