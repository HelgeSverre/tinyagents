# tinyagent-fsharp

F# / .NET 10 implementation of [tinyagent](../SPECIFICATION.md) — a minimal, single-binary AI coding agent.

## Status

Steps 1–8 complete. All seven tools wired; delegate/explorer/planner flows exercised end-to-end.

| Step                                       | Status                                                                                       |
| ------------------------------------------ | -------------------------------------------------------------------------------------------- |
| 1. Hello TUI                               | done                                                                                         |
| 2. Provider client (non-streaming)         | done — `--debug-prompt "…"`                                                                  |
| 3. Streaming (Anthropic + Groq)            | done — tokens appear inline                                                                  |
| 4. JSONL session log                       | done — `~/.tinyagent/sessions/<ulid>.jsonl` + `.meta.json`, `--resume <id>`, `--resume last` |
| 5. Tools (`read`, `write`, `bash`, `grep`) | done — bash streams lines, grep prefers `rg` and falls back to `grep -R`                     |
| 6. Agent loop                              | done — tool_use → execute → tool_result → re-stream                                          |
| 7. Second agent + `delegate`               | done — explorer via Groq; tool-interception in the agent loop                                |
| 8. `read_history` + safe buffer + planner  | done — 30% ratio, per-agent conversation filter, history manifest injected                   |

## Toolchain

- .NET 10 SDK (10.0.106)
- F# via `dotnet build`
- Zero NuGet dependencies — BCL `System.Text.Json`, `System.Net.Http`, hand-rolled SSE reader
- `rg` used by the `grep` tool if present; falls back to `grep -R`

## Build & run

```sh
just build              # debug build
just dev [path]         # build + run (optional starting cwd)
just build-release      # self-contained single-file publish (~78 MB, osx-arm64)
just install            # copy release binary to ~/.local/bin/tinyagent-fsharp
```

Env vars:

```sh
export ANTHROPIC_API_KEY=sk-ant-...
export GROQ_API_KEY=gsk_...
```

## Flags

| Flag                                 | Meaning                                                                 |
| ------------------------------------ | ----------------------------------------------------------------------- |
| `--agent {explorer\|planner\|coder}` | Starting agent (default: coder)                                         |
| `--resume <id>` or `--resume last`   | Reopen an existing session                                              |
| `--debug-prompt "<text>"`            | One-shot non-streaming call, raw JSON to stderr, exits 0                |
| `--prompt "<text>"`                  | Non-interactive first turn (useful with `--no-tui`)                     |
| `--no-tui`                           | Headless mode: no alt-buffer, plain stdout. Used for tests + smoke runs |
| `--context-window <n>`               | Override safe-buffer budget (default 1 000 000)                         |

Slash commands inside the TUI: `/coder`, `/planner`, `/explorer`, `/quit`.

## Layout

```
src/tinyagent/
  Common.fs                # Ulid, Time, Paths, Git
  Resources.fs             # embedded prompt reader
  Providers/
    Json.fs                # JsonElement helpers (no DU JSON dep)
    Sse.fs                 # line-based SSE reader (IAsyncEnumerable)
    Anthropic.fs           # non-streaming debug + streaming SSE client
    Groq.fs                # OpenAI-compatible streaming client
  Session/
    Log.fs                 # append-only JSONL writer + reader, Entry DU
    Meta.fs                # sibling .meta.json
  Tools/
    Types.fs, Registry.fs
    Read.fs, Write.fs, Bash.fs, Grep.fs
    Task.fs                # task_create / task_update / task_list / task_get_active
    ReadHistory.fs         # previews + manifest
    Delegate.fs            # dispatcher placeholder — loop intercepts `delegate`
  Agents/
    Spec.fs                # AgentKind, AgentSpec, prompt templating
    Loop.fs                # stream → tool_use → execute → loop
  Tui.fs                   # inline scrollback + fixed 4-line footer
  App.fs                   # arg parsing, session setup, input + sub-agent dispatch
  Program.fs               # entrypoint
```

## Verification snippets

```sh
# Step 2
dotnet run --project src/tinyagent -- --debug-prompt "say hi in 3 words"

# Step 5/6: tool use
dotnet run --project src/tinyagent -- --no-tui \
  --prompt "create /tmp/tinyagent-fsharp-test.txt with 'ok' using write, then verify"

# Step 7: delegation
dotnet run --project src/tinyagent -- --no-tui \
  --prompt "delegate to explorer with brief 'list top-level files'; then summarise"

# Step 8: read_history / safe buffer
dotnet run --project src/tinyagent -- --no-tui \
  --resume last --context-window 20000 \
  --prompt "call read_history {offset:0, query:'turn 5'} and tell me the first match"
```

## Deviations / notes

- **No FSharp.SystemTextJson.** The package created a hard-to-diagnose conflict with the `Tinyagent` namespace; we work directly with `JsonElement` and `Utf8JsonWriter`. This actually keeps dependencies at zero.
- **SSE reader is hand-rolled** (57 LOC). `System.Net.ServerSentEvents` in .NET 10 BCL would also work, but the hand-rolled parser already fit the Delta DU pattern cleanly.
- **PublishAot=true** fails on macOS arm64 because the AOT link step wants `libssl` (homebrew OpenSSL path not in linker defaults). `PublishSingleFile=true` works and produces a 78 MB self-contained binary.
- **Per-agent conversation filter.** Sub-agents (explorer/planner) write their messages with `agent` tag; the coder's stream is reconstructed only from entries whose `agent == "coder"` plus its `tool_result`s. This keeps the Anthropic `tool_use` → `tool_result` pairing intact after delegation.

See `JOURNAL.md` for implementation notes.
