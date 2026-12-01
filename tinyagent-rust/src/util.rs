//! Small utilities shared by every module: time, IDs, files, string width.

use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

// ── time ────────────────────────────────────────────────────────────────────

/// RFC 3339 UTC with milliseconds: `2026-11-30T09:04:24.123Z`.
pub fn iso_now() -> String {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let secs = now.as_secs() as i64;
    let ms = now.subsec_millis();
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let (y, mo, d) = civil_from_days(days);
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z",
        y,
        mo,
        d,
        rem / 3600,
        (rem % 3600) / 60,
        rem % 60,
        ms
    )
}

/// Howard Hinnant's days-from-civil inverse, for UTC formatting without libc
/// struct-time layout assumptions.
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if m <= 2 { y + 1 } else { y }, m, d)
}

// ── ids ─────────────────────────────────────────────────────────────────────

const CROCKFORD: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

/// Canonical ULID: 48-bit millisecond timestamp + 80 random bits.
pub fn ulid() -> String {
    let ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    let mut out = String::with_capacity(26);
    for i in 0..10 {
        let shift = 5 * (9 - i);
        out.push(CROCKFORD[((ms >> shift) & 31) as usize] as char);
    }
    let rnd = random_bytes(10);
    let bit = |i: usize| (rnd[i / 8] >> (7 - (i % 8))) & 1;
    for c in 0..16 {
        let mut v = 0u8;
        for b in 0..5 {
            v = (v << 1) | bit(c * 5 + b);
        }
        out.push(CROCKFORD[v as usize] as char);
    }
    out
}

/// RFC 4122 version 4 UUID, used for task files.
pub fn uuid_v4() -> String {
    let mut b = random_bytes(16);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h: String = b.iter().map(|x| format!("{:02x}", x)).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &h[0..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..32]
    )
}

fn random_bytes(n: usize) -> Vec<u8> {
    let mut v = vec![0u8; n];
    let ok = std::fs::File::open("/dev/urandom")
        .and_then(|mut f| io::Read::read_exact(&mut f, &mut v))
        .is_ok();
    if ok {
        return v;
    }
    // Last resort: a clock-seeded xorshift. Never ideal, never fatal.
    let seed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0x9e37_79b9_7f4a_7c15);
    let mut s = seed | 1;
    (0..n)
        .map(|_| {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            (s & 0xff) as u8
        })
        .collect()
}

// ── environment / paths ─────────────────────────────────────────────────────

/// An environment variable that is set but empty counts as unset.
pub fn env_nonempty(name: &str) -> Option<String> {
    match std::env::var(name) {
        Ok(v) if !v.is_empty() => Some(v),
        _ => None,
    }
}

pub fn home_dir() -> String {
    env_nonempty("HOME").unwrap_or_else(|| "/tmp".to_string())
}

pub fn tinyagent_dir() -> PathBuf {
    PathBuf::from(home_dir()).join(".tinyagent")
}

pub fn sessions_dir() -> PathBuf {
    tinyagent_dir().join("sessions")
}

/// Replace a leading `$HOME` with `~`.
pub fn home_shorten(path: &str) -> String {
    let home = home_dir();
    if path == home {
        "~".to_string()
    } else if let Some(rest) = path.strip_prefix(&(home + "/")) {
        format!("~/{}", rest)
    } else {
        path.to_string()
    }
}

/// The current branch (a short hash when detached), `None` outside a repo.
pub fn git_branch() -> Option<String> {
    let run = |args: &[&str]| -> Option<String> {
        let out = Command::new("git")
            .args(args)
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
        if s.is_empty() {
            None
        } else {
            Some(s)
        }
    };
    run(&["symbolic-ref", "--short", "-q", "HEAD"])
        .or_else(|| run(&["rev-parse", "--short", "HEAD"]))
}

// ── filesystem ──────────────────────────────────────────────────────────────

pub fn mkdir_p(path: &Path, perm: u32) {
    if path.as_os_str().is_empty() || path.exists() {
        return;
    }
    let _ = fs::create_dir_all(path);
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(perm));
}

/// `~/.tinyagent` and `~/.tinyagent/sessions` are 0700: sessions hold tool output.
pub fn ensure_sessions_dir() {
    let root = tinyagent_dir();
    let sessions = sessions_dir();
    mkdir_p(&root, 0o700);
    mkdir_p(&sessions, 0o700);
    for d in [&root, &sessions] {
        let _ = fs::set_permissions(d, fs::Permissions::from_mode(0o700));
    }
}

pub fn read_file(path: &Path) -> io::Result<String> {
    fs::read_to_string(path)
}

pub fn write_file(path: &Path, content: &str, perm: u32, dir_perm: u32) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            mkdir_p(parent, dir_perm);
        }
    }
    let mut f = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .mode(perm)
        .open(path)?;
    f.write_all(content.as_bytes())
}

pub fn append_line(path: &Path, line: &str) -> io::Result<()> {
    let mut f = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .open(path)?;
    f.write_all(line.as_bytes())?;
    f.write_all(b"\n")
}

// ── strings ─────────────────────────────────────────────────────────────────

/// First `n` Unicode characters of `s`.
pub fn take_chars(s: &str, n: usize) -> String {
    s.chars().take(n).collect()
}

pub fn utf8_len(s: &str) -> usize {
    s.chars().count()
}

/// `s` cut to `n` characters, with `…` when cut.
pub fn truncate_chars(s: &str, n: usize) -> String {
    if utf8_len(s) <= n {
        s.to_string()
    } else {
        format!("{}…", take_chars(s, n))
    }
}

/// Argument summaries: longer than 80 characters → the first 79 + `…`.
pub fn clip80(s: &str) -> String {
    if utf8_len(s) > 80 {
        format!("{}…", take_chars(s, 79))
    } else {
        s.to_string()
    }
}

/// Newlines become spaces.
pub fn one_line(s: &str) -> String {
    s.replace(['\n', '\r'], " ")
}

/// The number of `\n`, plus one for a non-empty unterminated last line
/// (`"alpha\n"` → 1, `""` → 0).
pub fn count_lines(s: &str) -> usize {
    let n = s.bytes().filter(|b| *b == b'\n').count();
    if !s.is_empty() && !s.ends_with('\n') {
        n + 1
    } else {
        n
    }
}

pub fn split_lines(s: &str) -> Vec<&str> {
    let t = s.trim();
    if t.is_empty() {
        Vec::new()
    } else {
        t.split('\n').collect()
    }
}

pub fn first_line(s: &str) -> String {
    split_lines(s)
        .first()
        .map(|l| l.to_string())
        .unwrap_or_default()
}

/// Everything after the first `\n` ("" when there is none).
pub fn after_first_line(s: &str) -> &str {
    match s.find('\n') {
        Some(i) => &s[i + 1..],
        None => "",
    }
}

/// Everything up to and including the last `\n`.
pub fn before_last_line(s: &str) -> &str {
    match s.rfind('\n') {
        Some(i) => &s[..=i],
        None => "",
    }
}
