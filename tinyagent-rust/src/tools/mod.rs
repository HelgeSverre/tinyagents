//! Tool registry. One `Tool` trait, one value per tool; each agent's toolset
//! is a subset, and the request's schemas are generated from the registry.

use serde_json::Value;

use crate::config::AgentKind;
use crate::session::Session;
use crate::types::{AgentError, ToolResult};

pub mod bash;
pub mod delegate;
pub mod grep;
pub mod history;
pub mod read;
pub mod tasks;
pub mod write;

pub struct ToolCtx<'a> {
    pub session: &'a Session,
    /// The agent whose loop is running — part of the contract even where a
    /// tool needs no specialization.
    #[allow(dead_code)]
    pub agent: AgentKind,
}

pub trait Tool: Sync {
    fn name(&self) -> &'static str;
    fn description(&self) -> &'static str;
    fn schema(&self) -> Value;
    /// `Err` aborts the turn (a provider/transport failure inside a delegate).
    fn run(&self, ctx: &ToolCtx, input: &Value) -> Result<ToolResult, AgentError>;
}

static BASH: bash::Bash = bash::Bash;
static GREP: grep::Grep = grep::Grep;
static READ: read::Read = read::Read;
static WRITE: write::Write = write::Write;
static HISTORY: history::ReadHistory = history::ReadHistory;
static TASK_CREATE: tasks::TaskCreate = tasks::TaskCreate;
static TASK_UPDATE: tasks::TaskUpdate = tasks::TaskUpdate;
static TASK_LIST: tasks::TaskList = tasks::TaskList;
static TASK_GET: tasks::TaskGetActive = tasks::TaskGetActive;
static DELEGATE: delegate::Delegate = delegate::Delegate;

pub type ToolSet = Vec<&'static dyn Tool>;

pub fn for_agent(kind: AgentKind) -> ToolSet {
    let names: &[&str] = match kind {
        AgentKind::Explorer => &["bash", "grep", "read", "read_history"],
        AgentKind::Planner => &[
            "grep",
            "read",
            "read_history",
            "task_create",
            "task_update",
            "task_list",
            "task_get_active",
            "delegate",
        ],
        AgentKind::Coder => &[
            "bash",
            "grep",
            "read",
            "write",
            "read_history",
            "task_create",
            "task_update",
            "task_list",
            "task_get_active",
            "delegate",
        ],
    };
    let all: [&'static dyn Tool; 10] = [
        &BASH,
        &GREP,
        &READ,
        &WRITE,
        &HISTORY,
        &TASK_CREATE,
        &TASK_UPDATE,
        &TASK_LIST,
        &TASK_GET,
        &DELEGATE,
    ];
    all.iter()
        .copied()
        .filter(|t| names.contains(&t.name()))
        .collect()
}

pub fn find<'a>(set: &'a [&'static dyn Tool], name: &str) -> Option<&'a dyn Tool> {
    set.iter().copied().find(|t| t.name() == name)
}

pub fn to_wire(set: &[&'static dyn Tool]) -> Vec<(String, String, Value)> {
    set.iter()
        .map(|t| {
            (
                t.name().to_string(),
                t.description().to_string(),
                t.schema(),
            )
        })
        .collect()
}

/// Render as a bullet list for the prompt templates' `{{tools}}`.
pub fn render_list(set: &[&'static dyn Tool]) -> String {
    set.iter()
        .map(|t| format!("- `{}` — {}", t.name(), t.description()))
        .collect::<Vec<_>>()
        .join("\n")
}

// ── small helpers shared by tools ───────────────────────────────────────────

pub fn bad_input(msg: &str) -> ToolResult {
    ToolResult::err(format!("bad input: {}", msg))
}

pub fn int_arg(input: &Value, key: &str) -> Option<i64> {
    input.get(key).and_then(Value::as_i64)
}

pub fn str_arg(input: &Value, key: &str) -> Option<String> {
    input.get(key).and_then(Value::as_str).map(str::to_string)
}
