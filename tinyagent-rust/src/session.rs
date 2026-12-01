//! Session log — one append-only JSONL file per session (SPEC → Data model).
//! There is no sidecar: static facts come from `session_start`, everything
//! else is derived by scanning the log.

use std::fs;
use std::path::PathBuf;

use serde_json::{json, Value};

use crate::config::AgentKind;
use crate::types::{ContentBlock, Message, Role, Usage};
use crate::util;

pub struct Session {
    pub id: String,
    pub path: PathBuf,
    /// From the first line (or the creating cwd).
    pub cwd: String,
    /// The session's one agent.
    pub agent: String,
}

pub enum Entry {
    SessionStart {
        cwd: String,
        git_branch: Option<String>,
        agent: String,
        model: String,
    },
    Message {
        role: String,
        agent: String,
        content: Value,
        usage: Option<Usage>,
        stop_reason: Option<String>,
    },
    ToolUse {
        agent: String,
        call_id: String,
        name: String,
        input: Value,
    },
    ToolResult {
        agent: String,
        call_id: String,
        is_error: bool,
        content: String,
        truncated: bool,
        original_bytes: u64,
    },
    DelegateStart {
        from: String,
        to: String,
        parent_call_id: String,
        brief: String,
    },
    DelegateEnd {
        from: String,
        to: String,
        parent_call_id: String,
        summary: String,
    },
}

impl Entry {
    fn to_json(&self) -> Value {
        let id = util::ulid();
        let ts = util::iso_now();
        match self {
            Entry::SessionStart {
                cwd,
                git_branch,
                agent,
                model,
            } => {
                let branch = match git_branch {
                    Some(b) => json!(b),
                    None => Value::Null,
                };
                json!({
                    "type": "session_start", "id": id, "ts": ts,
                    "cwd": cwd, "git_branch": branch, "agent": agent, "model": model,
                })
            }
            Entry::Message {
                role,
                agent,
                content,
                usage,
                stop_reason,
            } => {
                let mut v = json!({
                    "type": "message", "id": id, "ts": ts,
                    "role": role, "agent": agent, "content": content,
                });
                if let Some(u) = usage {
                    v["usage"] = u.to_json();
                }
                if let Some(r) = stop_reason {
                    v["stop_reason"] = json!(r);
                }
                v
            }
            Entry::ToolUse {
                agent,
                call_id,
                name,
                input,
            } => json!({
                "type": "tool_use", "id": id, "ts": ts,
                "agent": agent, "call_id": call_id, "name": name, "input": input,
            }),
            Entry::ToolResult {
                agent,
                call_id,
                is_error,
                content,
                truncated,
                original_bytes,
            } => json!({
                "type": "tool_result", "id": id, "ts": ts,
                "agent": agent, "call_id": call_id, "is_error": is_error,
                "content": content, "truncated": truncated,
                "original_bytes": original_bytes,
            }),
            Entry::DelegateStart {
                from,
                to,
                parent_call_id,
                brief,
            } => json!({
                "type": "delegate_start", "id": id, "ts": ts,
                "from": from, "to": to, "parent_call_id": parent_call_id, "brief": brief,
            }),
            Entry::DelegateEnd {
                from,
                to,
                parent_call_id,
                summary,
            } => json!({
                "type": "delegate_end", "id": id, "ts": ts,
                "from": from, "to": to, "parent_call_id": parent_call_id, "summary": summary,
            }),
        }
    }
}

pub struct RawEntry {
    pub index: usize,
    pub line: String,
    pub json: Value,
}

impl Session {
    pub fn path_for(id: &str) -> PathBuf {
        util::sessions_dir().join(format!("{}.jsonl", id))
    }

    pub fn create(cwd: &str, agent: AgentKind, model: &str) -> Session {
        util::ensure_sessions_dir();
        let id = util::ulid();
        let s = Session {
            id: id.clone(),
            path: Session::path_for(&id),
            cwd: cwd.to_string(),
            agent: agent.as_str().to_string(),
        };
        s.append(&Entry::SessionStart {
            cwd: cwd.to_string(),
            git_branch: util::git_branch(),
            agent: agent.as_str().to_string(),
            model: model.to_string(),
        });
        s
    }

    pub fn append(&self, entry: &Entry) {
        let line = entry.to_json().to_string();
        let _ = util::append_line(&self.path, &line);
    }

    /// Parsed entries with their position. Unparseable lines are skipped, so
    /// an entry's position is its `read_history` index.
    pub fn load_raw(&self) -> Vec<RawEntry> {
        let mut out = Vec::new();
        let text = match util::read_file(&self.path) {
            Ok(t) => t,
            Err(_) => return out,
        };
        for line in text.lines() {
            if line.is_empty() {
                continue;
            }
            if let Ok(json) = serde_json::from_str::<Value>(line) {
                out.push(RawEntry {
                    index: out.len(),
                    line: line.to_string(),
                    json,
                });
            }
        }
        out
    }

    pub fn entries(&self) -> Vec<Value> {
        self.load_raw().into_iter().map(|e| e.json).collect()
    }

    pub fn last_index(&self) -> i64 {
        self.load_raw().len() as i64 - 1
    }

    /// Resume from the `.jsonl` alone: cwd and agent come from the first line.
    pub fn resume(id: &str) -> Option<Session> {
        let path = Session::path_for(id);
        if !path.exists() {
            return None;
        }
        let text = util::read_file(&path).ok()?;
        let first: Value = text
            .lines()
            .next()
            .and_then(|l| serde_json::from_str(l).ok())?;
        if first.get("type").and_then(Value::as_str) != Some("session_start") {
            return None;
        }
        Some(Session {
            id: id.to_string(),
            path,
            cwd: crate::types::str_field(&first, "cwd"),
            agent: crate::types::str_field(&first, "agent"),
        })
    }

    /// Most recent session by mtime.
    pub fn find_last() -> Option<String> {
        let dir = util::sessions_dir();
        let rd = fs::read_dir(dir).ok()?;
        let mut best: Option<(std::time::SystemTime, String)> = None;
        for e in rd.flatten() {
            let path = e.path();
            if path.extension().and_then(|x| x.to_str()) != Some("jsonl") {
                continue;
            }
            let mtime = e
                .metadata()
                .and_then(|m| m.modified())
                .unwrap_or(std::time::UNIX_EPOCH);
            let id = path.file_stem()?.to_str()?.to_string();
            if best.as_ref().map(|(t, _)| mtime > *t).unwrap_or(true) {
                best = Some((mtime, id));
            }
        }
        best.map(|(_, id)| id)
    }

    /// Usage of `agent`'s most recent assistant message (status line).
    pub fn last_usage(&self, agent: AgentKind) -> Usage {
        let me = agent.as_str();
        let mut usage = Usage::default();
        for e in self.entries() {
            let ty = e.get("type").and_then(Value::as_str).unwrap_or("");
            let ag = e.get("agent").and_then(Value::as_str).unwrap_or("");
            if ty == "message" && ag == me {
                if let Some(u) = e.get("usage") {
                    usage = Usage::from_log(u);
                }
            }
        }
        usage
    }
}

// ── request building ────────────────────────────────────────────────────────

pub struct RequestEntry {
    pub index: usize,
    pub tokens: u64,
    pub json: Value,
}

impl Clone for RequestEntry {
    fn clone(&self) -> Self {
        RequestEntry {
            index: self.index,
            tokens: self.tokens,
            json: self.json.clone(),
        }
    }
}

fn ty(v: &Value) -> &str {
    v.get("type").and_then(Value::as_str).unwrap_or("")
}

fn s<'a>(v: &'a Value, k: &str) -> &'a str {
    v.get(k).and_then(Value::as_str).unwrap_or("")
}

/// `agent`'s entries, oldest first (SPEC → Rebuilding a request).
///
/// - Messages and tool results tagged with `agent`.
/// - Untagged legacy entries count only outside delegate spans (rule 1).
/// - Standalone `tool_use` entries are skipped: the assistant message already
///   carries its calls.
pub fn request_entries(agent: AgentKind, raw: &[RawEntry]) -> Vec<RequestEntry> {
    let me = agent.as_str();
    let mut depth: usize = 0;
    let mut out = Vec::new();
    for (i, e) in raw.iter().enumerate() {
        let j = &e.json;
        let keep = match ty(j) {
            "delegate_start" => {
                depth += 1;
                let user_follows = raw.get(i + 1).map(|n| {
                    ty(&n.json) == "message"
                        && s(&n.json, "role") == "user"
                        && s(&n.json, "agent") == me
                });
                s(j, "to") == me && user_follows != Some(true)
            }
            "delegate_end" => {
                depth = depth.saturating_sub(1);
                false
            }
            "message" | "tool_result" => match s(j, "agent") {
                "" => depth == 0,
                a => a == me,
            },
            _ => false,
        };
        if keep {
            out.push(RequestEntry {
                index: e.index,
                tokens: (e.line.len() as u64 + 3) / 4,
                json: e.json.clone(),
            });
        }
    }
    out
}

/// A user turn a request may start with (rule 0).
pub fn is_user_turn(e: &RequestEntry) -> bool {
    match ty(&e.json) {
        "delegate_start" => true,
        "message" => s(&e.json, "role") == "user",
        _ => false,
    }
}

/// Entries → provider-neutral messages; consecutive tool results share one
/// user message. Rules 2–5 are applied per request in `provider`.
pub fn to_messages(agent: AgentKind, entries: &[RequestEntry]) -> Vec<Message> {
    let mut out: Vec<Message> = Vec::new();
    for e in entries {
        let j = &e.json;
        match ty(j) {
            "delegate_start" => out.push(Message {
                role: Role::User,
                agent,
                content: vec![ContentBlock::Text(s(j, "brief").to_string())],
            }),
            "message" => {
                let content = j
                    .get("content")
                    .and_then(Value::as_array)
                    .map(|blocks| {
                        blocks
                            .iter()
                            .filter_map(ContentBlock::from_json)
                            .collect::<Vec<_>>()
                    })
                    .unwrap_or_default();
                out.push(Message {
                    role: Role::parse(s(j, "role")),
                    agent,
                    content,
                });
            }
            "tool_result" => {
                let block = ContentBlock::ToolResult {
                    call_id: s(j, "call_id").to_string(),
                    content: s(j, "content").to_string(),
                    is_error: j.get("is_error").and_then(Value::as_bool).unwrap_or(false),
                };
                let append_to_last = out
                    .last()
                    .map(|m| {
                        m.role == Role::User
                            && matches!(m.content.first(), Some(ContentBlock::ToolResult { .. }))
                    })
                    .unwrap_or(false);
                if append_to_last {
                    out.last_mut().unwrap().content.push(block);
                } else {
                    out.push(Message {
                        role: Role::User,
                        agent,
                        content: vec![block],
                    });
                }
            }
            _ => {}
        }
    }
    out
}

/// Content blocks from a raw `content` array.
pub fn blocks_of(v: &Value) -> Vec<ContentBlock> {
    v.get("content")
        .and_then(Value::as_array)
        .map(|blocks| blocks.iter().filter_map(ContentBlock::from_json).collect())
        .unwrap_or_default()
}
