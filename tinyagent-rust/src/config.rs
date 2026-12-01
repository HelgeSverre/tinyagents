//! Configuration — everything comes from the environment (SPEC → Providers).

use crate::util::env_nonempty;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum AgentKind {
    Explorer,
    Planner,
    Coder,
}

impl AgentKind {
    pub fn as_str(self) -> &'static str {
        match self {
            AgentKind::Explorer => "explorer",
            AgentKind::Planner => "planner",
            AgentKind::Coder => "coder",
        }
    }

    pub fn parse(s: &str) -> Option<AgentKind> {
        match s {
            "explorer" => Some(AgentKind::Explorer),
            "planner" => Some(AgentKind::Planner),
            "coder" => Some(AgentKind::Coder),
            _ => None,
        }
    }

    pub fn all() -> [AgentKind; 3] {
        [AgentKind::Explorer, AgentKind::Planner, AgentKind::Coder]
    }

    fn env_suffix(self) -> &'static str {
        match self {
            AgentKind::Explorer => "EXPLORER",
            AgentKind::Planner => "PLANNER",
            AgentKind::Coder => "CODER",
        }
    }
}

/// The two wire formats. Anything else is reached by pointing a base URL at
/// one of them.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Provider {
    OpenAi,
    Anthropic,
}

impl Provider {
    pub fn as_str(self) -> &'static str {
        match self {
            Provider::OpenAi => "openai",
            Provider::Anthropic => "anthropic",
        }
    }
}

pub struct ConfigError {
    pub var: String,
    pub value: String,
}

/// `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` → `openai`.
pub fn provider_for(kind: AgentKind) -> Result<Provider, ConfigError> {
    let agent_var = format!("TINYAGENT_{}_PROVIDER", kind.env_suffix());
    match env_nonempty(&agent_var) {
        Some(v) => provider_from(&agent_var, &v),
        None => match env_nonempty("TINYAGENT_PROVIDER") {
            Some(v) => provider_from("TINYAGENT_PROVIDER", &v),
            None => Ok(Provider::OpenAi),
        },
    }
}

fn provider_from(var: &str, value: &str) -> Result<Provider, ConfigError> {
    match value {
        "openai" => Ok(Provider::OpenAi),
        "anthropic" => Ok(Provider::Anthropic),
        _ => Err(ConfigError {
            var: var.to_string(),
            value: value.to_string(),
        }),
    }
}

pub fn default_model(provider: Provider, kind: AgentKind) -> &'static str {
    match (provider, kind) {
        (Provider::OpenAi, _) => "gpt-6-luna",
        (Provider::Anthropic, AgentKind::Explorer) => "claude-haiku-5-5",
        (Provider::Anthropic, _) => "claude-opus-5-5",
    }
}

/// `TINYAGENT_<AGENT>_MODEL` → `TINYAGENT_MODEL` → the provider's default.
pub fn model_for(kind: AgentKind) -> String {
    let agent_var = format!("TINYAGENT_{}_MODEL", kind.env_suffix());
    if let Some(m) = env_nonempty(&agent_var).or_else(|| env_nonempty("TINYAGENT_MODEL")) {
        return m;
    }
    let provider = provider_for(kind).unwrap_or(Provider::OpenAi);
    default_model(provider, kind).to_string()
}

/// Fail at startup on a typo'd provider, not halfway through a delegate.
pub fn validate() -> Result<(), ConfigError> {
    for k in AgentKind::all() {
        provider_for(k)?;
    }
    Ok(())
}

pub fn base_url(provider: Provider) -> String {
    let (var, default) = match provider {
        Provider::OpenAi => ("OPENAI_BASE_URL", "https://api.openai.com/v1"),
        Provider::Anthropic => ("ANTHROPIC_BASE_URL", "https://api.anthropic.com"),
    };
    let url = env_nonempty(var).unwrap_or_else(|| default.to_string());
    url.strip_suffix('/').map(str::to_string).unwrap_or(url)
}

pub fn key_var(provider: Provider) -> &'static str {
    match provider {
        Provider::OpenAi => "OPENAI_API_KEY",
        Provider::Anthropic => "ANTHROPIC_API_KEY",
    }
}

pub fn api_key(provider: Provider) -> Result<String, String> {
    let var = key_var(provider);
    env_nonempty(var).ok_or_else(|| var.to_string())
}

/// Check every provider any agent resolves to, before the first request.
pub fn check_keys() -> Result<(), String> {
    let mut seen: Vec<Provider> = Vec::new();
    for k in AgentKind::all() {
        let p = provider_for(k).map_err(|e| e.var)?;
        if !seen.contains(&p) {
            seen.push(p);
        }
    }
    for p in seen {
        api_key(p)?;
    }
    Ok(())
}

pub const ANTHROPIC_VERSION: &str = "2023-06-01";

/// Unset → `none` (required for function tools on OpenAI reasoning models);
/// set to empty → omit the field.
pub fn reasoning_effort() -> Option<String> {
    match std::env::var("OPENAI_REASONING_EFFORT") {
        Err(_) => Some("none".to_string()),
        Ok(v) if v.is_empty() => None,
        Ok(v) => Some(v),
    }
}

pub const MAX_OUTPUT_TOKENS: u32 = 32_000;
pub const DEBUG_MAX_OUTPUT_TOKENS: u32 = 1024;

pub fn context_window() -> u64 {
    env_nonempty("TINYAGENT_CONTEXT_WINDOW")
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|n| *n > 0)
        .unwrap_or(1_000_000)
}

/// 30% of the context window for the safe buffer.
pub fn safe_buffer_budget() -> u64 {
    (context_window() as f64 * 0.30) as u64
}

pub const CONNECT_TIMEOUT_S: u32 = 30;

pub fn idle_timeout() -> u64 {
    env_nonempty("TINYAGENT_IDLE_TIMEOUT")
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|n| *n > 0)
        .unwrap_or(120)
}
