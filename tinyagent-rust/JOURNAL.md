# JOURNAL — tinyagent-rust

Rust track of tinyagent. Contract: `../SPECIFICATION.md`. Build: `cargo`
(edition 2021, Rust 1.99). Dependencies: `serde_json`, `libc`.

## Numbers

| | |
| --- | --- |
| LOC (all `src/**/*.rs`) | **5,448** |
| Largest modules | `editor.rs` 491, `app.rs` 447, `runtime.rs` 423, `session.rs` 416 |
| Debug binary | 2.5 MB |
| Release binary | 986 KB (`lto = "thin"`) |
| `cargo build --release` (warm deps) | ~6 s |
| Incremental `cargo build` | ~1 s |
| Cold start (`--help`, first exec) | ~170 ms (dyld); subsequent ~2–5 ms |
| `scripts/tui-test rust` | **15 passed, 0 failed** |
| `scripts/smoke.sh … full` | **25 passed, 0 failed** (OpenAI + Anthropic) |

The smoke run happened to find `ANTHROPIC_API_KEY` in the environment, so the
Anthropic half ran too: E (anthropic write+read), R (resume an OpenAI session
on Anthropic — the provider-neutral log + repair path), and F (coder on
OpenAI, explorer on Anthropic) all passed.

## What was elegant

- **`include_str!` for the prompts.** No build script, no codegen step — the
  template is a `&'static str` baked into the binary, and `prompts/*.md` is
  never read at runtime. (The OCaml track needs a separate `gen_prompts`
  executable for the same effect.)
- **A `Delta` enum + exhaustive `match`.** The provider streams into the same
  seven variants for both wires; the accumulator and the two parsers are small
  and the compiler checks the plumbing. `StopReason` is likewise an enum with
  `as_str`/`parse`, so `"loop_cap"` and `"cancelled"` are ordinary values.
- **Two traits, one enum each.** `Tool` (name/description/schema/run) with
  static values in a registry, and `Wire` for the two HTTP shapes. Tool input
  is `serde_json::Value`; the JSON Schema is written next to `run`, which keeps
  the tool table honest.
- **`libc` was enough for the terminal.** macOS `termios` flag constants
  (`ECHOCTL`, `IEXTEN`, `VMIN`, `VTIME`) and `TIOCGWINSZ` are all in the
  crate — no C stubs, unlike the OCaml track.
- **The display-width table is hand-written**, exactly the spec's ranges, so
  there is no `unicode-width` dependency and no risk of the crate's Unicode
  version disagreeing with the golden screens.
- **Process groups via `pre_exec`.** `setpgid(0,0)` in the child, then
  `kill(-pgid, SIGTERM)` / `SIGKILL` after 2 s. The smoke test's orphan check
  (N5) passed first try.
- **`serde_json::json!`** made the log entry writers and the two request bodies
  short enough to read in one screen each.

## What fought back

1. **`fs::read("/dev/urandom")` blocks forever.** `File::read_to_end` waits
   for EOF; `/dev/urandom` never gives one. ULID generation therefore hung on
   the first session create, which looked like "the TUI test hangs in scenario
   02". Fix: open the device and `read_exact` into a fixed buffer.
2. **Non-CLOEXEC pipe file descriptors.** `libc::pipe` gives plain fds; the
   child inherits them across `exec`. For curl that meant it held the *write*
   end of its own stdin config pipe (so `-K -` never saw EOF) and the *read*
   end of its own stdout pipe. The symptom was an idle timeout with the stub
   server never seeing a connection. Fix: `FD_CLOEXEC` on every pipe end
   immediately after `pipe()`; `Stdio::from(File)` still dup2s the ends it
   needs into 0/1/2. Same fix in the `bash` tool, where the command otherwise
   held the read end of its own output pipe.
3. **The borrow checker around the status closure.** `let status = || …` that
   reads the session, passed to `editor.read_line`, cannot coexist with
   `session = Some(...)` in the same `match`. Binding the read result inside a
   block (`let result = { let status = …; editor.read_line(&status) };`) drops
   the borrow before the match arms run. Same shape for the provider callback:
   scope the `on_delta` closure so the accumulator can be read afterwards.
4. **Terminal restoration had to be callable from a signal handler.**
   `Mutex`/`OnceLock` are not async-signal-safe. The saved `termios` lives in
   an `AtomicPtr<SavedTermios>` allocated once; `restore_ffi` does a load,
   `tcsetattr`, and a raw `write(2)` of `ESC[?2004l`. SIGTERM/SIGHUP restore
   and re-raise; the panic hook restores too.
5. **The `[agent]` prefix rule is subtle.** The prefix waits for the first
   non-blank character of a round, so a tool-only round prints no prefix and
   whitespace-only deltas are dropped rather than flushed. Porting the OCaml
   shape (a `pending_prefix: Option<AgentKind>`) was the shortest route to
   byte-identical output; test 11 (delegate rendering) is the one that
   exercises the cross-agent case.
6. **Byte-at-a-time input.** The TUI harness writes one byte every 4 ms. The
   reader has to distinguish "no more bytes in this escape sequence" (50 ms
   for a lone ESC, 100 ms inside CSI) from a slow typist, and push back bytes
   that don't fit a UTF-8 continuation or an escape grammar. A tiny
   `Reader { pushed: Vec<u8> }` with `blocking()`/`timeout(ms)` was enough.

## Notes

- There is no async anywhere: one thread, `poll(2)` with 50–100 ms ticks for
  curl and the bash tool, so cancel and the idle timeout are honoured mid-
  stream without an executor.
- Session metadata stays derived: `last_usage` folds the log, `--resume` reads
  the first line, `find_last` sorts by mtime. No `.meta.json`.
- The `grep` tool prefers `rg` (which respects `.gitignore`) and falls back to
  `grep -R`. A regex error is surfaced as an error result; "no matches" is not
  an error.
- `task_*` writes `tasks-<uuid>.json` under `sessions/<ulid>/` with mode 0600,
  and `task_create` renames the prior file into `archive/` unchanged.
