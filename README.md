# tinyagents

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Spec](https://img.shields.io/badge/spec-SPEC.md-informational)](SPEC.md)
[![Implementations](https://img.shields.io/badge/implementations-7-8A2BE2)](#implementations)
[![Topic: coding-agents](https://img.shields.io/badge/topic-coding--agents-0A7BBB)](https://github.com/topics/coding-agents)
[![Topic: agentic-engineering](https://img.shields.io/badge/topic-agentic--engineering-0A7BBB)](https://github.com/topics/agentic-engineering)
[![Topic: experiment](https://img.shields.io/badge/topic-experiment-0A7BBB)](https://github.com/topics/experiment)

A minimal AI coding agent with an inline-TUI — specified once, reimplemented in many languages to compare how each language expresses the same problem.

One authoritative specification ([`SPEC.md`](SPEC.md)). Many parallel implementations under `tinyagent-<lang>/`. Identical feature set, identical command surface, identical on-disk JSONL format. Different idioms, different tradeoffs, different shapes.

---

## Implementations

| Language | Badge | Directory | Status | Toolchain highlights |
| --- | --- | --- | --- | --- |
| OCaml  | [![OCaml](https://img.shields.io/badge/OCaml-EC6813?logo=ocaml&logoColor=white)](tinyagent-ocaml/)       | [`tinyagent-ocaml/`](tinyagent-ocaml/)     | Steps 1–8   | dune, stdlib-only; `curl` shell-out for HTTP; hand-rolled SSE |
| F#     | [![F#](https://img.shields.io/badge/F%23-378BBA?logo=fsharp&logoColor=white)](tinyagent-fsharp/)         | [`tinyagent-fsharp/`](tinyagent-fsharp/)   | Steps 1–8   | .NET 10, `MailboxProcessor`, Spectre.Console |
| Nim    | [![Nim](https://img.shields.io/badge/Nim-FFE953?logo=nim&logoColor=black)](tinyagent-nim/)               | [`tinyagent-nim/`](tinyagent-nim/)         | Steps 1–8   | Nim 2.2, stdlib-only; `staticRead` prompts; direct ANSI |
| Haxe   | [![Haxe](https://img.shields.io/badge/Haxe-EA8220?logo=haxe&logoColor=white)](tinyagent-haxe/)           | [`tinyagent-haxe/`](tinyagent-haxe/)       | In progress | Haxe 4.3 + hxcpp; `haxe.Http` on worker threads; hand-rolled SSE |
| Kotlin | [![Kotlin](https://img.shields.io/badge/Kotlin-7F52FF?logo=kotlin&logoColor=white)](tinyagent-kotlin/)   | [`tinyagent-kotlin/`](tinyagent-kotlin/)   | In progress | Kotlin 2.1 / JVM with GraalVM native-image; Ktor SSE; Mordant |
| Swift  | [![Swift](https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white)](tinyagent-swift/)       | [`tinyagent-swift/`](tinyagent-swift/)     | In progress | Swift 6.2 + SwiftPM; `URLSession` streaming; `swift-subprocess` |
| Sema   | [![Sema](https://img.shields.io/badge/Sema-1.13-6E40C9)](tinyagent-sema/)                                | [`tinyagent-sema/`](tinyagent-sema/)       | In progress | Sema 1.13 VM; native `llm/chat`, `deftool`, `defagent` |

Implementation *steps* follow [`SPEC.md` → Implementation sequence](SPEC.md) (1. Hello TUI → 8. `read_history` + planner). Per-track detail — build notes, deviations, tradeoffs — lives in each implementation's `README.md` and `JOURNAL.md`.

---

## Quick start

```sh
export ANTHROPIC_API_KEY=…
export GROQ_API_KEY=…

cd tinyagent-ocaml          # or -fsharp, -nim, -haxe, -kotlin, -swift, -sema
just                        # list recipes
just dev ~/code/my-project  # build and launch the agent in that directory
```

Per-implementation prerequisites (OCaml switch, .NET SDK, Nim toolchain, …) are documented in each `tinyagent-<lang>/README.md`.

---

## The experiment

Modern AI coding agents (Claude Code, Cursor, Codex, and others) are full-featured products — permission systems, MCP servers, compaction strategies, IDE integrations, cloud indexing. **tinyagents** asks a narrower question:

> What is the smallest thing that still qualifies as an agent you would actually use — and what does it *look like* in each language?

Every language has its own favoured shapes: discriminated unions, actor mailboxes, compile-time macros, effect rows, channels, traits. The spec is deliberately small; the interesting part is how each language answers it.

Running the same brief across seven tracks lets us compare, on equal footing:

- Lines of code required for the same feature set
- Cold-start latency and release binary size
- Developer-loop friction (build, test, iterate)
- How naturally the language expresses each concept
- What the compiler and type system catch for free

---

## Design contract

The full contract lives in [`SPEC.md`](SPEC.md). In brief, every implementation commits to:

1. **Three specialised agents, not modes** — `explorer` (fast recon), `planner` (design), `coder` (implement and verify).
2. **No permission overlay** — agent behaviour is shaped by the system prompt, not by tool filtering.
3. **No context compaction** — the conversation is append-only JSONL; older entries become random-access through a `read_history` tool backed by a 30%-of-context safe buffer.
4. **Inline TUI** — a fixed four-line footer driven by `DECSTBM`; the terminal's own scrollback holds the transcript. No alternate-screen buffer.
5. **JSONL as the system of record** — one append-only file per session at `~/.tinyagent/sessions/<ulid>.jsonl`, with a sibling `<ulid>.meta.json`.
6. **Single-binary distribution** — no runtime prerequisites beyond `~/.local/bin` on `PATH`.
7. **Speed as a feature** — cold start under 300 ms, first token under one second.

---

## Repository layout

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

## Shared command surface

Every implementation ships a `Justfile` exposing exactly this target set:

| Recipe                | Purpose                                                                |
| --------------------- | ---------------------------------------------------------------------- |
| `just`                | List recipes (default target; never builds)                            |
| `just dev [path]`     | Build a debug binary and run it; optional `[path]` is the starting cwd |
| `just build`          | Debug build                                                            |
| `just build-release`  | Optimised build                                                        |
| `just clean`          | Remove build artefacts                                                 |
| `just install`        | Release build, then copy to `~/.local/bin/tinyagent-<lang>`            |
| `just uninstall`      | Remove the installed binary                                            |

Override the install location with `LOCAL_BIN=/path/to/bin`.

---

## Provider defaults

| Agent    | Provider  | Model                                        |
| -------- | --------- | -------------------------------------------- |
| explorer | Groq      | `meta-llama/llama-4-scout-17b-16e-instruct`  |
| planner  | Anthropic | `claude-opus-4-7`                            |
| coder    | Anthropic | `claude-opus-4-7`                            |

Credentials are read from `ANTHROPIC_API_KEY` and `GROQ_API_KEY`; implementations fail fast on first use when either is missing.

---

## Adding a new language

1. Copy an existing `tinyagent-<lang>/` directory as a skeleton.
2. Replace the toolchain manifest and entrypoint stub.
3. Keep the `Justfile` target set identical (tests may fail until later steps).
4. Copy the `prompts/` directory verbatim — contents are identical across implementations.
5. Follow [`SPEC.md` → Implementation sequence](SPEC.md) in order; do not copy another implementation's source layout. Let the language dictate the shape.
6. Record findings in `JOURNAL.md` (LOC, build time, what was elegant, what fought back). Document deviations in `README.md` under a *Notable deviations from SPEC* heading.

---

## Findings

Aggregated commentary will appear here as each track reaches step 8. The authoritative version of each track's notes stays in its `JOURNAL.md`; this section surfaces the standout comparisons (LOC, cold start, binary size, what surprised the implementer).

---

## Intent

`tinyagents` is not a library, a framework, or a product. It is an exhibit — a non-trivial but well-scoped problem used as a lens to compare languages in earnest. The agent is the MacGuffin; the comparison is the subject.

---

## License

MIT — see [`LICENSE`](LICENSE).
