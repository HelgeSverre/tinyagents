# tinyagent-racket — Implementation Journal

## Architecture & Language Fit

Racket (specifically Racket CS v9.3, running on Chez Scheme) turned out to be an unexpectedly clean fit for `tinyagent`:

1. **Compile-time prompt embedding (`define-syntax`)**: Rather than writing a build script or code generator to bundle `prompts/*.md`, a 12-line `embed-prompt` macro in `src/prompts.rkt` resolves the file relative to `syntax-source` at expansion time and emits a plain string literal into the compiled `.zo` bytecode. `raco exe` then packages that bytecode directly into the standalone binary.
2. **Synchronizable events (`sync/timeout`)**: Both timing-sensitive I/O paths in the spec — the 50 ms lone-ESC disambiguation in the raw-mode editor and the per-chunk SSE idle timeout — reduce to one-line `(sync/timeout ... port)` calls without spawning helper threads or writing a custom `poll`/`select` loop.
3. **Break exceptions (`exn:break?`)**: Racket maps `SIGINT` directly onto `exn:break` exceptions that interrupt blocking port reads and `sync/timeout` waits cleanly. Wrapping both `provider-stream` and `execute-tool` in `with-handlers ([exn:break? ...])` + `dynamic-wind` makes stream cancellation and process-group cleanup deterministic and leak-free.
4. **Process groups (`subprocess-group-enabled`)**: Setting `(parameterize ([subprocess-group-enabled #t]) (subprocess ...))` puts `bash -c` in its own process group whose PGID equals `(subprocess-pid proc)`. Paired with a 1-line FFI binding to POSIX `kill`, timeout and Ctrl-C reliably terminate the entire process tree (verified by smoke test `N5`).

## Gotchas & Lessons Learned

### 1. Apple Silicon variadic FFI (`ioctl`)
`int ioctl(int fd, unsigned long request, ...)` is variadic in C. On macOS ARM64 (Apple Silicon), variadic arguments are passed on the stack rather than in registers. Calling `ioctl` via `ffi/unsafe` without `#:varargs-after 2` returned `rc=0` with all-zero `winsize` fields (`rows=0, cols=0`). Adding `#:varargs-after 2` to the `_fun` type immediately fixed it (`rows=24, cols=80`).

### 2. Homebrew `minimal-racket` and `raco exe`
Homebrew's `minimal-racket` formula ships `racket-lib` without `compiler-lib`, so `raco exe` is unavailable until `raco pkg install --auto --batch compiler-lib` is run once. Once installed, `raco exe -o tinyagent-racket src/main.rkt` produces a self-contained ~11.6 MiB executable in ~13 seconds.

### 3. Termios portability via `stty -g` + FFI `ioctl`
Using `stty -g` for saving/restoring termios (and toggling raw/cooked-without-`echoctl` between turns) avoided duplicating macOS vs Linux `struct termios` layouts, while keeping FFI `ioctl(1, TIOCGWINSZ, ...)` for zero-overhead per-keystroke width checks.

## Verification Results

Both verification suites passed **100% on the first run**:

- `scripts/tui-test tinyagent-racket/tinyagent-racket`: **15 passed, 0 failed**
- `scripts/smoke.sh tinyagent-racket/tinyagent-racket full`: **25 passed, 0 failed**

## Benchmarks

- **Source size**: 2,945 LOC across 10 `.rkt` files
- **Clean build (`just build-release`)**: 13.25 s
- **Binary size**: 12,121,885 bytes (~11.6 MiB)
- **Cold start (`./tinyagent-racket --help`, 20 runs)**: median **154.1 ms** (min 145.9 ms, max 355.2 ms)
