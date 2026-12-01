# tinyagent-pony — Engineering Journal

## Build & Design Notes

### Pony 0.78.2 Idioms That Shone
- **Immutable `val` JSON trees**: Pony 0.78 ships a modernized `json` stdlib (`JSONObject`, `JSONArray`, `JSONParser`, `JSONPrinter`) backed by persistent collections where every JSON value is `val`. Returning `JSONObject` and `JSONArray` across functions, storing parsed entries in `SessionEntry`, and building OpenAI/Anthropic request bodies required zero defensive copying or capability gymnastics.
- **Reference capabilities (`iso` → `val` freezing)**: Pony's `String.add` and `String.substring` return `String iso^`. Writing `let s: String = a + b` (explicitly typing the binding as `String`, which defaults to `String val`) freezes the isolated string into an immutable `val` in one step so it can be shared freely across tool results, session logs, and terminal formatting.
- **Union types for control flow**: `ProviderOutcome` (`ProviderSuccess | ProviderCancelled | ProviderError`), `TurnOutcome` (`TurnDone | TurnCancelled | TurnLoopCap | TurnError`), and `EditorResult` (`EditorSubmit | EditorExit`) let `match` handle every outcome exhaustively without exceptions.
- **Built-in C shim compilation + static archive linking**: `ponyc` on 0.78.2 links `build/libta_posix.a` cleanly via `use "lib:ta_posix"` and `--path build`.

### Traps Hit & Fixed
1. **SIGINT cancel race on `13-cancel-stream`**:
   - On the first full `tui-test` run, 14/15 scenarios passed immediately, and only `13-cancel-stream` failed.
   - Cause: when `SIGINT` arrived during a stalled stream, `ta_sigint_handler` set `g_cancelled = 1` and immediately sent `SIGTERM` to `curl`'s process group. `curl` closed stdout so quickly that `read()` returned `0` (EOF) before the next `g_cancelled` check at the top of the loop, causing `stream_turn` to treat the partial stream as a normal `ProviderSuccess` instead of `ProviderCancelled`.
   - Fix: check `g_cancelled` right when `read()` returns `0` in `ta_http_read_chunk()` AND check `Posix.sigint_check()` before returning `ProviderSuccess` in `provider.pony`. `13-cancel-stream` immediately passed, bringing `tui-test` to 15/15.
2. **Thread signal mask under `libponyrt`**:
   - Calling `pthread_sigmask(SIG_UNBLOCK, ...)` for `SIGINT` in `ta_sigint_init()` ensured `SIGINT` was reliably delivered to the scheduler thread running the synchronous turn loop.
3. **Async `env.out` vs. raw-mode `termios`**:
   - Pony's `env.out` is an asynchronous actor (`OutStream`). Mixing async writes with synchronous `tcsetattr()` and `read(0, ...)` would race. Routing stdout/stderr through `write(1/2, ...)` in `posix_shim.c` kept every redraw, cursor placement, and cooked/raw transition deterministic.
4. **Pony syntax details**:
   - Tuple destructuring uses `(let a, let b) = ...` (not `let (a, b) = ...`).
   - Octal literals (`0o644`) are not supported; hex (`0x1A4`, `0x180`) is used for POSIX file modes.
   - Binary operators require explicit parentheses for precedence (`(b == 0x0D) or (b == 0x0A)`).

## Measurements

- **LOC**: 4,404 total (3,447 Pony across 8 files + 957 C in `src/posix_shim.c`, excluding generated `src/prompts_embedded.pony`).
  - `src/agent.pony`: 263
  - `src/config.pony`: 173
  - `src/main.pony`: 267
  - `src/posix.pony`: 249
  - `src/provider.pony`: 683
  - `src/session.pony`: 652
  - `src/terminal.pony`: 586
  - `src/tools.pony`: 574
  - `src/posix_shim.c`: 957
- **Clean release build (`just build-release`)**: 8.49 s
- **Release binary size (`--strip`)**: 1,329,312 bytes (1.27 MiB)
- **Cold start (`./tinyagent-pony --help`, 20 runs)**: 82.64 ms median (77.80 ms min, 216.07 ms max) — well under the 300 ms spec target (most of the ~80 ms is `libponyrt` scheduler thread pool init/teardown).
- **Verification**:
  - `scripts/tui-test`: **15 passed, 0 failed**
  - `scripts/smoke.sh ... full`: **25 passed, 0 failed**
