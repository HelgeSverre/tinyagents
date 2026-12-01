# tinyagent — Specification

A minimal, fast, single-binary AI coding agent. This document is the contract: any implementation, in any language, that follows it is a valid tinyagent.

The spec deliberately stays small. It tells you _what_ to build — not _how_. The "how" is an opportunity to showcase the language you're implementing in.

---

## Design axioms

These bets define the shape of the tool. Don't relax them without a deliberate reason.

1. **One agent per session, specialists by delegation.** explorer / planner / coder — each is a distinct bundle of model + system prompt + toolset. A session runs one of them for its whole life (coder by default, `--agent` to pick another); the others are reached only through `delegate`. There is no switching mid-session and no UI "modes" (no plan-mode toggle, no permission levels).
2. **YOLO by design.** No permission prompts. No allowlists. No sandboxing. If you can't trust the agent, don't run it.
3. **No context compaction.** Older conversation is never summarized or compressed. A fixed "safe buffer" holds recent messages; everything older becomes random-access via a `read_history` tool — the conversation is a file you can read chunks of.
4. **Scrollback transcript, one-line editor.** The transcript is plain output in the terminal's own scrollback — no alternate screen, no scroll regions, no footer. The only raw-mode code is the prompt line editor, which owns one line while the user types and restores the terminal before every turn. Rendering is specified cell for cell so every track looks the same.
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

| Agent    | Purpose                                   | Tools                                                                 |
| -------- | ----------------------------------------- | --------------------------------------------------------------------- |
| explorer | Fast, wide reconnaissance (read-only)     | `bash`, `grep`, `read`, `read_history`                                |
| planner  | Design strategy, produce tasks (no edits) | `grep`, `read`, `read_history`, `task_*`, `delegate`                  |
| coder    | Implement and verify (default agent)      | `bash`, `grep`, `read`, `write`, `read_history`, `task_*`, `delegate` |

Each agent resolves its own provider and model (see [Providers](#providers)), so explorer can run on a cheap fast model while coder runs on a stronger one.

**Agent vs. mode.** An _agent_ is a model + prompt + toolset. A _mode_ is a UI-level policy overlay. tinyagent ships only agents, chosen once per session. If you want read-only, start in planner: `tinyagent --agent planner`. There is no in-session switch: per-agent history filtering means a switched-to agent would see none of the conversation. `--resume` continues with the session's original agent; `--agent` together with `--resume` naming a different agent is a usage error (exit 2).

**Default = coder.** `tinyagent` with no flags lands you in the coder agent.

**Delegation.** planner and coder have a `delegate(agent, brief)` tool (explorer does not — see the table). When called, the current agent's loop pauses; the target agent runs its own loop in-process (same session file, entries tagged with the sub-agent's name). Its final text becomes the `tool_result` fed back to the caller. Serial only in v1. An agent cannot delegate to itself — `delegate` returns an error result naming the agent. A sub-agent\'s request is built from the brief plus its **own** earlier entries in this session (it remembers previous delegations to it).

---

## Tool catalog

Seven tools, MCP-shaped by convention (JSON Schema input, structured output), but **no MCP client/server ships in v1**.

| Tool           | Inputs                                                                                                | Notes                                                                                          |
| -------------- | ----------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| `bash`         | `command: string, timeout_s?: int = 120`                                                              | Streams stdout+stderr. Truncate at 100KB / 2000 lines. Kill the process group on timeout — see [Platform notes](#platform-notes). |
| `grep`         | `pattern: string, path?: string, glob?: string, case_insensitive?: bool`                              | Shell out to `rg`; respect `.gitignore`. Fall back to `grep -R` if `rg` missing.               |
| `read`         | `path: string, offset?: int (lines), limit?: int (lines, default 2000)`                               | Binary files rejected with a clear error.                                                      |
| `write`        | `path: string, content: string`                                                                       | Creates parent dirs. Overwrites freely. Returns `{bytes_written}`.                             |
| `read_history` | `offset?: int, limit?: int = 20, types?: string[], role?: string, query?: string, expand_index?: int` | Returns rendered entry summaries, or a single fully-expanded entry when `expand_index` is set. |
| `task_*`       | `task_create(title, items[])`, `task_update(id, status\|text)`, `task_list()`, `task_get_active()`    | Statuses: `pending` / `in_progress` / `done` / `skipped`. One active task file per session.    |
| `delegate`     | `agent: "explorer"\|"planner", brief: string`                                                         | Runs the named sub-agent; returns the sub-agent's final text as the tool result.               |


**Tool semantics that tracks must agree on:**

- `read_history`: entries are JSONL lines, 0-based (`session_start` is entry 0). `offset` is the **entry index** where the scan starts (default 0); `types` / `role` / `query` (case-insensitive substring of the rendered entry) filter from there; `limit` caps the number of entries returned. Each returned line is `[<index>] <ts> <type> <who>: <preview, 200 chars>`, where `<who>` is `<agent>/<role>` for messages, `<agent>/<tool name>` for tool entries, `<from>→<to>` for delegate entries, and `-` for `session_start`. `expand_index` ignores the other arguments and returns that one entry's full JSON.
- `task_list` returns the active list as markdown (`- [x] t1 text`, `- [ ] t2 text`, `- [~] t3 text` for in_progress, `- [-] t4 text` for skipped), or `no active task list`. `task_get_active` returns the active task file's JSON verbatim, or `null`.
- `bash`: a non-zero exit is **not** an error — `is_error: false`, content ends `exit=<n>`. `is_error: true` is reserved for timeout, cancel, and failure to spawn.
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
{"type":"session_start","id":"...","ts":"...","cwd":"...","git_branch":"main","agent":"coder","model":"<coder-model>"}
{"type":"message","id":"...","ts":"...","role":"user","agent":"coder","content":[{"type":"text","text":"..."}]}
{"type":"message","id":"...","ts":"...","role":"assistant","agent":"coder","content":[...],"usage":{"in":1200,"out":340,"cache_read":5400},"stop_reason":"tool_use"}
{"type":"tool_use","id":"...","ts":"...","agent":"coder","call_id":"toolu_...","name":"bash","input":{"command":"…"}}
{"type":"tool_result","id":"...","ts":"...","agent":"coder","call_id":"toolu_...","is_error":false,"content":"...","truncated":false,"original_bytes":4821}
{"type":"delegate_start","id":"...","ts":"...","from":"coder","to":"explorer","parent_call_id":"call_...","brief":"map auth surface"}
{"type":"message","id":"...","ts":"...","role":"user","agent":"explorer","content":[{"type":"text","text":"map auth surface"}]}
{"type":"delegate_end","id":"...","ts":"...","from":"coder","to":"explorer","parent_call_id":"call_...","summary":"..."}
```

- `agent` is **required** on `message`, `tool_use` and `tool_result`: it is the agent whose loop produced the entry. Per-agent request building filters on it.
- `parent_call_id` on both delegate entries is the `call_id` of the caller's `delegate` tool call — never empty.
- The brief is logged twice on purpose: as `delegate_start.brief` (for `jq` and `read_history`) and, immediately after it, as a `message` with `role: user` tagged with the **sub-agent**. That message is the sub-agent's user turn; request building uses it like any other tagged entry and never synthesises one from `delegate_start`.
- `tool_result.content` is stored in full (after the `bash` 100 KB / 2000-line truncation). The log is what later requests are rebuilt from; truncating it further corrupts history.
- Entries are written in order: assistant `message` (with its `tool_use` blocks in `content`) → one standalone `tool_use` entry per call → the matching `tool_result`. The standalone `tool_use` entries exist for `jq` and `read_history`; the request builder takes tool calls from the assistant message's `content` and **skips** standalone `tool_use` entries, so calls are never sent twice.
  With several calls in one turn, the standalone entries interleave per call: `tool_use₁, tool_result₁, tool_use₂, tool_result₂` (tools run sequentially, in the order the model emitted them).
- `git_branch` is `null` outside a git repository; `{{git_branch}}` then renders as `no git branch`.
- A cancelled turn (SIGINT) keeps non-empty partial assistant text with `stop_reason: "cancelled"` and no `usage`; a cancelled tool gets `is_error: true`, content `"[cancelled by user]"`. A turn cancelled before its first token logs no assistant message (the user message is already logged). After a cancelled turn the status line keeps its previous `<used>` value.
- A provider error never writes an assistant `message`. An empty assistant message in the log makes every later request fail.

### Rebuilding a request from the log

For the active agent, take the entries tagged with that agent, then repair before sending — both providers reject malformed tool history with a 400, and a crashed or cancelled turn leaves it malformed:

0. Start at a user turn: if the safe buffer cut leaves the request beginning with an assistant message or a tool result, drop entries until the first user message.
1. Drop everything between a `delegate_start` and its `delegate_end` when building the **caller's** request (the sub-agent's entries carry the sub-agent's tag anyway; this guards against untagged legacy entries).
2. A `tool_use` with no matching `tool_result` gets a synthetic one: `is_error: true`, content `"[tool call interrupted: no result recorded]"`.
3. A `tool_result` whose `tool_use` is not in the request (dropped by the safe buffer, or orphaned) is removed.
4. Duplicate `call_id`s: keep the first.
5. Anthropic only: merge consecutive same-role messages; tool results for one assistant turn go in a single user message, before any text.

Repairs happen in the request only; the log is never rewritten.

### Session metadata — derived, not stored

There is no sibling `.meta.json` in v1. Everything a session-list UI needs is already in the JSONL:

- static facts (`cwd`, `git_branch`, initial `agent`/`model`) live in the `session_start` line — read the first line.
- mutable facts (entry count, last agent/model, token totals) are **derived by scanning the file** — `tail -1` for the latest state, a one-pass fold for token sums.

Do not write a `<ulid>.meta.json`. `--resume` must work when only the `.jsonl` exists — `cwd` comes from `session_start`; `chdir` into it when it still exists (tools run there either way), otherwise warn and stay in the current directory.

### Tasks — `sessions/<ulid>/tasks-<uuid>.json`

One active task file per session. Creating a new one moves the prior file, unchanged, to `sessions/<ulid>/archive/tasks-<uuid>.json`.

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
  history_manifest ]
```

- `safe_buffer_budget` = 30% of the model's context window (configurable). For a 1M-token model, that's 300k — almost never hit in practice.
- Token count per entry (no tokenizer dependency): `ceil(utf8_bytes(entry JSON line) / 4)`. Walk from the newest entry backwards, adding entries while the running total stays within the budget; stop at the first entry that doesn't fit (never skip it to fit an older one). The newest user turn is always kept, even if it alone exceeds the budget — an empty request is a 400.
- The manifest is one line in the system prompt. Nothing dropped: `History: entries 0..<N> are all in context.` Something dropped: `History: entries 0..<K> are not in context; call read_history to fetch them. Entries <K+1>..<N> follow.` Don't invite a `read_history` call when nothing was dropped — models will make a useless one every turn. "Dropped" means the budget left out some of the **active agent's own** request entries; entry 0 and other agents' entries are never in its request and don't count.
- The budget counts only the entries that go into the active agent's request (its own tagged entries after repair), not the whole log.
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
    → if the turn contains tool calls: execute them all, append results, loop
      (regardless of stop_reason — some OpenAI-compatible servers report `stop`
       alongside tool calls; every logged tool_use must get a result)
    → otherwise: return control to the user
    → cap: 50 model round-trips per agent loop (a delegated sub-agent has its own 50); on hitting it, stop with
       stop_reason "loop_cap" (an `--prompt` exit 1)
  → if tool was `delegate(agent, brief)`:
       push active_agent onto stack,
       switch to target agent with its own system prompt + toolset,
       run agent loop to completion,
       pop back, treat sub-agent's final text as the delegate tool result.
```

### Configuration

All configuration comes from environment variables (see [Providers](#providers)). Each `Justfile` loads the repo-root `.env` (just's `dotenv-load` searches parent directories), so one gitignored `.env` serves every track; `.env.example` lists the variables.

- **An empty variable counts as unset**, everywhere except `OPENAI_REASONING_EFFORT`, where empty means "omit the field".
- **Exit codes** (all entrypoints): `0` success; `1` runtime failure (provider/transport error, non-`end_turn` ending); `2` usage or configuration error (unknown flag, unknown provider or agent, missing key, no session to resume).

- Optional `~/.tinyagent/config.toml`: default agent, safe-buffer-ratio, provider/model overrides. Environment variables win over the file.
- Optional per-project `.tinyagent.toml` (future).

---

## Providers

Two wire formats. Nothing else is provider-specific: any server that speaks one of them works by pointing its base URL at it (Groq, OpenRouter, Together, Ollama, vLLM, LM Studio, a proxy).

| Provider    | Wire format                       | Endpoint                           | Key                 | Base URL default             |
| ----------- | --------------------------------- | ---------------------------------- | ------------------- | ---------------------------- |
| `openai`    | Chat Completions, SSE             | `POST {OPENAI_BASE_URL}/chat/completions` | `OPENAI_API_KEY`    | `https://api.openai.com/v1`  |
| `anthropic` | Messages, SSE                     | `POST {ANTHROPIC_BASE_URL}/v1/messages`   | `ANTHROPIC_API_KEY` | `https://api.anthropic.com`  |

Strip one trailing `/` from a base URL before appending the path.

**Timeouts (both wire formats).** Connect timeout `30 s`. While streaming, an **idle timeout of `120 s`** with no bytes received aborts the request: close the connection, print `error: no data from <provider> for 120s`, log no assistant message, and end the turn (`--prompt` exit 1). Servers do stall mid-stream with the TCP connection still open; without an idle timeout the agent hangs forever (observed: a Nim run blocked 85 minutes on an `ESTABLISHED` socket). `TINYAGENT_IDLE_TIMEOUT` (seconds) overrides `120`. Measure it as the gap between received chunks, not a throughput average — curl's `--speed-limit/--speed-time` averages over ~5 s and fires late, so curl-based tracks time the gap themselves and keep curl's option as a backstop. `<provider>` in the message is the wire-format name (`openai` / `anthropic`). Runtimes whose HTTP client can't time the connect step separately may let the idle timeout cover connecting; document it. No overall request timeout — long tool-heavy turns are legitimate.

### Resolution

For each agent (`EXPLORER`, `PLANNER`, `CODER`), first match wins:

| Setting  | Lookup order                                                                                  |
| -------- | --------------------------------------------------------------------------------------------- |
| provider | `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` → `openai`                                 |
| model    | `TINYAGENT_<AGENT>_MODEL` → `TINYAGENT_MODEL` → the provider's default for that agent (below) |

| Provider    | explorer           | planner           | coder             |
| ----------- | ------------------ | ----------------- | ----------------- |
| `openai`    | `gpt-6-luna`       | `gpt-6-luna`      | `gpt-6-luna`      |
| `anthropic` | `claude-haiku-5-5` | `claude-opus-5-5` | `claude-opus-5-5` |

- Read the key only for providers some agent actually resolves to. Missing key → fail with an error naming the variable (exit 2) **before the first request and before anything is written** — not at startup, so `--help` and `--resume` replay work without keys. Check the keys of every provider any agent resolves to at that point, so a missing explorer key fails the turn up front instead of surfacing mid-turn as a `delegate` error. In `--prompt` mode the check runs before the session file is created; interactively it runs on the first submit, before the user message is appended.
- An unknown provider value is a startup error (exit 2) naming the variable.
- Output budget: `max_completion_tokens` / `max_tokens` = `32000` for agent turns. `--debug-prompt` uses `1024` (Anthropic rejects large `max_tokens` on non-streaming requests).
- `TINYAGENT_CONTEXT_WINDOW` (tokens, default `1000000`) sizes the safe buffer and the status line's budget.

### `openai` — Chat Completions

Request body:

```jsonc
{
  "model": "gpt-6-luna",
  "stream": true,
  "stream_options": { "include_usage": true },
  "max_completion_tokens": 32000,          // never "max_tokens": OpenAI rejects it for current models
  "reasoning_effort": "none",              // from OPENAI_REASONING_EFFORT, default "none"; omit the field when the variable is set to ""
  "messages": [
    { "role": "system", "content": "<rendered prompt + task snapshot + history manifest>" },
    { "role": "user", "content": "..." },
    { "role": "assistant", "content": "text or null",
      "tool_calls": [ { "id": "call_…", "type": "function", "function": { "name": "bash", "arguments": "{\"command\":\"ls\"}" } } ] },
    { "role": "tool", "tool_call_id": "call_…", "content": "..." }   // one message per tool result
  ],
  "tools": [ { "type": "function", "function": { "name": "bash", "description": "...", "parameters": { /* JSON Schema */ } } } ]
}
```

- `reasoning_effort: "none"` is required, not a tuning knob: OpenAI's reasoning models (including `gpt-6-luna`) reject function tools on Chat Completions at any other effort. Servers that don't know the field: set `OPENAI_REASONING_EFFORT=` (empty) to omit it.
- `function.arguments` is a JSON **string** on the wire, both directions.
- Stream parsing (`data: {…}` lines; `data: [DONE]` ends the stream; there are no `event:` lines):
  - `choices[0].delta.content` → `TextDelta`
  - `choices[0].delta.tool_calls[]` — keyed by `index`. The first chunk for an index carries `id` + `function.name` → `ToolUseStart`; later chunks carry `function.arguments` fragments → `ToolUseDelta`. Concatenate fragments per index; parse once at the end.
  - `choices[0].finish_reason`: `stop` → `end_turn`, `tool_calls` → `tool_use`, `length` → `max_tokens`. Anything else → `end_turn`.
  - The final chunk (empty `choices`) carries `usage`: `prompt_tokens` → `in`, `completion_tokens` → `out`, `prompt_tokens_details.cached_tokens` → `cache_read`.
  - Emit the final `Stop` at `[DONE]` (or end of stream), not at `finish_reason`: the usage chunk arrives **after** `finish_reason`, and stopping early loses it.
  - An HTTP error or a `{"error":{…}}` body: show `error.message`, return to the prompt. Read the body of non-2xx responses — they are JSON, not SSE.
- Tool results: Chat Completions has no error flag, so a result with `is_error: true` is sent as `"Error: " + content`.

### `anthropic` — Messages

Headers `x-api-key`, `anthropic-version: 2023-06-01`. Body: `model`, `max_tokens`, `system`, `messages`, `tools` (`name`, `description`, `input_schema`), `stream: true`. Stream events: `message_start` (input usage) / `content_block_start` / `content_block_delta` (`text_delta`, `input_json_delta`) / `message_delta` (`stop_reason`, output usage) / `message_stop`. Emit the final `Stop` at `message_stop`, not `message_delta` — `message_delta` carries the output-token count. Usage: `input_tokens` → `in`, `output_tokens` → `out` (take the `message_delta` value; don't add it to `message_start`'s), `cache_read_input_tokens` → `cache_read`. A request that has `tool_use`/`tool_result` blocks in its history must also send `tools`, even on a path that won't call any.

### JSONL stays provider-neutral

The session log always stores Anthropic-shaped content blocks (`text`, `tool_use`, `tool_result`) as in [Data model](#data-model), whichever provider produced them. `call_id` is the id the provider returned (`call_…` or `toolu_…`). The request builder converts log entries into the active agent's wire format, so a session started on one provider resumes on the other, and a delegate on a different provider than its caller works.

### `--debug-prompt`

`tinyagent --debug-prompt "<text>"` sends one non-streaming request to the **coder's** resolved provider/model — the coder's rendered system prompt, the user text, and the coder's tool schemas — and prints the raw response JSON to stderr. Writes no session file. Exit 0 on success, 1 on transport/HTTP error, 2 on missing key.

### `--prompt` (headless turn)

`tinyagent --prompt "<text>" [--agent <kind>]` runs exactly one user turn through the full agent loop — streaming, tools, `delegate`, `read_history` — with output on stdout, writes the session JSONL as usual, prints the session file path to stderr as `session: <path>`, and exits. Exit 0 when the turn ends with `end_turn`; 1 for any other ending (provider/transport error, `max_tokens`, a tool-loop cap); 2 on missing key. No prompt line, no status line, no terminal mode changes. This is the smoke-test entrypoint; it must work with stdin not a TTY.

`--resume <id|last> --prompt "<text>"` appends the turn to that session instead of creating one — the headless way to continue a session, including on a different provider.

Other flags (`--tool-test`, `--stream-prompt`, …) are allowed as per-track debugging aids; document them in the track README. They are not part of the contract.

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

The transcript is plain output in the terminal's own scrollback: no alternate screen, no scroll regions, no footer, no full-screen redraw. The one interactive widget is the **prompt line editor**, which owns exactly one line while the user types.

```
~/code/foo · coder · gpt-6-luna · 12.3k/1M
> help me add OAuth login
[coder] I'll start by exploring the auth surface.
  ∘ delegate(explorer, "map auth-related files")
[explorer] Looking for auth code.
  ⊙ bash(rg -l oauth)
    → exit=0 · 4 lines
  ∘ delegate → 312 chars
[coder] Here's the plan...
~/code/foo · coder · gpt-6-luna · 14.0k/1M
>
```

Rendered output must match **cell for cell** across implementations — same characters, same colors, same cursor position — given the same terminal size, input and provider responses. `scripts/tui-test` checks this by driving every track in a pseudo-terminal and comparing the emulated screen against golden files in `tests/tui/`. When the spec and a golden disagree, the spec wins and the golden is fixed.

### Session shape

- The first line a session prints is the status line — no banner, no session path (`session: <path>` goes to stderr in `--prompt` mode only). A resumed session prints the status line and then the earlier turns in the transcript format below.
- The **status line** is `<cwd> · <agent> · <model> · <used>/<budget>`: cwd with a leading `$HOME` replaced by `~`; `<used>` = `in + out` tokens of the active agent's most recent assistant message (`0` before the first reply, unchanged after a cancelled turn); `<budget>` = `TINYAGENT_CONTEXT_WINDOW`. Both numbers use one format: below 1000 as an integer; below 1,000,000 as thousands with one decimal and suffix `k`; otherwise millions with one decimal and `M`; a trailing `.0` is dropped (`0`, `999`, `1k`, `1.2k`, `12.3k`, `1M`, `1.5M`). Round half up.
- It is printed at startup and after every turn that reached a provider (including ones that ended in error or cancel). Not after a command, an empty line, or Ctrl-C at the prompt.
- Each turn's output starts on the line after the submitted prompt and ends with the cursor at column 0 of a fresh line. `[cancelled]` and `error: …` always start on a fresh line.
- Tool output is not echoed (not even `bash`): the transcript shows the call line and the result line only.

### Prompt line editor

Active when **both stdin and stdout are TTYs**. Otherwise read plain lines (`--prompt`, pipes, the smoke test) with no echo handling and no escape sequences.

**Terminal mode.** Save the termios settings, then while editing: clear `ICANON`, `ECHO`, `ISIG`, `IEXTEN`, `IXON`, `ICRNL`, `BRKINT`; keep `OPOST`; `VMIN=1`, `VTIME=0`. Enable bracketed paste (`ESC[?2004h`). Before a turn runs, restore the saved settings **with `ECHOCTL` cleared** and disable bracketed paste (`ESC[?2004l`) — cooked mode, so SIGINT cancels the turn, but without the kernel echoing `^C` into the transcript. Commands and empty lines don't run a turn and may stay in raw mode. On every exit path — Ctrl-D, `/exit`, fatal error, SIGTERM, SIGHUP — restore the saved settings exactly. A crash that leaves the terminal raw is a bug.

**Rendering.** The prompt is `> `. After every key: carriage return, prompt, the visible slice of the buffer, erase to end of line (`ESC[0K`), then place the cursor. Only this one row is ever touched while editing.

**Horizontal scroll.** The line never wraps while editing. With `cols` = terminal width (re-read on every redraw via `TIOCGWINSZ`; `80` if unknown), `P` = 2 (prompt width), the buffer as a list of codepoints, `pos` = cursor index into it, and `w(a..b)` = display width of codepoints `a..b-1`:

```
start = 0
while start < pos and P + w(start..pos) >= cols:  start += 1
end = len(buffer)
while end > start and P + w(start..end) > cols:   end -= 1
draw buffer[start..end];  cursor column = P + w(start..pos)
```

The `start < pos` and `end > start` guards are required, not defensive: when `cols <= P` the window width reaches 0 while `P >= cols` stays true, so the unguarded loops never terminate. A terminal reporting 1–2 columns must still leave the editor responsive.

A resize (`SIGWINCH`) needs no handling beyond the width re-read above: dragging a window mid-line may leave the row stale until the next keystroke or redraw. That is permitted — only the screen after the *next* redraw is specified.

**Display width.** 2 for U+1100–115F, U+2E80–303E, U+3041–33FF, U+3400–4DBF, U+4E00–9FFF, U+A000–A4CF, U+AC00–D7A3, U+F900–FAFF, U+FE30–FE4F, U+FF00–FF60, U+FFE0–FFE6, U+1F300–1F64F, U+1F900–1F9FF, U+20000–3FFFD; 0 for U+0300–036F, U+200B–200F, U+FE00–FE0F; 1 otherwise.

**Keys.** Input is read as bytes and decoded as UTF-8; a partial multi-byte sequence waits for its remaining bytes. Unlisted control bytes and escape sequences are consumed whole and ignored — nothing unrecognised is ever inserted or echoed.

| Input | Action |
| --- | --- |
| printable character (any UTF-8 codepoint ≥ U+0020 except U+007F) | insert at cursor |
| `0x7F` (Backspace), `0x08` (Ctrl-H) | delete the codepoint before the cursor |
| `ESC[3~` (Delete) | delete the codepoint at the cursor |
| Ctrl-D (`0x04`) | empty buffer: exit `0` (print a newline first); otherwise delete at cursor |
| `ESC[D`, `ESCOD`, Ctrl-B | cursor left one codepoint |
| `ESC[C`, `ESCOC`, Ctrl-F | cursor right one codepoint |
| `ESC[1;5D`, `ESCb` | cursor to the start of the previous word |
| `ESC[1;5C`, `ESCf` | cursor to the end of the next word |
| `ESC[H`, `ESCOH`, `ESC[1~`, `ESC[7~`, Ctrl-A | cursor to start |
| `ESC[F`, `ESCOF`, `ESC[4~`, `ESC[8~`, Ctrl-E | cursor to end |
| Ctrl-U | delete from start to cursor |
| Ctrl-K | delete from cursor to end |
| Ctrl-W | delete the word before the cursor: first any spaces, then non-spaces |
| `ESC[A`, `ESCOA`, Ctrl-P | previous history entry |
| `ESC[B`, `ESCOB`, Ctrl-N | next history entry |
| Ctrl-L | clear the screen (`ESC[H ESC[2J`), print the status line, redraw the prompt |
| Ctrl-C (`0x03`) | redraw the full buffer as on submit, append `^C`, `\r\n`, then an empty prompt — nothing is sent, never exits |
| Enter (`0x0D` or `0x0A`) | submit (below) |
| Tab | ignored |
| `ESC[200~` … `ESC[201~` (bracketed paste) | insert the pasted text at the cursor; CR, LF and Tab become a single space each; other control characters are dropped |
| lone `ESC` (nothing follows within 50 ms) | ignored |

A *word* is a maximal run of non-space codepoints.

**Submit.** Redraw the full buffer without scrolling (`\r`, prompt, whole buffer, `ESC[0K`), print `\r\n`, then act: an empty or all-space line just shows a fresh prompt; a `/…` line runs a command; anything else is a turn. Leading and trailing spaces are trimmed from the submitted text.

**History.** Session-local, in memory: every submitted non-empty line, skipping a line equal to the previous entry. Up from the live buffer saves it as a draft; Down past the newest entry restores the draft. Editing a recalled entry edits a copy.

### Colors

Only when stdout is a TTY and `NO_COLOR` is unset or empty. Each styled item is one SGR span closed with `ESC[0m` before the line ends.

| Item | SGR |
| --- | --- |
| status line (whole line) | `90` (bright black) |
| prompt `> ` | `1` (bold) |
| `[coder]` / `[planner]` / `[explorer]` prefix (the bracketed word only) | `1;36` / `1;33` / `1;35` |
| tool call line (whole line, from the first `⊙`) | `33` |
| tool result line (from `→`) | `90`; `31` when it is `→ error: …` |
| delegate lines (from `∘`) | `35` |
| `error: …` line | `31` |
| `[cancelled]` | `33` |

Everything else — assistant text, `^C`, command output — is default.

### Transcript format

This is the contract for every interactive and `--prompt` transcript, so tracks can be compared side by side and tested with the same script. `<…>` is a placeholder; everything else is literal. Each item is one line.

| What | Format |
| --- | --- |
| Assistant text | `[<agent>] <text…>` — the prefix opens each assistant text block; continuation lines are printed as they stream, unprefixed. No prefix is printed for a turn with no text. |
| Tool call | two spaces, `⊙ <tool>(<arg summary>)` |
| Tool result | four spaces, `→ <result summary>` |
| Delegate start | two spaces, `∘ delegate(<agent>, "<brief, first 60 chars>")` |
| Delegate end | two spaces, `∘ delegate → <n> chars` (length of the summary returned to the caller) |
| Delegate ended by cancel or error | two spaces, `∘ delegate → cancelled` / `∘ delegate → error: <message>`. A sub-agent's provider error or cancel ends the caller's turn too (print the error once, in this line); a sub-agent hitting the loop cap returns an error result and the caller continues. |
| Loop cap hit | `error: stopped after 50 model round-trips` |
| Delegate refused (self-delegation, unknown agent) | the start line, then four spaces, `→ error: <message>` — no sub-agent output, no delegate entries |
| Cancel | `[cancelled]` |
| Provider error | `error: <message>` |

Argument summary (newlines become spaces; longer than 80 chars → first 79 chars + `…`, so the total is 80):

| Tool | Summary |
| --- | --- |
| `bash` | the command |
| `read`, `write` | the path |
| `grep` | the pattern, then ` in <path>` when a path is given |
| `read_history` | `expand <i>` when `expand_index` is set, else `<offset>+<limit>` |
| `task_create` | the title |
| `task_update` | `<id> <status or "text">` |
| `task_list`, `task_get_active` | empty |

Result summary:

| Tool | Summary |
| --- | --- |
| `bash` | `exit=<n> · <k> lines`, or `killed after <n>s timeout` |
| `read` | `<k> lines` — `k` = number of `\n` in the content, plus 1 if it is non-empty and doesn't end with `\n` (`"alpha\n"` → `1 lines`, `""` → `0 lines`); same counting for `bash` |
| `write` | `<n> bytes` |
| `grep` | `<k> matches` (`no matches` for zero) |
| `read_history` | `<k> entries` |
| `task_*` | `ok` |
| any tool, `is_error: true` | `error: <first line of content, 80 chars>` — except `bash`, whose `exit=<n> · <k> lines` / timeout summary wins |
| cancelled | `cancelled` |

### Interactive commands

A line starting with `/` is a command, never sent to the model. Matching is exact and case-sensitive.

| Command | Effect |
| --- | --- |
| `/help` | Print exactly three lines: `/help`, `/exit`, `/quit` |
| `/exit`, `/quit` | Exit `0` (same as Ctrl-D) |
| any other `/…` | Print `unknown command: /…  (try /help)`; nothing is sent |

No other commands are part of the contract.

### Cancel, interrupt and exit

- While a request or tool runs, the terminal is in cooked mode and SIGINT (Ctrl-C) cancels it: abort the stream, kill the tool's process group, print `[cancelled]`, return to the prompt.
- At the prompt, Ctrl-C is a key (see the editor table) and never exits. Ctrl-D on an empty line, `/exit` and `/quit` exit `0`.
- Without a TTY (piped stdin), SIGINT at the idle read exits `0`; a runtime that cannot run a handler during a blocking read may exit `130`; document it. In `--prompt` mode SIGINT cancels the turn, kills the tool's process group, and exits `1`.
- **Missing key in the REPL**: the check on first submit prints the error and exits `2` (same as `--prompt`); the session file is created lazily, on the first entry, so nothing is left behind.

## Platform notes

Traps the tracks have hit. These are requirements, not tips.

**Process management (`bash` tool)**

- Run commands as `bash -c <command>` (not `sh` — `/bin/sh` is dash on Debian/Ubuntu) with **stdin = `/dev/null`**. Inheriting the agent's stdin lets a command steal the REPL's input or hang waiting on it.
- Start each command in its **own process group** and kill the **group** on timeout or cancel (`kill(-pgid, SIGTERM)`, then `SIGKILL` after 2 s). Use the runtime's API for this (`setpgid`/`posix_spawn` attributes, `ProcessBuilder` + `ProcessHandle.descendants()`, `Process.Start` + `Kill(entireProcessTree: true)`, …). **macOS has no `setsid` binary**: never shell out to `setsid`, and never treat "the wrapper started" as "the wrapper worked" (`env setsid …` starts fine, then exits 127).
- Drain stdout and stderr concurrently (or merge them, `2>&1`) — reading one to EOF first deadlocks once the other fills its pipe buffer (64 KB on Linux and macOS).
- Exit status: report `exit=<n>` in the tool result; a timeout reports `killed after <n>s timeout`.

**HTTP**

- Never put the API key on a command line (`curl -H "Authorization: …"` is visible in `ps` to every user on the machine). Tracks that shell out to `curl` pass headers and body on stdin (`curl -K -`) or via a temp file with mode `0600` that is deleted after use.
- Read non-2xx bodies; don't hand them to the SSE parser.

**Filesystem**

- macOS (APFS default) and Windows filesystems are **case-insensitive**. Generated files that differ from a system header only by case shadow it: a Haxe class `Time` → `Time.h` shadows `<time.h>` and breaks the C++ build. Avoid type/module names that collide case-insensitively with C headers (`Time`, `Paths`, `Signal`, `String`, `Assert`, …) in languages that generate C/C++.
- `.gitignore` binary rules must be anchored to the track root (`/tinyagent-nim`, not `tinyagent-nim`): an unanchored rule also matches the source directory of the same name and silently drops it from git.
- Home directory: `$HOME`, falling back to the platform API. Create `~/.tinyagent/` and `~/.tinyagent/sessions/` with mode `0700`, session files `0600` — sessions contain tool output.

**Signals and stdin (for headless testing)**

- A background job started by a non-interactive shell (`cmd &` in a script, a CI step) inherits **SIGINT as ignored**. The JVM and .NET then refuse to install a handler, and the agent looks like it ignores Ctrl-C. Automated cancel tests must reset the disposition before exec, e.g. `perl -e '$SIG{INT}="DEFAULT"; exec @ARGV' -- <bin>`. Implementations should warn at startup when SIGINT is ignored and stdin is a TTY.
- Some async stdin readers never report EOF on a **fifo** (Dart on macOS), though they do on a pipe. Use a blocking line read for the REPL — it's the spec's synchronous loop anyway — and test with both.
- "Is stdout a terminal?" must be answered by the OS (`isatty(1)`), not a cached runtime flag (`stdout.hasTerminal` in Dart is false on a fresh pty).

**Time and IDs**

- ULIDs need a 48-bit millisecond timestamp. Languages whose default integer or `floor` is 32-bit (Haxe `Math.floor`, some JS-hosted targets) silently corrupt it — use 64-bit or float math. A valid ULID created in 2026 starts with `01`.
- Timestamps (`ts`) are RFC 3339 UTC with milliseconds: `2026-11-30T09:04:24.123Z`.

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
- **planner**: design not implement; produce 3–8 concrete tasks each with a single verifiable outcome; return the plan to the caller (or the user, in a planner session) — never implement it.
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

1. **Hello REPL** — single-binary build + the prompt line editor (Terminal interaction → Prompt line editor) and a hardcoded status line. Ctrl-D exits cleanly; the terminal is restored.
2. **Provider client** — the `openai` wire format (see [Providers](#providers)): non-streaming chat completion with tools; dump raw JSON responses.
3. **Streaming** — SSE parser; render tokens inline as they arrive.
4. **JSONL session log** — append-only writer + reader.
5. **Tools** — `read`, `write`, `bash` (streaming stdout), `grep` (shell out to `rg`).
6. **Agent loop** — build request → stream → on `tool_use` → execute → append → loop.
7. **Second wire format + `delegate`** — add the `anthropic` wire format and per-agent provider/model resolution; wire explorer; implement `delegate` tool.
8. **`read_history` + safe buffer + planner** — manifest construction; `read_history` returning rendered summaries; planner agent + `task_*` tools.

---

## Verification (per step)

- **Step 1:** status line prints with fake values; typing at the prompt echoes and submits; Ctrl-D exits cleanly; terminal not left in a bad state.
- **Step 2:** `tinyagent --debug-prompt "hello"` prints the raw `gpt-6-luna` response to stderr and exits 0.
- **Step 3:** tokens appear as they arrive for a 5-second response (not all at once at the end); Ctrl-C cancels the stream and returns to the prompt without exiting.
- **Step 4:** after a session, `jq -c 'select(.type=="message")' <file>.jsonl` lists every turn; `--resume` replays into the scrollback.
- **Step 5:** LLM-driven `bash("ls")`, `read("README.md")`, `write("/tmp/x","hi")`, `grep("foo","src/")` all succeed end-to-end.
- **Step 6:** "create a file hello.txt with contents 'hi'" → coder calls `write`, verifies, reports success.
- **Step 7:** "what's in this codebase?" → coder delegates to explorer → explorer summarizes → coder incorporates. Repeat with `TINYAGENT_PROVIDER=anthropic`, and with `TINYAGENT_EXPLORER_PROVIDER=anthropic` (mixed providers in one session).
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
