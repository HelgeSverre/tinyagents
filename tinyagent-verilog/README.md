# tinyagent-verilog

SystemVerilog implementation of tinyagent — compiled into a single native executable via **Verilator 5.054**. See the top-level [`SPECIFICATION.md`](../SPECIFICATION.md) for the shared contract and [`JOURNAL.md`](JOURNAL.md) for design notes, measurements, and tradeoffs.

## Status

**Complete — steps 1–8 implemented.** Verified against both `scripts/tui-test` (15/15 golden scenarios) and `scripts/smoke.sh ... full` (25/25 live checks across OpenAI and Anthropic) on the first run.

| Step | Feature                                    | Status |
| ---- | ------------------------------------------ | ------ |
| 1    | Hello REPL (raw-mode editor + status line) | done   |
| 2    | Provider client (`openai`, non-streaming)  | done   |
| 3    | SSE streaming, idle timeout, Ctrl-C cancel | done   |
| 4    | JSONL session log + `--resume`             | done   |
| 5    | Tools: `read` / `write` / `bash` / `grep`  | done   |
| 6    | Agent loop (tool_use → execute → continue) | done   |
| 7    | `anthropic` wire format + `delegate`       | done   |
| 8    | `read_history` + safe buffer + planner     | done   |

## Toolchain

- **Verilator 5.054** (`verilator --cc --exe --build`) — verilates all SystemVerilog packages and the clocked `tinyagent_top` module into a standalone native binary.
- `python3` at build time only to generate `src/prompts_rom.sv` (`localparam string` ROM constants) from `prompts/*.md`.
- `curl` on `$PATH` for HTTPS transport (auth headers piped via `curl -K -` stdin; JSON body via mode-`0600` temp file removed after use).
- `rg` (ripgrep) on `$PATH` for the `grep` tool; falls back to `grep -R`.

Zero third-party Verilog libraries.

## Build

```sh
just build          # debug binary at ./tinyagent-verilog (~3.4s clean, 0.14s incremental)
just build-release  # -O2 release binary (2.6 MB)
just install        # copy to ~/.local/bin/tinyagent-verilog
```

## Run

```sh
tinyagent-verilog                                  # new coder session in $PWD
tinyagent-verilog --agent planner                  # a planner session
tinyagent-verilog --resume last                    # resume most recent session
tinyagent-verilog --resume 01K...Z                 # resume by ULID
tinyagent-verilog --debug-prompt "hello"           # one-shot raw JSON to stderr
tinyagent-verilog --prompt "write /tmp/x with hi"  # headless single turn
tinyagent-verilog --resume last --prompt "…"       # headless follow-up turn
```

## Directory layout

```
prompts/
  coder.md, explorer.md, planner.md   # compiled into src/prompts_rom.sv at build time
src/
  sim_main.cpp       # 26-line Verilator clock driver (toggles top->clk until top->done)
  dpi_posix.c        # DPI-C OS syscall boundary (termios, ioctl, sigaction, fork/pipe/poll, stat)
  pkg_dpi.sv         # SystemVerilog DPI-C import declarations & wrappers
  pkg_util.sv        # 128-bit bit-vector ULID & UUIDv4, RFC3339, UTF-8 width LUT, JSON quoting
  pkg_json.sv        # flat queue-arena recursive-descent JSON parser & serializer
  pkg_types.sv       # packed enums, structs, classes, and 10-bit TOOL_MASK ROM
  pkg_term.sv        # SGR rendering + queue-based UTF-8 raw-mode one-line prompt editor
  pkg_session.sv     # append-only JSONL log, --resume discovery, 30% safe buffer, request repair
  pkg_tools.sv       # tool schema ROM, prompt renderer, replay, subprocess runner, all 7 tools
  pkg_provider.sv    # OpenAI & Anthropic payload builders, curl -K - runner, poll() timeout, SSE parsers
  tinyagent_top.sv   # clocked top-level FSM (always @(posedge clk)), 50-turn loop, serial delegate
```

## Notable deviations from SPEC

- **DPI-C OS boundary (`src/dpi_posix.c`) + 26-line clock driver (`src/sim_main.cpp`)**: SystemVerilog has no native syntax for `termios`, `ioctl(TIOCGWINSZ)`, `sigaction`, `fork`/`pipe`/`poll`, or `stat`/`readdir`. Those OS syscalls live behind standard IEEE 1800 `import "DPI-C"` declarations, while 100% of the application logic — JSON parsing/serialization, OpenAI & Anthropic wire/SSE codecs, ULID/UUID bit-slicing, raw-mode UTF-8 line editing, JSONL session management, safe buffer & request repair, all 7 tools, agent loop, and top-level FSM — is written in SystemVerilog.
- **HTTP via `curl -K -`**: Auth headers and API keys are piped on `curl`'s stdin (never on argv) and request bodies are passed via a mode-`0600` temp file under `~/.tinyagent/` deleted immediately after use. Idle timeout (`TINYAGENT_IDLE_TIMEOUT`, default `120 s`) and `SIGINT` cancellation are driven directly via `poll()` and process-group `SIGTERM`/`SIGKILL`.
- **Optional `~/.tinyagent/config.toml`**: Not implemented (optional in v1); all configuration comes from environment variables and `.env`.
- **Thinking blocks**: `thinking_delta` blocks are not rendered in v1 (optional per spec).
