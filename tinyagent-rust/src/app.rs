//! Top-level app — CLI parsing and dispatch to the REPL / headless modes.
//! Exit codes (SPEC → Configuration): 0 success, 1 runtime failure,
//! 2 usage or configuration error.

use std::collections::HashMap;
use std::path::Path;

use serde_json::Value;

use crate::agent::{self, AgentSpec};
use crate::config::{self, AgentKind};
use crate::editor::{Editor, ReadResult};
use crate::provider;
use crate::runtime;
use crate::session::Session;
use crate::signal;
use crate::term;
use crate::types::{ContentBlock, Message, Request, Role, StopReason, ToolResult};
use crate::ui::{self, Callbacks, Ui};
use crate::util;

struct Args {
    agent: Option<AgentKind>,
    resume: Option<String>,
    cwd: Option<String>,
    prompt: Option<String>,
    debug_prompt: Option<String>,
    help: bool,
}

fn usage() -> &'static str {
    "tinyagent-rust — minimal AI coding agent

Usage: tinyagent-rust [options]

Options:
  --agent <explorer|planner|coder>   The session's agent (default: coder; fixed for its life)
  --resume <id|last>                 Resume a prior session (with --prompt: append one turn)
  --cwd <path>                       Working directory for a new session
  --prompt <text>                    Run one headless turn, print session path to stderr
  --debug-prompt <text>              One non-streaming request (coder); raw JSON to stderr
  -h, --help                         Show this help
"
}

fn quit(code: i32) -> ! {
    term::restore();
    std::process::exit(code);
}

fn die(msg: &str) -> ! {
    eprintln!("tinyagent: {}", msg);
    quit(2);
}

fn take(argv: &[String], i: &mut usize, flag: &str) -> String {
    *i += 1;
    argv.get(*i)
        .cloned()
        .unwrap_or_else(|| die(&format!("{} needs a value", flag)))
}

fn parse_args() -> Args {
    let mut a = Args {
        agent: None,
        resume: None,
        cwd: None,
        prompt: None,
        debug_prompt: None,
        help: false,
    };
    let argv: Vec<String> = std::env::args().skip(1).collect();
    let mut i = 0usize;
    while i < argv.len() {
        match argv[i].as_str() {
            "-h" | "--help" => a.help = true,
            "--agent" => {
                let v = take(&argv, &mut i, "--agent");
                a.agent = Some(
                    AgentKind::parse(&v).unwrap_or_else(|| die(&format!("unknown agent: {}", v))),
                );
            }
            "--resume" => a.resume = Some(take(&argv, &mut i, "--resume")),
            "--cwd" => a.cwd = Some(take(&argv, &mut i, "--cwd")),
            "--debug-prompt" => a.debug_prompt = Some(take(&argv, &mut i, "--debug-prompt")),
            "--prompt" => a.prompt = Some(take(&argv, &mut i, "--prompt")),
            other => die(&format!("unknown or incomplete argument: {}", other)),
        }
        i += 1;
    }
    a
}

fn cwd() -> String {
    std::env::current_dir()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_else(|_| ".".to_string())
}

fn check_keys_or_die() {
    if let Err(var) = config::check_keys() {
        eprintln!("tinyagent: {} is not set", var);
        quit(2);
    }
}

/// Everything a resumed session needs comes from the `.jsonl`.
fn resume_session(id: &str) -> Session {
    let id = if id == "last" {
        Session::find_last().unwrap_or_else(|| die("no session to resume"))
    } else {
        id.to_string()
    };
    match Session::resume(&id) {
        Some(s) => {
            if std::env::set_current_dir(&s.cwd).is_err() {
                eprintln!(
                    "tinyagent: session cwd {} is gone; staying in {}",
                    s.cwd,
                    cwd()
                );
            }
            s
        }
        None => die(&format!("no session {}", id)),
    }
}

/// One agent per session: a resumed session keeps its own agent, and naming a
/// different one is a usage error.
fn agent_for(args: &Args, resumed: Option<&Session>) -> AgentKind {
    match (&args.agent, resumed) {
        (Some(k), None) => *k,
        (None, None) => AgentKind::Coder,
        (requested, Some(s)) => match AgentKind::parse(&s.agent) {
            Some(k) => {
                if let Some(r) = requested {
                    if *r != k {
                        die(&format!(
                            "session {} runs the {} agent; --agent {} cannot change it",
                            s.id,
                            s.agent,
                            r.as_str()
                        ));
                    }
                }
                k
            }
            None => requested.unwrap_or(AgentKind::Coder),
        },
    }
}

fn debug_prompt(text: &str) -> ! {
    let spec = agent::spec_for(AgentKind::Coder);
    if let Err(var) = config::api_key(spec.provider) {
        eprintln!("tinyagent: {} is not set", var);
        quit(2);
    }
    let req = Request {
        system: agent::render_prompt(&spec, &cwd(), "", "none"),
        messages: vec![Message {
            role: Role::User,
            agent: AgentKind::Coder,
            content: vec![ContentBlock::Text(text.to_string())],
        }],
        tools: crate::tools::to_wire(&spec.tools),
        model: spec.model.clone(),
    };
    let resp = provider::create_once(spec.provider, &req, config::DEBUG_MAX_OUTPUT_TOKENS);
    eprintln!("{}", resp.body);
    match provider::error_message(spec.provider, &resp) {
        None => quit(0),
        Some(msg) => {
            eprintln!("tinyagent: {}", msg);
            quit(1)
        }
    }
}

fn headless(args: Args, text: &str) -> ! {
    check_keys_or_die();
    let resumed = args.resume.as_deref().map(resume_session);
    let kind = agent_for(&args, resumed.as_ref());
    let spec = agent::spec_for(kind);
    let session = match resumed {
        Some(s) => s,
        None => Session::create(&cwd(), kind, &spec.model),
    };
    eprintln!("session: {}", session.path.display());

    let mut ui = Ui::new();
    signal::reset();
    signal::set_in_flight(true);
    let outcome = runtime::user_turn(&session, &spec, text, &mut ui);
    signal::set_in_flight(false);

    match outcome {
        Ok(StopReason::EndTurn) => {
            ui.fresh_line();
            quit(0)
        }
        Ok(StopReason::Cancelled) => {
            let line = ui.cancelled_line();
            ui.line(&line);
            quit(1)
        }
        Ok(StopReason::LoopCap) => {
            let line = ui.error_line(&runtime::loop_cap_message());
            ui.line(&line);
            quit(1)
        }
        Ok(stop) => {
            ui.fresh_line();
            eprintln!("tinyagent: turn ended with {}", stop.as_str());
            quit(1)
        }
        Err(e) => {
            if !e.reported {
                let line = ui.error_line(&e.message);
                ui.line(&line);
            }
            quit(1)
        }
    }
}

/// Replay a resumed session in the transcript format.
fn replay(session: &Session, ui: &mut Ui) {
    let mut calls: HashMap<String, (String, Value)> = HashMap::new();
    for e in session.entries() {
        let ty = e.get("type").and_then(Value::as_str).unwrap_or("");
        match ty {
            "message" => {
                let agent = AgentKind::parse(&crate::types::str_field(&e, "agent"))
                    .unwrap_or(AgentKind::Coder);
                let text: String = crate::session::blocks_of(&e)
                    .iter()
                    .filter_map(|b| match b {
                        ContentBlock::Text(s) => Some(s.as_str()),
                        _ => None,
                    })
                    .collect();
                if crate::types::str_field(&e, "role") == "user" {
                    // A sub-agent's user message is its brief, already shown
                    // as the delegate line.
                    if crate::types::str_field(&e, "agent") == session.agent {
                        ui.fresh_line();
                        let prompt = ui.prompt();
                        ui.emit(&prompt);
                        ui.emit(&util::one_line(&text));
                        ui.emit("\n");
                    }
                } else {
                    ui.round_start(agent);
                    ui.text(&text);
                    if e.get("stop_reason").and_then(Value::as_str) == Some("cancelled") {
                        let line = ui.cancelled_line();
                        ui.line(&line);
                    }
                }
            }
            "tool_use" => {
                let name = crate::types::str_field(&e, "name");
                let input = e.get("input").cloned().unwrap_or(Value::Null);
                calls.insert(
                    crate::types::str_field(&e, "call_id"),
                    (name.clone(), input.clone()),
                );
                ui.tool_start(&name, &input);
            }
            "delegate_start" => ui.delegate_start(),
            "tool_result" => {
                let call_id = crate::types::str_field(&e, "call_id");
                if let Some((name, input)) = calls.get(&call_id) {
                    let result = ToolResult {
                        content: crate::types::str_field(&e, "content"),
                        is_error: e.get("is_error").and_then(Value::as_bool).unwrap_or(false),
                        truncated: false,
                        original_bytes: 0,
                    };
                    ui.tool_end(name, input, &result);
                }
            }
            _ => {}
        }
    }
    ui.fresh_line();
    ui.reset();
}

fn run_turn(
    session: &mut Option<Session>,
    spec: &AgentSpec,
    start_cwd: &str,
    text: &str,
    ui: &mut Ui,
) {
    // The key check runs before the session or the user message is written.
    check_keys_or_die();
    if session.is_none() {
        *session = Some(Session::create(start_cwd, spec.kind, &spec.model));
    }
    signal::reset();
    signal::set_in_flight(true);
    let outcome = runtime::user_turn(session.as_ref().unwrap(), spec, text, ui);
    signal::set_in_flight(false);

    match outcome {
        Ok(StopReason::Cancelled) => {
            let line = ui.cancelled_line();
            ui.line(&line);
        }
        Ok(StopReason::EndTurn) | Ok(StopReason::ToolUse) => ui.fresh_line(),
        Ok(StopReason::LoopCap) => {
            let line = ui.error_line(&runtime::loop_cap_message());
            ui.line(&line);
        }
        Ok(stop) => {
            ui.fresh_line();
            eprintln!("tinyagent: turn ended with {}", stop.as_str());
        }
        Err(e) => {
            if !e.reported {
                let line = ui.error_line(&e.message);
                ui.line(&line);
            }
        }
    }
}

fn plain_read(ui: &mut Ui) -> Option<String> {
    let prompt = ui.prompt();
    ui.emit(&prompt);
    let mut buf = String::new();
    match std::io::stdin().read_line(&mut buf) {
        Ok(0) => None,
        Ok(_) => {
            let line = buf.strip_suffix('\n').unwrap_or(&buf);
            let line = line.strip_suffix('\r').unwrap_or(line);
            ui.emit(line);
            ui.emit("\n");
            Some(line.trim().to_string())
        }
        Err(_) => None,
    }
}

fn interactive(args: Args) -> ! {
    let resumed = args.resume.as_deref().map(resume_session);
    let kind = agent_for(&args, resumed.as_ref());
    let spec = agent::spec_for(kind);
    let start_cwd = cwd();
    let mut ui = Ui::new();
    let color = ui.color();
    let mut session = resumed;

    let initial = {
        let usage = session
            .as_ref()
            .map(|s| s.last_usage(kind))
            .unwrap_or_default();
        ui::status_line(color, &start_cwd, kind, &spec.model, usage)
    };
    ui.line(&initial);
    if let Some(s) = session.as_ref() {
        replay(s, &mut ui);
    }

    let use_editor = term::is_tty(term::STDIN) && term::is_tty(term::STDOUT);
    let mut editor = Editor::new(ui.prompt());

    loop {
        let read = if use_editor {
            let result = {
                let status = || {
                    let usage = session
                        .as_ref()
                        .map(|s| s.last_usage(kind))
                        .unwrap_or_default();
                    ui::status_line(color, &start_cwd, kind, &spec.model, usage)
                };
                editor.read_line(&status)
            };
            match result {
                ReadResult::Line(t) => Some(t),
                ReadResult::Eof => {
                    ui.emit("\n");
                    quit(0)
                }
            }
        } else {
            plain_read(&mut ui)
        };

        let Some(input) = read else {
            ui.emit("\n");
            quit(0);
        };

        match input.as_str() {
            "" => {}
            "/exit" | "/quit" => quit(0),
            "/help" => ui.emit("/help\n/exit\n/quit\n"),
            cmd if cmd.starts_with('/') => {
                ui.emit_str(format!("unknown command: {}  (try /help)\n", cmd));
            }
            text => {
                run_turn(&mut session, &spec, &start_cwd, text, &mut ui);
                let usage = session
                    .as_ref()
                    .map(|s| s.last_usage(kind))
                    .unwrap_or_default();
                let line = ui::status_line(color, &start_cwd, kind, &spec.model, usage);
                ui.line(&line);
            }
        }
    }
}

pub fn main() {
    term::install_guards();
    signal::install();

    let args = parse_args();
    if args.help {
        print!("{}", usage());
        quit(0);
    }
    if let Err(e) = config::validate() {
        die(&format!(
            "unknown provider {:?} in {} (expected openai or anthropic)",
            e.value, e.var
        ));
    }
    if let Some(dir) = &args.cwd {
        if let Err(e) = std::env::set_current_dir(Path::new(dir)) {
            die(&format!("--cwd: {}", e));
        }
    }

    match (args.debug_prompt.clone(), args.prompt.clone()) {
        (Some(text), _) => debug_prompt(&text),
        (None, Some(text)) => headless(args, &text),
        (None, None) => interactive(args),
    }
}
