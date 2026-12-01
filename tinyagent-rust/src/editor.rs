//! The prompt line editor (SPEC → Terminal interaction → Prompt line editor).
//!
//! Only active when stdin and stdout are TTYs. It owns one row while the user
//! types, restores the saved terminal settings before every turn, and restores
//! them exactly on every exit path.

use std::io::Write;

use crate::term;

pub enum ReadResult {
    Line(String),
    Eof,
}

pub struct Editor {
    prompt: String,
    /// Newest first.
    history: Vec<String>,
}

#[derive(Default)]
struct Line {
    buf: Vec<char>,
    pos: usize,
    recalled: Option<usize>,
    draft: Vec<char>,
}

enum Key {
    Insert(Vec<char>),
    Backspace,
    Delete,
    CtrlD,
    Left,
    Right,
    WordLeft,
    WordRight,
    Home,
    End,
    KillStart,
    KillEnd,
    KillWord,
    Up,
    Down,
    Clear,
    Interrupt,
    Enter,
    Ignored,
    Eof,
}

fn out(s: &str) {
    let mut o = std::io::stdout();
    let _ = o.write_all(s.as_bytes());
    let _ = o.flush();
}

// ── byte input ──────────────────────────────────────────────────────────────

struct Reader {
    pushed: Vec<u8>,
}

impl Reader {
    fn new() -> Self {
        Reader { pushed: Vec::new() }
    }

    fn push(&mut self, b: u8) {
        self.pushed.push(b);
    }

    /// Next byte, waiting forever. `None` on EOF.
    fn blocking(&mut self) -> Option<u8> {
        if let Some(b) = self.pushed.pop() {
            return Some(b);
        }
        loop {
            let mut b = 0u8;
            let n = unsafe { libc::read(term::STDIN, &mut b as *mut u8 as *mut libc::c_void, 1) };
            if n == 1 {
                return Some(b);
            }
            if n == 0 {
                return None;
            }
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            // EAGAIN or a terminal hiccup: wait for readiness and retry.
            let mut pfd = libc::pollfd {
                fd: term::STDIN,
                events: libc::POLLIN,
                revents: 0,
            };
            unsafe { libc::poll(&mut pfd, 1, 100) };
        }
    }

    /// Next byte, or `None` when `ms` passes with nothing to read.
    fn timeout(&mut self, ms: i32) -> Option<u8> {
        if let Some(b) = self.pushed.pop() {
            return Some(b);
        }
        loop {
            let mut pfd = libc::pollfd {
                fd: term::STDIN,
                events: libc::POLLIN,
                revents: 0,
            };
            let r = unsafe { libc::poll(&mut pfd, 1, ms) };
            if r == 0 {
                return None;
            }
            if r < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                return None;
            }
            let mut b = 0u8;
            let n = unsafe { libc::read(term::STDIN, &mut b as *mut u8 as *mut libc::c_void, 1) };
            if n == 1 {
                return Some(b);
            }
            if n == 0 {
                return None;
            }
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return None;
        }
    }
}

// ── display width ───────────────────────────────────────────────────────────

const WIDE: &[(u32, u32)] = &[
    (0x1100, 0x115F),
    (0x2E80, 0x303E),
    (0x3041, 0x33FF),
    (0x3400, 0x4DBF),
    (0x4E00, 0x9FFF),
    (0xA000, 0xA4CF),
    (0xAC00, 0xD7A3),
    (0xF900, 0xFAFF),
    (0xFE30, 0xFE4F),
    (0xFF00, 0xFF60),
    (0xFFE0, 0xFFE6),
    (0x1F300, 0x1F64F),
    (0x1F900, 0x1F9FF),
    (0x20000, 0x3FFFD),
];

const ZERO: &[(u32, u32)] = &[(0x0300, 0x036F), (0x200B, 0x200F), (0xFE00, 0xFE0F)];

fn width(c: char) -> usize {
    let cp = c as u32;
    if WIDE.iter().any(|(lo, hi)| cp >= *lo && cp <= *hi) {
        2
    } else if ZERO.iter().any(|(lo, hi)| cp >= *lo && cp <= *hi) {
        0
    } else {
        1
    }
}

fn span(cs: &[char]) -> usize {
    cs.iter().map(|c| width(*c)).sum()
}

fn collect(cs: &[char]) -> String {
    cs.iter().collect()
}

// ── keys ────────────────────────────────────────────────────────────────────

fn csi(rd: &mut Reader) -> Key {
    let mut params = Vec::new();
    loop {
        match rd.timeout(100) {
            None => return Key::Ignored,
            Some(c) if (0x20..=0x3F).contains(&c) => params.push(c),
            Some(c) if (0x40..=0x7E).contains(&c) => {
                params.push(c);
                let s = String::from_utf8_lossy(&params).to_string();
                return match s.as_str() {
                    "D" => Key::Left,
                    "C" => Key::Right,
                    "1;5D" => Key::WordLeft,
                    "1;5C" => Key::WordRight,
                    "H" | "1~" | "7~" => Key::Home,
                    "F" | "4~" | "8~" => Key::End,
                    "3~" => Key::Delete,
                    "A" => Key::Up,
                    "B" => Key::Down,
                    "200~" => paste(rd),
                    _ => Key::Ignored,
                };
            }
            Some(c) => {
                rd.push(c);
                return Key::Ignored;
            }
        }
    }
}

/// Bracketed paste: CR/LF/Tab become spaces, other control characters drop.
fn paste(rd: &mut Reader) -> Key {
    const STOP: &[u8] = b"\x1b[201~";
    let mut buf: Vec<u8> = Vec::new();
    loop {
        match rd.blocking() {
            None => break,
            Some(b) => {
                buf.push(b);
                if buf.len() >= STOP.len() && &buf[buf.len() - STOP.len()..] == STOP {
                    buf.truncate(buf.len() - STOP.len());
                    break;
                }
            }
        }
    }
    let text = String::from_utf8_lossy(&buf);
    let cps: Vec<char> = text
        .chars()
        .filter_map(|c| match c {
            '\r' | '\n' | '\t' => Some(' '),
            c if (c as u32) < 0x20 || c as u32 == 0x7F => None,
            c => Some(c),
        })
        .collect();
    Key::Insert(cps)
}

fn escape(rd: &mut Reader) -> Key {
    match rd.timeout(50) {
        None => Key::Ignored,  // lone ESC
        Some(0x5B) => csi(rd), // [
        Some(0x4F) => match rd.timeout(100) {
            Some(0x44) => Key::Left,
            Some(0x43) => Key::Right,
            Some(0x48) => Key::Home,
            Some(0x46) => Key::End,
            Some(0x41) => Key::Up,
            Some(0x42) => Key::Down,
            _ => Key::Ignored,
        },
        Some(0x62) => Key::WordLeft,
        Some(0x66) => Key::WordRight,
        Some(_) => Key::Ignored,
    }
}

fn utf8(rd: &mut Reader, lead: u8) -> Key {
    let need = if lead < 0x80 {
        0
    } else if lead & 0xE0 == 0xC0 {
        1
    } else if lead & 0xF0 == 0xE0 {
        2
    } else if lead & 0xF8 == 0xF0 {
        3
    } else {
        return Key::Ignored;
    };
    let mut bytes = vec![lead];
    for _ in 0..need {
        match rd.blocking() {
            None => return Key::Eof,
            Some(c) if c & 0xC0 == 0x80 => bytes.push(c),
            Some(c) => {
                rd.push(c);
                return Key::Ignored;
            }
        }
    }
    match std::str::from_utf8(&bytes) {
        Ok(s) => {
            let mut it = s.chars();
            match (it.next(), it.next()) {
                (Some(c), None) => Key::Insert(vec![c]),
                _ => Key::Ignored,
            }
        }
        Err(_) => Key::Ignored,
    }
}

fn read_key(rd: &mut Reader) -> Key {
    match rd.blocking() {
        None => Key::Eof,
        Some(b) => match b {
            0x1B => escape(rd),
            0x7F | 0x08 => Key::Backspace,
            0x04 => Key::CtrlD,
            0x02 => Key::Left,
            0x06 => Key::Right,
            0x01 => Key::Home,
            0x05 => Key::End,
            0x15 => Key::KillStart,
            0x0B => Key::KillEnd,
            0x17 => Key::KillWord,
            0x10 => Key::Up,
            0x0E => Key::Down,
            0x0C => Key::Clear,
            0x03 => Key::Interrupt,
            0x0D | 0x0A => Key::Enter,
            b if b < 0x20 => Key::Ignored,
            b => utf8(rd, b),
        },
    }
}

// ── editor ──────────────────────────────────────────────────────────────────

impl Editor {
    pub fn new(prompt: String) -> Self {
        Editor {
            prompt,
            history: Vec::new(),
        }
    }

    fn redraw(&self, l: &Line) {
        let cols = term::cols();
        let p = 2usize;
        let n = l.buf.len();
        let mut start = 0usize;
        while start < l.pos && p + span(&l.buf[start..l.pos]) >= cols {
            start += 1;
        }
        let mut end = n;
        while end > start && p + span(&l.buf[start..end]) > cols {
            end -= 1;
        }
        let col = p + span(&l.buf[start..l.pos]);
        out(&format!(
            "\r{}{}\x1b[0K\r\x1b[{}C",
            self.prompt,
            collect(&l.buf[start..end]),
            col
        ));
    }

    fn draw_full(&self, l: &Line) {
        out(&format!("\r{}{}\x1b[0K", self.prompt, collect(&l.buf)));
    }

    fn word_edge(l: &Line, mut i: usize, d: isize) -> usize {
        let n = l.buf.len();
        let at = |j: usize| -> char {
            if d < 0 {
                l.buf[j - 1]
            } else {
                l.buf[j]
            }
        };
        let ok = |j: usize| -> bool {
            if d < 0 {
                j > 0
            } else {
                j < n
            }
        };
        while ok(i) && at(i) == ' ' {
            i = (i as isize + d) as usize;
        }
        while ok(i) && at(i) != ' ' {
            i = (i as isize + d) as usize;
        }
        i
    }

    fn recall(&self, l: &mut Line, idx: Option<usize>) {
        if l.recalled.is_none() && idx.is_some() {
            l.draft = l.buf.clone();
        }
        l.recalled = idx;
        match idx {
            Some(i) => l.buf = self.history[i].chars().collect(),
            None => l.buf = l.draft.clone(),
        }
        l.pos = l.buf.len();
    }

    fn handle(&self, l: &mut Line, key: Key) {
        match key {
            Key::Insert(cps) => {
                let n = cps.len();
                l.buf.splice(l.pos..l.pos, cps);
                l.pos += n;
            }
            Key::Backspace => {
                if l.pos > 0 {
                    l.buf.remove(l.pos - 1);
                    l.pos -= 1;
                }
            }
            Key::Delete => {
                if l.pos < l.buf.len() {
                    l.buf.remove(l.pos);
                }
            }
            Key::Left => l.pos = l.pos.saturating_sub(1),
            Key::Right => l.pos = (l.pos + 1).min(l.buf.len()),
            Key::WordLeft => l.pos = Self::word_edge(l, l.pos, -1),
            Key::WordRight => l.pos = Self::word_edge(l, l.pos, 1),
            Key::Home => l.pos = 0,
            Key::End => l.pos = l.buf.len(),
            Key::KillStart => {
                l.buf.drain(0..l.pos);
                l.pos = 0;
            }
            Key::KillEnd => l.buf.truncate(l.pos),
            Key::KillWord => {
                let from = Self::word_edge(l, l.pos, -1);
                l.buf.drain(from..l.pos);
                l.pos = from;
            }
            Key::Up => {
                let next = match l.recalled {
                    None => 0,
                    Some(i) => i + 1,
                };
                if next < self.history.len() {
                    self.recall(l, Some(next));
                }
            }
            Key::Down => match l.recalled {
                Some(0) => self.recall(l, None),
                Some(i) => self.recall(l, Some(i - 1)),
                None => {}
            },
            Key::Clear | Key::Interrupt | Key::Enter | Key::CtrlD | Key::Ignored | Key::Eof => {}
        }
    }

    /// Edit one line. Returns with the terminal restored.
    pub fn read_line(&mut self, status: &dyn Fn() -> String) -> ReadResult {
        let mut l = Line::default();
        let mut rd = Reader::new();
        term::enter_raw();
        self.redraw(&l);
        loop {
            let key = read_key(&mut rd);
            match key {
                Key::Eof => {
                    term::restore();
                    return ReadResult::Eof;
                }
                Key::CtrlD if l.buf.is_empty() => {
                    term::restore();
                    return ReadResult::Eof;
                }
                Key::Enter => {
                    self.draw_full(&l);
                    out("\r\n");
                    term::leave_raw();
                    let text = collect(&l.buf).trim().to_string();
                    if !text.is_empty() && self.history.first() != Some(&text) {
                        self.history.insert(0, text.clone());
                    }
                    return ReadResult::Line(text);
                }
                Key::Interrupt => {
                    self.draw_full(&l);
                    out("^C\r\n");
                    l = Line::default();
                    self.redraw(&l);
                }
                Key::Clear => {
                    out("\x1b[H\x1b[2J");
                    out(&status());
                    out("\r\n");
                    self.redraw(&l);
                }
                k => {
                    self.handle(&mut l, k);
                    self.redraw(&l);
                }
            }
        }
    }
}
