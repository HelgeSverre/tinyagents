# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

`tinyagent` is an **experiment**: the same minimal AI coding agent, reimplemented in many languages, to compare how each language expresses the same problem. There is exactly **one** design contract (`SPECIFICATION.md`) and **N** independent implementations under `tinyagent-<lang>/`. Current tracks: OCaml, F#, Nim, Dart, Kotlin, Haxe, Sema, Swift (all complete, steps 1–8); PHP (started). `scripts/smoke.sh <binary> full` is the shared conformance check — every track must pass it.

Read `SPECIFICATION.md` before making any architectural change. It's the authoritative source for JSONL entry shapes, tool signatures, agent definitions, the safe-buffer/`read_history` mechanism, the prompt template shape, and the implementation sequence (steps 1–8). Do not modify `SPECIFICATION.md` casually — drift across N implementations is the expensive thing this repo is designed to avoid.

## Commands

**Top-level** (from repo root):

```sh
just <lang> [prompt]  # build that track, then REPL (no args), one --prompt turn ("text"), or pass -flags through
just smoke <lang>     # scripts/smoke.sh against real providers
just test             # smoke all eight tracks in parallel, logs in .smoke/
just                  # list recipes
```

**Per-project** (inside any `tinyagent-<lang>/`):

```sh
just                 # lists recipes (default target; NEVER runs a build)
just dev [path]      # build + run; optional [path] is the session's starting cwd
just build           # debug build
just build-release   # optimized build
just clean           # remove build artifacts
just install         # release build + copy binary to ~/.local/bin/tinyagent-<lang>
just uninstall       # remove installed binary
```

These targets are a contract — every implementation exposes exactly this set. Override install location with `LOCAL_BIN=/path/to/bin`.

## Architectural invariants (non-negotiable without a SPEC change)

These bets define the project shape. Violating any of them almost certainly means you're building the wrong thing:

1. **One agent per session, specialists by delegation.** explorer (fast recon, read-only) / planner (design + tasks) / coder (implement + verify, default). A session runs one agent for its whole life (`--agent` picks it); the others are reached only via `delegate`. No in-session switching (per-agent history filtering would give the switched-to agent amnesia), no plan-mode, no permission overlay.
2. **YOLO by design.** No permission prompts, no denylists, no sandbox. Agent-specific behavior is shaped **through the system prompt**, not through tool-level filtering. The `bash` tool is uniform across all agents.
3. **No context compaction.** The conversation is an append-only JSONL file. A 30%-of-context "safe buffer" holds recent messages; a `history_manifest` line in the system prompt points at older entries; the agent fetches them via the `read_history` tool (RLM pattern).
4. **Scrollback transcript, one-line editor** — output streams into the terminal's own scrollback (no alternate screen, scroll regions or footer). The only raw-mode code is the prompt line editor (backspace, arrows, history, word kills, bracketed paste), which restores the terminal before every turn. Rendering is specified cell for cell and checked by `scripts/tui-test`.
5. **JSONL for everything persistent.** One append-only file per session at `~/.tinyagent/sessions/<ulid>.jsonl`. Entry types: `session_start | message | tool_use | tool_result | delegate_start | delegate_end`. Session metadata is **derived from the log** (no sidecar `.meta.json` in v1) — static facts from `session_start`, mutable facts by scanning; a `.meta.json` cache is a permitted optimization but never the source of truth. Task list at `sessions/<ulid>/tasks-<uuid>.json`.
6. **Single binary, minimal deps.** If you reach for a library, it should earn its place. All existing implementations ship zero-or-few third-party deps; several are stdlib-only (Nim) or avoid HTTP libraries entirely (OCaml shells out to `curl`).
7. **Prompts embedded at build time.** Every implementation ships the binary with the `prompts/*.md` contents compiled in. No runtime disk reads for prompts.

## Per-project structure (shared)

Every `tinyagent-<lang>/` contains:

- `Justfile` — the shared command surface above
- `prompts/{explorer,planner,coder}.md` — **same content across all implementations**; if you change one, change all of them (and the root `SPECIFICATION.md` if the contract shifts)
- `README.md` — build/run/deviations
- `JOURNAL.md` — tradeoffs, surprises, LOC, startup times, what fought the implementer
- `SPECIFICATION.md` — pointer to the root `SPECIFICATION.md` (authoritative)
- source tree — language-native layout; each implementation picks what fits

Most implementations organize modules along the same axes: `providers/` (OpenAI Chat Completions + Anthropic Messages SSE clients), `tools/` (7 tools + registry), `session/` (JSONL log + meta), `agents/` (specs + loop), `tui` module, top-level runtime. The **layout should be idiomatic to the language** — don't port one implementation's structure into another.

## Implementation spirit

From `SPECIFICATION.md`: *"Don't port idioms across languages. Pick the patterns your language is best at — that's the whole point of this experiment. The spec tells you *what*, not *how*."*

When extending an implementation or adding a new one, lean into what the language is best at: discriminated unions + exhaustive `match` where available, actor mailboxes where idiomatic, variant objects + compile-time `staticRead` in Nim, effect-typed rows where the language supports them, etc. Copying another implementation's file tree is an anti-pattern.

## Adding a new language

1. Copy an existing `tinyagent-<lang>/` as a skeleton.
2. Replace the toolchain manifest and entrypoint stub.
3. Keep the `Justfile` target set identical (tests are allowed to fail until later steps).
4. Copy the `prompts/` directory verbatim (same contents as the other implementations).
5. Follow `SPECIFICATION.md` §"Implementation sequence" steps 1–8 in order.
6. Track findings in `JOURNAL.md`. Document deviations in `README.md` under a "Notable deviations from SPEC" heading.

## Provider + model defaults

Two wire formats: `openai` (Chat Completions, default) and `anthropic` (Messages). No provider-specific clients — Groq, OpenRouter, Ollama etc. are reached via `OPENAI_BASE_URL`. Full contract: `SPECIFICATION.md` → Providers.

- Default: all three agents on `openai` / `gpt-6-luna`.
- Override with `TINYAGENT_PROVIDER` / `TINYAGENT_MODEL`, or per agent `TINYAGENT_<AGENT>_PROVIDER` / `TINYAGENT_<AGENT>_MODEL`.
- Keys: `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` in the repo-root `.env` (gitignored; every Justfile has `set dotenv-load`). Template: `.env.example`. Fail fast at first request if the key for a resolved provider is unset.

## Testing against real providers

Smoke-test headless, never by driving a TTY. `just dev` loads `.env`; outside just, `set -a; source ../.env; set +a`.

- **`gpt-6-luna` rejects function tools on Chat Completions unless `reasoning_effort` is `"none"`**, and rejects `max_tokens` (use `max_completion_tokens`). Both are 400s.
- Run the step-6/7 checks once on the default (`openai`) and once with `TINYAGENT_PROVIDER=anthropic`.

## Gotchas worth remembering across implementations

**Read `SPECIFICATION.md` → Platform notes first** — process groups (no `setsid` on macOS), `bash` stdin, keys never on a `curl` command line, case-insensitive filesystems, ULID integer width. Those are requirements. The bullets below are the softer lessons.


- **Anthropic request invariant**: don't duplicate `tool_use` IDs in the messages array, and don't interleave sub-agent entries between a `tool_use` and its matching `tool_result` — both produce 400s. Filter JSONL entries by `agent` when building per-agent requests.
- **Anthropic content-block codecs**: the wire format is `{"type":"text",...}` (adjacent-tag). Most idiomatic DU/ADT codecs default to a different encoding; expect to hand-roll or configure the tag encoding.
- **`bash` subprocess streaming** is the most common place to blow an afternoon. Languages have traps — pick the stdlib primitives that give you line-by-line output without blocking on stderr back-pressure.
- **SSE parsing**: frames are delimited by `\n\n`, lines by `\n`. Parse `event:` and `data:` lines; everything else is metadata or comment. A worker thread + channel beats over-engineered async for step-3.
- **Stop at the end of the stream, not at the first stop signal**: OpenAI sends usage after `finish_reason`; Anthropic sends output tokens in `message_delta`, before `message_stop`. Five of eight tracks lost usage this way.

## Reference material

`tui/` (at repo root) contains reference shell scripts and an HTML design guide for the footer/scrollback pattern — useful if the inline-TUI idea needs prototyping in a new terminal emulator.

