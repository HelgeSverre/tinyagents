//! `read(path, offset?, limit?)` — line-based, binary files rejected.

use std::fs;
use std::path::Path;

use serde_json::{json, Value};

use crate::types::{AgentError, ToolResult};

use super::{bad_input, int_arg, str_arg, Tool, ToolCtx};

pub struct Read;

fn is_probably_binary(data: &[u8]) -> bool {
    let n = data.len().min(8192);
    data[..n].iter().any(|&c| {
        if c == 0 {
            true
        } else {
            c < 9 || (c > 13 && c < 32)
        }
    })
}

impl Tool for Read {
    fn name(&self) -> &'static str {
        "read"
    }

    fn description(&self) -> &'static str {
        "Read a text file. Returns the requested line range."
    }

    fn schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute or relative file path."},
                "offset": {"type": "integer", "description": "1-indexed line to start from."},
                "limit": {"type": "integer", "description": "Max number of lines to return (default 2000)."}
            },
            "required": ["path"]
        })
    }

    fn run(&self, _ctx: &ToolCtx, input: &Value) -> Result<ToolResult, AgentError> {
        let path = match str_arg(input, "path") {
            Some(p) => p,
            None => return Ok(bad_input("`path` must be a string")),
        };
        let offset = int_arg(input, "offset").unwrap_or(1).max(1);
        let limit = int_arg(input, "limit").filter(|n| *n > 0).unwrap_or(2000) as usize;

        let p = Path::new(&path);
        let meta = match fs::metadata(p) {
            Ok(m) => m,
            Err(_) => return Ok(ToolResult::err(format!("file not found: {}", path))),
        };
        if meta.is_dir() {
            return Ok(ToolResult::err(format!("is a directory: {}", path)));
        }
        let data = match fs::read(p) {
            Ok(d) => d,
            Err(e) => return Ok(ToolResult::err(format!("read failed: {}: {}", path, e))),
        };
        if is_probably_binary(&data) {
            return Ok(ToolResult::err(format!("binary file rejected: {}", path)));
        }
        let text = String::from_utf8_lossy(&data).to_string();
        let lines: Vec<&str> = text.split('\n').collect();
        let total = lines.len();
        let skip = (offset as usize - 1).min(total);
        let end = (skip + limit).min(total);
        let selected = &lines[skip..end];
        let body = selected.join("\n");
        let original_bytes = body.len() as u64;
        let truncated = end < total;
        let header = format!("{}:{}-{} (of {})\n", path, skip + 1, end, total);
        Ok(ToolResult {
            content: header + &body,
            is_error: false,
            truncated,
            original_bytes,
        })
    }
}
