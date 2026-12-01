# tinyagent-verilog — Journal

Notes from implementing `tinyagent` in **SystemVerilog** compiled to a standalone native binary via **Verilator 5.054** against `SPECIFICATION.md`.

## Measurements

| Metric | Value |
| --- | --- |
| SystemVerilog source LOC (`src/*.sv`, excl. generated ROM) | 4,098 total / 3,734 non-blank non-comment |
| Verilator clock driver (`src/sim_main.cpp`) | 26 total / 21 code lines |
| DPI-C POSIX boundary (`src/dpi_posix.c`) | 550 total / 491 code lines |
| Third-party dependencies | 0 (`verilator` + system `curl` + `rg`/`grep`) |
| Clean debug build (`-O0`) | 3.45 s (verilation: 0.38 s, C++ compile: 2.79 s) |
| Clean release build (`-O2`) | 125.8 s (Clang optimizing 6.6 MB of verilated C++) |
| Release binary size (arm64 macOS) | **2.6 MB** |
| Cold start (`--help`, 20 runs) | **2.84 ms** median (2.55 ms min) |
| TUI golden suite (`scripts/tui-test`) | **15/15** passed on first run |
| Live conformance (`scripts/smoke.sh full`) | **25/25** passed on first run |

### LOC by file

| File | Total lines | Code lines | Role |
| --- | ---: | ---: | --- |
| `src/pkg_tools.sv` | 857 | 786 | Tool schema ROM, prompt renderer, replay, subprocess runner, all 7 tools |
| `src/pkg_provider.sv` | 636 | 580 | OpenAI + Anthropic payload builders, `curl -K -` pipe runner, SSE parsers |
| `src/tinyagent_top.sv` | 560 | 498 | Clocked top-level FSM (`always @(posedge clk)`), 50-turn loop, serial `delegate` |
| `src/dpi_posix.c` | 550 | 491 | DPI-C POSIX syscall boundary (`termios`, `ioctl`, `sigaction`, `fork`/`pipe`/`poll`, `stat`) |
| `src/pkg_session.sv` | 509 | 473 | Append-only JSONL log, `--resume` discovery, 30% safe buffer, request repair |
| `src/pkg_term.sv` | 457 | 419 | SGR rendering + queue-based UTF-8 raw-mode one-line prompt editor |
| `src/pkg_util.sv` | 429 | 392 | 128-bit bit-vector ULID & UUIDv4, RFC3339, UTF-8 width LUT, JSON quoting |
| `src/pkg_json.sv` | 363 | 341 | Flat queue-arena recursive-descent JSON parser & serializer |
| `src/pkg_types.sv` | 209 | 177 | Packed enums, structs, classes, 10-bit `TOOL_MASK` ROM |
| `src/pkg_dpi.sv` | 78 | 68 | `import "DPI-C"` declarations & wrappers |
| `src/sim_main.cpp` | 26 | 21 | Verilator clock generator (`while (!top->done) { clk=1; eval(); clk=0; eval(); }`) |

## What was genuinely awesome in SystemVerilog

- **Arbitrary-width bit-vectors for ULID and UUIDv4.** No 32-bit/64-bit shift acrobatics:
  ```systemverilog
  logic [47:0]  ts_ms  = 48'(dpi_unix_ms());
  logic [79:0]  rand80 = {dpi_rand_u32(), dpi_rand_u32(), 16'(dpi_rand_u32())};
  logic [129:0] packed_bits = {2'b00, ts_ms, rand80};
  for (int i = 0; i < 26; i++) res.putc(i, CROCKFORD[packed_bits[(25 - i) * 5 +: 5]]);
  ```
  And UUIDv4 version/variant bits are literally bit-slice assignments: `u[79:76] = 4'h4; u[63:62] = 2'b10;`.
- **10-bit hardware Tool Capability Mask ROM.** `localparam logic [9:0] TOOL_MASK [0:2]` encodes each agent's toolset as a single 10-bit vector (`10'b1111111111` coder, `10'b1111110110` planner, `10'b0000010111` explorer), queried by `TOOL_MASK[agent][i]`.
- **Clocked top-level FSM.** `tinyagent_top` is a genuine Verilog module with `input logic clk`, `output logic done`, and `output int exit_code` transitioning across `S_BOOT → S_REPL_INIT → S_REPL_PROMPT ↔ S_REPL_TURN → S_EXIT` on `posedge clk` (driven by 21 lines of C++ clock toggling).
- **Queues (`[$]`) and associative arrays (`[string]`) cut LOC sharply.** SystemVerilog's verification data structures made the implementation **~1,500 lines shorter than Fortran** and **~700 lines shorter than Odin** — `buf.insert(pos, cp)`, `buf.delete(pos)`, `res_map.exists(call_id)`, and `cid_by_idx[idx]` felt remarkably expressive.
- **2.84 ms cold start & first-try green sweep.** Verilator compiles SystemVerilog to native C++ with zero VM startup overhead; all 15 TUI goldens and 25 live conformance checks passed on the very first run.

## What fought back

1. **`buf` is a Verilog primitive gate keyword.** Naming the line editor's codepoint queue `buf` caused a cascade of parser errors because `buf` is a built-in hardware buffer gate in Verilog — renamed to `cbuf`.
2. **Hardware `CASEINCOMPLETE` lint checks on packed enums.** A `typedef enum logic [2:0]` with 6 named values still has 2 unused 3-bit patterns (`3'd6`, `3'd7`). Verilator flagged every `case` without a `default:` branch as a potential inferred latch.
3. **Verilator compiles `.c` files with `c++`.** Passing `src/dpi_posix.c` to `verilator --exe --build` invoked `clang++`, C++-mangling every DPI symbol until wrapped in `#ifdef __cplusplus extern "C" { #endif`.
4. **Signed `byte` trap in UTF-8 handling.** In SystemVerilog, `byte` is signed (`-128..127`), so reading UTF-8 bytes directly from `s[i]` yields negative integers for non-ASCII characters. Wrapping every byte access in `ubyte_at()` (via `byte unsigned`) eliminated the footgun cleanly.
5. **Release `-O2` compile time.** Verilator generates ~6.6 MB of C++ across 41 translation units; `-O0` builds in 3.45 s, while `-O2` takes ~2 minutes as Clang optimizes the verilated state machine and string helpers.
