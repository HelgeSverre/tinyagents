//! SIGINT semantics (SPEC → Cancel, interrupt and exit).
//!
//! While a request or tool runs the terminal is cooked and SIGINT sets the
//! cancel flag: the stream is aborted and the tool's process group killed.
//! At the prompt there is no SIGINT in TTY mode (the editor owns the byte);
//! with piped stdin it exits 0.

use std::sync::atomic::{AtomicBool, Ordering};

pub static CANCEL: AtomicBool = AtomicBool::new(false);
pub static IN_FLIGHT: AtomicBool = AtomicBool::new(false);

pub fn cancelled() -> bool {
    CANCEL.load(Ordering::SeqCst)
}

pub fn reset() {
    CANCEL.store(false, Ordering::SeqCst);
}

pub fn set_in_flight(v: bool) {
    IN_FLIGHT.store(v, Ordering::SeqCst);
}

unsafe extern "C" fn on_sigint(_sig: libc::c_int) {
    if IN_FLIGHT.load(Ordering::SeqCst) {
        CANCEL.store(true, Ordering::SeqCst);
    } else {
        crate::term::restore_ffi();
        libc::_exit(0);
    }
}

pub fn install() {
    unsafe {
        let mut old: libc::sigaction = std::mem::zeroed();
        if libc::sigaction(libc::SIGINT, std::ptr::null(), &mut old) == 0
            && old.sa_sigaction == libc::SIG_IGN
            && crate::term::is_tty(crate::term::STDIN)
        {
            eprintln!("tinyagent: SIGINT is ignored in this shell; Ctrl-C will not cancel a turn");
        }
        libc::signal(libc::SIGINT, on_sigint as *const () as libc::sighandler_t);
    }
}
