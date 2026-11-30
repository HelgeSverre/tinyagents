# tinyagent — Shared Spec

This is a summary. The authoritative spec is [`../SPECIFICATION.md`](../SPECIFICATION.md).

## Summary

- **Agents**: explorer, planner, coder (default); each resolves its own provider (`openai` default, or `anthropic`) and model, default `gpt-6-luna`. See the root spec → Providers
- **No modes, no permission prompts** — YOLO by design
- **Sessions**: append-only JSONL at `~/.tinyagent/sessions/<ulid>.jsonl`; sibling `<ulid>.meta.json` for mutable metadata
- **Tasks**: `~/.tinyagent/sessions/<ulid>/tasks-<uuid>.json`; single active
- **Context**: no compaction; safe-buffer (30% of context window) + `read_history` tool for older entries
- **TUI**: inline scrollback + fixed 4-line footer; no alt-buffer
- **Tools**: `bash`, `grep`, `read`, `write`, `read_history`, `task_*`, `delegate`
- **Delegation**: `delegate(agent, brief)` runs sub-agent serially in-process; v2 = parallel

## Implementation sequence

1. Hello TUI
2. Provider client (non-streaming, `openai` wire format)
3. SSE streaming
4. JSONL session log
5. Tools (read/write/bash/grep)
6. Agent loop
7. Second wire format (`anthropic`) + delegate
8. `read_history` + safe buffer + planner

## Deferred to v2

MCP, journal, parallel delegate, plan-mode overlay, session branching.
