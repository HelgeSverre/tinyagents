//! `delegate(agent, brief)` — the tool's schema lives here; the loop itself is
//! in `runtime`, which intercepts this name before dispatching to `run`.

use serde_json::{json, Value};

use crate::types::{AgentError, ToolResult};

use super::{Tool, ToolCtx};

pub struct Delegate;

impl Tool for Delegate {
    fn name(&self) -> &'static str {
        "delegate"
    }

    fn description(&self) -> &'static str {
        "Hand off to another agent (explorer|planner|coder, never yourself). Returns its final text."
    }

    fn schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "agent": {"type": "string", "description": "Target agent: explorer | planner | coder (not yourself)"},
                "brief": {"type": "string", "description": "Task description / question for the sub-agent."}
            },
            "required": ["agent", "brief"]
        })
    }

    fn run(&self, _ctx: &ToolCtx, _input: &Value) -> Result<ToolResult, AgentError> {
        // Reached only if the runtime forgot to intercept; keep it honest.
        Ok(ToolResult::err("delegate unavailable here".to_string()))
    }
}
