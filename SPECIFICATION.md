# tinyagent — Specification

A minimal, fast, single-binary AI coding agent. This document is the contract: any implementation, in any language, that follows it is a valid tinyagent.

The spec deliberately stays small. It tells you _what_ to build — not _how_. The "how" is an opportunity to showcase the language you're implementing in.

---

## Design axioms

These bets define the shape of the tool. Don't relax them without a deliberate reason.

1. **Three specialized agents, not modes.** explorer / planner / coder — each is a distinct bundle of model + system prompt + toolset. The active LLM on the wire changes when you switch agents. There are no UI "modes" (no plan-mode toggle, no permission levels).
2. **YOLO by design.** No permission prompts. No allowlists. No sandboxing. If you can't trust the agent, don't run it.
3. **No context compaction.** Older conversation is never summarized or compressed. A fixed "safe buffer" holds recent messages; everything older becomes random-access via a `read_history` tool — the conversation is a file you can read chunks of.
4. **Plain line-based REPL.** No alternate screen buffer, no raw mode, no cursor gymnastics. Read a line, stream the reply to stdout, print tool calls inline. The terminal's own scrollback is the transcript. Anything fancier (a redrawn status footer, collapsible tool output) is optional polish, not part of the contract.
5. **JSONL for everything persistent.** One append-only file per session — inspectable with `jq`, replayable, grepable. No SQLite, no binary formats, no sidecar state files in v1.
6. **Single binary distribution.** Whatever language you pick, you ship one artifact. No runtime, no PATH setup beyond `~/.local/bin`.
7. **Speed is a feature.** Cold start under 300ms, first token under 1s on a fast network. Every design decision is weighed against startup + interactive latency.

---

## Non-goals (v1)

To stay minimal, these are explicitly out:

- No MCP client/server. Unix tools and direct API calls cover most integrations.
- No permission layer or sandboxing (YOLO axiom).
- No plan-mode or any UI policy overlay.
- No session branching, no compaction, no editing past turns.
- No parallel sub-agent dispatch (serial `delegate` only).
- No observational memory / journal layer.
- No IDE integration, web UI, or remote protocols.

Each of the above is a clean extension point — v2 territory.

---

## Agents

| Agent    | Model (default) | Purpose                                   | Tools                                                                 |
| -------- | --------------- | ----------------------------------------- | --------------------------------------------------------------------- |
| explorer | `<fast-model>`  | Fast, wide reconnaissance (read-only)     | `bash`, `grep`, `read`, `read_history`                                |
| planner  | `<plan-model>`  | Design strategy, produce tasks (no edits) | `grep`, `read`, `read_history`, `task_*`, `delegate`                  |
| coder    | `<code-model>`  | Implement and verify (default agent)      | `bash`, `grep`, `read`, `write`, `read_history`, `task_*`, `delegate` |

Suggested defaults: explorer → a cheap, fast chat model; planner & coder → a strong reasoning model. Exact model IDs are configuration, not spec.

**Agent vs. mode.** An _agent_ changes which LLM is on the wire. A _mode_ is a UI-level policy overlay. tinyagent ships only agents. If you want read-only, start in planner: `tinyagent --agent planner`.

**Default = coder.** `tinyagent` with no flags lands you in the coder agent.

**Delegation.** Every agent has a `delegate(agent, brief)` tool. When called, the current agent's loop pauses; the target agent runs its own loop in-process (same session file, entries tagged with the sub-agent's name). Its final text becomes the `tool_result` fed back to the caller. Serial only in v1.

---

## Tool catalog

Seven tools, MCP-shaped by convention (JSON Schema input, structured output), but **no MCP client/server ships in v1**.

| Tool           | Inputs                                                                                                | Notes                                                                                          |
| -------------- | ----------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| `bash`         | `command: string, timeout_s?: int = 120`                                                              | Streams stdout+stderr. Truncate at 100KB / 2000 lines. Kill process tree on timeout.           |
| `grep`         | `pattern: string, path?: string, glob?: string, case_insensitive?: bool`                              | Shell out to `rg`; respect `.gitignore`. Fall back to `grep -R` if `rg` missing.               |
| `read`         | `path: string, offset?: int (lines), limit?: int (lines, default 2000)`                               | Binary files rejected with a clear error.                                                      |
| `write`        | `path: string, content: string`                                                                       | Creates parent dirs. Overwrites freely. Returns `{bytes_written}`.                             |
| `read_history` | `offset?: int, limit?: int = 20, types?: string[], role?: string, query?: string, expand_index?: int` | Returns rendered entry summaries, or a single fully-expanded entry when `expand_index` is set. |
| `task_*`       | `task_create(title, items[])`, `task_update(id, status\|text)`, `task_list()`, `task_get_active()`    | Statuses: `pending` / `in_progress` / `done` / `skipped`. One active task file per session.    |
| `delegate`     | `agent: "explorer"\|"planner", brief: string`                                                         | Runs the named sub-agent; returns the sub-agent's final text as the tool result.               |

**Tool access is uniform.** `bash` is the same tool for every agent. No denylists, no sandboxes, no tool-level allowlists (YAGNI + YOLO). Agent-specific behavior — e.g. explorer not modifying files, coder being careful with destructive operations — is shaped entirely through the **system prompt**. The model has the judgment; the tool just runs commands.

Tool output streams inline to stdout as it's produced. Collapsing long output to head+tail, or a keybind to re-expand, is optional polish — not required.

**Wiring tools — two sanctioned approaches.** Both are valid; pick whichever your language expresses cleanly:

1. **Language-idiomatic registry (preferred).** A `Tool` interface/trait/record (`name`, `description`, `input_schema`, `run`) with one value per tool, collected in a registry. Each agent's toolset is a subset. The request's tool schemas are generated from the registry — derive them from function signatures via macros/reflection where the language supports it. This keeps tools modular and pluggable.
2. **Hardcoded JSON blob.** Inline a static JSON array of tool schemas directly in the request payload, and `match`/`switch` on the tool name when a `tool_use` comes back. Less modular, but legitimate for a minimal implementation — the seven tools are fixed in v1.

---

## Data model

All state lives under `~/.tinyagent/`.

### Sessions — `sessions/<ulid>.jsonl`

Append-only. One entry per line. Every entry carries `type`, `id`, `ts`.

```jsonc
{"type":"session_start","id":"...","ts":"...","cwd":"...","agent":"coder","model":"<coder-model>"}
{"type":"message","id":"...","ts":"...","role":"user","agent":"coder","content":[{"type":"text","text":"..."}]}
{"type":"message","id":"...","ts":"...","role":"assistant","agent":"coder","content":[...],"usage":{"in":1200,"out":340,"cache_read":5400},"stop_reason":"tool_use"}
{"type":"tool_use","id":"...","ts":"...","call_id":"toolu_...","name":"bash","input":{"command":"…"}}
{"type":"tool_result","id":"...","ts":"...","call_id":"toolu_...","is_error":false,"content":"...","truncated":false,"original_bytes":4821}
{"type":"delegate_start","id":"...","ts":"...","from":"coder","to":"explorer","brief":"map auth surface"}
{"type":"delegate_end","id":"...","ts":"...","parent_call_id":"...","summary":"..."}
```

### Session metadata — derived, not stored

There is no sibling `.meta.json` in v1. Everything a session-list UI needs is already in the JSONL:

- static facts (`cwd`, `git_branch`, initial `agent`/`model`) live in the `session_start` line — read the first line.
- mutable facts (entry count, last agent/model, token totals) are **derived by scanning the file** — `tail -1` for the latest state, a one-pass fold for token sums.

If a future implementation finds the scan too slow for a long session list, a `<ulid>.meta.json` cache is a permitted optimization — but it must be reconstructable from the log alone and is never the source of truth.

### Tasks — `sessions/<ulid>/tasks-<uuid>.json`

One active task file per session. Creating a new one archives the prior to `tasks/archive/`.

```json
{
  "id": "...",
  "session_id": "...",
  "created_at": "...",
  "updated_at": "...",
  "title": "...",
  "items": [
    { "id": "t1", "status": "done", "text": "..." },
    { "id": "t2", "status": "in_progress", "text": "..." },
    { "id": "t3", "status": "pending", "text": "..." }
  ]
}
```

---

## Safe buffer + `read_history`

No compaction, ever. The message list sent to the provider is:

```
[ system_prompt,
  task_list_snapshot,
  ...safe_buffer (newest-first until token budget),
  history_manifest ("entries 0..N-K exist; call read_history to fetch") ]
```

- `safe_buffer_budget` = 30% of the model's context window (configurable). For a 1M-token model, that's 300k — almost never hit in practice.
- When an entry falls out of the buffer, the manifest's range extends. The model knows exactly where to reach.
- `read_history` returns **rendered summaries** of older entries (~200-char previews per entry, metadata included). `expand_index` fetches a single full entry.
- Indexing is **message-index based**, not token or byte. JSONL line numbers map 1:1 to entry indices, stable across the session.

---

## Architecture

Single process, one read-eval-print loop. No concurrent render/input/agent loops are required — a synchronous loop is enough:

```
loop:
  print prompt → read a line of input (blocking)
  → run the agent step (below), streaming output to stdout
  → repeat
```

The only concurrency you may need is cancelling an in-flight stream (Ctrl-C / Esc). A second thread or a select on a cancel channel covers it; nothing more elaborate is in the contract.

### Agent step

```
user submit
  → build_request(active_agent, history, tools_for(active_agent))
  → stream SSE from provider
    → for each content block:
      · text          → write inline
      · tool_use      → pause stream, execute tool, append tool_result JSONL entry, resume
      · thinking      → render dimmed (optional)
    → on stop_reason=end_turn:   return control to user
    → on stop_reason=tool_use:   loop until done
  → if tool was `delegate(agent, brief)`:
       push active_agent onto stack,
       switch to target agent with its own system prompt + toolset,
       run agent loop to completion,
       pop back, treat sub-agent's final text as the delegate tool result.
```

### Configuration

- `ANTHROPIC_API_KEY`, `GROQ_API_KEY` (or your provider's equivalents) from env. Fail fast at first use if missing.
- Optional `~/.tinyagent/config.toml`: default agent, safe-buffer-ratio, model overrides.
- Optional per-project `.tinyagent.toml` (future).

---

## Architectural contracts

Language-agnostic type/shape sketches. Every implementation should line these up:

```
# Provider stream deltas drive the loop directly; a synchronous
# implementation needs no Event type at all. If you do model events
# (e.g. to support cancel), these are the only ones that matter:
Event =
  | Submit(text: string)
  | Cancel
  | Exit

# Tool contract
Tool {
  name: string
  description: string
  input_schema: JSONSchema
  run(input: JSON) -> ToolResult
}
ToolResult { content: string; is_error: bool; truncated: bool; original_bytes: int }

# Provider contract
Provider.stream(messages, tools, system, model) -> AsyncIter<Delta>
Delta =
  | TextDelta(text)
  | ToolUseStart(call_id, name)
  | ToolUseDelta(call_id, input_chunk)
  | Thinking(text)
  | Stop(reason)

# Content blocks on messages (tagged by "type" in JSONL + provider API)
ContentBlock = text | tool_use | tool_result | thinking

# Agent specialization
AgentKind = "explorer" | "planner" | "coder"
AgentSpec {
  kind: AgentKind
  model: string
  system_prompt: string            # rendered from prompts/<kind>.md
  tools: list<Tool>                # subset of the 7
}
```

---

## Terminal interaction

A plain line-based REPL. No alternate screen buffer, no raw mode, no cursor repositioning, no footer.

```
~/code/foo · coder · <model> · 12.3k/1M
> help me add OAuth login
[coder] I'll start by exploring the auth surface...
  ∘ delegate(explorer, "map auth-related files")
  ⊙ bash(rg -l oauth) → 4 files
[coder] Here's the plan...
>
```

Required:

- A **prompt line** for input — read with the language's ordinary line-reading (readline/`fgets`/`stdin.lines`). History/editing via a small readline lib is allowed but optional.
- A **status line** printed once per turn (before the prompt, or as the prompt's prefix) showing, left to right: working directory (`~` for `$HOME`), active agent, active model, and context-window usage (`<used>/<budget>`). It's a normal printed line — not a redrawn region.
- **Streaming**: write assistant tokens and tool output straight to stdout as they arrive. The terminal scrolls; you do nothing.
- **Cancel**: Ctrl-C (or Esc) aborts the in-flight stream and returns to the prompt without exiting. Ctrl-D / `/exit` exits cleanly.

Optional polish (not in the contract): a redrawn status footer, collapsing long tool output to head+tail, color, spinners. Implementations may add these, but no implementation is judged on them and none should depend on terminal-emulator-specific escape sequences to be correct.

---

## Prompt templates

Live as files under `prompts/*.md`, embedded into the binary at build time. Runtime substitution of:

- `{{pwd}}`, `{{git_branch}}`, `{{date}}`, `{{model}}`
- `{{tools}}` — auto-generated from the tool registry
- `{{task}}` — current task list as markdown (or "none")
- `{{observations}}` — reserved for v2 journal integration

Each prompt is ~400–800 words and follows this shape:

```
# Identity
You are the <agent>. <one-sentence purpose.>

# Capabilities
{{tools}}

# Behavior rules
- <bulleted, tight, 6–10 items>

# Output discipline
- <how to format final replies to the user>

# Context
- Working directory: {{pwd}} ({{git_branch}})
- Date: {{date}}
- Active task list:
{{task}}
```

Core behavior rules per agent:

- **explorer**: fast not deep; prefer tool calls over prose; read-only — never write/modify files, never run destructive shell commands (`rm`, `mv`, `chmod`, `chown`, redirections to paths, HTTP writes, git pushes, `nimble/opam/dotnet publish`, anything that mutates state); summarize in 5–15 lines and return.
- **planner**: design not implement; produce 3–8 concrete tasks each with a single verifiable outcome; pause for approval before delegating to coder.
- **coder**: match existing code style; prefer small diffs; no comments unless asked; mark tasks `in_progress` before starting and `done` when verified; if a task reveals the plan is wrong, stop and report — do not re-plan.
- **coder (destructive ops caution)**: `rm -rf`, mass deletions, force-pushes, dropping database tables, publishing packages, and similar hard-to-reverse operations must be a deliberate choice — state the intent, confirm it's what the user asked for, prefer reversible alternatives (move to `/tmp`, stash, soft-delete) when viable.

These behavior contracts replace the tool-level denylists an earlier draft considered. The LLM is smart enough; constrain via prompt, not via keyword filter.

---

## Implementation spirit

> Don't port idioms across languages. Pick the patterns your language is best at — that's the whole point of this experiment. The spec tells you _what_, not _how_.

Treat every implementation as an exhibit of its language. If you'd be embarrassed to show it to a senior practitioner of the language, rewrite it. Some nudges:

- **Pattern-matching / ADT-heavy languages** — sum-type events, recursive update functions, exhaustiveness checks for tool variants.
- **Actor-oriented languages** — one mailbox per loop (input / agent / render); message types mirror the `Event` sketch.
- **Effect-typed languages** — typed effect rows for network / filesystem / terminal; make YOLO explicit in the effect annotations.
- **Async/await + channel languages** — three tasks-or-goroutines + typed channels; close channels to signal shutdown.
- **Macro / metaprogramming-friendly languages** — compile-time embedding of `prompts/*.md`; derive tool schemas from function signatures.
- **Type-class / interface-rich languages** — one `Provider` trait/interface, one `Tool` trait/interface; swap implementations in tests without rewiring.

Always:

- Single binary, no runtime install step for the user.
- Minimal dependencies. Each one should earn its place.
- No fake abstractions — if the language gives you raw tools that work, use them.
- Small surface area. Rewriting from scratch in 2 weeks should be realistic.

Anti-patterns:

- Copy-pasting another implementation's file structure. Your language probably wants a different layout.
- Introducing Promises/Futures when your stdlib already solved concurrency a different way.
- Inventing a DSL for something your pattern-matching already expresses.

---

## Implementation sequence

Eight steps, each independently verifiable. Ship after step 8 for v1.

1. **Hello REPL** — single-binary build + a read-line/print loop with a hardcoded status line. Ctrl-D exits cleanly.
2. **Provider client** — non-streaming message create with tool use; dump raw JSON responses.
3. **Streaming** — SSE parser; render tokens inline as they arrive.
4. **JSONL session log** — append-only writer + reader.
5. **Tools** — `read`, `write`, `bash` (streaming stdout), `grep` (shell out to `rg`).
6. **Agent loop** — build request → stream → on `tool_use` → execute → append → loop.
7. **Second agent + `delegate`** — add a second provider client; wire explorer; implement `delegate` tool.
8. **`read_history` + safe buffer + planner** — manifest construction; `read_history` returning rendered summaries; planner agent + `task_*` tools.

---

## Verification (per step)

- **Step 1:** status line prints with fake values; typing at the prompt echoes and submits; Ctrl-D exits cleanly; terminal not left in a bad state.
- **Step 2:** `tinyagent --debug-prompt "hello"` prints raw provider response to stderr and exits 0.
- **Step 3:** tokens appear character-by-character for 5-second prompts; Esc cancels the stream without crashing.
- **Step 4:** after a session, `jq -c 'select(.type=="message")' <file>.jsonl` lists every turn; `--resume` replays into the scrollback.
- **Step 5:** LLM-driven `bash("ls")`, `read("README.md")`, `write("/tmp/x","hi")`, `grep("foo","src/")` all succeed end-to-end.
- **Step 6:** "create a file hello.txt with contents 'hi'" → coder calls `write`, verifies, reports success.
- **Step 7:** "what's in this codebase?" → coder delegates to explorer → explorer summarizes → coder incorporates.
- **Step 8:** run a 50+ turn session, confirm safe-buffer drops old entries, ask "what did I ask you 40 turns ago?" and watch the agent call `read_history` to answer. Planner produces a task list for a real-world change request.

End-to-end smoke: build a TODO app feature ("add dark mode toggle") in each implementation against the same toy codebase. Record tokens, wall clock, and ergonomics in each project's `JOURNAL.md`.

---

## Deferred to v2

- **Observational memory (journal)** — JSONL is self-describing; a post-hoc summarizer can ingest sessions without changing v1.
- **MCP client support** — revisit via a `mcp2cli` shim that exposes any MCP server as a shell command, preserving the minimal built-in tool set.
- **Parallel `delegate_many`** — add only if serial delegation proves too slow for common flows.
- **Plan-mode-style policy overlay** — skip unless strong demand emerges.
- **Resume + branch** — v1 supports `--resume <id>` only. No branching, no compaction, no editing of past turns.

---

## Per-implementation notes

Implementations live alongside this spec under `tinyagent-<lang>/`. Each has its own `README.md` with language-specific build instructions and a `JOURNAL.md` capturing learnings, tradeoffs, and LOC/startup comparisons.

All implementations share:

- A `Justfile` with these targets: `default` (lists), `dev [path]`, `build`, `build-release`, `clean`, `install`, `uninstall`.
- A `prompts/{explorer,planner,coder}.md` directory (same content across all).
- An installed binary name of `tinyagent-<lang>` in `~/.local/bin` so multiple implementations coexist.

The contract ends there. Source layout, build tool, library choices, concurrency model — all up to the implementer.
