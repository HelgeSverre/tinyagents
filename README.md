# tinyagents

[![license](https://img.shields.io/badge/license-MIT-1a7f37?style=flat-square&labelColor=24292f)](LICENSE)
[![complete](https://img.shields.io/badge/complete-8%20of%208-8250df?style=flat-square&labelColor=24292f)](#implementations)
[![planned](https://img.shields.io/badge/planned-49-57606a?style=flat-square&labelColor=24292f)](#planned-languages)
[![spec](https://img.shields.io/badge/spec-SPECIFICATION.md-9a6700?style=flat-square&labelColor=24292f)](SPECIFICATION.md)

A minimal AI coding agent with an inline-TUI — specified once, reimplemented in many languages to compare how each language expresses the same problem.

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

Per-track detail — progress, build notes, deviations, tradeoffs — lives in each implementation's `README.md` and `JOURNAL.md`.

### Planned languages

_Not started. These get picked up once the spec and the reference tracks are tight enough that an agent can take one from an empty directory to a passing step 8 on its own._

| Language        | Status         | Language       | Status         | Language           | Status         |
| --------------- | -------------- | -------------- | -------------- | ------------------ | -------------- |
| Rust            | ⬜ Not started | Go             | ⬜ Not started | Zig                | ⬜ Not started |
| C               | ⬜ Not started | C++            | ⬜ Not started | Odin               | ⬜ Not started |
| Gleam           | ⬜ Not started | Elixir         | ⬜ Not started | Erlang             | ⬜ Not started |
| Haskell         | ⬜ Not started | Clojure        | ⬜ Not started | Common Lisp        | ⬜ Not started |
| Racket          | ⬜ Not started | Crystal        | ⬜ Not started | Ruby               | ⬜ Not started |
| Python          | ⬜ Not started | TypeScript/Bun | ⬜ Not started | PHP                | ⬜ Not started |
| Lua             | ⬜ Not started | Java           | ⬜ Not started | C#                 | ⬜ Not started |
| Scala           | ⬜ Not started | Julia          | ⬜ Not started | Roc                | ⬜ Not started |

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
just test                   # smoke-test all eight in parallel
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
  T["Inline TUI<br/>(fixed footer + terminal scrollback)"]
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
├── Justfile               – `just <lang> [prompt]`, `just smoke <lang>`, `just test`
├── scripts/               – smoke.sh (conformance check), track.sh (build + launch any track)
├── tui/                   – reference ANSI/DECSTBM prototypes for the footer pattern
│
├── tinyagent-ocaml/       – OCaml    · dune, stdlib-only
├── tinyagent-fsharp/      – F#       · .NET 10
├── tinyagent-nim/         – Nim      · stdlib-only
├── tinyagent-dart/        – Dart     · stdlib-only, AOT
├── tinyagent-haxe/        – Haxe     · hxcpp + curl
├── tinyagent-kotlin/      – Kotlin   · JVM + GraalVM native-image
├── tinyagent-swift/       – Swift    · SwiftPM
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
Begin with step 1: a "Hello TUI" that renders the inline four-line footer with
DECSTBM (scroll region) + cursor save/restore on raw stdin, with normal terminal
scrollback above. Do not enter the alternate screen buffer.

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
