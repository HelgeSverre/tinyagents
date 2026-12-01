//! Task lists — `sessions/<ulid>/tasks-<uuid>.json`. One active file at a
//! time; creating a new one moves the prior file, unchanged, to `archive/`.

use std::fs;
use std::path::PathBuf;
use std::time::SystemTime;

use serde_json::{json, Value};

use crate::types::{AgentError, ToolResult};
use crate::util;

use super::{bad_input, str_arg, Tool, ToolCtx};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Status {
    Pending,
    InProgress,
    Done,
    Skipped,
}

impl Status {
    fn as_str(self) -> &'static str {
        match self {
            Status::Pending => "pending",
            Status::InProgress => "in_progress",
            Status::Done => "done",
            Status::Skipped => "skipped",
        }
    }

    fn parse(s: &str) -> Option<Status> {
        match s {
            "pending" => Some(Status::Pending),
            "in_progress" => Some(Status::InProgress),
            "done" => Some(Status::Done),
            "skipped" => Some(Status::Skipped),
            _ => None,
        }
    }

    fn mark(self) -> &'static str {
        match self {
            Status::Pending => "[ ]",
            Status::InProgress => "[~]",
            Status::Done => "[x]",
            Status::Skipped => "[-]",
        }
    }
}

struct Item {
    id: String,
    status: Status,
    text: String,
}

struct Task {
    id: String,
    session_id: String,
    created_at: String,
    updated_at: String,
    title: String,
    items: Vec<Item>,
    file_path: PathBuf,
}

impl Task {
    fn to_json(&self) -> Value {
        json!({
            "id": self.id,
            "session_id": self.session_id,
            "created_at": self.created_at,
            "updated_at": self.updated_at,
            "title": self.title,
            "items": self.items.iter().map(|i| json!({
                "id": i.id, "status": i.status.as_str(), "text": i.text
            })).collect::<Vec<_>>(),
        })
    }

    fn from_json(file_path: PathBuf, v: &Value) -> Option<Task> {
        let g = |k: &str| -> String { crate::types::str_field(v, k) };
        let items = v
            .get("items")?
            .as_array()?
            .iter()
            .map(|it| Item {
                id: crate::types::str_field(it, "id"),
                status: Status::parse(&crate::types::str_field(it, "status"))
                    .unwrap_or(Status::Pending),
                text: crate::types::str_field(it, "text"),
            })
            .collect();
        Some(Task {
            id: g("id"),
            session_id: g("session_id"),
            created_at: g("created_at"),
            updated_at: g("updated_at"),
            title: g("title"),
            items,
            file_path,
        })
    }

    fn save(&self) -> std::io::Result<()> {
        let text = serde_json::to_string_pretty(&self.to_json()).unwrap_or_default() + "\n";
        util::write_file(&self.file_path, &text, 0o600, 0o700)
    }

    fn markdown(&self) -> String {
        let lines: Vec<String> = self
            .items
            .iter()
            .map(|i| format!("- {} {} {}", i.status.mark(), i.id, i.text))
            .collect();
        format!("## {}\n{}", self.title, lines.join("\n"))
    }
}

fn tasks_dir(session_id: &str) -> PathBuf {
    util::sessions_dir().join(session_id)
}

fn find_active(session_id: &str) -> Option<Task> {
    let dir = tasks_dir(session_id);
    let rd = fs::read_dir(&dir).ok()?;
    let mut candidates: Vec<(SystemTime, PathBuf)> = Vec::new();
    for e in rd.flatten() {
        let name = e.file_name().to_string_lossy().to_string();
        if name.starts_with("tasks-") && name.ends_with(".json") {
            let mtime = e
                .metadata()
                .and_then(|m| m.modified())
                .unwrap_or(SystemTime::UNIX_EPOCH);
            candidates.push((mtime, e.path()));
        }
    }
    candidates.sort_by(|a, b| b.0.cmp(&a.0));
    let (_, path) = candidates.first()?;
    let text = util::read_file(path).ok()?;
    let json: Value = serde_json::from_str(&text).ok()?;
    Task::from_json(path.clone(), &json)
}

fn create_task(session_id: &str, title: &str, items: &[String]) -> std::io::Result<Task> {
    // Archive the prior list, unchanged.
    if let Some(prior) = find_active(session_id) {
        let archive = tasks_dir(session_id).join("archive");
        util::mkdir_p(&archive, 0o700);
        if let Some(name) = prior.file_path.file_name() {
            let _ = fs::rename(&prior.file_path, archive.join(name));
        }
    }
    let id = util::uuid_v4();
    let now = util::iso_now();
    let dir = tasks_dir(session_id);
    util::mkdir_p(&dir, 0o700);
    let file_path = dir.join(format!("tasks-{}.json", id));
    let items = items
        .iter()
        .enumerate()
        .map(|(i, text)| Item {
            id: format!("t{}", i + 1),
            status: Status::Pending,
            text: text.clone(),
        })
        .collect();
    let task = Task {
        id,
        session_id: session_id.to_string(),
        created_at: now.clone(),
        updated_at: now,
        title: title.to_string(),
        items,
        file_path,
    };
    task.save()?;
    Ok(task)
}

// ── tools ───────────────────────────────────────────────────────────────────

fn create(ctx: &ToolCtx, input: &Value) -> ToolResult {
    let title = match str_arg(input, "title") {
        Some(t) => t,
        None => return bad_input("`title` must be a string"),
    };
    let items: Vec<String> = match input.get("items").and_then(Value::as_array) {
        Some(a) => a
            .iter()
            .map(|v| v.as_str().unwrap_or("").to_string())
            .collect(),
        None => return bad_input("`items` must be an array of strings"),
    };
    match create_task(&ctx.session.id, &title, &items) {
        Ok(t) => ToolResult::ok(format!(
            "task list created ({}, {} items)",
            t.id,
            t.items.len()
        )),
        Err(e) => ToolResult::err(format!("task_create failed: {}", e)),
    }
}

fn update(ctx: &ToolCtx, input: &Value) -> ToolResult {
    let id = match str_arg(input, "id") {
        Some(i) => i,
        None => return bad_input("`id` must be a string"),
    };
    let mut task = match find_active(&ctx.session.id) {
        Some(t) => t,
        None => return ToolResult::err("no active task list".to_string()),
    };
    let new_status = str_arg(input, "status").and_then(|s| Status::parse(&s));
    let new_text = str_arg(input, "text");
    let mut found = false;
    for item in task.items.iter_mut() {
        if item.id == id {
            found = true;
            if let Some(s) = new_status {
                item.status = s;
            }
            if let Some(t) = &new_text {
                item.text = t.clone();
            }
        }
    }
    if !found {
        return ToolResult::err(format!("no such item: {}", id));
    }
    task.updated_at = util::iso_now();
    match task.save() {
        Ok(()) => ToolResult::ok(format!("updated {}", id)),
        Err(e) => ToolResult::err(format!("task_update failed: {}", e)),
    }
}

fn list(ctx: &ToolCtx) -> ToolResult {
    match find_active(&ctx.session.id) {
        Some(t) => ToolResult::ok(t.markdown()),
        None => ToolResult::ok("no active task list".to_string()),
    }
}

fn get_active(ctx: &ToolCtx) -> ToolResult {
    match find_active(&ctx.session.id) {
        Some(t) => match util::read_file(&t.file_path) {
            Ok(text) => ToolResult::ok(text),
            Err(e) => ToolResult::err(e.to_string()),
        },
        None => ToolResult::ok("null".to_string()),
    }
}

/// The `{{task}}` substitution: the active list as markdown, or "none".
pub fn active_markdown(session_id: &str) -> String {
    match find_active(session_id) {
        Some(t) => t.markdown(),
        None => "none".to_string(),
    }
}

// ── registry values ─────────────────────────────────────────────────────────

pub struct TaskCreate;
pub struct TaskUpdate;
pub struct TaskList;
pub struct TaskGetActive;

impl Tool for TaskCreate {
    fn name(&self) -> &'static str {
        "task_create"
    }
    fn description(&self) -> &'static str {
        "Create a new task list for this session. Archives any prior list."
    }
    fn schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "title": {"type": "string"},
                "items": {"type": "array", "items": {"type": "string"}}
            },
            "required": ["title", "items"]
        })
    }
    fn run(&self, ctx: &ToolCtx, input: &Value) -> Result<ToolResult, AgentError> {
        Ok(create(ctx, input))
    }
}

impl Tool for TaskUpdate {
    fn name(&self) -> &'static str {
        "task_update"
    }
    fn description(&self) -> &'static str {
        "Update the status or text of a task item."
    }
    fn schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "id": {"type": "string", "description": "Item id like t1, t2 …"},
                "status": {"type": "string", "description": "pending|in_progress|done|skipped"},
                "text": {"type": "string", "description": "Optional: replace item text."}
            },
            "required": ["id"]
        })
    }
    fn run(&self, ctx: &ToolCtx, input: &Value) -> Result<ToolResult, AgentError> {
        Ok(update(ctx, input))
    }
}

impl Tool for TaskList {
    fn name(&self) -> &'static str {
        "task_list"
    }
    fn description(&self) -> &'static str {
        "Show the active task list as markdown."
    }
    fn schema(&self) -> Value {
        json!({"type": "object", "properties": {}})
    }
    fn run(&self, ctx: &ToolCtx, _input: &Value) -> Result<ToolResult, AgentError> {
        Ok(list(ctx))
    }
}

impl Tool for TaskGetActive {
    fn name(&self) -> &'static str {
        "task_get_active"
    }
    fn description(&self) -> &'static str {
        "Return the active task file's JSON verbatim, or null."
    }
    fn schema(&self) -> Value {
        json!({"type": "object", "properties": {}})
    }
    fn run(&self, ctx: &ToolCtx, _input: &Value) -> Result<ToolResult, AgentError> {
        Ok(get_active(ctx))
    }
}
