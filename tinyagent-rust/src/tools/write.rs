//! `write(path, content)` — creates parent directories, overwrites freely.

use std::path::Path;

use serde_json::{json, Value};

use crate::types::{AgentError, ToolResult};
use crate::util;

use super::{bad_input, str_arg, Tool, ToolCtx};

pub struct Write;

impl Tool for Write {
    fn name(&self) -> &'static str {
        "write"
    }

    fn description(&self) -> &'static str {
        "Write a file. Creates parent directories. Overwrites freely."
    }

    fn schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "File path to write."},
                "content": {"type": "string", "description": "Full file contents."}
            },
            "required": ["path", "content"]
        })
    }

    fn run(&self, _ctx: &ToolCtx, input: &Value) -> Result<ToolResult, AgentError> {
        let path = match str_arg(input, "path") {
            Some(p) => p,
            None => return Ok(bad_input("`path` must be a string")),
        };
        let content = match str_arg(input, "content") {
            Some(c) => c,
            None => return Ok(bad_input("`content` must be a string")),
        };
        match util::write_file(Path::new(&path), &content, 0o644, 0o755) {
            Ok(()) => Ok(ToolResult::ok(format!(
                "wrote {} bytes to {}",
                content.len(),
                path
            ))),
            Err(e) => Ok(ToolResult::err(format!("write failed: {}: {}", path, e))),
        }
    }
}
