# tinyagent-prolog

A **SWI-Prolog** implementation of `tinyagent` conforming to [`SPECIFICATION.md`](../SPECIFICATION.md) (steps 1–8).

100% pure Prolog — zero C shims, zero Python/awk helpers. Compiles to a single standalone executable via `qsave_program/2` (`stand_alone(true), autoload(false)`) with `prompts/*.md` baked in at compile time via `term_expansion/2`.

## Prerequisites

- **SWI-Prolog 9+** (tested with SWI-Prolog 11.0.1 via `brew install swi-prolog`)
- **`curl`** on `PATH` (streaming HTTP/SSE)
- **`stty`** on `PATH` (raw/cooked terminal mode)
- **`rg`** or **`grep`** on `PATH` (for the `grep` tool)

## Build & Run

```sh
just                 # list recipes (never builds)
just build           # build ./tinyagent-prolog via qsave_program/2
just build-release   # optimised build (-O)
just dev [path]      # build and launch REPL in [path]
just install         # release build → $LOCAL_BIN/tinyagent-prolog (default ~/.local/bin)
just uninstall       # remove installed binary
just clean           # remove build artefact
```

From the repo root:

```sh
just prolog                          # interactive REPL in cwd
just prolog "summarize this repo"    # one headless --prompt turn
just tui prolog                      # 15/15 TUI golden scenarios
just smoke prolog                    # 25/25 live OpenAI + Anthropic checks
```

## Status

- **Steps 1–8**: ✅ Complete
- **TUI golden suite** (`scripts/tui-test prolog`): **15 passed, 0 failed**
- **Live conformance suite** (`just smoke prolog`): **25 passed, 0 failed**

## Architecture

| File | Role |
| ---- | ---- |
| `src/util.pl` | 48-bit ms + 80-bit CSPRNG ULID, UUIDv4, RFC3339 timestamps, `format_count/2`, UTF-8 display width & truncation |
| `src/prompts.pl` | Compile-time `term_expansion/2` embedding `prompts/*.md` into `prompt_template/2` facts; DCG `render_dcg//2` for `{{key}}` rendering |
| `src/term.pl` | TTY detection, `stty` raw/cooked(`-echoctl`)/exact-restore, horizontal scrolling, zipper-based (`zip(LeftRev, Right)`) UTF-8 prompt editor, DCG `csi_action//1` escape decoder, 50 ms lone-ESC timeout |
| `src/session.pl` | Append-only JSONL (`0700`/`0600`), `--resume <id\|last>`, derived token count, 30% safe buffer, Rules 0–4 request repair, history manifest |
| `src/tools.pl` | Declarative `tool_schema/3` & `agent_tool/2` facts, `detached(true)` process-group subprocess runner (`wait_for_input([Out, Err], ...)`), `bash`, `grep`, `read`, `write`, `read_history` (via backtracking/`findall/3`), `task_*`, and transcript replay |
| `src/provider.pl` | OpenAI Chat Completions & Anthropic Messages payload builders (with Rule 5 same-role merging), `curl -K -` streaming with auth headers on stdin, DCG `sse_line//1` parser, idle timeout & `ta_cancelled` SIGINT unwinding |
| `src/agent.pl` | 50-round-trip streaming agent loop and serial `delegate` |
| `src/main.pl` | CLI parsing, declarative `default_model/3`, lazy key validation, `on_signal/3` handlers, `--debug-prompt` / `--prompt` / REPL |

## Notable deviations from SPEC

- **Standalone binary runtime dependency**: `qsave_program/2` produces a single 258 KB executable (`tinyagent-prolog`) with all compiled bytecode and embedded prompts bundled inside, but the stub links against the host SWI-Prolog emulator (`swipl` / `libswipl`), similar to how the JVM/Dart/Sema tracks relate to their runtimes. Cold start is ~22 ms.
- **Terminal raw mode & `stty`**: SWI-Prolog does not expose POSIX `tcgetattr`/`tcsetattr` directly in its standard library, so `src/term.pl` saves and restores exact terminal state via `stty -g` / `stty <saved>` and reads terminal width via `tty_size/2` (falling back to `stty size` / `COLUMNS` / 80).
- **HTTP/SSE transport**: Uses `curl -sS -N -i --connect-timeout 30 -K -` with auth headers piped on stdin and the JSON request body in a `0600` temp file removed via `setup_call_cleanup/3` (same pattern as the OCaml, Haxe, Odin, and Sema tracks).
