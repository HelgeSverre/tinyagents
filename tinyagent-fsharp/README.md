# tinyagent-fsharp

F# / .NET 10 implementation of [tinyagent](../SPECIFICATION.md) — a minimal, single-binary AI coding agent.

## Status

Steps 1–8 complete and conforming to the current spec (2026-11-30): one agent per session, the transcript format, `/help`-only commands, byte-based safe-buffer estimate, cancelled-turn logging, `git_branch` in `session_start`, 0700/0600 permissions. `scripts/smoke.sh <bin> full` passes 23/23 against real OpenAI and Anthropic.

| Step                                       | Status                                                                                       |
| ------------------------------------------ | -------------------------------------------------------------------------------------------- |
| 1. Hello REPL                              | done — plain line REPL, status line first and per turn, Ctrl-D / `/exit` exits               |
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
| `--agent {explorer\|planner\|coder}` | The session's agent (default: coder), fixed for the session's life. With `--resume` it must name the session's own agent, otherwise exit 2 |
| `--resume <id>` or `--resume last`   | Reopen an existing session with its original agent; chdirs into `session_start.cwd` when it still exists (else warns and stays) |
| `--debug-prompt "<text>"`            | One non-streaming request (with tools) to the coder's provider; raw JSON to stderr. Exit 0 / 1 HTTP or transport error / 2 missing key |
| `--prompt "<text>"`                  | Headless single turn through the full loop; prints `session: <path>` to stderr. Exit 0 on `end_turn` / 1 any other ending (provider error, `max_tokens`, `loop_cap`, SIGINT) / 2 missing key |
| `--resume <id\|last> --prompt "<text>"` | Append one headless turn to an existing session (any provider)       |
| `--context-window <n>`               | Track extra, not in the spec: overrides `TINYAGENT_CONTEXT_WINDOW` (debugging aid for the safe buffer) |
| `--help`                             | Usage                                                                   |

Unknown flags, a bad `--agent`, an unknown provider and a missing session exit 2.

## Interactive REPL

Plain line-based. The first line printed is the status line (`cwd · agent · model · used/budget`, dim on a TTY), repeated before each `> ` prompt; `used` is in+out of the session agent's latest assistant message. Input is read with the kernel's canonical line discipline. Replies and tool calls follow the spec's transcript format:

```
[coder] text…
  ⊙ bash(ls)
    <bash output, indented>
    → exit=0 · 4 lines
  ∘ delegate(explorer, "<brief, 60 chars>")
[explorer] …
  ∘ delegate → 312 chars
[cancelled]
error: <provider error>
```

No raw mode, no alternate screen, no cursor movement. Color only when stdout is a TTY and `NO_COLOR` is unset or empty.

- Commands: `/help`; `/exit`, `/quit` or Ctrl-D quit (exit 0). Any other `/…` prints `unknown command: /…  (try /help)` and sends nothing.
- There is no agent switching; the other agents are reached through `delegate`.
- Ctrl-C (SIGINT) while a request or tool runs cancels it (the bash process tree is killed), logs partial text with `stop_reason: "cancelled"` / the tool as `[cancelled by user]`, and returns to the prompt; at the idle prompt it exits 0. In `--prompt` mode it exits 1.
- A missing API key on the first submit exits 2; the session file is created lazily, so nothing is left behind.
- Works with piped stdin or a fifo: `printf 'say hi\n' | tinyagent-fsharp`.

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
- **Idle timeout also covers the response headers.** The spec times out silence "while streaming"; here the same `TINYAGENT_IDLE_TIMEOUT` deadline also applies to the wait for the response headers, since a server that never answers stalls the turn just the same. The connect timeout (30 s) comes first.
- **No startup warning when SIGINT is inherited as ignored.** .NET exposes no API to read the disposition; `PosixSignalRegistration` silently does nothing then. Headless cancel tests need `perl -e '$SIG{INT}="DEFAULT"; exec @ARGV' -- <bin>`.
- **PublishAot=true** fails on macOS arm64 because the AOT link step wants `libssl`. `PublishSingleFile=true` works and produces a ~78 MB self-contained binary.

See `JOURNAL.md` for implementation notes.
