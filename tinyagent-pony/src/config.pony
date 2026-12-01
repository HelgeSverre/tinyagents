use "collections"

class val AgentConfig
  let kind: String
  let provider: String
  let model: String

  new val create(kind': String, provider': String, model': String) =>
    kind = kind'
    provider = provider'
    model = model'

class val AppConfig
  let explorer: AgentConfig
  let planner: AgentConfig
  let coder: AgentConfig
  let openai_base_url: String
  let anthropic_base_url: String
  let openai_reasoning_effort: (String | None)
  let context_window: U64
  let idle_timeout_s: I64
  let safe_buffer_budget: U64
  let home_dir: String

  new val create(
    explorer': AgentConfig,
    planner': AgentConfig,
    coder': AgentConfig,
    openai_base_url': String,
    anthropic_base_url': String,
    openai_reasoning_effort': (String | None),
    context_window': U64,
    idle_timeout_s': I64,
    safe_buffer_budget': U64,
    home_dir': String)
  =>
    explorer = explorer'
    planner = planner'
    coder = coder'
    openai_base_url = openai_base_url'
    anthropic_base_url = anthropic_base_url'
    openai_reasoning_effort = openai_reasoning_effort'
    context_window = context_window'
    idle_timeout_s = idle_timeout_s'
    safe_buffer_budget = safe_buffer_budget'
    home_dir = home_dir'

  fun for_agent(kind: String): AgentConfig =>
    match kind
    | "explorer" => explorer
    | "planner" => planner
    else coder
    end

  fun validate_keys(): (String | None) =>
    var need_openai = false
    var need_anthropic = false
    for ac in [explorer; planner; coder].values() do
      if ac.provider == "openai" then need_openai = true
      elseif ac.provider == "anthropic" then need_anthropic = true
      end
    end
    if need_openai then
      match Posix.getenv_nonempty("OPENAI_API_KEY")
      | None => return "missing OPENAI_API_KEY"
      end
    end
    if need_anthropic then
      match Posix.getenv_nonempty("ANTHROPIC_API_KEY")
      | None => return "missing ANTHROPIC_API_KEY"
      end
    end
    None

  fun api_key_for(provider: String): String =>
    if provider == "anthropic" then
      match Posix.getenv_nonempty("ANTHROPIC_API_KEY")
      | let s: String => s
      else ""
      end
    else
      match Posix.getenv_nonempty("OPENAI_API_KEY")
      | let s: String => s
      else ""
      end
    end

  fun sessions_dir(): String =>
    home_dir + "/.tinyagent/sessions"

primitive ConfigLoader
  fun load(): (AppConfig | String) =>
    let exp = match _resolve_agent("explorer", "EXPLORER")
      | let ac: AgentConfig => ac
      | let err: String => return err
      end
    let pln = match _resolve_agent("planner", "PLANNER")
      | let ac: AgentConfig => ac
      | let err: String => return err
      end
    let cod = match _resolve_agent("coder", "CODER")
      | let ac: AgentConfig => ac
      | let err: String => return err
      end

    let openai_url = _strip_one_slash(
      match Posix.getenv_nonempty("OPENAI_BASE_URL")
      | let s: String => s
      else "https://api.openai.com/v1"
      end)
    let anthropic_url = _strip_one_slash(
      match Posix.getenv_nonempty("ANTHROPIC_BASE_URL")
      | let s: String => s
      else "https://api.anthropic.com"
      end)

    let reasoning: (String | None) = match Posix.getenv("OPENAI_REASONING_EFFORT")
      | None => "none"
      | let s: String =>
        if s.size() == 0 then None else s end
      end

    let ctx_win: U64 = match Posix.getenv_nonempty("TINYAGENT_CONTEXT_WINDOW")
      | let s: String => try s.u64()? else 1_000_000 end
      else 1_000_000
      end

    let idle_s: I64 = match Posix.getenv_nonempty("TINYAGENT_IDLE_TIMEOUT")
      | let s: String => try s.i64()? else 120 end
      else 120
      end

    let budget: U64 = (ctx_win * 30) / 100
    AppConfig(exp, pln, cod, openai_url, anthropic_url, reasoning, ctx_win, idle_s, budget, Posix.home_dir())

  fun _resolve_agent(kind: String, upper: String): (AgentConfig | String) =>
    let p_var: String = "TINYAGENT_" + upper + "_PROVIDER"
    (let provider, let source_var) = match Posix.getenv_nonempty(p_var)
      | let s: String => (s, p_var)
      else
        match Posix.getenv_nonempty("TINYAGENT_PROVIDER")
        | let s: String => (s, "TINYAGENT_PROVIDER")
        else ("openai", "")
        end
      end
    if (provider != "openai") and (provider != "anthropic") then
      return "unknown provider '" + provider + "' in " + source_var
    end

    let m_var: String = "TINYAGENT_" + upper + "_MODEL"
    let model = match Posix.getenv_nonempty(m_var)
      | let s: String => s
      else
        match Posix.getenv_nonempty("TINYAGENT_MODEL")
        | let s: String => s
        else _default_model(provider, kind)
        end
      end
    AgentConfig(kind, provider, model)

  fun _default_model(provider: String, kind: String): String =>
    if provider == "anthropic" then
      if kind == "explorer" then "claude-haiku-5-5" else "claude-opus-5-5" end
    else
      "gpt-6-luna"
    end

  fun _strip_one_slash(s: String): String =>
    if (s.size() > 0) and (try s(s.size() - 1)? == '/' else false end) then
      s.substring(0, (s.size() - 1).isize())
    else
      s
    end
