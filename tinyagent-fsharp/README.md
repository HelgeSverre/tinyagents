# tinyagent-fsharp

F# / .NET 10 implementation of [tinyagent](../SPECIFICATION.md) — a minimal, single-binary AI coding agent.

## Status

Steps 1–8 complete. All seven tools wired; delegate/explorer/planner flows exercised end-to-end.

| Step                                       | Status                                                                                       |
| ------------------------------------------ | -------------------------------------------------------------------------------------------- |
| 1. Hello TUI                               | done                                                                                         |
| 2. Provider client (non-streaming)         | done — `--debug-prompt "…"` against the coder's provider (default `openai` / `gpt-6-luna`)   |
| 3. Streaming (OpenAI + Anthropic)          | done — tokens appear inline                                                                  |
| 4. JSONL session log                       | done — `~/.tinyagent/sessions/<ulid>.jsonl` + `.meta.json`, `--resume <id>`, `--resume last` |
| 5. Tools (`read`, `write`, `bash`, `grep`) | done — bash streams lines, grep prefers `rg` and falls back to `grep -R`                     |
| 6. Agent loop                              | done — tool_use → execute → tool_result → re-stream                                          |
| 7. Second wire format + `delegate`         | done — per-agent provider/model resolution; mixed providers in one session                   |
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

## Providers

Two wire formats, per the root spec: `openai` (Chat Completions SSE at `{OPENAI_BASE_URL}/chat/completions`) and `anthropic` (Messages SSE at `{ANTHROPIC_BASE_URL}/v1/messages`). Groq, OpenRouter, Ollama etc. go through `OPENAI_BASE_URL`. `just` loads the repo-root `.env`.

| Variable                                            | Default                                    |
| --------------------------------------------------- | ------------------------------------------ |
| `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` | `openai`                                   |
| `TINYAGENT_<AGENT>_MODEL` → `TINYAGENT_MODEL`       | provider default (below)                   |
| `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`               | read at the first request to that provider |
| `OPENAI_BASE_URL`                                   | `https://api.openai.com/v1`                |
| `ANTHROPIC_BASE_URL`                                | `https://api.anthropic.com`                |
| `OPENAI_REASONING_EFFORT`                           | `none`; set empty to omit the field        |
| `TINYAGENT_CONTEXT_WINDOW`                          | `1000000` (safe buffer = 30%)              |

`<AGENT>` is `EXPLORER`, `PLANNER` or `CODER`. Provider defaults: `openai` → `gpt-6-luna` for all three; `anthropic` → `claude-haiku-5-5` (explorer), `claude-opus-5-5` (planner, coder).

## Flags

| Flag                                 | Meaning                                                                 |
| ------------------------------------ | ----------------------------------------------------------------------- |
| `--agent {explorer\|planner\|coder}` | Starting agent (default: coder)                                         |
| `--resume <id>` or `--resume last`   | Reopen an existing session                                              |
| `--debug-prompt "<text>"`            | One non-streaming request (with tools) to the coder's provider; raw JSON to stderr. Exit 0 / 1 HTTP or transport error / 2 missing key |
| `--prompt "<text>"`                  | Headless single turn through the full loop; prints `session: <path>` to stderr. Exit 0 on `end_turn` / 1 provider error / 2 missing key |
| `--no-tui`                           | Plain stdout, no footer. Without `--prompt` there is no input, so it exits after setup |
| `--context-window <n>`               | Override `TINYAGENT_CONTEXT_WINDOW`                                     |

Slash commands inside the TUI: `/coder`, `/planner`, `/explorer`, `/quit`.

## Layout

```
src/tinyagent/
  Common.fs                # Ulid, Time, Paths, Git
  Resources.fs             # embedded prompt reader
  Providers/
    Json.fs                # JsonElement helpers (no DU JSON dep)
    Sse.fs                 # line-based SSE reader (IAsyncEnumerable)
    Wire.fs                # Format DU, Delta, neutral Turn, endpoints/keys, SSE POST
    Anthropic.fs           # Messages body + event parser
    OpenAI.fs              # Chat Completions body + chunk parser
    Provider.fs            # Format → stream/complete dispatch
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
set -a; source ../.env; set +a
ta() { dotnet src/tinyagent/bin/Debug/net10.0/tinyagent.dll "$@"; }

# Step 2
ta --debug-prompt "hello"

# Step 5/6: tool use
ta --prompt "Create hello.txt containing exactly: hi. Then read it back and confirm."

# Step 7: delegation, mixed providers
TINYAGENT_EXPLORER_PROVIDER=anthropic ta \
  --prompt "Use the delegate tool to ask the explorer to list the files in this directory, then summarize its answer in one line."

# Step 8: read_history / safe buffer
ta --resume last --context-window 20000 \
  --prompt "call read_history {offset:0, query:'turn 5'} and tell me the first match"
```

## Notable deviations from SPEC

- **No FSharp.SystemTextJson.** The package created a hard-to-diagnose conflict with the `Tinyagent` namespace; we work directly with `JsonElement` and `Utf8JsonWriter`. This actually keeps dependencies at zero.
- **SSE reader is hand-rolled** (57 LOC). `System.Net.ServerSentEvents` in .NET 10 BCL would also work, but the hand-rolled parser already fit the Delta DU pattern cleanly.
- **PublishAot=true** fails on macOS arm64 because the AOT link step wants `libssl` (homebrew OpenSSL path not in linker defaults). `PublishSingleFile=true` works and produces a 78 MB self-contained binary.
- **Push, not pull, for provider deltas.** `Provider.stream` takes a `Delta -> unit` sink and returns a `Task`, instead of the spec sketch's `AsyncIter<Delta>`. The loop consumed deltas one at a time anyway, and without the hand-written `IAsyncEnumerator`s the two clients plus shared plumbing (`Wire`, `Provider`) come to 495 lines against the old Anthropic + Groq pair's 554, while adding usage, base URLs and error-body parsing.
- **Unpaired tool calls are repaired on the way out.** Before a request, tool results whose call fell out of the safe buffer are dropped, and a call with no recorded result (crash or cancel mid-turn) gets a stub `(no result recorded)` error result. Both wire formats 400 otherwise, which would make such a session unresumable.
- **Startup config errors exit 2** (unknown provider value, bad `--agent`); the spec says "startup error" without a code.
- **`max_tokens` / `max_completion_tokens` is 32000** for both formats.
- **`.meta.json` cache** is still written on exit. It is rebuilt from the log and never read for anything the log can't answer (the spec permits this).
- **Per-agent conversation filter.** Sub-agents (explorer/planner) write their messages with `agent` tag; the coder's stream is reconstructed only from entries whose `agent == "coder"` plus its `tool_result`s. This keeps the Anthropic `tool_use` → `tool_result` pairing intact after delegation.

See `JOURNAL.md` for implementation notes.
