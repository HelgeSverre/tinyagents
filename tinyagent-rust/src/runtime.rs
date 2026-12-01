//! The agent runtime: build a request (safe buffer + manifest), stream,
//! execute tools, loop; delegate pushes a sub-agent loop in-process.

use serde_json::{json, Value};

use crate::agent::{self, AgentSpec};
use crate::config::{self, AgentKind};
use crate::provider::{self, HttpResponse};
use crate::session::{self, Entry, RequestEntry, Session};
use crate::signal;
use crate::tools::{self, ToolCtx};
use crate::types::{
    AgentError, ContentBlock, Delta, Message, Request, Role, StopReason, ToolResult, Usage,
};
use crate::ui::Callbacks;

/// Model round-trips per agent loop before stopping with `loop_cap`.
const MAX_ROUNDS: u32 = 50;

pub fn loop_cap_message() -> String {
    format!("stopped after {} model round-trips", MAX_ROUNDS)
}

// ── safe buffer ─────────────────────────────────────────────────────────────

/// Split `agent`'s entries into (kept, evicted). Newest first, stop at the
/// first entry that doesn't fit; then make sure the request opens with a user
/// turn (rule 0).
fn apply_safe_buffer(
    budget: u64,
    entries: Vec<RequestEntry>,
) -> (Vec<RequestEntry>, Vec<RequestEntry>) {
    let newest_user = entries.iter().rposition(session::is_user_turn);

    let mut kept_newest_first: Vec<RequestEntry> = Vec::new();
    let mut evicted_newest_first: Vec<RequestEntry> = Vec::new();
    let mut used = 0u64;
    let mut full = false;
    for e in entries.iter().rev() {
        if !full && used + e.tokens <= budget {
            used += e.tokens;
            kept_newest_first.push(e.clone());
        } else {
            full = true;
            evicted_newest_first.push(e.clone());
        }
    }
    let mut kept: Vec<RequestEntry> = kept_newest_first.into_iter().rev().collect();
    let mut evicted: Vec<RequestEntry> = evicted_newest_first.into_iter().rev().collect();

    // The newest user turn is always kept, even when it alone exceeds the
    // budget: an empty request is a 400.
    if let Some(uidx) = newest_user {
        if !kept.iter().any(|e| e.index == uidx) {
            if let Some(pos) = evicted.iter().position(|e| e.index == uidx) {
                let e = evicted.remove(pos);
                let ins = kept
                    .iter()
                    .position(|k| k.index > uidx)
                    .unwrap_or(kept.len());
                kept.insert(ins, e);
            }
        }
    }

    let mut dropped = Vec::new();
    while !kept.is_empty() && !session::is_user_turn(&kept[0]) {
        dropped.push(kept.remove(0));
    }
    evicted.extend(dropped);
    (kept, evicted)
}

/// One line in the system prompt (SPEC → Safe buffer). It invites a
/// `read_history` call only when something was dropped.
fn build_manifest(last: i64, evicted: &[RequestEntry]) -> String {
    match evicted.last() {
        None => format!("History: entries 0..{} are all in context.", last),
        Some(newest) => format!(
            "History: entries 0..{} are not in context; call read_history to fetch them. Entries {}..{} follow.",
            newest.index,
            newest.index + 1,
            last
        ),
    }
}

// ── delta accumulator ───────────────────────────────────────────────────────

struct Acc {
    text: String,
    /// (id, name, raw JSON fragments)
    tool_uses: Vec<(String, String, String)>,
    stop: StopReason,
    usage: Usage,
    err: Option<String>,
}

impl Acc {
    fn new() -> Acc {
        Acc {
            text: String::new(),
            tool_uses: Vec::new(),
            stop: StopReason::EndTurn,
            usage: Usage::default(),
            err: None,
        }
    }

    fn blocks(&self) -> Vec<ContentBlock> {
        let mut blocks = Vec::new();
        if !self.text.is_empty() {
            blocks.push(ContentBlock::Text(self.text.clone()));
        }
        for (call_id, name, raw) in &self.tool_uses {
            let input = if raw.is_empty() {
                json!({})
            } else {
                serde_json::from_str(raw).unwrap_or_else(|_| Value::String(raw.clone()))
            };
            blocks.push(ContentBlock::ToolUse {
                call_id: call_id.clone(),
                name: name.clone(),
                input,
            });
        }
        blocks
    }
}

fn handle_delta(acc: &mut Acc, cb: &mut dyn Callbacks, d: Delta) {
    match d {
        Delta::Text(s) => {
            acc.text.push_str(&s);
            cb.text(&s);
        }
        Delta::ToolUseStart { call_id, name } => {
            if !acc.tool_uses.iter().any(|(id, _, _)| *id == call_id) {
                acc.tool_uses.push((call_id, name, String::new()));
            }
        }
        Delta::ToolUseDelta {
            call_id,
            json_chunk,
        } => {
            if let Some(t) = acc.tool_uses.iter_mut().find(|(id, _, _)| *id == call_id) {
                t.2.push_str(&json_chunk);
            }
        }
        Delta::Stop { reason, usage } => {
            acc.stop = reason;
            if usage.output_tokens > 0 || usage.input_tokens > 0 {
                acc.usage = usage;
            }
        }
        Delta::Error(msg) => acc.err = Some(msg),
        Delta::MessageStart | Delta::ContentBlockStop | Delta::Thinking(_) => {}
    }
}

// ── one round-trip ──────────────────────────────────────────────────────────

fn run_one_round(
    session: &Session,
    spec: &AgentSpec,
    cb: &mut dyn Callbacks,
) -> Result<(Message, StopReason), AgentError> {
    let raw = session.load_raw();
    let entries = session::request_entries(spec.kind, &raw);
    let (kept, evicted) = apply_safe_buffer(config::safe_buffer_budget(), entries);
    let manifest = build_manifest(session.last_index(), &evicted);
    let task_md = tools::tasks::active_markdown(&session.id);

    let req = Request {
        system: agent::render_prompt(spec, &session.cwd, &manifest, &task_md),
        messages: session::to_messages(spec.kind, &kept),
        tools: tools::to_wire(&spec.tools),
        model: spec.model.clone(),
    };

    cb.round_start(spec.kind);
    let mut acc = Acc::new();
    let resp: HttpResponse = {
        let mut on_delta = |d: Delta| handle_delta(&mut acc, cb, d);
        provider::stream(spec.provider, &req, &mut on_delta, &signal::CANCEL)
    };

    if let Some(msg) = provider::error_message(spec.provider, &resp).or_else(|| acc.err.clone()) {
        return Err(AgentError::provider(msg));
    }

    let (blocks, stop) = if resp.cancelled {
        (
            acc.blocks()
                .into_iter()
                .filter(|b| matches!(b, ContentBlock::Text(_)))
                .collect::<Vec<_>>(),
            StopReason::Cancelled,
        )
    } else {
        (acc.blocks(), acc.stop.clone())
    };

    let msg = Message {
        role: Role::Assistant,
        agent: spec.kind,
        content: blocks,
    };
    // Never log an empty assistant message; a cancelled one has no usage.
    if !msg.content.is_empty() {
        session.append(&Entry::Message {
            role: "assistant".to_string(),
            agent: spec.kind.as_str().to_string(),
            content: Value::Array(msg.content.iter().map(ContentBlock::to_json).collect()),
            usage: if stop == StopReason::Cancelled {
                None
            } else {
                Some(acc.usage)
            },
            stop_reason: Some(stop.as_str().to_string()),
        });
    }
    Ok((msg, stop))
}

// ── tool execution ──────────────────────────────────────────────────────────

fn execute_tool_uses(
    session: &Session,
    spec: &AgentSpec,
    cb: &mut dyn Callbacks,
    calls: &[(String, String, Value)],
) -> Result<(), AgentError> {
    let agent = spec.kind.as_str().to_string();
    for (call_id, name, input) in calls {
        session.append(&Entry::ToolUse {
            agent: agent.clone(),
            call_id: call_id.clone(),
            name: name.clone(),
            input: input.clone(),
        });

        let result = if signal::cancelled() {
            ToolResult::cancelled()
        } else {
            cb.tool_start(name, input);
            if name == "delegate" {
                match run_delegate(session, spec, cb, call_id, input) {
                    Ok(r) => r,
                    Err(e) => {
                        // The delegate line carries the sub-agent's error;
                        // the caller's turn ends silently after it.
                        cb.tool_end(name, input, &ToolResult::err(e.message.clone()));
                        return Err(AgentError::already_reported(e.message));
                    }
                }
            } else {
                let ctx = ToolCtx {
                    session,
                    agent: spec.kind,
                };
                match tools::find(&spec.tools, name) {
                    None => ToolResult::err(format!("unknown tool: {}", name)),
                    Some(tool) => match tool.run(&ctx, input) {
                        Ok(r) => r,
                        Err(e) => {
                            cb.tool_end(name, input, &ToolResult::err(e.message.clone()));
                            return Err(e);
                        }
                    },
                }
            }
        };
        cb.tool_end(name, input, &result);
        session.append(&Entry::ToolResult {
            agent: agent.clone(),
            call_id: call_id.clone(),
            is_error: result.is_error,
            content: result.content.clone(),
            truncated: result.truncated,
            original_bytes: result.original_bytes,
        });
    }
    Ok(())
}

fn run_delegate(
    session: &Session,
    spec: &AgentSpec,
    cb: &mut dyn Callbacks,
    parent_call_id: &str,
    input: &Value,
) -> Result<ToolResult, AgentError> {
    let target_s = crate::types::str_field(input, "agent");
    let brief = crate::types::str_field(input, "brief");
    let target = match AgentKind::parse(&target_s) {
        None => return Ok(ToolResult::err(format!("unknown agent: {}", target_s))),
        Some(t) => t,
    };
    if target == spec.kind {
        return Ok(ToolResult::err(format!(
            "{} cannot delegate to itself",
            target_s
        )));
    }
    let from = spec.kind.as_str().to_string();
    let to = target.as_str().to_string();
    // The brief is logged twice: for jq/read_history, and as the sub-agent's
    // own user message — the turn its request is built from.
    session.append(&Entry::DelegateStart {
        from: from.clone(),
        to: to.clone(),
        parent_call_id: parent_call_id.to_string(),
        brief: brief.clone(),
    });
    session.append(&Entry::Message {
        role: "user".to_string(),
        agent: to.clone(),
        content: Value::Array(vec![ContentBlock::Text(brief).to_json()]),
        usage: None,
        stop_reason: None,
    });
    cb.delegate_start();

    let sub = agent::spec_for(target);
    let close = |summary: &str| {
        session.append(&Entry::DelegateEnd {
            from: from.clone(),
            to: to.clone(),
            parent_call_id: parent_call_id.to_string(),
            summary: summary.to_string(),
        });
    };

    match run_agent(session, &sub, cb) {
        Ok((summary, StopReason::Cancelled)) => {
            close(&summary);
            Ok(ToolResult::cancelled())
        }
        Ok((summary, StopReason::LoopCap)) => {
            close(&summary);
            Ok(ToolResult::err(loop_cap_message()))
        }
        Ok((summary, _)) => {
            close(&summary);
            Ok(ToolResult::ok(summary))
        }
        Err(e) => {
            close(&format!("[delegate failed: {}]", e.message));
            Err(e)
        }
    }
}

// ── agent loop ──────────────────────────────────────────────────────────────

/// Runs `spec` until a round has no tool calls. Returns its final text and the
/// stop reason that ended the loop.
pub fn run_agent(
    session: &Session,
    spec: &AgentSpec,
    cb: &mut dyn Callbacks,
) -> Result<(String, StopReason), AgentError> {
    let mut round = 0u32;
    let mut final_text = String::new();
    loop {
        if signal::cancelled() {
            return Ok((final_text, StopReason::Cancelled));
        }
        if round >= MAX_ROUNDS {
            return Ok((final_text, StopReason::LoopCap));
        }
        let (msg, stop) = run_one_round(session, spec, cb)?;
        let texts: Vec<String> = msg
            .content
            .iter()
            .filter_map(|b| match b {
                ContentBlock::Text(s) => Some(s.clone()),
                _ => None,
            })
            .collect();
        if !texts.is_empty() {
            final_text = texts.concat();
        }
        let calls: Vec<(String, String, Value)> = msg
            .content
            .iter()
            .filter_map(|b| match b {
                ContentBlock::ToolUse {
                    call_id,
                    name,
                    input,
                } => Some((call_id.clone(), name.clone(), input.clone())),
                _ => None,
            })
            .collect();
        if calls.is_empty() {
            return Ok((final_text, stop));
        }
        // Run tools whenever the turn has any, whatever stop_reason says.
        execute_tool_uses(session, spec, cb, &calls)?;
        round += 1;
    }
}

/// Log the user's message and run the agent to completion. Keys are checked
/// by the caller before anything is written.
pub fn user_turn(
    session: &Session,
    spec: &AgentSpec,
    text: &str,
    cb: &mut dyn Callbacks,
) -> Result<StopReason, AgentError> {
    cb.reset();
    session.append(&Entry::Message {
        role: "user".to_string(),
        agent: spec.kind.as_str().to_string(),
        content: Value::Array(vec![ContentBlock::Text(text.to_string()).to_json()]),
        usage: None,
        stop_reason: None,
    });
    run_agent(session, spec, cb).map(|(_, stop)| stop)
}
