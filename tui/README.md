# tinyagent TUI Reference

This directory is the visual contract for tinyagent's terminal interface. The
style is based on the Gemini-inspired reference: colorful but sparse, aligned,
and scrollback-first.

Run the interactive behavioral reference:

```sh
uv run --script tui/reference-gemini-interactive.py
```

Or run it through the shell launcher:

```sh
tui/reference-gemini-interactive.sh
```

Run the static references:

```sh
tui/reference-gemini-comprehensive.sh
tui/reference-gemini-states.sh
tui/reference-gemini-wrapping.sh
tui/playback-claude-initial.sh
open tui/design-guide.html
```

## Reference Scope

The shell files are static renderers. They do not implement a real input loop.
Their job is to make the desired output states unambiguous before each language
implementation builds the live TUI.

`reference-gemini-interactive.sh` is the behavioral reference. It is a
stdlib-only Python program wrapped by a shell launcher. It uses raw terminal
input and ANSI scroll regions instead of curses, so it behaves like the desired
tinyagent UI: transcript as normal scrollback, footer redrawn in place.

- `reference-gemini-comprehensive.sh` shows one full conversation transcript:
  long user input, long assistant output, markdown, table, code, tool output,
  write-file preview, errors, collapsed and expanded transcript sections, task
  state, and delegation.
- `reference-gemini-states.sh` isolates all state variants: pending, running,
  success, output, error, collapsed output, expanded output, every v1 tool, and
  delegate start/end.
- `reference-gemini-wrapping.sh` documents wrapping and narrow terminal rules.
- `reference-gemini-interactive.sh` lets you type, submit, run slash commands,
  watch the spinner, resize the terminal, expand/collapse output, and play the
  Claude Code origin sequence interactively.
- `playback-claude-initial.sh` animates a trimmed, sanitized playback of the
  initial Claude Code session that created the tinyagent direction in this
  project.
- `design-guide.html` is the readable brand and behavior guide.

## Intended TUI Behavior

tinyagent uses inline scrollback plus a fixed footer.

- Conversation, markdown, streaming tokens, and tool output are normal stdout.
- The terminal owns scrollback.
- Only the bottom footer rows are redrawn.
- No alternate screen in v1.
- Already-emitted scrollback is never reflowed after resize.

## Visual Language

Symbols are intentionally small and repeated consistently:

| Symbol          | Meaning                                            |
| --------------- | -------------------------------------------------- |
| `›`             | user prompt / input cursor                         |
| `◆`             | tool call                                          |
| `✓`             | success                                            |
| `✕`             | error                                              |
| `↳`             | output / child line                                |
| `…`             | collapsed content                                  |
| `• Explored`    | grouped read/search operations                     |
| `• Edited`      | grouped write operations with file stats and hunks |
| `⠋` `⠙` `⠹` `⠸` | thinking / working spinner frames                  |

Gemini-inspired colors:

| Token           | ANSI             |
| --------------- | ---------------- |
| primary blue    | `\033[38;5;75m`  |
| cyan streaming  | `\033[38;5;81m`  |
| success green   | `\033[38;5;77m`  |
| tool amber      | `\033[38;5;221m` |
| error rose      | `\033[38;5;203m` |
| delegate violet | `\033[38;5;141m` |
| muted gray      | `\033[38;5;245m` |

The working indicator uses Braille spinner frames when Unicode is available:

```text
⠋ thinking (0.8s • esc to interrupt)
⠙ working (2.4s • esc to interrupt)
⠹ streaming (1.1s • esc to interrupt)
⠸ running: bash(...) (3.6s • esc to interrupt)
```

ASCII fallback:

```text
- thinking
\ working
| streaming
/ running: bash(...)
```

## Implementation Recommendation

Each implementation should first add a deterministic reference command:

```sh
tinyagent --reference-ui comprehensive
tinyagent --reference-ui states
tinyagent --reference-ui wrapping
```

That command can render hardcoded fixture data. The live TUI should then reuse
the same formatting functions for real session entries.

For behavior, use:

```sh
uv run --script tui/reference-gemini-interactive.py
```

Equivalent launcher:

```sh
tui/reference-gemini-interactive.sh
```

Useful commands inside it:

```text
/help
/playback
/states
/explore
/write
/tool
/error
/expand
/collapse
/thinking
/quit
```
