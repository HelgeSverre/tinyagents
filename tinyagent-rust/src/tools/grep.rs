//! `grep(pattern, path?, glob?, case_insensitive?)` — shell out to `rg`,
//! falling back to `grep -R` when `rg` is missing.

use std::process::{Command, Stdio};

use serde_json::{json, Value};

use crate::types::{AgentError, ToolResult};

use super::{bad_input, str_arg, Tool, ToolCtx};

pub struct Grep;

fn have_rg() -> bool {
    Command::new("rg")
        .arg("--version")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

impl Tool for Grep {
    fn name(&self) -> &'static str {
        "grep"
    }

    fn description(&self) -> &'static str {
        "Search file contents with ripgrep (falls back to grep -R). Respects .gitignore when rg is present."
    }

    fn schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "pattern": {"type": "string", "description": "Regex pattern (rg-flavored)."},
                "path": {"type": "string", "description": "Path to search in (default .)."},
                "glob": {"type": "string", "description": "Glob filter, e.g. '*.rs'."},
                "case_insensitive": {"type": "boolean"}
            },
            "required": ["pattern"]
        })
    }

    fn run(&self, _ctx: &ToolCtx, input: &Value) -> Result<ToolResult, AgentError> {
        let pattern = match str_arg(input, "pattern") {
            Some(p) => p,
            None => return Ok(bad_input("`pattern` must be a string")),
        };
        let path = str_arg(input, "path").unwrap_or_else(|| ".".to_string());
        let glob = str_arg(input, "glob");
        let ci = input
            .get("case_insensitive")
            .and_then(Value::as_bool)
            .unwrap_or(false);

        let output = if have_rg() {
            let mut c = Command::new("rg");
            c.args(["--no-heading", "--line-number", "--color=never"]);
            if ci {
                c.arg("-i");
            }
            if let Some(g) = &glob {
                c.arg("--glob").arg(g);
            }
            c.arg("--").arg(&pattern).arg(&path);
            c.stdin(Stdio::null()).output()
        } else {
            let mut c = Command::new("grep");
            c.arg(if ci { "-Rni" } else { "-Rn" })
                .arg(&pattern)
                .arg(&path);
            c.stdin(Stdio::null()).output()
        };

        match output {
            Ok(o) => {
                let mut content = String::from_utf8_lossy(&o.stdout).to_string();
                content.push_str(&String::from_utf8_lossy(&o.stderr));
                // rg exits 1 for "no matches" (fine) and 2 for a real error.
                if o.status.code() == Some(2) {
                    let msg = crate::util::first_line(&content);
                    Ok(ToolResult::err(if msg.is_empty() {
                        "grep failed".to_string()
                    } else {
                        msg
                    }))
                } else {
                    Ok(ToolResult::ok(content))
                }
            }
            Err(e) => Ok(ToolResult::err(format!("grep failed: {}", e))),
        }
    }
}
