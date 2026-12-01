use "collections"

actor Main
  new create(env: Env) =>
    let code = _run(env.args)
    Posix.term_restore()
    env.exitcode(code)

  fun _run(args: Array[String] val): I32 =>
    var flag_agent: (String | None) = None
    var flag_resume: (String | None) = None
    var flag_prompt: (String | None) = None
    var flag_debug_prompt: (String | None) = None

    var i: USize = 1
    while i < args.size() do
      let arg = try args(i)? else "" end
      match arg
      | "-h" | "--help" =>
        Posix.write_out(_usage())
        return 0
      | "--agent" =>
        i = i + 1
        try
          let v = args(i)?
          if (v != "coder") and (v != "planner") and (v != "explorer") then
            Posix.write_err("error: unknown agent '" + v + "' (expected coder, planner, or explorer)\n")
            return 2
          end
          flag_agent = v
        else
          Posix.write_err("error: --agent requires a value\n")
          return 2
        end
      | "--resume" =>
        i = i + 1
        try
          flag_resume = args(i)?
        else
          Posix.write_err("error: --resume requires a session id or 'last'\n")
          return 2
        end
      | "--prompt" =>
        i = i + 1
        try
          flag_prompt = args(i)?
        else
          Posix.write_err("error: --prompt requires a value\n")
          return 2
        end
      | "--debug-prompt" =>
        i = i + 1
        try
          flag_debug_prompt = args(i)?
        else
          Posix.write_err("error: --debug-prompt requires a value\n")
          return 2
        end
      else
        Posix.write_err("error: unknown argument: " + arg + "\n")
        return 2
      end
      i = i + 1
    end

    let cfg = match ConfigLoader.load()
      | let c: AppConfig => c
      | let err: String =>
        Posix.write_err("error: " + err + "\n")
        return 2
      end

    let sigint_was_ignored = Posix.sigint_init()

    // --debug-prompt mode
    match flag_debug_prompt
    | let dp: String =>
      match cfg.validate_keys()
      | let kerr: String =>
        Posix.write_err("error: " + kerr + "\n")
        return 2
      end
      let coder_cfg = cfg.for_agent("coder")
      let dummy_sess = Session.create_new(cfg.sessions_dir(), Posix.getcwd(), Posix.git_branch(), "coder", coder_cfg.model)
      let sys_prompt = PromptRenderer.render("coder", coder_cfg.model, dummy_sess, "")
      let tools = ToolRegistry.tools_for("coder")
      (let resp, let ok) = ProviderClient.debug_prompt(cfg, coder_cfg, sys_prompt, dp, tools)
      Posix.write_err(resp + "\n")
      return if ok then 0 else 1 end
    end

    // Load or create session
    var session: Session = match flag_resume
      | let rid: String =>
        match SessionLoader.load(cfg.sessions_dir(), rid)
        | let s: Session =>
          match flag_agent
          | let fa: String if fa != s.initial_agent =>
            Posix.write_err("error: --agent " + fa + " conflicts with resumed session agent " + s.initial_agent + "\n")
            return 2
          end
          if Posix.is_dir(s.initial_cwd) then
            Posix.chdir(s.initial_cwd)
          else
            Posix.write_err("warning: session cwd no longer exists: " + s.initial_cwd + "\n")
          end
          s
        | let err: String =>
          Posix.write_err("error: " + err + "\n")
          return 2
        end
      else
        let ag = match flag_agent | let a: String => a else "coder" end
        let ac = cfg.for_agent(ag)
        Session.create_new(cfg.sessions_dir(), Posix.getcwd(), Posix.git_branch(), ag, ac.model)
      end

    let active_agent = session.initial_agent
    let active_cfg = cfg.for_agent(active_agent)

    // --prompt headless mode
    match flag_prompt
    | let ptxt: String =>
      match cfg.validate_keys()
      | let kerr: String =>
        Posix.write_err("error: " + kerr + "\n")
        return 2
      end
      Posix.sigint_clear()
      session.log_user_message(cfg.sessions_dir(), active_agent, ptxt)
      let outcome = AgentLoop.run(cfg, session, active_agent, false)
      Posix.write_err("session: " + session.path + "\n")
      match outcome
      | let done: TurnDone if done.stop_reason == "end_turn" => return 0
      else return 1
      end
    end

    // Interactive REPL mode
    let is_tty = Posix.isatty(0) and Posix.isatty(1)
    if sigint_was_ignored and Posix.isatty(0) then
      Posix.write_err("warning: SIGINT was ignored at startup\n")
    end

    let status0 = TermFormat.status_line(
      Posix.getcwd(), cfg.home_dir, active_agent, active_cfg.model,
      session.last_used_tokens, cfg.context_window)
    Posix.write_out(status0 + "\n")

    match flag_resume
    | let _: String => SessionReplayer.replay(session)
    end

    if is_tty then
      Posix.term_save()
      _repl_tty(cfg, session, active_agent, active_cfg)
    else
      _repl_plain(cfg, session, active_agent, active_cfg)
    end

  fun _repl_tty(cfg: AppConfig, session: Session, agent: String, agent_cfg: AgentConfig): I32 =>
    let editor = LineEditor
    Posix.term_raw()
    var keys_checked = false

    while true do
      let status = TermFormat.status_line(
        Posix.getcwd(), cfg.home_dir, agent, agent_cfg.model,
        session.last_used_tokens, cfg.context_window)

      match editor.read_line(status)
      | EditorExit =>
        Posix.term_restore()
        return 0
      | let sub: EditorSubmit =>
        let line = sub.text
        if line.at("/", 0) then
          match _handle_command(line, true)
          | true =>
            Posix.term_restore()
            return 0
          end
          continue
        end
        if not keys_checked then
          match cfg.validate_keys()
          | let kerr: String =>
            Posix.term_restore()
            Posix.write_err("error: " + kerr + "\n")
            return 2
          end
          keys_checked = true
        end
        Posix.term_cooked_turn()
        Posix.sigint_clear()
        session.log_user_message(cfg.sessions_dir(), agent, line)
        AgentLoop.run(cfg, session, agent, false)
        let new_status = TermFormat.status_line(
          Posix.getcwd(), cfg.home_dir, agent, agent_cfg.model,
          session.last_used_tokens, cfg.context_window)
        Posix.write_out(new_status + "\n")
        Posix.term_raw()
      end
    end
    0

  fun _repl_plain(cfg: AppConfig, session: Session, agent: String, agent_cfg: AgentConfig): I32 =>
    var keys_checked = false
    while true do
      Posix.sigint_clear()
      match Posix.read_line_plain()
      | (None, _) => return 0
      | (let raw: String, _) =>
        let line = _trim_spaces(raw)
        if line.size() == 0 then continue end
        if line.at("/", 0) then
          match _handle_command(line, false)
          | true => return 0
          end
          continue
        end
        if not keys_checked then
          match cfg.validate_keys()
          | let kerr: String =>
            Posix.write_err("error: " + kerr + "\n")
            return 2
          end
          keys_checked = true
        end
        Posix.sigint_clear()
        session.log_user_message(cfg.sessions_dir(), agent, line)
        AgentLoop.run(cfg, session, agent, false)
        let new_status = TermFormat.status_line(
          Posix.getcwd(), cfg.home_dir, agent, agent_cfg.model,
          session.last_used_tokens, cfg.context_window)
        Posix.write_out(new_status + "\n")
      end
    end
    0

  fun _handle_command(cmd: String, raw_mode: Bool): Bool =>
    let nl = if raw_mode then "\r\n" else "\n" end
    match cmd
    | "/help" =>
      Posix.write_out("/help" + nl + "/exit" + nl + "/quit" + nl)
      false
    | "/exit" | "/quit" =>
      true
    else
      Posix.write_out("unknown command: " + cmd + "  (try /help)" + nl)
      false
    end

  fun _trim_spaces(s: String): String =>
    var a: USize = 0
    var b: USize = s.size()
    while (a < b) and (try s(a)? == ' ' else false end) do a = a + 1 end
    while (b > a) and (try s(b - 1)? == ' ' else false end) do b = b - 1 end
    s.substring(a.isize(), b.isize())

  fun _usage(): String =>
    "tinyagent-pony — minimal AI coding agent\n\n" +
    "Usage:\n" +
    "  tinyagent-pony [--agent coder|planner|explorer] [--resume <id|last>]\n" +
    "  tinyagent-pony --prompt <text> [--agent <kind>] [--resume <id|last>]\n" +
    "  tinyagent-pony --debug-prompt <text>\n" +
    "  tinyagent-pony --help\n"
