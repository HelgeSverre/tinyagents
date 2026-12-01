//! HTTP client backed by `curl` (SPEC → HTTP).
//!
//! Nothing secret goes on curl's command line: the URL and headers are a curl
//! config fed on stdin (`-K -`), the body a 0600 temp file removed afterwards.
//! The idle timeout is measured between received chunks, because curl's
//! `--speed-limit` averages over a window and fires late.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::io::FromRawFd;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use crate::config;
use crate::util;

pub struct HttpResponse {
    pub status: i32,
    pub body: String,
    pub curl_exit: i32,
    pub curl_error: String,
    pub cancelled: bool,
    pub idle_timed_out: bool,
}

const STATUS_MARKER: &str = "__HTTP_STATUS__:";
const STATUS_PREFIX: &str = "%{stderr}__HTTP_STATUS__:%{http_code}";

fn temppath(tag: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!("tinyagent-{}-{}", tag, util::ulid()))
}

fn mark_cloexec(fd: i32) {
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFD);
        libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
    }
}

fn quote(v: &str) -> String {
    let mut out = String::with_capacity(v.len() + 2);
    out.push('"');
    for c in v.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' | '\r' => {}
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn parse_status(stderr: &str) -> (i32, String) {
    match stderr.rfind(STATUS_MARKER) {
        None => (0, stderr.trim().to_string()),
        Some(i) => {
            let code = stderr[i + STATUS_MARKER.len()..].trim();
            let status = code.parse::<i32>().unwrap_or(0);
            (status, stderr[..i].trim().to_string())
        }
    }
}

/// POST `body` to `url`. Every stdout chunk goes to `on_chunk` as it arrives.
/// Flip `cancel` to kill curl.
pub fn post(
    url: &str,
    headers: &[(String, String)],
    body: &str,
    on_chunk: &mut dyn FnMut(&str),
    cancel: &AtomicBool,
    idle_timeout: Option<u64>,
) -> HttpResponse {
    let body_path = temppath("req");
    let err_path = temppath("err");
    if util::write_file(&body_path, body, 0o600, 0o700).is_err() {
        return HttpResponse {
            status: 0,
            body: String::new(),
            curl_exit: 127,
            curl_error: "could not write request body".to_string(),
            cancelled: false,
            idle_timed_out: false,
        };
    }
    let err_file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .mode(0o600)
        .open(&err_path);
    let err_file = match err_file {
        Ok(f) => f,
        Err(e) => {
            let _ = fs::remove_file(&body_path);
            return HttpResponse {
                status: 0,
                body: String::new(),
                curl_exit: 127,
                curl_error: e.to_string(),
                cancelled: false,
                idle_timed_out: false,
            };
        }
    };

    let mut config = String::new();
    config.push_str(&format!("url = {}\n", quote(url)));
    config.push_str(&format!(
        "header = {}\n",
        quote("Content-Type: application/json")
    ));
    for (k, v) in headers {
        config.push_str(&format!("header = {}\n", quote(&format!("{}: {}", k, v))));
    }

    let mut cfg_pipe = [0i32; 2];
    let mut out_pipe = [0i32; 2];
    if unsafe { libc::pipe(cfg_pipe.as_mut_ptr()) } != 0
        || unsafe { libc::pipe(out_pipe.as_mut_ptr()) } != 0
    {
        let _ = fs::remove_file(&body_path);
        let _ = fs::remove_file(&err_path);
        return HttpResponse {
            status: 0,
            body: String::new(),
            curl_exit: 127,
            curl_error: "pipe failed".to_string(),
            cancelled: false,
            idle_timed_out: false,
        };
    }
    // An inherited write end of our own stdin pipe would keep curl from ever
    // seeing EOF; the read end of the stdout pipe would hide curl's EOF.
    for fd in [cfg_pipe[0], cfg_pipe[1], out_pipe[0], out_pipe[1]] {
        mark_cloexec(fd);
    }

    let stdin_file = unsafe { File::from_raw_fd(cfg_pipe[0]) };
    let mut cfg_writer = unsafe { File::from_raw_fd(cfg_pipe[1]) };
    let stdout_file = unsafe { File::from_raw_fd(out_pipe[1]) };
    let mut reader = unsafe { File::from_raw_fd(out_pipe[0]) };
    unsafe {
        let flags = libc::fcntl(out_pipe[0], libc::F_GETFL);
        libc::fcntl(out_pipe[0], libc::F_SETFL, flags | libc::O_NONBLOCK);
    }

    let mut cmd = Command::new("curl");
    cmd.args([
        "-sS",
        "-N",
        "-X",
        "POST",
        "-K",
        "-",
        "--connect-timeout",
        &config::CONNECT_TIMEOUT_S.to_string(),
        "--data-binary",
        &format!("@{}", body_path.display()),
        "-w",
        STATUS_PREFIX,
    ])
    .stdin(Stdio::from(stdin_file))
    .stdout(Stdio::from(stdout_file))
    .stderr(Stdio::from(err_file));

    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            let _ = fs::remove_file(&body_path);
            let _ = fs::remove_file(&err_path);
            return HttpResponse {
                status: 0,
                body: String::new(),
                curl_exit: 127,
                curl_error: format!("curl: {}", e),
                cancelled: false,
                idle_timed_out: false,
            };
        }
    };

    // Small enough for the pipe buffer; write, then close so curl starts.
    let _ = cfg_writer.write_all(config.as_bytes());
    drop(cfg_writer);

    let mut all = String::new();
    let mut chunk = [0u8; 8192];
    let mut last_byte = Instant::now();
    let mut cancelled = false;
    let mut idle_timed_out = false;
    loop {
        if cancel.load(Ordering::SeqCst) {
            cancelled = true;
            unsafe { libc::kill(child.id() as i32, libc::SIGTERM) };
            break;
        }
        let idle_expired = idle_timeout
            .map(|s| last_byte.elapsed() >= Duration::from_secs(s))
            .unwrap_or(false);
        if idle_expired {
            idle_timed_out = true;
            unsafe { libc::kill(child.id() as i32, libc::SIGTERM) };
            break;
        }
        let mut pfd = libc::pollfd {
            fd: out_pipe[0],
            events: libc::POLLIN,
            revents: 0,
        };
        unsafe { libc::poll(&mut pfd, 1, 50) };
        let mut eof = false;
        loop {
            match reader.read(&mut chunk) {
                Ok(0) => {
                    eof = true;
                    break;
                }
                Ok(n) => {
                    last_byte = Instant::now();
                    let s = String::from_utf8_lossy(&chunk[..n]).to_string();
                    all.push_str(&s);
                    on_chunk(&s);
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        if eof {
            std::thread::sleep(Duration::from_millis(10));
        }
        match child.try_wait() {
            Ok(Some(_)) => {
                // Drain the rest.
                loop {
                    match reader.read(&mut chunk) {
                        Ok(0) => break,
                        Ok(n) => {
                            let s = String::from_utf8_lossy(&chunk[..n]).to_string();
                            all.push_str(&s);
                            on_chunk(&s);
                        }
                        Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                        Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                        Err(_) => break,
                    }
                }
                break;
            }
            Ok(None) => {}
            Err(_) => break,
        }
    }

    let status = child.wait();
    let curl_exit = match status {
        Ok(s) => s.code().unwrap_or(-1),
        Err(_) => -1,
    };
    let stderr_text = util::read_file(&err_path).unwrap_or_default();
    let (http_status, curl_error) = parse_status(&stderr_text);
    let _ = fs::remove_file(&body_path);
    let _ = fs::remove_file(&err_path);

    HttpResponse {
        status: http_status,
        body: all,
        curl_exit,
        curl_error,
        cancelled,
        idle_timed_out,
    }
}
