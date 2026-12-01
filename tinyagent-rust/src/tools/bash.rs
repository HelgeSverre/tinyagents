//! `bash(command, timeout_s?)` — SPEC → Platform notes.
//!
//! - `bash -c <command>` with stdin = /dev/null; stdout and stderr share one
//!   pipe, so there is nothing to drain concurrently.
//! - The child leads its own process group (`setpgid`), so a timeout or
//!   Ctrl-C kills the group: SIGTERM, then SIGKILL after 2 s.
//! - Output is captured up to 100 KB / 2000 lines and never echoed; the
//!   transcript shows only the call and result lines.

use std::fs::File;
use std::io::{self, Read};
use std::os::unix::io::FromRawFd;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::signal;
use crate::types::{AgentError, ToolResult};

use super::{bad_input, int_arg, str_arg, Tool, ToolCtx};

const MAX_BYTES: usize = 100 * 1024;
const MAX_LINES: usize = 2000;

pub struct Bash;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Ending {
    Exited(i32),
    TimedOut,
    Cancelled,
}

impl Tool for Bash {
    fn name(&self) -> &'static str {
        "bash"
    }

    fn description(&self) -> &'static str {
        "Run a shell command via `bash -c`. Captures stdout+stderr, truncates at 100KB/2000 lines, reports exit=<n>."
    }

    fn schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "command": {"type": "string", "description": "Shell command to execute."},
                "timeout_s": {"type": "integer", "description": "Timeout in seconds (default 120)."}
            },
            "required": ["command"]
        })
    }

    fn run(&self, _ctx: &ToolCtx, input: &Value) -> Result<ToolResult, AgentError> {
        let command = match str_arg(input, "command") {
            Some(c) => c,
            None => return Ok(bad_input("`command` must be a string")),
        };
        let timeout = int_arg(input, "timeout_s")
            .filter(|n| *n > 0)
            .unwrap_or(120);
        Ok(run_command(&command, timeout as u64))
    }
}

fn run_command(command: &str, timeout_s: u64) -> ToolResult {
    let mut cmd = Command::new("bash");
    cmd.arg("-c").arg(command).stdin(Stdio::null());
    // Build one shared pipe explicitly, so stdout and stderr interleave in
    // capture order rather than down two pipes.
    let mut fds = [0i32; 2];
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return ToolResult::err(format!(
            "failed to spawn bash: {}",
            io::Error::last_os_error()
        ));
    }
    // The command must not inherit the read end of its own output pipe.
    for fd in fds {
        unsafe {
            let flags = libc::fcntl(fd, libc::F_GETFD);
            libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
        }
    }
    let w1 = unsafe { File::from_raw_fd(fds[1]) };
    let w2 = match w1.try_clone() {
        Ok(f) => f,
        Err(e) => return ToolResult::err(format!("failed to spawn bash: {}", e)),
    };
    let mut reader = unsafe { File::from_raw_fd(fds[0]) };
    unsafe {
        let flags = libc::fcntl(fds[0], libc::F_GETFL);
        libc::fcntl(fds[0], libc::F_SETFL, flags | libc::O_NONBLOCK);
    }
    cmd.stdout(Stdio::from(w1)).stderr(Stdio::from(w2));
    unsafe {
        cmd.pre_exec(|| {
            if libc::setpgid(0, 0) != 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => return ToolResult::err(format!("failed to spawn bash: {}", e)),
    };

    let mut buf: Vec<u8> = Vec::new();
    let mut seen: u64 = 0;
    let mut lines: usize = 0;
    let mut truncated = false;
    let deadline = Instant::now() + Duration::from_secs(timeout_s);

    let ending = loop {
        if signal::cancelled() {
            kill_group(&mut child);
            break Ending::Cancelled;
        }
        if Instant::now() > deadline {
            kill_group(&mut child);
            break Ending::TimedOut;
        }
        // Wait for output or the tick.
        let mut pfd = libc::pollfd {
            fd: fds[0],
            events: libc::POLLIN,
            revents: 0,
        };
        unsafe { libc::poll(&mut pfd, 1, 100) };
        let eof = drain(&mut reader, &mut buf, &mut seen, &mut lines, &mut truncated);
        match child.try_wait() {
            Ok(Some(status)) => {
                // Leftovers may still sit in the pipe: drain once.
                let _ = drain(&mut reader, &mut buf, &mut seen, &mut lines, &mut truncated);
                let code = status
                    .code()
                    .unwrap_or_else(|| 128 + status.signal().unwrap_or(0));
                break Ending::Exited(code);
            }
            Ok(None) => {
                if eof {
                    std::thread::sleep(Duration::from_millis(50));
                }
            }
            Err(_) => break Ending::Exited(-1),
        }
    };
    let out = String::from_utf8_lossy(&buf).to_string();
    let sep = if out.is_empty() || out.ends_with('\n') {
        ""
    } else {
        "\n"
    };
    let (content, is_error) = match ending {
        // a non-zero exit is not an error (SPEC → Tool semantics)
        Ending::Exited(code) => (format!("{}{}exit={}", out, sep, code), false),
        Ending::TimedOut => (
            format!("{}{}killed after {}s timeout", out, sep, timeout_s),
            true,
        ),
        Ending::Cancelled => (crate::types::CANCELLED_CONTENT.to_string(), true),
    };
    ToolResult {
        content,
        is_error,
        truncated,
        original_bytes: seen,
    }
}

/// Read whatever is available. Returns true at EOF.
fn drain(
    reader: &mut File,
    buf: &mut Vec<u8>,
    seen: &mut u64,
    lines: &mut usize,
    truncated: &mut bool,
) -> bool {
    let mut chunk = [0u8; 8192];
    loop {
        match reader.read(&mut chunk) {
            Ok(0) => return true,
            Ok(n) => capture(&chunk[..n], buf, seen, lines, truncated),
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => return false,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return true,
        }
    }
}

fn capture(
    piece: &[u8],
    buf: &mut Vec<u8>,
    seen: &mut u64,
    lines: &mut usize,
    truncated: &mut bool,
) {
    for &b in piece {
        *seen += 1;
        if *truncated {
            continue;
        }
        if buf.len() >= MAX_BYTES || *lines >= MAX_LINES {
            *truncated = true;
            continue;
        }
        buf.push(b);
        if b == b'\n' {
            *lines += 1;
        }
    }
}

fn group_alive(pgid: i32) -> bool {
    unsafe {
        if libc::kill(-pgid, 0) == 0 {
            true
        } else {
            let err = io::Error::last_os_error();
            err.raw_os_error() != Some(libc::ESRCH)
        }
    }
}

/// SIGTERM the group, reap for up to 2 s, then SIGKILL.
fn kill_group(child: &mut Child) {
    let pgid = child.id() as i32;
    unsafe { libc::kill(-pgid, libc::SIGTERM) };
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let _ = child.try_wait();
        if !group_alive(pgid) {
            break;
        }
        if Instant::now() > deadline {
            unsafe { libc::kill(-pgid, libc::SIGKILL) };
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let _ = child.wait();
}
