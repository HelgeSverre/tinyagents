local util = require("util")
local json = require("json")
local prompts = require("prompts")
local session_mod = require("session")
local term = require("term")
local tools = require("tools")
local provider = require("provider")
local agent = require("agent")

local DEFAULT_MODELS = {
  openai = {
    explorer = "gpt-6-luna",
    planner = "gpt-6-luna",
    coder = "gpt-6-luna",
  },
  anthropic = {
    explorer = "claude-haiku-5-5",
    planner = "claude-opus-5-5",
    coder = "claude-opus-5-5",
  },
}

local VALID_AGENTS = { explorer = true, planner = true, coder = true }
local VALID_PROVIDERS = { openai = true, anthropic = true }

local function usage_error(msg)
  term.write_err("error: " .. msg .. "\n")
  ta.exit(2)
end

local function print_help()
  term.write([[
tinyagent-lua — minimal single-binary AI coding agent (Lua 5.5)

Usage:
  tinyagent-lua [options]

Options:
  --agent <explorer|planner|coder>  Agent for this session (default: coder)
  --resume <id|last>                Resume an existing session
  --prompt <text>                   Run a single headless turn and exit
  --debug-prompt <text>             Send one non-streaming request and dump JSON to stderr
  -h, --help                        Show this help and exit
]])
end

local function parse_args(args)
  local opts = {
    agent = nil,
    resume = nil,
    prompt = nil,
    debug_prompt = nil,
    help = false,
  }
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "-h" or a == "--help" then
      opts.help = true
      i = i + 1
    elseif a == "--agent" then
      i = i + 1
      if i > #args then usage_error("--agent requires a value") end
      opts.agent = args[i]
      if not VALID_AGENTS[opts.agent] then
        usage_error("unknown agent: " .. opts.agent)
      end
      i = i + 1
    elseif a == "--resume" then
      i = i + 1
      if i > #args then usage_error("--resume requires a session id or 'last'") end
      opts.resume = args[i]
      i = i + 1
    elseif a == "--prompt" then
      i = i + 1
      if i > #args then usage_error("--prompt requires text") end
      opts.prompt = args[i]
      i = i + 1
    elseif a == "--debug-prompt" then
      i = i + 1
      if i > #args then usage_error("--debug-prompt requires text") end
      opts.debug_prompt = args[i]
      i = i + 1
    else
      usage_error("unknown flag: " .. a)
    end
  end
  return opts
end

local function resolve_config()
  local global_prov = util.env("TINYAGENT_PROVIDER")
  if global_prov and not VALID_PROVIDERS[global_prov] then
    usage_error("unknown provider in TINYAGENT_PROVIDER: " .. global_prov)
  end
  local global_model = util.env("TINYAGENT_MODEL")

  local agents = {}
  for _, kind in ipairs({ "explorer", "planner", "coder" }) do
    local upper = kind:upper()
    local p_var = "TINYAGENT_" .. upper .. "_PROVIDER"
    local p = util.env(p_var)
    if p and not VALID_PROVIDERS[p] then
      usage_error("unknown provider in " .. p_var .. ": " .. p)
    end
    local prov = p or global_prov or "openai"
    local m = util.env("TINYAGENT_" .. upper .. "_MODEL") or global_model or DEFAULT_MODELS[prov][kind]
    agents[kind] = { provider = prov, model = m }
  end

  local raw_effort = os.getenv("OPENAI_REASONING_EFFORT")
  local effort
  if raw_effort == nil then
    effort = "none"
  elseif raw_effort == "" then
    effort = nil
  else
    effort = raw_effort
  end

  local ctx_win = tonumber(util.env("TINYAGENT_CONTEXT_WINDOW")) or 1000000
  local idle_to = tonumber(util.env("TINYAGENT_IDLE_TIMEOUT")) or 120

  return {
    agents = agents,
    openai_api_key = util.env("OPENAI_API_KEY"),
    openai_base_url = util.env("OPENAI_BASE_URL") or "https://api.openai.com/v1",
    openai_reasoning_effort = effort,
    anthropic_api_key = util.env("ANTHROPIC_API_KEY"),
    anthropic_base_url = util.env("ANTHROPIC_BASE_URL") or "https://api.anthropic.com",
    context_window = math.floor(ctx_win),
    idle_timeout = math.floor(idle_to),
  }
end

local function validate_keys(cfg, only_provider)
  local needed = {}
  if only_provider then
    needed[only_provider] = true
  else
    for _, ac in pairs(cfg.agents) do
      needed[ac.provider] = true
    end
  end
  if needed.openai and not cfg.openai_api_key then
    usage_error("missing OPENAI_API_KEY")
  end
  if needed.anthropic and not cfg.anthropic_api_key then
    usage_error("missing ANTHROPIC_API_KEY")
  end
end

local function main()
  local opts = parse_args(ta.args)
  if opts.help then
    print_help()
    ta.exit(0)
  end

  local cfg = resolve_config()

  -- --debug-prompt
  if opts.debug_prompt ~= nil then
    local coder_cfg = cfg.agents.coder
    validate_keys(cfg, coder_cfg.provider)
    local gb = util.git_branch()
    local sys_prompt = prompts.render("coder", {
      pwd = ta.getcwd(),
      git_branch = gb or "no git branch",
      date = ta.today_iso(),
      model = coder_cfg.model,
      tools = tools.tools_markdown("coder"),
      task = "none",
      observations = "",
    })
    local ok, out = provider.debug_prompt({
      provider = coder_cfg.provider,
      model = coder_cfg.model,
      cfg = cfg,
      system_prompt = sys_prompt,
      tools = tools.tools_for("coder"),
      prompt_text = opts.debug_prompt,
    })
    if not ok then
      term.write_err("error: " .. tostring(out) .. "\n")
      ta.exit(1)
    end
    term.write_err(out .. "\n")
    ta.exit(0)
  end

  -- Install signal handlers
  local sigint_was_ignored = ta.install_signals()
  if sigint_was_ignored and ta.isatty(0) then
    term.write_err("warning: SIGINT was ignored by parent process\n")
  end

  -- Session setup (new or resumed)
  local session
  local active_agent
  if opts.resume then
    local s, err = session_mod.load(opts.resume)
    if not s then
      usage_error(err)
    end
    if opts.agent and opts.agent ~= s.agent then
      usage_error(string.format("--resume session agent is %s, cannot switch to %s", s.agent, opts.agent))
    end
    session = s
    active_agent = s.agent
    if s.cwd and #s.cwd > 0 then
      if ta.is_dir(s.cwd) then
        ta.chdir(s.cwd)
      else
        term.write_err("warning: session cwd no longer exists: " .. s.cwd .. "\n")
      end
    end
  else
    active_agent = opts.agent or "coder"
    local cwd = ta.getcwd()
    local gb = util.git_branch()
    session = session_mod.new(active_agent, cfg.agents[active_agent].model, cwd, gb)
  end

  -- --prompt (headless single turn)
  if opts.prompt ~= nil then
    validate_keys(cfg)
    ta.sigint_clear()
    session:ensure_started()
    session:append({
      type = "message",
      role = "user",
      agent = active_agent,
      content = json.array({ { type = "text", text = opts.prompt } }),
    })
    local res = agent.run_loop(active_agent, session, cfg, false)
    if res.status == "cancelled" then
      if not res.already_printed then term.print_cancelled() end
      term.write_err("session: " .. session.path .. "\n")
      ta.exit(1)
    elseif res.status == "error" then
      if not res.already_printed then term.print_error(res.error or "provider error") end
      term.write_err("session: " .. session.path .. "\n")
      ta.exit(1)
    elseif res.status ~= "end_turn" then
      term.write_err("session: " .. session.path .. "\n")
      ta.exit(1)
    end
    term.write_err("session: " .. session.path .. "\n")
    ta.exit(0)
  end

  -- Interactive REPL
  local is_tty = term.is_tty()
  local ed = term.new_editor()
  if is_tty then
    ta.term_save()
  end

  local active_model = cfg.agents[active_agent].model
  local function show_status()
    local used = session:last_usage(active_agent)
    term.print_status(ta.getcwd(), active_agent, active_model, used, cfg.context_window)
  end

  show_status()
  if opts.resume then
    tools.replay_session(session)
  end

  local keys_checked = false

  while true do
    local kind, line
    if is_tty then
      kind, line = term.read_line_tty(ed, show_status)
    else
      kind, line = term.read_line_plain()
    end

    if kind == "eof" then
      if is_tty then term.leave_raw_restore(ed) end
      ta.exit(0)
    end

    if not line or #line == 0 then
      -- Empty line: stay in loop, no status line
    elseif line:sub(1, 1) == "/" then
      -- Interactive command (never sent to model, no status line)
      if line == "/help" then
        term.write("/help\n/exit\n/quit\n")
      elseif line == "/exit" or line == "/quit" then
        if is_tty then term.leave_raw_restore(ed) end
        ta.exit(0)
      else
        term.write("unknown command: " .. line .. "  (try /help)\n")
      end
    else
      -- Turn: validate keys lazily before writing session file
      if not keys_checked then
        validate_keys(cfg)
        keys_checked = true
      end

      if is_tty then
        term.leave_raw_for_turn(ed)
      end
      ta.sigint_clear()

      session:ensure_started()
      session:append({
        type = "message",
        role = "user",
        agent = active_agent,
        content = json.array({ { type = "text", text = line } }),
      })

      local res = agent.run_loop(active_agent, session, cfg, false)
      if res.status == "cancelled" then
        if not res.already_printed then term.print_cancelled() end
      elseif res.status == "error" then
        if not res.already_printed then term.print_error(res.error or "provider error") end
      end

      show_status()
    end
  end
end

main()
