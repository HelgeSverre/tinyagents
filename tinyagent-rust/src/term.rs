//! Terminal mode and geometry. The saved termios state is kept in a boxed
//! static so the signal handlers can restore it without allocating.

use std::io::Write;
use std::mem;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicPtr, Ordering};

#[repr(C)]
struct SavedTermios {
    attrs: libc::termios,
    /// The original ECHOCTL bit — `restore()` must put it back exactly.
    echoctl: bool,
}

static SAVED: AtomicPtr<SavedTermios> = AtomicPtr::new(ptr::null_mut());
static RAW: AtomicBool = AtomicBool::new(false);

pub const STDIN: i32 = 0;
pub const STDOUT: i32 = 1;

pub fn is_tty(fd: i32) -> bool {
    unsafe { libc::isatty(fd) == 1 }
}

/// Columns of the terminal on stdout; 80 when unknown (SPEC → Horizontal scroll).
pub fn cols() -> usize {
    unsafe {
        let mut ws: libc::winsize = mem::zeroed();
        if libc::ioctl(STDOUT, libc::TIOCGWINSZ, &mut ws) == 0 && ws.ws_col > 0 {
            ws.ws_col as usize
        } else {
            80
        }
    }
}

fn write_stdout(s: &str) {
    let mut out = std::io::stdout();
    let _ = out.write_all(s.as_bytes());
    let _ = out.flush();
}

unsafe fn apply(p: *const SavedTermios, echo_ctl: bool) {
    if p.is_null() {
        return;
    }
    let saved = &*p;
    let mut t = saved.attrs;
    if echo_ctl {
        t.c_lflag |= libc::ECHOCTL;
    } else {
        t.c_lflag &= !libc::ECHOCTL;
    }
    libc::tcsetattr(STDIN, libc::TCSANOW, &t);
}

/// Capture the user's settings once, then go to the editor's raw mode.
pub fn enter_raw() {
    if !is_tty(STDIN) {
        return;
    }
    unsafe {
        let mut p = SAVED.load(Ordering::Acquire);
        if p.is_null() {
            let mut t: libc::termios = mem::zeroed();
            if libc::tcgetattr(STDIN, &mut t) != 0 {
                return;
            }
            let echoctl = t.c_lflag & libc::ECHOCTL != 0;
            p = Box::into_raw(Box::new(SavedTermios { attrs: t, echoctl }));
            SAVED.store(p, Ordering::Release);
        }
        let mut t = (*p).attrs;
        t.c_iflag &= !(libc::IXON | libc::ICRNL | libc::BRKINT);
        t.c_lflag &= !(libc::ICANON | libc::ECHO | libc::ISIG | libc::IEXTEN);
        t.c_cc[libc::VMIN] = 1;
        t.c_cc[libc::VTIME] = 0;
        libc::tcsetattr(STDIN, libc::TCSANOW, &t);
    }
    RAW.store(true, Ordering::Release);
    write_stdout("\x1b[?2004h");
}

/// Cooked mode for a turn: the saved settings except ECHOCTL, so a Ctrl-C
/// that cancels a turn isn't echoed as `^C` into the transcript.
pub fn leave_raw() {
    if !RAW.swap(false, Ordering::AcqRel) {
        return;
    }
    unsafe { apply(SAVED.load(Ordering::Acquire), false) };
    write_stdout("\x1b[?2004l");
}

/// Exactly the saved settings. Every exit path calls this.
pub fn restore() {
    RAW.store(false, Ordering::Release);
    let p = SAVED.load(Ordering::Acquire);
    if p.is_null() {
        return; // never entered raw mode: nothing to restore, no escapes
    }
    unsafe { apply(p, true) };
    write_stdout("\x1b[?2004l");
}

/// Async-signal-friendly variant: no allocation, no locks, raw `write`.
pub fn restore_ffi() {
    unsafe {
        let p = SAVED.load(Ordering::Acquire);
        if p.is_null() {
            return;
        }
        apply(p, (*p).echoctl);
        let seq = b"\x1b[?2004l";
        libc::write(STDOUT, seq.as_ptr() as *const libc::c_void, seq.len());
    }
}

unsafe extern "C" fn on_terminate(sig: libc::c_int) {
    restore_ffi();
    libc::signal(sig, libc::SIG_DFL);
    libc::raise(sig);
}

/// SIGTERM / SIGHUP restore the terminal and then die of the same signal; a
/// panic restores it before the usual message.
pub fn install_guards() {
    unsafe {
        libc::signal(
            libc::SIGTERM,
            on_terminate as *const () as libc::sighandler_t,
        );
        libc::signal(
            libc::SIGHUP,
            on_terminate as *const () as libc::sighandler_t,
        );
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }
    let default_hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        restore_ffi();
        default_hook(info);
    }));
}
