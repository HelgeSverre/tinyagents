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
static volatile sig_atomic_t ta_sigint_hit = 0;
static void ta_on_sigint(int sig) { (void)sig; ta_sigint_hit = 1; }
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

    public function get():Bool {
        m.acquire();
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
