# tinyagent-dart — Journal

## Result

This port aims for a stdlib-first Dart implementation of the full tinyagent v1 contract: inline-footer TUI, OpenAI Chat Completions and Anthropic Messages streaming clients, JSONL sessions, serial delegation, safe-buffer history access, and the seven built-in tools.

## Design choices

- **Stdlib-only runtime.** `dart:io`, `dart:convert`, `dart:async`, and AOT compilation via `dart compile exe` were enough for the full stack, so there is no package dependency surface.
- **Prompt embedding via source constants.** The shared `prompts/*.md` files stay in the repo, while the compiled binary uses embedded raw-string copies from `embedded_prompts.dart`.
- **Evented TUI instead of isolates.** Raw stdin bytes and `SIGWINCH` updates feed a lightweight event stream; long-running provider streams run as futures while the terminal keeps accepting Esc for cancellation.
- **One registry, context-aware runners.** All tools share one registry and receive an execution context carrying the session path, task path, delegate callback, emitter, and cancellation token.

## Expected rough edges

- ANSI footer behavior depends on terminal emulator quirks; the implementation sticks to the same save/restore + scroll-region pattern as the rest of the repo.
- Dart does not expose process-group management directly, so `bash` uses `setsid` when available and falls back to a plain shell spawn if needed.
- Safe-buffer accounting is deliberately approximate and based on serialized message size rather than true tokenizer output.

## 2026-11-30 — two wire formats, per-agent providers

- **Groq client removed.** The spec now has exactly two wire formats, `openai` and `anthropic`. `Provider` is a sealed class with one subclass per format; each owns its endpoint, headers, body builder and SSE decoder, and the shared streaming loop lives on the base class. `Delta` and `ContentBlock` became sealed hierarchies too, so the stream loop and the OpenAI message converter are exhaustive `switch`es with record patterns instead of `kind` enums.
- **Resolution is a pure function of the environment.** `resolveAgent(kind, env)` walks `TINYAGENT_<AGENT>_*` then `TINYAGENT_*`; the default model comes from a `switch` over `(provider, agent)` records. The roster is a lazy top-level `final`, forced once at startup so an unknown provider is exit 2 before anything else runs.
- **The log stays Anthropic-shaped.** Only the OpenAI body builder converts: tool results become one `tool` message each, `tool_use.input` turns into a JSON string. A coder on `openai` delegating to an explorer on `anthropic` worked first try, and so did resuming an Anthropic session on `gpt-6-luna` (`toolu_…` ids are fine as `tool_call_id`).
- **OpenAI sends `finish_reason` before usage.** With `include_usage` the usage arrives in a final chunk with empty `choices`, so the decoder remembers the finish reason and stops at `[DONE]`. The old Anthropic decoder had the same bug in a different spot: it stopped at `message_delta`, before reading that event's own output-token count. It now stops at `message_stop`.
- **Missing keys throw, they don't stream.** `Provider.stream` reads the key before handing off to the `async*` body, so `MissingKeyError` reaches the caller as an exception (exit 2) instead of being caught and turned into an `ErrorDelta`.
- **`bash` was broken on macOS.** It spawned `/usr/bin/env setsid ...` and relied on a spawn failure to fall back, but `env` always exists and simply exits 127. It now looks for a `setsid` binary first. Without one, a timeout stops the shell, kills its children, then kills the shell.
- Headless output dropped its ANSI colors: they are only emitted when stdout is a terminal.
