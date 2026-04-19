# tinyagents

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Implementations: 7](https://img.shields.io/badge/implementations-7-8A2BE2)](#implementations)
[![Spec](https://img.shields.io/badge/spec-SPEC.md-EC6813)](SPEC.md)

A minimal AI coding agent with an inline-TUI — specified once, reimplemented in many languages to compare how each language expresses the same problem.

One authoritative specification ([`SPEC.md`](SPEC.md)). Many parallel implementations under `tinyagent-<lang>/`. Identical feature set, identical command surface, identical on-disk JSONL format. Different idioms, different tradeoffs, different shapes.

---

## Implementations

*The seven tracks. Each row links to the track directory; the toolchain column is a short fingerprint of what that implementation leans on.*

| Language | Badge | Directory | Toolchain highlights |
| --- | --- | --- | --- |
| OCaml  | [![OCaml](https://img.shields.io/badge/OCaml-EC6813?logo=ocaml&logoColor=white)](tinyagent-ocaml/)       | [`tinyagent-ocaml/`](tinyagent-ocaml/)     | **dune**, stdlib-only; `curl` shell-out for HTTP; hand-rolled SSE |
| F#     | [![F#](https://img.shields.io/badge/F%23-378BBA?logo=fsharp&logoColor=white)](tinyagent-fsharp/)         | [`tinyagent-fsharp/`](tinyagent-fsharp/)   | **.NET 10**, `MailboxProcessor`, Spectre.Console |
| Nim    | [![Nim](https://img.shields.io/badge/Nim-FFE953?logo=nim&logoColor=black)](tinyagent-nim/)               | [`tinyagent-nim/`](tinyagent-nim/)         | **Nim 2.2**, stdlib-only; `staticRead` prompts; direct ANSI |
| Haxe   | [![Haxe](https://img.shields.io/badge/Haxe-EA8220?logo=haxe&logoColor=white)](tinyagent-haxe/)           | [`tinyagent-haxe/`](tinyagent-haxe/)       | **Haxe 4.3 + hxcpp**; `haxe.Http` on worker threads; hand-rolled SSE |
| Kotlin | [![Kotlin](https://img.shields.io/badge/Kotlin-7F52FF?logo=kotlin&logoColor=white)](tinyagent-kotlin/)   | [`tinyagent-kotlin/`](tinyagent-kotlin/)   | **Kotlin 2.1 / JVM + GraalVM** native-image; Ktor SSE; Mordant |
| Swift  | [![Swift](https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white)](tinyagent-swift/)       | [`tinyagent-swift/`](tinyagent-swift/)     | **Swift 6.2 + SwiftPM**; `URLSession` streaming; `swift-subprocess` |
| Sema   | [![Sema](https://img.shields.io/badge/Sema-1.13-6E40C9)](tinyagent-sema/)                                | [`tinyagent-sema/`](tinyagent-sema/)       | **Sema 1.13 VM**; native `llm/chat`, `deftool`, `defagent` |

Per-track detail — progress, build notes, deviations, tradeoffs — lives in each implementation's `README.md` and `JOURNAL.md`.

---

## Quick start

*Pick any track and run it. The command surface is identical across all seven.*

```sh
export ANTHROPIC_API_KEY=…
export GROQ_API_KEY=…

cd tinyagent-ocaml          # or -fsharp, -nim, -haxe, -kotlin, -swift, -sema
just                        # list recipes
just dev ~/code/my-project  # build and launch the agent in that directory
```

**Per-implementation prerequisites** (OCaml switch, .NET SDK, Nim toolchain, and so on) are documented in each `tinyagent-<lang>/README.md`.

---

## The experiment

*What we're actually comparing, and why a shared spec makes the comparison fair.*

Modern AI coding agents — Claude Code, Cursor, Codex, and others — are full-featured products: permission systems, MCP servers, compaction strategies, IDE integrations, cloud indexing. `tinyagents` strips that down to a narrower question:

> **What is the smallest thing that still qualifies as an agent you would actually use — and what does it look like in each language?**

Every language has its own favoured shapes: discriminated unions, actor mailboxes, compile-time macros, effect rows, channels, traits. The spec is deliberately small so the implementation is where the interesting part happens. Running the same brief across seven tracks lets us compare, on equal footing:

- **Lines of code** required for the same feature set
- **Cold-start latency** and release binary size
- **Developer-loop friction** — build, test, iterate
- **Idiomatic fit** — how naturally the language expresses each concept
- **Compiler leverage** — what the type system catches for free

---

## Design contract

*What every implementation is required to do. The long version lives in [`SPEC.md`](SPEC.md); these are the non-negotiables.*

1. **Three specialised agents, not modes** — `explorer` (fast recon), `planner` (design), `coder` (implement and verify).
2. **No permission overlay** — agent behaviour is shaped by the system prompt, not by tool filtering.
3. **No context compaction** — the conversation is append-only JSONL; older entries become random-access through a `read_history` tool backed by a **30%-of-context safe buffer**.
4. **Inline TUI** — a fixed four-line footer driven by `DECSTBM`; the terminal's own scrollback holds the transcript. **No alternate-screen buffer.**
5. **JSONL as the system of record** — one append-only file per session at `~/.tinyagent/sessions/<ulid>.jsonl`, with a sibling `<ulid>.meta.json`.
6. **Single-binary distribution** — no runtime prerequisites beyond `~/.local/bin` on `PATH`.
7. **Speed as a feature** — **cold start under 300 ms, first token under one second.**

---

## Repository layout

*Where to look for what. Every `tinyagent-<lang>/` has the same shape on the outside.*

```
tinyagent/
├── README.md              – this file
├── SPEC.md                – authoritative design contract
└── tinyagent-<lang>/
    ├── README.md          – language-specific build, status, deviations
    ├── JOURNAL.md         – tradeoffs, surprises, LOC, what fought the implementer
    ├── Justfile           – shared command surface (identical target set)
    ├── prompts/           – explorer.md, planner.md, coder.md (identical content)
    └── src/ … (or bin/ + lib/ — idiomatic to the language)
```

---

## Command surface

*The `Justfile` recipes every track exposes. Learn them once; they work everywhere.*

| Recipe                | Purpose                                                                |
| --------------------- | ---------------------------------------------------------------------- |
| `just`                | List recipes (default target; **never builds**)                        |
| `just dev [path]`     | Build a debug binary and run it; optional `[path]` is the starting cwd |
| `just build`          | Debug build                                                            |
| `just build-release`  | Optimised build                                                        |
| `just clean`          | Remove build artefacts                                                 |
| `just install`        | Release build, then copy to `~/.local/bin/tinyagent-<lang>`            |
| `just uninstall`      | Remove the installed binary                                            |

Override the install location with **`LOCAL_BIN=/path/to/bin`**.

---

## Providers and models

*Which provider each of the three agents talks to out of the box.*

| Agent    | Provider  | Model                                        |
| -------- | --------- | -------------------------------------------- |
| explorer | Groq      | `meta-llama/llama-4-scout-17b-16e-instruct`  |
| planner  | Anthropic | `claude-opus-4-7`                            |
| coder    | Anthropic | `claude-opus-4-7`                            |

Credentials are read from **`ANTHROPIC_API_KEY`** and **`GROQ_API_KEY`**. Implementations fail fast on first use if either is missing.

---

## Adding a new language

*The checklist for contributing an eighth track without breaking the contract.*

1. **Copy an existing `tinyagent-<lang>/`** as a skeleton.
2. Replace the toolchain manifest and entrypoint stub.
3. **Keep the `Justfile` target set identical** — tests may fail until later steps.
4. Copy the `prompts/` directory **verbatim** — contents are identical across implementations.
5. Follow [`SPEC.md` → Implementation sequence](SPEC.md) in order. **Do not copy another implementation's source layout** — let the language dictate the shape.
6. Record findings in `JOURNAL.md` (LOC, build time, what was elegant, what fought back). Document deviations in `README.md` under a *Notable deviations from SPEC* heading.

---

## Findings

*Cross-track comparison — filled in as each implementation reaches step 8.*

The authoritative version of each track's notes stays in its `JOURNAL.md`. This section surfaces the **standout comparisons** across tracks: LOC, cold start, binary size, what surprised each implementer.

---

## License

**MIT** — see [`LICENSE`](LICENSE).
