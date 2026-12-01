# tinyagent-odin — Journal

Notes from implementing `tinyagent` in **Odin** (`dev-2026-09`) from scratch against `SPECIFICATION.md`.

## Measurements

| Metric | Value |
| --- | --- |
| Source LOC (`src/*.odin`) | 4,990 total / 4,459 non-blank non-comment |
| Third-party dependencies | 0 (`core:` stdlib + system `curl` + `rg`/`grep`) |
| Debug build (`odin build src`) | 0.44 s |
| Release build (`odin build src -o:speed`) | 4.07 s |
| Release binary size (arm64 macOS) | 473 KB |
| Cold start (`--help`, 20 runs) | 2.01 ms median (1.80 ms min) |
| TUI golden suite (`scripts/tui-test`) | 15/15 passed on first run |
| Live conformance (`scripts/smoke.sh full`) | 25/25 passed (OpenAI + Anthropic + mixed) |

### LOC by file

| File | Total lines | Code lines | Role |
| --- | ---: | ---: | --- |
| `src/provider.odin` | 1,024 | 927 | OpenAI + Anthropic JSON payloads, `curl -K -` pipe runner, SSE parsers |
| `src/tools.odin` | 985 | 886 | Static tool table, POSIX process-group runner, all 7 tools |
| `src/term.odin` | 807 | 731 | Termios raw/cooked mode, SGR formatting, one-line UTF-8 editor |
| `src/session.odin` | 768 | 698 | JSONL writer/parser, `--resume`, 30% safe buffer, request repair |
| `src/main.odin` | 407 | 352 | CLI flags, env config, signals, REPL / `--prompt` / `--debug-prompt` |
| `src/agent.odin` | 397 | 341 | 50-turn loop, streaming output state, serial `delegate` |
| `src/util.odin` | 308 | 274 | ULID, UUIDv4, RFC3339, count formatting, display width, JSON helpers |
| `src/types.odin` | 246 | 208 | Structs, enums, tagged unions (`Content_Block`, `Delta`) |
| `src/prompts.odin` | 48 | 42 | `#load` compile-time prompt embedding + template substitution |

## What felt great in Odin

- **Compile-time `#load` for prompts.** `PROMPT_CODER :: #load("../prompts/coder.md", string)` embedded all three prompt templates in 3 lines with zero build scripts, plugins, or code generators.
- **Explicit allocators (`context.temp_allocator` + `free_all`).** Every REPL iteration calls `free_all(context.temp_allocator)` once at the top of the loop. Scratch strings, parsed JSON trees, formatted summaries, and temporary slices all go to the temp allocator with zero manual cleanup ceremony, while persistent session entries stay on the default allocator.
- **Data-oriented flat package & static tables.** All nine source files share one `package tinyagent`. The tool registry is a plain static array `[?]Tool_Def` with function pointers (`Tool_Proc`) — no traits, interfaces, or dynamic dispatch wrappers. Enum-indexed arrays (`agents: [Agent_Kind]Agent_Config`) give compile-time bounds safety and zero heap overhead.
- **Typed POSIX `bit_set`s.** `core:sys/posix` models termios flags (`raw.c_lflag -= {.ICANON, .ECHO, .ISIG, .IEXTEN}`), file permissions (`{.Read_User, .Write_User}` for `0600`), and `pollfd` events as typed bitsets. Reading and modifying terminal flags is cleaner than C without hiding what the kernel receives.
- **Exhaustive `switch` on tagged unions and enums.** Adding a variant to `Content_Block`, `Delta`, or `Entry_Kind` immediately surfaces every unhandled call site at compile time.
- **Tiny binary and instant startup.** 473 KB stripped native binary, ~2 ms cold start, 0.44 s debug compile.

## What fought back

1. **`fmt.sbprintf` treats `{` as a format delimiter.** Odin's `core:fmt` supports both `%d` and `{}`-style verbs. Writing `fmt.sbprintf(&b, `,"usage":{"in":%d,...}`, ...)` silently produced `%!(MISSING CLOSE BRACE)` in the JSONL log — caught immediately by `scripts/smoke.sh` (`jq` parse error). Lesson: never put literal JSON braces inside `fmt.*printf` format strings in Odin; write them with `strings.write_string` or escape them.
2. **Indexing string constants.** `CROCKFORD[t & 31]` and `END_SEQ[matched]` are rejected at compile time when the index is dynamic — Odin requires binding the constant to a local variable first (`alphabet := CROCKFORD`). Easy fix, slightly surprising if coming from C/Zig/Go.
3. **Non-POSIX terminal constants (`ECHOCTL`, `TIOCGWINSZ`).** `core:sys/posix/termios.odin` sticks strictly to POSIX, so clearing `ECHOCTL` during cooked turns (so `^C` isn't echoed into the transcript) and calling `ioctl(..., TIOCGWINSZ, ...)` require small `when ODIN_OS == .Darwin` platform constants and a one-line `foreign libc { ioctl }` declaration.
4. **No stdlib HTTPS client.** `core:net` handles TCP/UDP sockets, not TLS/HTTP. Spawning `curl -sS -N -i -K -` with auth headers piped over stdin and body in a `0600` temp file avoids C-library TLS link issues and keeps the binary dependency-free, at the cost of ~150 lines of HTTP header/status parsing and subprocess plumbing.
5. **Verbosity of manual JSON serialization.** Because `Content_Block` and `Log_Entry` use adjacent-tag JSON wire shapes (`{"type":"tool_use",...}`), hand-writing serializers with `strings.Builder` was clearer and more predictable than configuring `json.marshal`, which pushed total LOC higher (~4.5k code lines vs ~3k in OCaml/Nim) while keeping the compiled binary tiny.
