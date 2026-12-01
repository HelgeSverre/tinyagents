//! Core data types — provider-neutral, Anthropic-shaped content blocks.

use serde_json::{json, Value};

use crate::config::AgentKind;

#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct Usage {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read: u64,
}

impl Usage {
    /// The log's neutral shape: `{"in","out","cache_read"}`.
    pub fn to_json(self) -> Value {
        json!({
            "in": self.input_tokens,
            "out": self.output_tokens,
            "cache_read": self.cache_read,
        })
    }

    pub fn from_log(v: &Value) -> Usage {
        Usage {
            input_tokens: int_field(v, "in"),
            output_tokens: int_field(v, "out"),
            cache_read: int_field(v, "cache_read"),
        }
    }
}

pub fn int_field(v: &Value, key: &str) -> u64 {
    v.get(key).and_then(Value::as_u64).unwrap_or(0)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Role {
    User,
    Assistant,
}

impl Role {
    pub fn as_str(self) -> &'static str {
        match self {
            Role::User => "user",
            Role::Assistant => "assistant",
        }
    }

    pub fn parse(s: &str) -> Role {
        if s == "assistant" {
            Role::Assistant
        } else {
            Role::User
        }
    }
}

#[derive(Clone, Debug)]
pub enum ContentBlock {
    Text(String),
    ToolUse {
        call_id: String,
        name: String,
        input: Value,
    },
    ToolResult {
        call_id: String,
        content: String,
        is_error: bool,
    },
    #[allow(dead_code)]
    Thinking(String),
}

impl ContentBlock {
    pub fn to_json(&self) -> Value {
        match self {
            ContentBlock::Text(s) => json!({"type": "text", "text": s}),
            ContentBlock::ToolUse {
                call_id,
                name,
                input,
            } => json!({"type": "tool_use", "id": call_id, "name": name, "input": input}),
            ContentBlock::ToolResult {
                call_id,
                content,
                is_error,
            } => json!({
                "type": "tool_result",
                "tool_use_id": call_id,
                "content": content,
                "is_error": is_error,
            }),
            ContentBlock::Thinking(s) => json!({"type": "thinking", "thinking": s}),
        }
    }

    pub fn from_json(v: &Value) -> Option<ContentBlock> {
        let ty = v.get("type").and_then(Value::as_str).unwrap_or("");
        match ty {
            "text" => Some(ContentBlock::Text(str_field(v, "text"))),
            "tool_use" => Some(ContentBlock::ToolUse {
                call_id: str_field(v, "id"),
                name: str_field(v, "name"),
                input: v.get("input").cloned().unwrap_or(Value::Null),
            }),
            "tool_result" => {
                let content = match v.get("content") {
                    Some(Value::String(s)) => s.clone(),
                    Some(Value::Array(blocks)) => blocks
                        .iter()
                        .map(|b| {
                            b.get("text")
                                .and_then(Value::as_str)
                                .map(str::to_string)
                                .unwrap_or_else(|| b.to_string())
                        })
                        .collect::<Vec<_>>()
                        .join(""),
                    Some(other) => other.to_string(),
                    None => String::new(),
                };
                Some(ContentBlock::ToolResult {
                    call_id: str_field(v, "tool_use_id"),
                    content,
                    is_error: v.get("is_error").and_then(Value::as_bool).unwrap_or(false),
                })
            }
            "thinking" => Some(ContentBlock::Thinking(str_field(v, "thinking"))),
            _ => None,
        }
    }
}

pub fn str_field(v: &Value, key: &str) -> String {
    v.get(key).and_then(Value::as_str).unwrap_or("").to_string()
}

#[derive(Clone, Debug)]
pub struct Message {
    pub role: Role,
    pub agent: AgentKind,
    pub content: Vec<ContentBlock>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ToolResult {
    pub content: String,
    pub is_error: bool,
    pub truncated: bool,
    pub original_bytes: u64,
}

pub const CANCELLED_CONTENT: &str = "[cancelled by user]";

impl ToolResult {
    pub fn ok(content: String) -> ToolResult {
        let original_bytes = content.len() as u64;
        ToolResult {
            content,
            is_error: false,
            truncated: false,
            original_bytes,
        }
    }

    pub fn err(content: String) -> ToolResult {
        let original_bytes = content.len() as u64;
        ToolResult {
            content,
            is_error: true,
            truncated: false,
            original_bytes,
        }
    }

    pub fn cancelled() -> ToolResult {
        ToolResult::err(CANCELLED_CONTENT.to_string())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StopReason {
    EndTurn,
    ToolUse,
    MaxTokens,
    StopSequence,
    LoopCap,
    Cancelled,
    Other(String),
}

impl StopReason {
    pub fn as_str(&self) -> &str {
        match self {
            StopReason::EndTurn => "end_turn",
            StopReason::ToolUse => "tool_use",
            StopReason::MaxTokens => "max_tokens",
            StopReason::StopSequence => "stop_sequence",
            StopReason::LoopCap => "loop_cap",
            StopReason::Cancelled => "cancelled",
            StopReason::Other(s) => s,
        }
    }

    pub fn parse(s: &str) -> StopReason {
        match s {
            "end_turn" => StopReason::EndTurn,
            "tool_use" => StopReason::ToolUse,
            "max_tokens" => StopReason::MaxTokens,
            "stop_sequence" => StopReason::StopSequence,
            "loop_cap" => StopReason::LoopCap,
            "cancelled" => StopReason::Cancelled,
            other => StopReason::Other(other.to_string()),
        }
    }
}

/// A request, wire-format neutral. Tools are (name, description, JSON Schema).
#[derive(Clone)]
pub struct Request {
    pub system: String,
    pub messages: Vec<Message>,
    pub tools: Vec<(String, String, Value)>,
    pub model: String,
}

/// An error that aborts the turn. `reported` means the transcript already
/// showed it (a sub-agent's provider error, printed in the delegate line).
#[derive(Debug)]
pub struct AgentError {
    pub message: String,
    pub reported: bool,
}

impl AgentError {
    pub fn provider(msg: impl Into<String>) -> AgentError {
        AgentError {
            message: msg.into(),
            reported: false,
        }
    }

    pub fn already_reported(msg: impl Into<String>) -> AgentError {
        AgentError {
            message: msg.into(),
            reported: true,
        }
    }
}

/// Provider stream deltas drive the loop directly.
#[derive(Clone, Debug)]
pub enum Delta {
    Text(String),
    ToolUseStart {
        call_id: String,
        name: String,
    },
    ToolUseDelta {
        call_id: String,
        json_chunk: String,
    },
    MessageStart,
    ContentBlockStop,
    Stop {
        reason: StopReason,
        usage: Usage,
    },
    #[allow(dead_code)]
    Thinking(String),
    Error(String),
}
