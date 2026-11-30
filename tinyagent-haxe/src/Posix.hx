// The few POSIX calls the Haxe stdlib does not expose, written inline as C++
// through hxcpp's `untyped __cpp__`, plus the SIGINT-driven cancel state built
// on them.
//
// What needs native code and why:
//   - process groups: `sys.io.Process` forks and execs with no pre-exec hook,
//     so the `bash` tool re-executes this binary in a wrapper mode that calls
//     setpgid(0, 0), points stdin at /dev/null and execs `bash -c` (see
//     `execBashInOwnGroup` and Tool.hx → BashTool). The parent kills the group
//     with kill(-pgid, …).
//   - SIGINT: a C handler sets a flag; a Haxe thread polls it (Interrupt).
//   - isatty (color only on a terminal), chmod 0700 on the sessions dir.
//
// Module and class names avoid the case-insensitive header trap (SPEC →
// Platform notes): hxcpp writes `include/Posix.h`, and no libc header is
// called posix.h.

import sys.io.Process;
import sys.thread.Mutex;
import sys.thread.Thread;

@:cppFileCode('
#include <signal.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <poll.h>
#include <errno.h>
#include <stdlib.h>
static volatile sig_atomic_t ta_sigint_hit = 0;
static void ta_on_sigint(int sig) { (void)sig; ta_sigint_hit = 1; }

// Terminal state for the prompt line editor. `ta_term_changed` is set while
// the termios of stdin differs from the saved settings (raw while editing, or the
// turn mode); every exit path puts the saved settings back.
static struct termios ta_term_saved;
static volatile sig_atomic_t ta_term_saved_ok = 0;
static volatile sig_atomic_t ta_term_changed = 0;
static void ta_term_restore(void) {
    if (!ta_term_saved_ok || !ta_term_changed) return;
    tcsetattr(0, TCSANOW, &ta_term_saved);
    ssize_t n = write(1, "\\033[?2004l", 8); (void)n;
    ta_term_changed = 0;
}
static void ta_on_fatal(int sig) {
    ta_term_restore();
    signal(sig, SIG_DFL);
    raise(sig);
}
')
class Posix {
    public static inline var TERM = 15; // not SIGTERM: <signal.h> macros
    public static inline var KILL = 9;

    // SA_RESTART matters: hxcpp's process reads treat EINTR as end of file.
    public static function trapSigint():Void {
        untyped __cpp__("struct sigaction sa; memset(&sa, 0, sizeof sa); sa.sa_handler = ta_on_sigint; sigemptyset(&sa.sa_mask); sa.sa_flags = SA_RESTART; sigaction(SIGINT, &sa, NULL)");
    }

    // True once per delivered SIGINT.
    public static function takeSigint():Bool {
        var hit:Int = untyped __cpp__("(int)ta_sigint_hit");
        if (hit == 0) return false;
        untyped __cpp__("ta_sigint_hit = 0");
        return true;
    }

    // kill(2). A negative pid addresses a process group.
    public static function sendSignal(pid:Int, sig:Int):Bool {
        var rc:Int = untyped __cpp__("(int)::kill({0}, {1})", pid, sig);
        return rc == 0;
    }

    public static function setGroup(pid:Int, pgid:Int):Void {
        untyped __cpp__("::setpgid({0}, {1})", pid, pgid);
    }

    public static function isTty(fd:Int):Bool {
        var rc:Int = untyped __cpp__("::isatty({0})", fd);
        return rc == 1;
    }

    public static function setMode(path:String, mode:Int):Void {
        untyped __cpp__("::chmod({0}.utf8_str(), (mode_t){1})", path, mode);
    }

    // Exit without running static destructors — safe from a non-main thread.
    public static function quickExit(code:Int):Void {
        untyped __cpp__("::_exit({0})", code);
    }

    // ---- terminal (prompt line editor, SPEC §Terminal interaction) ----------

    // Saves stdin's termios and arranges for it to come back on exit(),
    // SIGTERM and SIGHUP. False when stdin is not a terminal.
    public static function saveTerminal():Bool {
        var ok:Int = untyped __cpp__("(tcgetattr(0, &ta_term_saved) == 0 ? 1 : 0)");
        if (ok == 0) return false;
        untyped __cpp__("ta_term_saved_ok = 1; atexit(ta_term_restore); struct sigaction sa; memset(&sa, 0, sizeof sa); sa.sa_handler = ta_on_fatal; sigemptyset(&sa.sa_mask); sigaction(SIGTERM, &sa, NULL); sigaction(SIGHUP, &sa, NULL)");
        return true;
    }

    // Raw mode for the editor: no ICANON/ECHO/ISIG/IEXTEN, no IXON/ICRNL/
    // BRKINT, OPOST kept, VMIN=1 VTIME=0. The caller writes ESC[?2004h.
    public static function rawTerminal():Void {
        untyped __cpp__("struct termios t = ta_term_saved; t.c_lflag &= ~(ICANON | ECHO | ISIG | IEXTEN); t.c_iflag &= ~(IXON | ICRNL | BRKINT); t.c_cc[VMIN] = 1; t.c_cc[VTIME] = 0; ta_term_changed = 1; tcsetattr(0, TCSANOW, &t)");
    }

    // Cooked mode for a turn: the saved settings minus ECHOCTL, so the
    // kernel does not echo `^C` into the transcript when Ctrl-C cancels
    // (the SPEC's `[cancelled]` is the only trace of it).
    public static function turnTerminal():Void {
        untyped __cpp__("struct termios t = ta_term_saved; t.c_lflag &= ~ECHOCTL; ta_term_changed = 1; tcsetattr(0, TCSANOW, &t)");
    }

    // The saved settings exactly, and bracketed paste off (on exit).
    public static function restoreTerminal():Void {
        untyped __cpp__("ta_term_restore()");
    }

    // Terminal width from TIOCGWINSZ on stdout; 80 when unknown.
    public static function terminalColumns():Int {
        var cols:Int = untyped __cpp__("({ struct winsize ws; (ioctl(1, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) ? (int)ws.ws_col : 80; })");
        return cols;
    }

    // One byte from stdin with read(2), bypassing stdio buffering. With
    // `timeoutMs` >= 0, waits at most that long: -2 on timeout. -1 at end of
    // input or on error.
    public static function readByte(timeoutMs:Int):Int {
        var r:Int = 0;
        untyped __cpp__("hx::EnterGCFreeZone();
        {
            int res = -1;
            for (;;) {
                if ({1} >= 0) {
                    struct pollfd pfd; pfd.fd = 0; pfd.events = POLLIN; pfd.revents = 0;
                    int pr = ::poll(&pfd, 1, {1});
                    if (pr < 0 && errno == EINTR) continue;
                    if (pr == 0) { res = -2; break; }
                    if (pr < 0) { res = -1; break; }
                }
                unsigned char c;
                ssize_t n = ::read(0, &c, 1);
                if (n == 1) { res = c; break; }
                if (n < 0 && errno == EINTR) continue;
                res = -1; break;
            }
            {0} = res;
        }
        hx::ExitGCFreeZone()", r, timeoutMs);
        return r;
    }

    // Wrapper-mode body: new process group, stdin = /dev/null, then become
    // `bash -c <command>`. Returns only if exec failed.
    public static function execBashInOwnGroup(command:String):Int {
        untyped __cpp__("::setpgid(0, 0); int fd = ::open(\"/dev/null\", O_RDONLY); if (fd >= 0) { ::dup2(fd, 0); if (fd != 0) ::close(fd); } ::execlp(\"bash\", \"bash\", \"-c\", {0}.utf8_str(), (char *)NULL)", command);
        return 127;
    }
}

// Cancel state for one in-flight turn. SIGINT while busy sets `cancelled`
// and kills the running curl; the bash tool's watchdog sees `get()` and kills
// its process group. SIGINT while idle calls `onIdle` (the REPL exits).
//
// Structurally it is both the stop flag (`get`) and the curl handle
// (`set` / `clear`) that AgentLoop and Provider take.
class Interrupt {
    public static final shared = new Interrupt();

    var m = new Mutex();
    var busy = false;
    var cancelled = false;
    var curl:Null<Process> = null;

    function new() {}

    public function trap(onIdle:() -> Void):Void {
        Posix.trapSigint();
        Thread.create(function() {
            while (true) {
                Sys.sleep(0.05);
                if (!Posix.takeSigint()) continue;
                m.acquire();
                var wasBusy = busy;
                if (wasBusy) cancelled = true;
                var c = curl;
                m.release();
                if (!wasBusy) onIdle();
                else if (c != null) terminate(c);
            }
        });
    }

    public function begin():Void {
        m.acquire();
        Posix.takeSigint(); // a stale flag from before the turn
        busy = true;
        cancelled = false;
        m.release();
    }

    public function end():Void {
        m.acquire();
        busy = false;
        curl = null;
        m.release();
    }

    // Also takes a pending SIGINT itself: curl shares the terminal's process
    // group, so Ctrl-C kills it too and the stream can end before the
    // watcher thread has polled the flag.
    public function get():Bool {
        m.acquire();
        if (busy && Posix.takeSigint()) cancelled = true;
        var c = cancelled;
        m.release();
        return c;
    }

    public function set(p:Process):Void {
        m.acquire();
        curl = p;
        var c = cancelled;
        m.release();
        if (c) terminate(p);
    }

    // `Process.kill()` is a no-op in hxcpp 4.3.2 on macOS and Linux (its
    // kill(2) call is compiled only for AppleTV), so signal the pid directly.
    public static function terminate(p:Process):Void {
        var pid = try p.getPid() catch (_:Dynamic) -1;
        if (pid > 0) Posix.sendSignal(pid, Posix.TERM);
    }

    public function clear():Void {
        m.acquire();
        curl = null;
        m.release();
    }
}
