# tinyagents

[![license](https://img.shields.io/badge/license-MIT-1a7f37?style=flat-square&labelColor=24292f)](LICENSE)
[![complete](https://img.shields.io/badge/complete-29%20of%2029-8250df?style=flat-square&labelColor=24292f)](#implementations)
[![planned](https://img.shields.io/badge/planned-34-57606a?style=flat-square&labelColor=24292f)](#planned-languages)
[![spec](https://img.shields.io/badge/spec-SPECIFICATION.md-9a6700?style=flat-square&labelColor=24292f)](SPECIFICATION.md)

A minimal AI coding agent with a scrollback transcript and a one-line prompt editor — specified once, reimplemented in many languages to compare how each language expresses the same problem.

One authoritative specification ([`SPECIFICATION.md`](SPECIFICATION.md)). Many parallel implementations under `tinyagent-<lang>/`. Identical feature set, identical command surface, identical on-disk JSONL format. Different idioms, different tradeoffs, different shapes.

---

## Implementations

_Each row links to the track directory. Status counts the eight steps of [`SPECIFICATION.md` → Implementation sequence](SPECIFICATION.md#implementation-sequence); the toolchain column is a short fingerprint of what that implementation leans on._

| Language | Badge                                                                                                  | Directory                                | Status                                                     | Toolchain highlights                                                                                |
| -------- | ------------------------------------------------------------------------------------------------------ | ---------------------------------------- | ---------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| OCaml    | [![OCaml](https://img.shields.io/badge/OCaml-EC6813?logo=ocaml&logoColor=white)](tinyagent-ocaml/)     | [`tinyagent-ocaml/`](tinyagent-ocaml/)   | ✅ Complete (1–8) — reference | **dune**; one dep (`yojson`); `curl` subprocess with key on stdin; hand-rolled SSE |
| F#       | [![F#](https://img.shields.io/badge/F%23-378BBA?logo=fsharp&logoColor=white)](tinyagent-fsharp/)       | [`tinyagent-fsharp/`](tinyagent-fsharp/) | ✅ Complete (1–8) | **.NET 10**, zero NuGet deps; `HttpClient` streaming; raw-fd line REPL |
| Nim      | [![Nim](https://img.shields.io/badge/Nim-FFE953?logo=nim&logoColor=black)](tinyagent-nim/)             | [`tinyagent-nim/`](tinyagent-nim/)       | ✅ Complete (1–8) — reference | **Nim 2.2**, stdlib-only; `AsyncHttpClient` on a worker thread; `posix_spawn`; `staticRead` prompts |
| Dart     | [![Dart](https://img.shields.io/badge/Dart-0175C2?logo=dart&logoColor=white)](tinyagent-dart/)         | [`tinyagent-dart/`](tinyagent-dart/)     | ✅ Complete (1–8) | **Dart 3.11**, stdlib-only; `dart compile exe` AOT; `set -m` bash wrapper for process groups |
| Sema     | [<img src="tinyagent-sema/assets/badge.svg" alt="Sema" height="20">](tinyagent-sema/)                  | [`tinyagent-sema/`](tinyagent-sema/)     | ✅ Complete (1–8) | **Sema 2.0 VM** — a Lisp; `curl -N` subprocess for streaming; prompts bundled with `sema build --include` |
| Kotlin   | [![Kotlin](https://img.shields.io/badge/Kotlin-7F52FF?logo=kotlin&logoColor=white)](tinyagent-kotlin/) | [`tinyagent-kotlin/`](tinyagent-kotlin/) | ✅ Complete (1–8) | **Kotlin 2.1 / JVM** (GraalVM native-image not wired yet); Ktor CIO + kotlinx.serialization |
| Haxe     | [![Haxe](https://img.shields.io/badge/Haxe-EA8220?logo=haxe&logoColor=white)](tinyagent-haxe/)         | [`tinyagent-haxe/`](tinyagent-haxe/)     | ✅ Complete (1–8) | **Haxe 4.3 + hxcpp**; `curl -K -` subprocess; small inline-C++ POSIX shim |
| Swift    | [![Swift](https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white)](tinyagent-swift/)     | [`tinyagent-swift/`](tinyagent-swift/)   | ✅ Complete (1–8) | **Swift 6.2 + SwiftPM**; `URLSession` streaming; `posix_spawn` process groups; build plugin embeds prompts |
| Rust     | [![Rust](https://img.shields.io/badge/Rust-000000?logo=rust&logoColor=white)](tinyagent-rust/)         | [`tinyagent-rust/`](tinyagent-rust/)     | ✅ Complete (1–8) | **Cargo / Rust**; hand-rolled SSE, raw termios line editor, `include_str!` embedded prompts |
| Bun      | [![Bun](https://img.shields.io/badge/Bun-000000?logo=bun&logoColor=white)](tinyagent-bun/)             | [`tinyagent-bun/`](tinyagent-bun/)       | ✅ Complete (1–8) | **Bun / TypeScript**; `bun build --compile` single binary; embedded prompts; native `fetch` SSE |
| C        | [![C](https://img.shields.io/badge/C-A8B9CC?logo=c&logoColor=black)](tinyagent-c/)                     | [`tinyagent-c/`](tinyagent-c/)           | ✅ Complete (1–8) | **C**, zero third-party deps; arena allocator, hand-rolled JSON & SSE, `gen/prompts.h` embedded prompts |
| Odin     | [![Odin](https://img.shields.io/badge/Odin-3882D2?logoColor=white)](tinyagent-odin/)                   | [`tinyagent-odin/`](tinyagent-odin/)     | ✅ Complete (1–8) | **Odin 2026-09**, stdlib-only (`core:`); `curl -K -` with `poll()` idle timeout; `#load` prompts; 473 KB binary |
| Fortran  | [![Fortran](https://img.shields.io/badge/Fortran-734F96?logo=fortran&logoColor=white)](tinyagent-fortran/) | [`tinyagent-fortran/`](tinyagent-fortran/) | ✅ Complete (1–8) | **gfortran 16.2** (Fortran 2018/2023); `elemental` UTF-8 line editor, arena JSON, 2D tool matrix, C POSIX shim; 338 KB binary |
| Verilog  | [![SystemVerilog](https://img.shields.io/badge/Verilog-007ACC?logoColor=white)](tinyagent-verilog/)    | [`tinyagent-verilog/`](tinyagent-verilog/) | ✅ Complete (1–8) | **Verilator 5.054** (SystemVerilog); clocked top-level FSM, 128-bit bit-vector ULID, 10-bit `TOOL_MASK` ROM, DPI-C POSIX bridge |
| Make     | [![GNU Make](https://img.shields.io/badge/GNU%20Make-A42E2B?logo=gnu&logoColor=white)](tinyagent-make/) | [`tinyagent-make/`](tinyagent-make/)     | ✅ Complete (1–8) | **GNU Make 3.81** + `jq`; native Make provider resolution, `tool-*` targets, recursive `$(MAKE)` delegate; documented POSIX helpers |
| Prolog   | [![SWI-Prolog](https://img.shields.io/badge/Prolog-74283C?logo=prolog&logoColor=white)](tinyagent-prolog/) | [`tinyagent-prolog/`](tinyagent-prolog/) | ✅ Complete (1–8) | **SWI-Prolog 11**, 100% pure Prolog; `term_expansion` prompts, DCG SSE/CSI parsers, zipper UTF-8 editor, `qsave_program` 258 KB binary |
| Forth    | [![Gforth](https://img.shields.io/badge/Forth-5C4B51?logoColor=white)](tinyagent-forth/)               | [`tinyagent-forth/`](tinyagent-forth/)   | ✅ Complete (1–8) | **Gforth 0.7.3** (`gforth-fast`); `create ... c,` prompts, 8-cell JSON arena, 9-bit tool mask, `c-library` POSIX bridge |
| Janet    | [![Janet](https://img.shields.io/badge/Janet-4B32C3?logoColor=white)](tinyagent-janet/)                | [`tinyagent-janet/`](tinyagent-janet/)   | ✅ Complete (1–8) | **Janet 1.42** (`libjanet.a`); PEGs for JSON/SSE/CSI/templates; 844 KB single native binary; 8.7 ms cold start |
| Tcl      | [![Tcl](https://img.shields.io/badge/Tcl-1D4E89?logoColor=white)](tinyagent-tcl/)                      | [`tinyagent-tcl/`](tinyagent-tcl/)       | ✅ Complete (1–8) | **Tcl 8.5** (`-framework Tcl`); tagged JSON lists, `string map` prompts; 134 KB single native binary; 7.5 ms cold start |
| Go       | [![Go](https://img.shields.io/badge/Go-00ADD8?logo=go&logoColor=white)](tinyagent-go/)                 | [`tinyagent-go/`](tinyagent-go/)         | ✅ Complete (1–8) | **Go 1.27**, zero external deps; `net/http` streaming, `//go:embed` prompts; 6.4 MB binary; 4.4 ms cold start |
| Zig      | [![Zig](https://img.shields.io/badge/Zig-F7A41D?logo=zig&logoColor=black)](tinyagent-zig/)             | [`tinyagent-zig/`](tinyagent-zig/)       | ✅ Complete (1–8) | **Zig 0.16**, `@embedFile` prompts, explicit allocators; 792 KiB binary; 2.3 ms cold start |
| Lua      | [![Lua](https://img.shields.io/badge/Lua-2C2D72?logo=lua&logoColor=white)](tinyagent-lua/)             | [`tinyagent-lua/`](tinyagent-lua/)       | ✅ Complete (1–8) | **Lua 5.5** (`liblua.a`); `package.preload` bundled modules + POSIX C host; 359 KB static binary; 4.3 ms cold start |
| Racket   | [![Racket](https://img.shields.io/badge/Racket-9F1D20?logo=racket&logoColor=white)](tinyagent-racket/) | [`tinyagent-racket/`](tinyagent-racket/) | ✅ Complete (1–8) | **Racket 9.3** (`#lang racket/base`); compile-time `define-syntax` prompts, `sync/timeout`, `raco exe` standalone binary |
| Ruby     | [![Ruby](https://img.shields.io/badge/Ruby-CC342D?logo=ruby&logoColor=white)](tinyagent-ruby/)         | [`tinyagent-ruby/`](tinyagent-ruby/)     | ✅ Complete (1–8) | **Ruby 4.0**, stdlib-only (`Net::HTTP`, `io/console`, `Process.spawn` pgroup); zero gems; 90 KB bundled script |
| Pony     | [![Pony](https://img.shields.io/badge/Pony-D96B27?logoColor=white)](tinyagent-pony/)                   | [`tinyagent-pony/`](tinyagent-pony/)     | ✅ Complete (1–8) | **Pony 0.78**, actors + reference capabilities, persistent `json`, C POSIX shim; 1.27 MiB native binary |
| Just     | [![Just](https://img.shields.io/badge/Just-3B82F6?logoColor=white)](tinyagent-just/)                   | [`tinyagent-just/`](tinyagent-just/)     | ✅ Complete (1–8) | **Just 1.58** + `jq`; raw triple-quoted prompts, parameterized `[no-cd]` recipes, recursive `just` delegate |
| Jake     | [![Jake](https://img.shields.io/badge/Jake-10B981?logoColor=white)](tinyagent-jake/)                   | [`tinyagent-jake/`](tinyagent-jake/)     | ✅ Complete (1–8) | **Jake 0.9.9** + `jq`; `@if` provider selection, 24-recipe task graph, recursive `jake` delegate |
| V        | [![V](https://img.shields.io/badge/V-5D87BF?logo=v&logoColor=white)](tinyagent-v/)                     | [`tinyagent-v/`](tinyagent-v/)           | ✅ Complete (1–8) | **V 0.5.2**, stdlib-only (`x.json2`, `$embed_file` prompts, `#flag` POSIX shim); 628 KB binary; 3.4 ms cold start |
| COBOL    | [![COBOL](https://img.shields.io/badge/COBOL-005CA5?logoColor=white)](tinyagent-cobol/)                | [`tinyagent-cobol/`](tinyagent-cobol/)   | ✅ Complete (1–8) | **GnuCOBOL 3.2.0** (`cobc -x -free`); `COPY` hex-embedded prompts, iterative 4-frame delegate stack, POSIX C bridge; 202 KB binary; 5.2 ms cold start |

Per-track detail — progress, build notes, deviations, tradeoffs — lives in each implementation's `README.md` and `JOURNAL.md`.

### Planned languages

_Not started. These get picked up once the spec and the reference tracks are tight enough that an agent can take one from an empty directory to a passing step 8 on its own._

_Chosen for paradigm contrast rather than for convenience: every entry below is ⬜ not started, and every one of them has to clear the same axioms — one binary, prompts embedded at build time, no alternate screen, cold start under 300 ms. A few (PowerShell, Smalltalk, Julia) land outside that last budget by construction; the build-file runners (Make, Just, Jake) land outside the one-binary axiom entirely. Closing those gaps, or documenting precisely why they can't be closed, is part of the result. Directory naming is always `tinyagent-<lang>/`._

#### Systems & low-level

| Language                                  | What it stresses                                                          |
| ----------------------------------------- | ------------------------------------------------------------------------- |
| [C++](https://isocpp.org)                 | RAII + `<format>`; how much stdlib before the comparison stops meaning something |
| [D](https://dlang.org)                    | CTFE and mixins do the codegen; GC vs `@nogc`, ranges, `ldc2`             |
| [Ada](https://ada-lang.io)                | Contracts, strong typing and tasking; a safety-critical posture           |
| [Hare](https://harelang.org)              | No runtime, no generics, small stdlib; C's discipline, modern spelling    |
| [C3](https://c3-lang.org)                 | C evolution: modules, contracts, optionals, slices                        |
| [Hylo](https://hylo-lang.org)             | Mutable value semantics and lifetimes without a borrow checker            |

#### Functional & type-theoretic

| Language                                    | What it stresses                                                       |
| ------------------------------------------- | ---------------------------------------------------------------------- |
| [Haskell](https://www.haskell.org)          | Laziness and monad transformers, then strictness annotations to hit 300 ms |
| [Gleam](https://gleam.run)                  | BEAM concurrency with a Rust-ish type system; OTP supervises delegates |
| [Elixir](https://elixir-lang.org)           | Actors, `Task`/`GenServer`, config as data; the script-vs-release gap  |
| [Erlang](https://www.erlang.org)            | The purest actor story; records vs maps vs binaries as the data model  |
| [Clojure](https://clojure.org)              | Transducers and `deps.edn`; JVM cold start is the fight                |
| [Common Lisp](https://common-lisp.net)      | Macros all the way down; image vs dumped executable                    |
| [Roc](https://roc-lang.org)                 | Platform/application split; how much of the agent lives in the host    |
| [Standard ML](https://sml-family.org)       | MLton's whole-program optimisation, functors, zero FFI ceremony        |
| [Koka](https://koka-lang.github.io)         | Algebraic effect handlers + Perceus reference counting, compiles to C  |
| [Lean 4](https://lean-lang.org)             | Dependent types, `do`-notation IO, its own runtime and `lake`          |
| [ReScript](https://rescript-lang.org)       | OCaml semantics, JS output, near-instant compiler, tiny runtime        |

#### JVM, .NET & managed

| Language                                             | What it stresses                                                   |
| ---------------------------------------------------- | ------------------------------------------------------------------ |
| [Java](https://dev.java)                             | Virtual threads vs one thread per stream; `jlink` and native-image budget |
| [C#](https://dot.net)                                | `async`/`await`, `System.Text.Json`, NativeAOT vs JIT startup      |
| [Scala](https://www.scala-lang.org)                  | `given`s, case classes, and how much sbt weighs before hello world |
| [Groovy](https://groovy-lang.org)                    | Dynamic by default, `@CompileStatic` when it hurts, Gradle-native  |
| [PowerShell](https://microsoft.com/powershell)       | Object pipelines instead of text; `pwsh` on macOS, startup as a feature |

#### Scripting & dynamic

| Language                              | What it stresses                                                    |
| ------------------------------------- | ------------------------------------------------------------------- |
| [Python](https://www.python.org)      | `asyncio`/`httpx`; 300 ms takes real care                           |
| [PHP](https://www.php.net)            | Generators and `curl` streaming; a cold start you get almost for free |
| [Crystal](https://crystal-lang.org)   | Ruby feel with static types, fibers, `--release` binaries           |
| [Raku](https://raku.org)              | Grammars for the SSE/JSON parsing, built-in concurrency             |
| [Wren](https://wren.io)               | Tiny class-based VM with fibers; `wren-cli` plus a curl subprocess  |
| [Mojo](https://www.modular.com/mojo)  | Python syntax with ownership; MLIR, and a language still moving    |

#### Declarative, array & scientific

| Language                                        | What it stresses                                              |
| ----------------------------------------------- | ------------------------------------------------------------- |
| [Julia](https://julialang.org)                  | Multiple dispatch, JIT warm-up vs `--compile=min`             |
| [BQN](https://mlochbaum.github.io/BQN)          | Tacit array code for reshaping JSON; CBQN as the runtime      |

#### Paradigm probes

| Language                                              | What it stresses                                                |
| ----------------------------------------------------- | --------------------------------------------------------------- |
| [Zed](https://github.com/zedlanguage/zed)             | Reactive dataflow where the program is a value DAG              |
| [Zerolang](https://zerolang.ai)                       | Graph-is-the-program, agent-checked patches, readable projections |
| [Unison](https://www.unison-lang.org)                 | Content-addressed code; no build-or-link step in the usual sense |
| [Pharo](https://pharo.org)                            | Live image and message passing; where the "single binary" goes  |

_First three to start with, if the choice is free: **Pony**, **Koka** and **Unison** — none of the three has a covered analogue among the eight complete tracks._

**On the build-file tracks (Make, Just, Jake).** None of these are here as a joke. All three can express the loop: a `turn` target that runs the next model call, a target per tool, provider selection at the top of the file, session state in files, and `jq` standing in for the data model a language would have given you. The differences worth measuring are real — Make is the most hostile (string-only, one shell per line, tabs) and the most interesting for exactly that reason; Just gives real parameters and shebang recipes, so a whole program fits inside one recipe; Jake adds conditionals, namespaced imports and typo-corrected diagnostics. What none of them can do is hold state between targets, so the REPL loop, the SSE parser and the safe buffer fall into shell: the artifact becomes a build file plus `jq`, `curl` and the shell, not one binary. Three things to settle before any of them starts, and to judge all three by equally: (1) the harness assumes a binary (`scripts/track.sh bin`, `smoke.sh <binary>`), so each track ships a three-line wrapper script as its "binary"; (2) prompts get inlined into the build file at "build" time, since there is no compile step to embed anything in; (3) the axiom-4 line editor is not expressible in any of the three — either it stays a helper and is recorded as a deviation, or the track shells out to a shared editor process, which [`../ledix`](../ledix) specs as a standalone Rust utility (`ledix -p '> '`, line on stdout, terminal restored before the turn). A build-file track that passes steps 1–8 with those deviations documented is a better result than one quietly scored against different rules.

_Considered and left off for now: V, Free Pascal, Perl 5, Idris 2, Agda, PureScript, Fennel, Grain, Bosque, Objective-C — plus Elm (browser-only), Solidity (no general IO) and Nix (no HTTP client in the language)._

---

## Quick start

_Pick any track and run it. The command surface is identical across every complete track._

```sh
cp .env.example .env        # add OPENAI_API_KEY (and ANTHROPIC_API_KEY if you use it)

just                        # list recipes
just nim                    # build the Nim track and open its REPL in the current directory
just ocaml "summarize this repo"           # one headless turn (--prompt)
just dart --resume last --prompt "and now?"  # flags pass straight through
just smoke kotlin           # smoke-test one track against the real providers
just tui swift              # render-check one track's terminal UI against the goldens
just test                   # smoke + TUI-test all eight in parallel
```

To run an agent on another project, call the Justfile from there: `cd ~/code/my-project && just -f ~/code/tinyagent/Justfile swift`. Each `tinyagent-<lang>/` also keeps its own `just dev [path]`, `build`, `install`.

Every `Justfile` loads the repo-root `.env`. **Per-implementation prerequisites** (OCaml switch, .NET SDK, Nim toolchain, and so on) are documented in each `tinyagent-<lang>/README.md`.

### Providers

Two wire formats, no provider-specific clients. Defaults to OpenAI `gpt-6-luna` for all three agents.

| Variable                                                  | Effect                                                              |
| --------------------------------------------------------- | ------------------------------------------------------------------- |
| `TINYAGENT_PROVIDER`                                      | `openai` (default, Chat Completions) or `anthropic` (Messages)      |
| `TINYAGENT_MODEL`                                         | Model for every agent                                               |
| `TINYAGENT_<AGENT>_PROVIDER`, `TINYAGENT_<AGENT>_MODEL`   | Per agent: `EXPLORER`, `PLANNER`, `CODER`                           |
| `OPENAI_BASE_URL`                                         | Any OpenAI-compatible server — Groq, OpenRouter, Ollama, vLLM, …    |
| `ANTHROPIC_BASE_URL`                                      | Any Anthropic-compatible server or proxy                            |
| `OPENAI_REASONING_EFFORT`                                 | Defaults to `none` (required for tools on OpenAI reasoning models); empty omits it |

Full contract: [`SPECIFICATION.md` → Providers](SPECIFICATION.md#providers).

---

## The experiment

_What we're actually comparing, and why a shared spec makes the comparison fair._

Modern AI coding agents — Claude Code, Cursor, Codex, and others — are full-featured products: permission systems, MCP servers, compaction strategies, IDE integrations, cloud indexing. `tinyagents` strips that down to a narrower question:

> **What is the smallest thing that still qualifies as an agent you would actually use — and what does it look like in each language?**

Every language has its own favoured shapes: discriminated unions, actor mailboxes, compile-time macros, effect rows, channels, traits. The spec is deliberately small so the implementation is where the interesting part happens. Running the same brief across every track lets us compare, on equal footing:

- **Lines of code** required for the same feature set
- **Cold-start latency** and release binary size
- **Developer-loop friction** — build, test, iterate
- **Idiomatic fit** — how naturally the language expresses each concept
- **Compiler leverage** — what the type system catches for free

---

## Architecture

_The shared mental model every implementation follows. The full contract — tool schemas, wire format, prompt templates, step-by-step build order — lives in [`SPECIFICATION.md`](SPECIFICATION.md)._

### Agent state and data model

A session is an **append-only JSONL log** plus two small sibling files. One of three agents is active at a time; each agent is a bundle of (model, system prompt, tool subset). The conversation flows through a tool-use loop and streams every turn, tool call, and tool result into the log. Older turns stay addressable through `read_history`, so there is no compaction.

```mermaid
flowchart LR
  U([User])
  T["Scrollback transcript<br/>+ one-line prompt editor"]
  A{{"Active agent<br/>explorer · planner · coder"}}
  X["Tools<br/>bash · grep · read · write<br/>read_history · task_* · delegate"]
  L[("&lt;ulid&gt;.jsonl<br/>append-only session log")]
  M[("&lt;ulid&gt;.meta.json<br/>rewritten on close")]
  K[("&lt;ulid&gt;/tasks-*.json<br/>active task list")]

  U <--> T
  T <--> A
  A -- tool_use --> X
  X -- tool_result --> A
  A -- append message --> L
  X -- append tool_use / tool_result --> L
  L -. safe buffer + read_history .-> A
  A -. rewrite on close .-> M
  X -. task_create / task_update .-> K
  A -. delegate .-> A
```

Every entry in the JSONL log carries a `type` discriminator — `session_start`, `message`, `tool_use`, `tool_result`, `delegate_start`, `delegate_end` — and an `agent` tag so per-agent conversation views can be reconstructed without storing them separately. See [`SPECIFICATION.md` → Data model](SPECIFICATION.md#data-model) for the wire shape.

### Axioms

The seven invariants every track commits to. Details and rationale for each live in [`SPECIFICATION.md` → Design axioms](SPECIFICATION.md#design-axioms).

1. **One agent per session, specialists by delegation** — `coder` (default) implements and verifies; `planner` produces a task list without touching files; `explorer` does fast read-only recon. A session runs one of them (`--agent` picks it); the others are reached through `delegate`. No in-session switching, no UI-level mode or permission overlay.
2. **No permission layer** — every agent sees the same `bash`. Agent-specific restraint is shaped **through the system prompt**, not through tool filtering.
3. **No context compaction** — conversation is never summarised. A **30%-of-context safe buffer** holds recent entries; older entries become random-access through the `read_history` tool, which returns rendered summaries plus an `expand_index` for full retrieval.
4. **Scrollback transcript, one-line editor** — output streams into the terminal's own scrollback (no alternate screen, scroll regions or footer). The only raw-mode code is the prompt line editor (backspace, arrows, history, word kills, bracketed paste), which restores the terminal before every turn. Rendering is specified cell for cell and checked by `scripts/tui-test`.
5. **JSONL as the system of record** — one append-only file at `~/.tinyagent/sessions/<ulid>.jsonl`, inspectable with `jq`, replayable, greppable. No SQLite, no binary formats.
6. **Single-binary distribution** — one artifact per language. Prompts are embedded at build time; nothing is read off disk at runtime for the agent definitions themselves.
7. **Speed as a feature** — **cold start under 300 ms, first token under one second** on a fast network. Every design choice is weighed against startup and interactive latency.

---

## Repository layout

_Where to look for what. Every `tinyagent-<lang>/` has the same shape on the outside._

```
tinyagent/
├── README.md              – this file
├── SPECIFICATION.md                – authoritative design contract
├── Justfile               – `just <lang> [prompt]`, `just smoke <lang>`, `just tui <lang>`, `just test`
├── scripts/               – smoke.sh (conformance check), tui-test (screen goldens), track.sh (build + launch any track)
├── tests/tui/             – keystroke scripts + expected screens, one pair per scenario
├── tui/                   – reference prototypes and design notes for the line editor and scrollback
│
├── tinyagent-ocaml/       – OCaml    · dune, stdlib-only
├── tinyagent-fsharp/      – F#       · .NET 10
├── tinyagent-nim/         – Nim      · stdlib-only
├── tinyagent-dart/        – Dart     · stdlib-only, AOT
├── tinyagent-haxe/        – Haxe     · hxcpp + curl
├── tinyagent-kotlin/      – Kotlin   · JVM + GraalVM native-image
├── tinyagent-swift/       – Swift    · SwiftPM
├── tinyagent-rust/        – Rust     · Cargo, raw termios, hand-rolled SSE
├── tinyagent-bun/         – Bun      · TypeScript, bun build --compile
├── tinyagent-c/           – C        · zero deps, arena allocator, hand-rolled JSON/SSE
├── tinyagent-odin/        – Odin     · stdlib-only, #load prompts
├── tinyagent-fortran/     – Fortran  · gfortran 16.2, arena JSON, C POSIX shim
├── tinyagent-verilog/     – Verilog  · Verilator 5.054, clocked FSM, DPI-C shim
├── tinyagent-make/        – Make     · GNU Make 3.81 + jq, recursive $(MAKE) delegate
├── tinyagent-prolog/      – Prolog   · SWI-Prolog 11, pure Prolog, DCGs, zipper editor
├── tinyagent-forth/       – Forth    · Gforth 0.7.3, JSON arena, c-library POSIX shim
├── tinyagent-janet/       – Janet    · libjanet.a single binary (844 KB), PEGs
├── tinyagent-tcl/         – Tcl      · -framework Tcl single binary (134 KB)
├── tinyagent-go/          – Go       · Go 1.27, zero deps, net/http, //go:embed
├── tinyagent-zig/         – Zig      · Zig 0.16, @embedFile, 792 KiB binary
├── tinyagent-lua/         – Lua      · Lua 5.5, liblua.a static binary (359 KB)
├── tinyagent-racket/      – Racket   · Racket 9.3, raco exe, compile-time macros
├── tinyagent-ruby/        – Ruby     · Ruby 4.0, stdlib-only, zero gems
├── tinyagent-pony/        – Pony     · Pony 0.78, actors + ref caps, 1.27 MiB binary
├── tinyagent-just/        – Just     · Just 1.58 + jq, parameterized [no-cd] recipes
├── tinyagent-jake/        – Jake     · Jake 0.9.9 + jq, @if task graph
├── tinyagent-v/           – V        · V 0.5.2, $embed_file prompts, 628 KB binary
├── tinyagent-cobol/       – COBOL    · GnuCOBOL 3.2.0, COPY prompts, 202 KB binary
└── tinyagent-sema/        – Sema     · VM-hosted
```

Every `tinyagent-<lang>/` follows the same outer shape:

```
tinyagent-<lang>/
├── README.md              – build, status, deviations from SPEC
├── JOURNAL.md             – tradeoffs, LOC, what fought the implementer
├── Justfile               – shared command surface (identical target set)
├── prompts/               – explorer.md, planner.md, coder.md (identical content)
└── src/ … (or bin/ + lib/ — idiomatic to the language)
```

---

## Command surface

_The `Justfile` recipes every track exposes. Learn them once; they work everywhere._

| Recipe               | Purpose                                                                |
| -------------------- | ---------------------------------------------------------------------- |
| `just`               | List recipes (default target; **never builds**)                        |
| `just dev [path]`    | Build a debug binary and run it; optional `[path]` is the starting cwd |
| `just build`         | Debug build                                                            |
| `just build-release` | Optimised build                                                        |
| `just clean`         | Remove build artefacts                                                 |
| `just install`       | Release build, then copy to `~/.local/bin/tinyagent-<lang>`            |
| `just uninstall`     | Remove the installed binary                                            |
| `just tui <lang> [scenario…]` | Render-check the terminal UI against `tests/tui/*.screen` goldens |

Override the install location with **`LOCAL_BIN=/path/to/bin`**.

---

## Adding a new language

_The checklist for starting a planned track without breaking the contract._

1. **Pick a language from [Planned languages](#planned-languages)** and copy a complete `tinyagent-<lang>/` as a skeleton.
2. Replace the toolchain manifest and entrypoint stub.
3. **Keep the `Justfile` target set identical** — tests may fail until later steps.
4. Copy the `prompts/` directory **verbatim** — contents are identical across implementations.
5. Follow [`SPECIFICATION.md` → Implementation sequence](SPECIFICATION.md) in order. **Do not copy another implementation's source layout** — let the language dictate the shape.
6. Record findings in `JOURNAL.md` (LOC, build time, what was elegant, what fought back). Document deviations in `README.md` under a _Notable deviations from SPEC_ heading.

### Kicking one off with a coding agent

The tracks themselves are small enough that Claude, Cursor, Codex — or your agent of choice — can bootstrap one with the right brief. Paste something like this into the agent and point it at a freshly copied `tinyagent-<lang>/` skeleton:

```text
You are implementing a new track of `tinyagents` in [LANGUAGE/FRAMEWORK].

Start by reading the top-level SPECIFICATION.md in full — it is the authoritative contract. Then
look at one reference implementation (for example tinyagent-ocaml/ or tinyagent-nim/)
to see the shape of a finished track. Do NOT port that track's file layout — pick what
is idiomatic to [LANGUAGE/FRAMEWORK].

Work one step at a time, following SPECIFICATION.md → "Implementation sequence" (steps 1–8).
Begin with step 1: a "Hello REPL" — the prompt line editor (backspace, arrows,
history, word kills, bracketed paste) plus a hardcoded status line, with output
streaming into the terminal's normal scrollback. Never enter the alternate screen
buffer and never draw a footer. `scripts/tui-test` must pass on the shared goldens.

Ground rules:
- Justfile target set must match the other tracks exactly.
- Prompts in prompts/ are copied verbatim from another track.
- Ship a single binary; embed the prompts at build time.
- Favour [LANGUAGE/FRAMEWORK]'s native idioms for concurrency, IO, and data modelling
  over porting patterns from another language.
- Track LOC, build time, surprises, and deviations in JOURNAL.md as you go.

When a step is done, verify with the criteria in SPECIFICATION.md → "Verification (per step)"
before moving on. Stop and ask before relaxing any Design axiom.
```

Adjust the `[LANGUAGE/FRAMEWORK]` placeholder (e.g. `Rust`, `Go + Bubble Tea`, `Zig`, `Gleam`) and hand the agent the working directory of the new track.
