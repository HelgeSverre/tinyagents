# tinyagent-cobol

A GnuCOBOL (`cobc -x -free`) implementation of [tinyagent](SPECIFICATION.md) — a minimal, multi-agent coding CLI supporting OpenAI and Anthropic streaming SSE, tools, persistent JSONL sessions, task tracking, and sub-agent delegation.

## Architecture

| File | Role |
|---|---|
| [src/main.cob](src/main.cob) | Pure GnuCOBOL (`-free`) core: CLI flag parsing, per-agent provider/model env resolution, ULID & UUIDv4 generators, `COPY`-embedded prompt templates (`{{tools}}`, `{{pwd}}`, `{{git_branch}}`, `{{date}}`, `{{task}}`), full one-line UTF-8 terminal prompt editor (horizontal scrolling, East Asian width, bracketed paste, CSI/SS3/Alt/Ctrl keys, 200-entry history), COBOL-owned task store (`task_create` with JSON archiving, `task_list`, `task_update`), declarative tool permission checks, iterative 4-deep call-frame stack for the 50-round-trip agent loop + `delegate`, SGR transcript rendering, and REPL. |
| [src/posix_shim.c](src/posix_shim.c) | C POSIX/runtime bridge linked directly into the binary by `cobc`: `termios` raw/cooked mode, `SIGWINCH`/`SIGINT` handling, `poll` byte reads, `fork`/`exec`/`setpgid` for `bash` and `curl -K -` (auth headers via stdin, payload via `0600` temp file), JSON/SSE streaming parser (OpenAI + Anthropic, safe UTF-8 buffer, Rules 0–4 transcript repair, Rule 5 compaction), JSONL session append/resume/replay, and `read`/`write`/`grep`/`read_history` tools. |
| `build/prompts_embedded.cpy` | Generated at build time from `prompts/{coder,planner,explorer}.md` as 64-byte `VALUE X"..."` COBOL copybook chunks and included via `COPY "prompts_embedded.cpy".` |

## Prerequisites

- **GnuCOBOL 3.2.0** (`brew install gnu-cobol`)
- `curl` (macOS system `curl`)
- `just` and `python3` (for generating `build/prompts_embedded.cpy`)

## Build & Run

```bash
just build          # compile ./tinyagent-cobol
just build-release  # compile with -O2
just dev            # build and launch interactive REPL
just install        # install release binary to ~/.local/bin/tinyagent-cobol
```

From the repo root:

```bash
just cobol
just cobol "summarize this directory"
scripts/tui-test cobol
just smoke cobol
```

## Metrics (macOS arm64, GnuCOBOL 3.2.0)

- **LOC**: 3,008 lines COBOL (`src/main.cob`) + 2,088 lines C shim (`src/posix_shim.c`)
- **Release build time** (`just build-release`, clean): ~1.3s
- **Release binary size**: 202 KB
- **Cold start** (`--help`, median of 20 runs): ~5.2 ms
- **Verification**: `scripts/tui-test cobol` **15 passed, 0 failed**; `just smoke cobol` **25 passed, 0 failed**

## Notable deviations from SPEC

- **COBOL + C split**: Because GnuCOBOL has no built-in `termios`, `poll`, `fork`/`exec`, TLS/HTTP, or dynamic JSON parser, those POSIX/protocol primitives live in `src/posix_shim.c` and are linked into the single native executable by `cobc`. All application logic (CLI, config, ULID/UUID, prompt rendering, UTF-8 line editor, task store, permissions, iterative delegation stack, transcript rendering, and REPL) is implemented in `src/main.cob`.
- **Fixed-size COBOL `WORKING-STORAGE` tables**: The prompt editor holds up to 4,096 Unicode codepoints per line and 200 history entries; the task store holds up to 128 active items; the iterative agent call-frame stack supports up to 4 delegation frames with up to 32 tool calls per round-trip.
