//! Per-agent specialization: provider + model + prompt template + toolset.

use crate::config::{self, AgentKind};
use crate::tools::{self, ToolSet};
use crate::util;

pub struct AgentSpec {
    pub kind: AgentKind,
    pub provider: config::Provider,
    pub model: String,
    pub template: &'static str,
    pub tools: ToolSet,
}

pub fn spec_for(kind: AgentKind) -> AgentSpec {
    let template = match kind {
        AgentKind::Explorer => include_str!("../prompts/explorer.md"),
        AgentKind::Planner => include_str!("../prompts/planner.md"),
        AgentKind::Coder => include_str!("../prompts/coder.md"),
    };
    AgentSpec {
        kind,
        provider: config::provider_for(kind).unwrap_or(config::Provider::OpenAi),
        model: config::model_for(kind),
        template,
        tools: tools::for_agent(kind),
    }
}

/// Render the system prompt by substituting template variables.
pub fn render_prompt(spec: &AgentSpec, cwd: &str, manifest: &str, task_md: &str) -> String {
    let branch = util::git_branch().unwrap_or_else(|| "no git branch".to_string());
    let tools_desc = tools::render_list(&spec.tools);
    let rendered = spec
        .template
        .replace("{{pwd}}", cwd)
        .replace("{{git_branch}}", &branch)
        .replace("{{date}}", &util::iso_now())
        .replace("{{model}}", &spec.model)
        .replace("{{tools}}", &tools_desc)
        .replace("{{task}}", task_md)
        .replace("{{observations}}", "");
    if manifest.is_empty() {
        rendered
    } else {
        format!("{}\n\n{}", rendered, manifest)
    }
}
