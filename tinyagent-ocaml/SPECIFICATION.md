# tinyagent — Shared Spec

The full, authoritative spec is `../SPECIFICATION.md`. This is a summary.

## Summary

- **Agents**: explorer, planner, coder (default); each resolves its own provider (`openai` default, or `anthropic`) and model (default `gpt-6-luna`)
- **No modes, no permission prompts** — YOLO by design
- **Sessions**: append-only JSONL at `~/.tinyagent/sessions/<ulid>.jsonl`; metadata derived from the log (`<ulid>.meta.json` is only a cache)
- **Tasks**: `~/.tinyagent/sessions/<ulid>/tasks-<uuid>.json`; single active
- **Context**: no compaction; safe-buffer (30% of context window) + `read_history` tool for older entries
- **TUI**: inline scrollback + fixed 4-line footer; no alt-buffer
- **Tools**: `bash`, `grep`, `read`, `write`, `read_history`, `task_*`, `delegate`
- **Delegation**: `delegate(agent, brief)` runs sub-agent serially in-process; v2 = parallel

## Implementation sequence

1. Hello TUI
2. Provider client (`openai` wire format, non-streaming)
3. SSE streaming
4. JSONL session log
5. Tools (read/write/bash/grep)
6. Agent loop
7. Second wire format (`anthropic`) + delegate
8. `read_history` + safe buffer + planner

## Deferred to v2

MCP, journal, parallel delegate, plan-mode overlay, session branching.
