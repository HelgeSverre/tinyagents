# tinyagent-ruby

A complete Ruby 4.0.7 implementation of [tinyagent](SPECIFICATION.md) (steps 1–8), built exclusively on the Ruby standard library with **zero gems**.

## Requirements

- **Ruby 4.0.7** (`/opt/homebrew/opt/ruby/bin/ruby`)
- [`just`](https://github.com/casey/just) (for build/install recipes)
- Optional: `rg` (ripgrep) for `grep` tool (falls back to `grep -R`)

## Build & Run

```bash
just build          # Bundle src/*.rb + prompts/*.md into ./tinyagent-ruby
just build-release  # Same single-file bundle
just dev            # Build and run in current directory
just install        # Install to ~/.local/bin/tinyagent-ruby
just uninstall      # Remove from ~/.local/bin/tinyagent-ruby
just clean          # Remove ./tinyagent-ruby
```

At build time, `Justfile` concatenates `src/*.rb` in dependency order and bakes `prompts/{coder,planner,explorer}.md` into `TinyAgent::EMBEDDED_PROMPTS`, producing a single standalone executable script (`./tinyagent-ruby`) with zero runtime disk reads for source files or prompt templates.

## Usage

```bash
./tinyagent-ruby                              # Interactive coder session
./tinyagent-ruby --agent planner              # Interactive planner session
./tinyagent-ruby --resume last                # Resume most recent session
./tinyagent-ruby --prompt "list files"        # Single headless turn
./tinyagent-ruby --debug-prompt "say ok"      # Non-streaming raw JSON to stderr
```

## Verification

```bash
../scripts/tui-test ./tinyagent-ruby
# tui-test: 15 passed, 0 failed

set -a; source ../.env; set +a
../scripts/smoke.sh ./tinyagent-ruby full
# smoke: 25 passed, 0 failed
```

## Architecture

| File | LOC | Responsibility |
| --- | ---: | --- |
| `src/util.rb` | 129 | ULID (bignum 48-bit ms + 80-bit random), RFC 3339 timestamps, token formatting, Unicode display width |
| `src/config.rb` | 171 | Env + optional `config.toml` resolution, per-agent provider/model, lazy key validation |
| `src/prompts.rb` | 39 | Embedded prompt rendering with `{{pwd}}`, `{{git_branch}}`, `{{tools}}`, `{{task}}`, history manifest |
| `src/tasks.rb` | 109 | Session task file CRUD + archive rotation under `~/.tinyagent/sessions/<ulid>/` |
| `src/session.rb` | 261 | Append-only JSONL session log (lazy creation, `0600`), history repair, 30% safe buffer + manifest |
| `src/term.rb` | 438 | ANSI SGR styling, raw/cooked termios management, single-line UTF-8 prompt editor with horizontal scroll & bracketed paste |
| `src/tools.rb` | 580 | Tool registry (`bash`, `grep`, `read`, `write`, `read_history`, `task_*`, `delegate`), process-group timeout/cancel |
| `src/provider.rb` | 443 | `net/http` SSE streaming for OpenAI Chat Completions & Anthropic Messages with idle timeout |
| `src/agent.rb` | 364 | 50-round agent loop, streaming transcript renderer, serial `delegate` sub-agent execution |
| `src/main.rb` | 303 | CLI flags, `--debug-prompt`, `--prompt`, interactive/piped REPL, session replay |
| **Total** | **2,837** | |

## Notable deviations from SPEC

- **Ruby interpreter requirement (single-file script, not native ELF/Mach-O binary):** Rather than compiling to a native binary, `just build` / `just build-release` bundles all `src/*.rb` and `prompts/*.md` into a single executable Ruby script (`tinyagent-ruby`) with shebang `#!/opt/homebrew/opt/ruby/bin/ruby`. Running it requires Ruby 4.0.7 installed at that path, though it has zero gem dependencies and performs zero runtime disk reads for source or prompt files.
- **Terminal mode via `stty`:** Raw/cooked termios transitions (including clearing `ECHOCTL` during turns and restoring exact saved settings on exit) shell out to POSIX `stty` on mode transitions (once per prompt/turn), while terminal width (`TIOCGWINSZ`) is queried directly via `io/console`'s `$stdout.winsize` on every redraw.
