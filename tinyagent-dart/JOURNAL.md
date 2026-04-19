# tinyagent-dart — Journal

## Result

This port aims for a stdlib-first Dart implementation of the full tinyagent v1 contract: inline-footer TUI, Anthropic and Groq streaming clients, JSONL sessions, serial delegation, safe-buffer history access, and the seven built-in tools.

## Design choices

- **Stdlib-only runtime.** `dart:io`, `dart:convert`, `dart:async`, and AOT compilation via `dart compile exe` were enough for the full stack, so there is no package dependency surface.
- **Prompt embedding via source constants.** The shared `prompts/*.md` files stay in the repo, while the compiled binary uses embedded raw-string copies from `embedded_prompts.dart`.
- **Evented TUI instead of isolates.** Raw stdin bytes and `SIGWINCH` updates feed a lightweight event stream; long-running provider streams run as futures while the terminal keeps accepting Esc for cancellation.
- **One registry, context-aware runners.** All tools share one registry and receive an execution context carrying the session path, task path, delegate callback, emitter, and cancellation token.

## Expected rough edges

- ANSI footer behavior depends on terminal emulator quirks; the implementation sticks to the same save/restore + scroll-region pattern as the rest of the repo.
- Dart does not expose process-group management directly, so `bash` uses `setsid` when available and falls back to a plain shell spawn if needed.
- Safe-buffer accounting is deliberately approximate and based on serialized message size rather than true tokenizer output.
