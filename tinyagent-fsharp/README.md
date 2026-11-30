# tinyagent-fsharp

F# / .NET 10 implementation of [tinyagent](../SPECIFICATION.md) — a minimal, single-binary AI coding agent.

## Status

Steps 1–8 complete and conforming to the 2026-11-30 spec revision (plain line REPL, derived session metadata, request repair rules, platform notes). All seven tools wired; delegate/explorer/planner flows exercised end-to-end on both wire formats.

| Step                                       | Status                                                                                       |
| ------------------------------------------ | -------------------------------------------------------------------------------------------- |
| 1. Hello REPL                              | done — plain line REPL, status line per turn, Ctrl-D / `/exit` exits                         |
| 2. Provider client (non-streaming)         | done — `--debug-prompt "…"` against the coder's provider (default `openai` / `gpt-6-luna`)   |
| 3. Streaming (OpenAI + Anthropic)          | done — tokens appear inline                                                                  |
| 4. JSONL session log                       | done — `~/.tinyagent/sessions/<ulid>.jsonl` only (no `.meta.json`), `--resume <id\|last>`    |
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
| `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`               | checked before the first turn, for every provider any agent resolves to (exit 2, nothing written) |
| `OPENAI_BASE_URL`                                   | `https://api.openai.com/v1`                |
| `ANTHROPIC_BASE_URL`                                | `https://api.anthropic.com`                |
| `OPENAI_REASONING_EFFORT`                           | `none`; set empty to omit the field        |
| `TINYAGENT_CONTEXT_WINDOW`                          | `1000000` (safe buffer = 30%)              |

An empty variable counts as unset (except `OPENAI_REASONING_EFFORT`). `<AGENT>` is `EXPLORER`, `PLANNER` or `CODER`. Provider defaults: `openai` → `gpt-6-luna` for all three; `anthropic` → `claude-haiku-5-5` (explorer), `claude-opus-5-5` (planner, coder).

## Flags

| Flag                                 | Meaning                                                                 |
| ------------------------------------ | ----------------------------------------------------------------------- |
| `--agent {explorer\|planner\|coder}` | Starting agent (default: coder)                                         |
| `--resume <id>` or `--resume last`   | Reopen an existing session                                              |
| `--debug-prompt "<text>"`            | One non-streaming request (with tools) to the coder's provider; raw JSON to stderr. Exit 0 / 1 HTTP or transport error / 2 missing key |
| `--prompt "<text>"`                  | Headless single turn through the full loop; prints `session: <path>` to stderr. Exit 0 on `end_turn` / 1 any other ending (provider error, `max_tokens`, `loop_cap`, SIGINT) / 2 missing key |
| `--resume <id\|last> --prompt "<text>"` | Append one headless turn to an existing session (any provider)       |
| `--context-window <n>`               | Override `TINYAGENT_CONTEXT_WINDOW` (track-local debugging aid)         |
| `--help`                             | Usage                                                                   |

Unknown flags, a bad `--agent`, an unknown provider and a missing session exit 2.

## Interactive REPL

Plain line-based: a dim status line (`cwd · agent · model · used/budget`) is printed before each `> ` prompt, input is read with the kernel's canonical line discipline, replies and tool calls stream inline (`⊙ bash(ls)`, `∘ delegate(explorer, "…")`, bash output indented, `→` result summary). No raw mode, no alternate screen, no cursor movement. Color only when stdout is a TTY and `NO_COLOR` is unset or empty.

- Commands: `/coder`, `/planner`, `/explorer` switch agent; `/exit`, `/quit` or Ctrl-D quit.
- Ctrl-C (SIGINT) while a request or tool runs cancels it (the bash process tree is killed) and returns to the prompt; at the idle prompt it exits 0.
- Works with piped stdin: `printf 'say hi\n' | tinyagent-fsharp`.

## Layout

```
src/tinyagent/
  Common.fs                # Ulid, Time, Paths, Git
  Term.fs                  # fd-level stdout/stderr/stdin, color gate, status line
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
  Tools/
    Types.fs, Registry.fs
    Read.fs, Write.fs, Bash.fs, Grep.fs
    Task.fs                # task_create / task_update / task_list / task_get_active
    ReadHistory.fs         # previews + manifest
    Delegate.fs            # dispatcher placeholder — loop intercepts `delegate`
  Agents/
    Spec.fs                # AgentKind, AgentSpec, prompt templating
    Loop.fs                # request rebuild + repair, stream → tools → loop, 50-trip cap
  App.fs                   # arg parsing, sessions, REPL, SIGINT, delegate dispatch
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

# Plain REPL on piped stdin (no escape sequences when piped)
printf 'say hi\n' | ta
```

## Notable deviations from SPEC

- **Push, not pull, for provider deltas.** `Provider.stream` takes a `Delta -> unit` sink and returns a `Task`, instead of the spec sketch's `AsyncIter<Delta>`. An idiom choice; the loop consumes deltas one at a time either way.
- **No process group.** .NET cannot `setpgid` a child, so timeout and cancel use `Process.Kill(entireProcessTree: true)` (descendant walk, SIGKILL straight away, no SIGTERM grace). The spec names this as acceptable. A descendant that re-parents itself (daemonises) escapes it.
- **bash stdin is a closed pipe, not `/dev/null`.** `ProcessStartInfo` can't point stdin at a file, so stdin is redirected and closed at once; reads see EOF just as with `/dev/null`.
- **PublishAot=true** fails on macOS arm64 because the AOT link step wants `libssl`. `PublishSingleFile=true` works and produces a ~78 MB self-contained binary.

See `JOURNAL.md` for implementation notes.
