# tinyagent-ruby — Implementation Journal

## Metrics

- **Toolchain:** Ruby 4.0.7 (`+PRISM [arm64-darwin24]`), stdlib-only, zero gems
- **Source LOC (`src/*.rb`):** 2,837 lines across 10 files
- **Build time (`just build-release`):** 161.2 ms
- **Bundled executable size:** 91,788 bytes (89.6 KB)
- **Cold start (`./tinyagent-ruby --help`, median of 20 runs):** 47.6 ms (min 44.5 ms, max 151.5 ms)
- **TUI suite (`scripts/tui-test`):** 15 passed, 0 failed
- **Smoke suite (`scripts/smoke.sh full`):** 25 passed, 0 failed

## Design & Ruby Idioms

1. **Zero-gem stdlib stack:** Every subsystem maps cleanly onto Ruby's standard library: `json`, `securerandom`, `fileutils`, `time`, `io/console`, `io/wait`, `uri`, and `net/http`. Lazy-requiring `uri` and `net/http` inside `Provider.load_http!` keeps `--help` cold start under 50 ms by avoiding OpenSSL initialization until a request is actually made.
2. **Arbitrary-precision ULIDs:** Ruby's native bignums let us pack the 48-bit UTC millisecond timestamp and 80 random bits from `SecureRandom.random_bytes(10)` into a single 128-bit integer and shift 5 bits at a time into Crockford Base32 — zero risk of 32-bit truncation.
3. **Process-group isolation (`bash` & `grep`):** `Process.spawn(*argv, chdir: cwd, in: File::NULL, out: w, err: w, pgroup: true)` merges stdout and stderr onto one pipe (eliminating two-pipe deadlocks) and places each command in its own process group. On timeout or `Interrupt`, `Process.kill("-TERM", pid)` followed by a 2 s poll and `Process.kill("-KILL", pid)` guarantees no orphaned children survive (verified by smoke test `N5`).
4. **Native SSE + idle timeout + Ctrl-C:** `Net::HTTP` with `open_timeout = 30` and `read_timeout = idle_timeout` gives per-chunk idle timeout semantics out of the box. Because Ruby's `IO` wait wakes immediately on `SIGINT`, trapping `INT` to raise `Interrupt` during a turn aborts a stalled SSE stream or running `bash` child cleanly, logs partial assistant text with `stop_reason: "cancelled"`, and returns to the prompt.
5. **Single-file bundle:** `Justfile` uses Ruby itself to serialize `prompts/*.md` into `TinyAgent::EMBEDDED_PROMPTS` using `.inspect` (safe for any Markdown/UTF-8 content) and concatenate `src/*.rb` in dependency order into `./tinyagent-ruby`.

## Tradeoffs

- **Interpreter dependency vs. build speed & size:** Bundling to a single Ruby script yields an 89.6 KB artifact and a ~160 ms build with 47.6 ms cold start, at the cost of requiring Ruby 4.0.7 on the host machine.
- **`stty` for termios flags:** Ruby's `io/console` exposes `winsize` (direct `TIOCGWINSZ` ioctl) and `raw`/`cooked`, but does not expose `ECHOCTL` or raw `tcgetattr`/`tcsetattr` struct manipulation without FFI/C extensions. Using `stty -g` / `stty <saved> -echoctl` on mode transitions is portable across macOS and Linux, adds negligible latency (only once per turn), and restores terminal state identically on every exit path.
