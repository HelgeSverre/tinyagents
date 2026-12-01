//! Transcript rendering, colors and the status line (SPEC → Terminal
//! interaction). Output goes straight into the terminal's scrollback.

use std::io::Write;

use serde_json::Value;

use crate::config::{self, AgentKind};
use crate::types::{str_field, ToolResult, Usage};
use crate::util::{self, clip80, count_lines, first_line, one_line, take_chars, utf8_len};

/// What the agent runtime reports while it runs.
pub trait Callbacks {
    /// Start of a user turn: no half-open delegate state may leak across.
    fn reset(&mut self);
    fn round_start(&mut self, agent: AgentKind);
    fn text(&mut self, s: &str);
    fn tool_start(&mut self, name: &str, input: &Value);
    fn tool_end(&mut self, name: &str, input: &Value, result: &ToolResult);
    fn delegate_start(&mut self);
}

pub fn color_enabled() -> bool {
    crate::term::is_tty(crate::term::STDOUT) && util::env_nonempty("NO_COLOR").is_none()
}

pub struct Ui {
    color: bool,
    at_bol: bool,
    pending_prefix: Option<AgentKind>,
    /// One flag per open delegate call: did its sub-agent actually start?
    delegates: Vec<bool>,
}

impl Ui {
    pub fn new() -> Ui {
        Ui {
            color: color_enabled(),
            at_bol: true,
            pending_prefix: None,
            delegates: Vec::new(),
        }
    }

    pub fn color(&self) -> bool {
        self.color
    }

    fn sgr(&self, code: &str, s: &str) -> String {
        if self.color {
            format!("\x1b[{}m{}\x1b[0m", code, s)
        } else {
            s.to_string()
        }
    }

    pub fn prompt(&self) -> String {
        self.sgr("1", "> ")
    }

    pub fn agent_label(&self, agent: AgentKind) -> String {
        let code = match agent {
            AgentKind::Coder => "1;36",
            AgentKind::Planner => "1;33",
            AgentKind::Explorer => "1;35",
        };
        self.sgr(code, &format!("[{}]", agent.as_str()))
    }

    pub fn error_line(&self, msg: &str) -> String {
        self.sgr("31", &format!("error: {}", msg))
    }

    pub fn cancelled_line(&self) -> String {
        self.sgr("33", "[cancelled]")
    }

    pub fn tool_call_line(&self, s: &str) -> String {
        format!("  {}", self.sgr("33", &format!("⊙ {}", s)))
    }

    pub fn result_line(&self, summary: &str) -> String {
        let code = if summary.starts_with("error: ") {
            "31"
        } else {
            "90"
        };
        format!("    {}", self.sgr(code, &format!("→ {}", summary)))
    }

    pub fn delegate_line(&self, s: &str) -> String {
        format!("  {}", self.sgr("35", &format!("∘ {}", s)))
    }

    // ── raw output ─────────────────────────────────────────────────────────

    pub fn emit(&mut self, s: &str) {
        if s.is_empty() {
            return;
        }
        let mut out = std::io::stdout();
        let _ = out.write_all(s.as_bytes());
        let _ = out.flush();
        self.at_bol = s.ends_with('\n');
    }

    pub fn emit_str(&mut self, s: String) {
        self.emit(&s);
    }

    pub fn fresh_line(&mut self) {
        if !self.at_bol {
            self.emit("\n");
        }
    }

    pub fn line(&mut self, s: &str) {
        self.fresh_line();
        self.emit(s);
        self.emit("\n");
    }

    fn on_text(&mut self, s: &str) {
        match self.pending_prefix {
            None => self.emit(s),
            Some(agent) => {
                if let Some(i) = s.find(|c: char| !matches!(c, ' ' | '\n' | '\r' | '\t')) {
                    self.pending_prefix = None;
                    self.fresh_line();
                    let label = self.agent_label(agent);
                    self.emit(&label);
                    self.emit(" ");
                    self.emit(&s[i..]);
                }
            }
        }
    }

    pub fn tool_end_lines(&mut self, name: &str, input: &Value, result: &ToolResult) {
        if name == "delegate" {
            let started = self.delegates.pop().unwrap_or(false);
            let line = if !started {
                self.result_line(&result_summary(name, input, result))
            } else if result.content == crate::types::CANCELLED_CONTENT {
                self.delegate_line("delegate → cancelled")
            } else if result.is_error {
                self.delegate_line(&format!(
                    "delegate → error: {}",
                    clip80(&first_line(&result.content))
                ))
            } else {
                self.delegate_line(&format!("delegate → {} chars", utf8_len(&result.content)))
            };
            self.line(&line);
        } else {
            let line = self.result_line(&result_summary(name, input, result));
            self.line(&line);
        }
    }
}

impl Callbacks for Ui {
    fn reset(&mut self) {
        self.pending_prefix = None;
        self.delegates.clear();
    }

    fn round_start(&mut self, agent: AgentKind) {
        self.pending_prefix = Some(agent);
    }

    fn text(&mut self, s: &str) {
        self.on_text(s);
    }

    fn tool_start(&mut self, name: &str, input: &Value) {
        if name == "delegate" {
            self.delegates.push(false);
            let brief = take_chars(&one_line(&str_field(input, "brief")), 60);
            let line = self.delegate_line(&format!(
                "delegate({}, \"{}\")",
                str_field(input, "agent"),
                brief
            ));
            self.line(&line);
        } else {
            let line = self.tool_call_line(&format!("{}({})", name, arg_summary(name, input)));
            self.line(&line);
        }
    }

    fn tool_end(&mut self, name: &str, input: &Value, result: &ToolResult) {
        self.tool_end_lines(name, input, result);
    }

    fn delegate_start(&mut self) {
        if let Some(flag) = self.delegates.last_mut() {
            *flag = true;
        }
    }
}

// ── status numbers ──────────────────────────────────────────────────────────

pub fn sgr(color: bool, code: &str, s: &str) -> String {
    if color {
        format!("\x1b[{}m{}\x1b[0m", code, s)
    } else {
        s.to_string()
    }
}

pub fn status_line(color: bool, cwd: &str, agent: AgentKind, model: &str, usage: Usage) -> String {
    let used = usage.input_tokens + usage.output_tokens;
    sgr(
        color,
        "90",
        &format!(
            "{} · {} · {} · {}/{}",
            util::home_shorten(cwd),
            agent.as_str(),
            model,
            human(used),
            human(config::context_window())
        ),
    )
}

/// 999, 1k, 1.2k, 12.3k, 1M, 1.5M; a trailing `.0` is dropped, half rounds up.
pub fn human(n: u64) -> String {
    fn scaled(n: u64, div: u64, suffix: &str) -> String {
        let tenths = (n * 10 + div / 2) / div;
        if tenths % 10 == 0 {
            format!("{}{}", tenths / 10, suffix)
        } else {
            format!("{}.{}{}", tenths / 10, tenths % 10, suffix)
        }
    }
    if n < 1_000 {
        n.to_string()
    } else if n < 1_000_000 {
        scaled(n, 1_000, "k")
    } else {
        scaled(n, 1_000_000, "M")
    }
}

// ── summaries (SPEC → Transcript format) ────────────────────────────────────

fn field_string(v: &Value, key: &str) -> Option<String> {
    match v.get(key) {
        Some(Value::String(s)) => Some(s.clone()),
        Some(Value::Number(n)) => Some(n.to_string()),
        _ => None,
    }
}

fn get(v: &Value, key: &str) -> String {
    field_string(v, key).unwrap_or_default()
}

pub fn arg_summary(name: &str, input: &Value) -> String {
    let s = match name {
        "bash" => get(input, "command"),
        "read" | "write" => get(input, "path"),
        "grep" => {
            let mut s = get(input, "pattern");
            if let Some(p) = field_string(input, "path") {
                s.push_str(" in ");
                s.push_str(&p);
            }
            s
        }
        "read_history" => match field_string(input, "expand_index") {
            Some(i) => format!("expand {}", i),
            None => format!(
                "{}+{}",
                field_string(input, "offset").unwrap_or_else(|| "0".to_string()),
                field_string(input, "limit").unwrap_or_else(|| "20".to_string())
            ),
        },
        "task_create" => get(input, "title"),
        "task_update" => format!(
            "{} {}",
            get(input, "id"),
            field_string(input, "status").unwrap_or_else(|| "text".to_string())
        ),
        _ => String::new(),
    };
    clip80(&one_line(&s))
}

pub fn result_summary(name: &str, input: &Value, r: &ToolResult) -> String {
    if r.content == crate::types::CANCELLED_CONTENT {
        return "cancelled".to_string();
    }
    match name {
        "bash" => {
            let lines = util::split_lines(&r.content);
            match lines.last() {
                Some(last) if last.starts_with("killed after") => last.to_string(),
                Some(last) if last.starts_with("exit=") => format!(
                    "{} · {} lines",
                    last,
                    count_lines(util::before_last_line(&r.content))
                ),
                _ => format!("error: {}", clip80(&first_line(&r.content))),
            }
        }
        _ if r.is_error => format!("error: {}", clip80(&first_line(&r.content))),
        "read" => format!("{} lines", count_lines(util::after_first_line(&r.content))),
        "write" => format!("{} bytes", get(input, "content").len()),
        "grep" => {
            let k = util::split_lines(&r.content)
                .iter()
                .filter(|l| !l.is_empty())
                .count();
            if k == 0 {
                "no matches".to_string()
            } else {
                format!("{} matches", k)
            }
        }
        "read_history" => {
            if field_string(input, "expand_index").is_some() {
                "1 entries".to_string()
            } else {
                let k = util::split_lines(&r.content)
                    .iter()
                    .filter(|l| l.starts_with('['))
                    .count();
                format!("{} entries", k)
            }
        }
        _ => "ok".to_string(),
    }
}
