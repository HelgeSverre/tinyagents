//! `read_history(offset?, limit?, types?, role?, query?, expand_index?)`.
//! Returns rendered summaries of older entries (~200-char previews), or one
//! fully-expanded entry when `expand_index` is set.

use std::collections::HashMap;

use serde_json::{json, Value};

use crate::types::{AgentError, ToolResult};
use crate::util;

use super::{int_arg, str_arg, Tool, ToolCtx};

pub struct ReadHistory;

fn preview(s: &str) -> String {
    let folded: String = s
        .trim()
        .chars()
        .map(|c| match c {
            '\n' | '\r' | '\t' => ' ',
            c => c,
        })
        .collect();
    util::truncate_chars(&folded, 200)
}

fn render(names: &HashMap<String, String>, ix: usize, j: &Value) -> String {
    let t = j.get("type").and_then(Value::as_str).unwrap_or("");
    let g = |k: &str| crate::types::str_field(j, k);
    let (who, body) = match t {
        "message" => {
            let text = j
                .get("content")
                .and_then(Value::as_array)
                .map(|blocks| {
                    blocks
                        .iter()
                        .filter_map(|b| match b.get("type").and_then(Value::as_str) {
                            Some("text") => {
                                b.get("text").and_then(Value::as_str).map(str::to_string)
                            }
                            Some("tool_use") => b
                                .get("name")
                                .and_then(Value::as_str)
                                .map(|n| format!("[{} call]", n)),
                            _ => None,
                        })
                        .collect::<Vec<_>>()
                        .join(" ")
                })
                .unwrap_or_default();
            (format!("{}/{}", g("agent"), g("role")), text)
        }
        "tool_use" => (
            format!("{}/{}", g("agent"), g("name")),
            j.get("input").map(|v| v.to_string()).unwrap_or_default(),
        ),
        "tool_result" => {
            let name = names
                .get(&g("call_id"))
                .cloned()
                .unwrap_or_else(|| "?".to_string());
            let is_error = j.get("is_error").and_then(Value::as_bool).unwrap_or(false);
            let prefix = if is_error { "[error] " } else { "" };
            (
                format!("{}/{}", g("agent"), name),
                format!("{}{}", prefix, g("content")),
            )
        }
        "delegate_start" => (format!("{}→{}", g("from"), g("to")), g("brief")),
        "delegate_end" => (format!("{}→{}", g("from"), g("to")), g("summary")),
        "session_start" => (g("agent"), format!("model={} cwd={}", g("model"), g("cwd"))),
        _ => (String::new(), String::new()),
    };
    format!("[{}] {} {} {}: {}", ix, g("ts"), t, who, preview(&body))
}

impl Tool for ReadHistory {
    fn name(&self) -> &'static str {
        "read_history"
    }

    fn description(&self) -> &'static str {
        "Read summaries of older session entries. Use expand_index for a single full entry."
    }

    fn schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "offset": {"type": "integer", "description": "Entry index (0-based) where the scan starts."},
                "limit": {"type": "integer", "description": "Max entries returned. Default 20."},
                "types": {"type": "array", "items": {"type": "string"}, "description": "Filter by entry type (message/tool_use/…)."},
                "role": {"type": "string", "description": "Filter messages by role."},
                "query": {"type": "string", "description": "Case-insensitive substring of the rendered entry."},
                "expand_index": {"type": "integer", "description": "Return full entry at this 0-based index."}
            }
        })
    }

    fn run(&self, ctx: &ToolCtx, input: &Value) -> Result<ToolResult, AgentError> {
        let raw = ctx.session.load_raw();
        let n = raw.len();
        let last = n as i64 - 1;

        if let Some(idx) = int_arg(input, "expand_index") {
            if idx >= 0 && (idx as usize) < n {
                return Ok(ToolResult::ok(raw[idx as usize].line.clone()));
            }
            return Ok(ToolResult::err(format!(
                "no entry at index {} (entries 0..{})",
                idx, last
            )));
        }

        let offset = int_arg(input, "offset").unwrap_or(0).max(0) as usize;
        let limit = int_arg(input, "limit").unwrap_or(20).max(0) as usize;
        let types: Option<Vec<String>> = input.get("types").and_then(Value::as_array).map(|a| {
            a.iter()
                .filter_map(|v| v.as_str().map(str::to_string))
                .collect()
        });
        let role = str_arg(input, "role").filter(|r| !r.is_empty());
        let query = str_arg(input, "query").filter(|q| !q.is_empty());

        let mut names: HashMap<String, String> = HashMap::new();
        let mut lines: Vec<String> = Vec::new();
        for e in &raw {
            let j = &e.json;
            let ty = j.get("type").and_then(Value::as_str).unwrap_or("");
            if ty == "tool_use" {
                names.insert(
                    crate::types::str_field(j, "call_id"),
                    crate::types::str_field(j, "name"),
                );
            }
            if e.index < offset || lines.len() >= limit {
                continue;
            }
            let line = render(&names, e.index, j);
            let keep = types
                .as_ref()
                .map(|ts| ts.iter().any(|t| t == ty))
                .unwrap_or(true)
                && role
                    .as_ref()
                    .map(|r| j.get("role").and_then(Value::as_str) == Some(r.as_str()))
                    .unwrap_or(true)
                && query
                    .as_ref()
                    .map(|q| line.to_lowercase().contains(&q.to_lowercase()))
                    .unwrap_or(true);
            if keep {
                lines.push(line);
            }
        }
        if lines.is_empty() {
            return Ok(ToolResult::ok(format!(
                "no matching entries (entries 0..{})",
                last
            )));
        }
        Ok(ToolResult::ok(lines.join("\n")))
    }
}
