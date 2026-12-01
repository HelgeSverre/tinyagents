//! One interface, two wire formats. The rest of the program talks only to
//! this module, in provider-neutral (Anthropic-shaped) messages.

use std::collections::HashSet;
use std::sync::atomic::AtomicBool;

use serde_json::Value;

use crate::config::{self, AgentKind, Provider};
use crate::types::{ContentBlock, Delta, Message, Request, Role, Usage};

pub mod anthropic;
pub mod http;
pub mod openai;
pub mod sse;

pub use http::HttpResponse;

pub trait Wire {
    fn stream(
        &self,
        req: &Request,
        on_delta: &mut dyn FnMut(Delta),
        cancel: &AtomicBool,
    ) -> HttpResponse;
    fn create_once(&self, req: &Request, max_tokens: u32) -> HttpResponse;
}

static OPENAI: openai::OpenAi = openai::OpenAi;
static ANTHROPIC: anthropic::Anthropic = anthropic::Anthropic;

fn wire(provider: Provider) -> &'static dyn Wire {
    match provider {
        Provider::OpenAi => &OPENAI,
        Provider::Anthropic => &ANTHROPIC,
    }
}

pub fn stream(
    provider: Provider,
    req: &Request,
    on_delta: &mut dyn FnMut(Delta),
    cancel: &AtomicBool,
) -> HttpResponse {
    let sanitized = sanitize_request(req);
    wire(provider).stream(&sanitized, on_delta, cancel)
}

pub fn create_once(provider: Provider, req: &Request, max_tokens: u32) -> HttpResponse {
    let sanitized = sanitize_request(req);
    wire(provider).create_once(&sanitized, max_tokens)
}

// ── history repair (SPEC → Rebuilding a request from the log) ───────────────
//
// Both APIs 400 on malformed tool history, and a crashed or cancelled turn or
// a safe-buffer cut leaves it malformed. Repairs happen in the request only.

fn interrupted(call_id: String) -> ContentBlock {
    ContentBlock::ToolResult {
        call_id,
        content: "[tool call interrupted: no result recorded]".to_string(),
        is_error: true,
    }
}

/// Consecutive same-role messages merge; an empty message is dropped.
fn merge_same_role(msgs: Vec<Message>) -> Vec<Message> {
    let mut out: Vec<Message> = Vec::new();
    for m in msgs {
        if m.content.is_empty() {
            continue;
        }
        if let Some(prev) = out.last_mut() {
            if prev.role == m.role {
                prev.content.extend(m.content);
                continue;
            }
        }
        out.push(m);
    }
    out
}

fn visible(b: &ContentBlock) -> bool {
    match b {
        ContentBlock::Thinking(_) => false,
        ContentBlock::Text(s) => !s.is_empty(),
        _ => true,
    }
}

pub fn sanitize(messages: Vec<Message>) -> Vec<Message> {
    // 1. only visible blocks, then merge, then open with a user turn.
    let msgs: Vec<Message> = messages
        .into_iter()
        .map(|m| Message {
            content: m.content.into_iter().filter(visible).collect(),
            ..m
        })
        .collect();
    let mut msgs = merge_same_role(msgs);
    while let Some(first) = msgs.first() {
        if first.role == Role::Assistant {
            msgs.remove(0);
        } else {
            break;
        }
    }

    // 2–4. tool_use/tool_result pairing, duplicate call ids.
    let mut seen_use: HashSet<String> = HashSet::new();
    let mut answered: HashSet<String> = HashSet::new();
    let mut pending: Vec<String> = Vec::new();
    let mut out: Vec<Message> = Vec::new();

    for m in msgs {
        match m.role {
            Role::Assistant => {
                let mut content: Vec<ContentBlock> = Vec::new();
                for b in m.content {
                    match b {
                        ContentBlock::ToolUse { ref call_id, .. } if seen_use.contains(call_id) => {
                        }
                        ContentBlock::ToolUse { ref call_id, .. } => {
                            seen_use.insert(call_id.clone());
                            content.push(b);
                        }
                        ContentBlock::ToolResult { .. } => {}
                        other => content.push(other),
                    }
                }
                pending = content
                    .iter()
                    .filter_map(|b| match b {
                        ContentBlock::ToolUse { call_id, .. } => Some(call_id.clone()),
                        _ => None,
                    })
                    .collect();
                out.push(Message {
                    role: Role::Assistant,
                    agent: m.agent,
                    content,
                });
            }
            Role::User => {
                let (results, other): (Vec<ContentBlock>, Vec<ContentBlock>) = m
                    .content
                    .into_iter()
                    .partition(|b| matches!(b, ContentBlock::ToolResult { .. }));
                let mut kept = Vec::new();
                for r in results {
                    if let ContentBlock::ToolResult { call_id, .. } = &r {
                        if pending.contains(call_id) && !answered.contains(call_id) {
                            answered.insert(call_id.clone());
                            kept.push(r);
                        }
                    }
                }
                for id in pending.iter() {
                    if !answered.contains(id) {
                        answered.insert(id.clone());
                        kept.push(interrupted(id.clone()));
                    }
                }
                kept.extend(other);
                out.push(Message {
                    role: Role::User,
                    agent: m.agent,
                    content: kept,
                });
            }
        }
    }

    // A trailing assistant turn with unanswered calls gets a synthetic user
    // turn so the next request is valid.
    if !pending.is_empty() {
        let agent = out.last().map(|m| m.agent).unwrap_or(AgentKind::Coder);
        let content = pending
            .iter()
            .filter(|id| !answered.contains(*id))
            .map(|id| interrupted(id.clone()))
            .collect::<Vec<_>>();
        out.push(Message {
            role: Role::User,
            agent,
            content,
        });
    }

    merge_same_role(out)
}

fn sanitize_request(req: &Request) -> Request {
    Request {
        system: req.system.clone(),
        messages: sanitize(req.messages.clone()),
        tools: req.tools.clone(),
        model: req.model.clone(),
    }
}

// ── errors ──────────────────────────────────────────────────────────────────

fn preview_bytes(s: &str, max: usize) -> String {
    if s.len() <= max {
        s.to_string()
    } else {
        let mut end = max;
        while end > 0 && !s.is_char_boundary(end) {
            end -= 1;
        }
        format!("{}…", &s[..end])
    }
}

pub fn error_message(provider: Provider, r: &HttpResponse) -> Option<String> {
    if r.cancelled {
        return None;
    }
    if r.idle_timed_out {
        return Some(format!(
            "no data from {} for {}s",
            provider.as_str(),
            config::idle_timeout()
        ));
    }
    if r.status == 0 || (r.status < 400 && r.curl_exit != 0) {
        return Some(format!(
            "transport error (curl exit {}): {}",
            r.curl_exit, r.curl_error
        ));
    }
    if r.status >= 400 {
        let from_body = serde_json::from_str::<Value>(&r.body).ok().and_then(|j| {
            j.get("error")
                .and_then(|e| e.get("message"))
                .and_then(Value::as_str)
                .map(str::to_string)
        });
        return Some(match from_body {
            Some(m) => m,
            None => format!("HTTP {}: {}", r.status, preview_bytes(&r.body, 500)),
        });
    }
    None
}

// ── shared usage helper ─────────────────────────────────────────────────────

pub fn usage_of(v: &Value) -> Usage {
    Usage {
        input_tokens: v.get("input_tokens").and_then(Value::as_u64).unwrap_or(0),
        output_tokens: v.get("output_tokens").and_then(Value::as_u64).unwrap_or(0),
        cache_read: v
            .get("cache_read_input_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0),
    }
}
