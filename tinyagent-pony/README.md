# tinyagent-pony

Pony implementation of `tinyagent` conforming to [SPECIFICATION.md](SPECIFICATION.md) (steps 1–8).

## Toolchain

- **Pony**: `0.78.2` (`ponyc`, arm64 macOS)
- **C compiler**: AppleClang (`cc`) for the POSIX FFI shim (`src/posix_shim.c` → `build/libta_posix.a`)
- **HTTP client**: system `curl` (streaming SSE via `-sS -N -i -K -`, auth headers on stdin, body in `0600` temp file)

## Build & Run

```sh
just                 # list recipes
just build           # debug build -> ./tinyagent-pony
just build-release   # stripped release build -> ./tinyagent-pony
just dev             # build and run in current directory
just install         # release build -> ~/.local/bin/tinyagent-pony
just uninstall       # remove ~/.local/bin/tinyagent-pony
just clean           # remove build/, binary, dSYM, generated prompts
```

## Architecture

- **`actor Main`** (`src/main.pony`): CLI parsing (`--help`, `--agent`, `--resume`, `--prompt`, `--debug-prompt`), lazy key validation, interactive TTY and plain-stdin REPL loops.
- **Built-in persistent `json` package**: Uses Pony 0.78's immutable `val` `JSONObject`/`JSONArray`/`JSONParser` across session logging, request building, tool schemas, and SSE chunk parsing.
- **Compile-time embedded prompts**: `Justfile` generates `src/prompts_embedded.pony` with `val` string literals from `prompts/{coder,planner,explorer}.md` — zero runtime disk reads.
- **POSIX FFI shim** (`src/posix_shim.c`, `src/posix.pony`): Thin C library compiled to `build/libta_posix.a` and linked via `use "lib:ta_posix"` for `termios`, `TIOCGWINSZ`, `poll`, `sigaction`, `fork`/`execvp`/`setpgid`/`killpg`, `arc4random_buf`, `0700`/`0600` file I/O, and streaming `curl`.
- **Modules**:
  - `src/posix_shim.c` + `src/posix.pony` — POSIX / OS boundary and ULID generator
  - `src/config.pony` — per-agent provider/model resolution and env config
  - `src/session.pony` — append-only JSONL log, safe buffer, request repair, `read_history`
  - `src/terminal.pony` — ANSI color formatting, transcript helpers, raw-mode prompt line editor
  - `src/tools.pony` — `bash`, `grep`, `read`, `write`, `read_history`, `task_*`, `delegate` schema
  - `src/provider.pony` — OpenAI Chat Completions and Anthropic Messages SSE clients
  - `src/agent.pony` — 50-round-trip agent loop, prompt template renderer, delegation, session replay

## Metrics (macOS arm64, Pony 0.78.2)

| Metric | Value |
| --- | --- |
| Source LOC (`src/*.pony` + `src/posix_shim.c`) | 4,404 (3,447 Pony + 957 C) |
| `just build-release` (clean) | 8.49 s |
| Release binary size (`--strip`) | 1.27 MiB (1,329,312 bytes) |
| Median cold start (`--help`, 20 runs) | 82.64 ms (min 77.80 ms) |
| `scripts/tui-test` | 15 passed, 0 failed |
| `scripts/smoke.sh ... full` | 25 passed, 0 failed |

## Notable deviations from SPEC

- **HTTP via `curl` subprocess**: Rather than bundling a Pony OpenSSL/TLS HTTP client, requests shell out to `curl -sS -N -i --connect-timeout 30 --speed-limit 1 --speed-time <idle> -K -` with auth headers passed on stdin and the request body in a `0600` temporary file (unlinked on completion). Per-chunk idle timeout is measured directly in `ta_http_read_chunk()` via `poll()` + `CLOCK_MONOTONIC`, with `curl`'s `--speed-time` as a backstop.
- **Synchronous stdout/stderr**: Terminal output uses `write(1/2, ...)` in `posix_shim.c` rather than Pony's asynchronous `env.out`/`env.err` actors so raw-mode `termios` transitions, cursor positioning, and streamed tokens stay strictly ordered.
- **No `config.toml`**: Configuration is read from environment variables only (the optional `~/.tinyagent/config.toml` file is not implemented).
- **Build-time prompt embedding**: `prompts/*.md` are embedded into `src/prompts_embedded.pony` during `just build` / `just build-release` via a short Python snippet in `Justfile`.
