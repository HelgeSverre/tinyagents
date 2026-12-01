use "collections"
use json = "json"

class val TurnDone
  let text: String
  let stop_reason: String
  new val create(text': String, stop_reason': String) =>
    text = text'
    stop_reason = stop_reason'

primitive TurnCancelled
primitive TurnLoopCap

class val TurnError
  let message: String
  new val create(message': String) => message = message'

type TurnOutcome is (TurnDone | TurnCancelled | TurnLoopCap | TurnError)

class AgentTextSink is TextSink
  let _agent: String
  var started: Bool = false
  var ended_with_nl: Bool = false

  new create(agent': String) =>
    _agent = agent'

  fun ref on_text(chunk: String) =>
    if chunk.size() == 0 then return end
    if not started then
      Posix.write_out(TermFormat.agent_prefix(_agent))
      started = true
    end
    Posix.write_out(chunk)
    ended_with_nl = try chunk(chunk.size() - 1)? == '\n' else false end

  fun ref finish_line() =>
    if started and (not ended_with_nl) then
      Posix.write_out("\n")
      ended_with_nl = true
    end

primitive PromptRenderer
  fun render(agent: String, model: String, session: Session box, manifest: String): String =>
    let tmpl: String = match agent
      | "explorer" => PromptsEmbedded.explorer()
      | "planner" => PromptsEmbedded.planner()
      else PromptsEmbedded.coder()
      end
    let cwd = Posix.getcwd()
    let branch = match Posix.git_branch()
      | let b: String => b
      else "no git branch"
      end
    let date = Posix.now_date()
    let tools_md = ToolRegistry.format_tools_markdown(agent)
    let task_md = match TaskStore.render_markdown(session)
      | let t: String => t
      else "none"
      end

    var s = tmpl.clone()
    s.replace("{{pwd}}", cwd)
    s.replace("{{git_branch}}", branch)
    s.replace("{{date}}", date)
    s.replace("{{model}}", model)
    s.replace("{{tools}}", tools_md)
    s.replace("{{task}}", task_md)
    s.replace("{{observations}}", "")
    let rendered: String = consume s
    if manifest.size() > 0 then
      rendered + "\n\n" + manifest
    else
      rendered
    end

primitive AgentLoop
  fun run(cfg: AppConfig, session: Session, agent: String, is_subagent: Bool = false): TurnOutcome =>
    let agent_cfg = cfg.for_agent(agent)
    let tools = ToolRegistry.tools_for(agent)
    let sessions_dir = cfg.sessions_dir()
    var round: USize = 0

    while round < 50 do
      round = round + 1
      (let turns, let manifest) = session.build_request(agent, cfg.safe_buffer_budget)
      let system_prompt = PromptRenderer.render(agent, agent_cfg.model, session, manifest)
      let sink = AgentTextSink(agent)

      match ProviderClient.stream_turn(cfg, agent_cfg, system_prompt, turns, tools, sink)
      | let canc: ProviderCancelled =>
        sink.finish_line()
        if canc.partial_text.size() > 0 then
          let content = json.JSONArray.push(
            json.JSONObject.update("type", "text").update("text", canc.partial_text))
          session.log_assistant_message(sessions_dir, agent, content, "cancelled", 0, 0, 0, false)
        end
        if not is_subagent then
          Posix.write_out(TermFormat.cancelled_line())
        end
        return TurnCancelled
      | let err: ProviderError =>
        sink.finish_line()
        if not is_subagent then
          Posix.write_out(TermFormat.error_line(err.message))
        end
        return TurnError(err.message)
      | let ok: ProviderSuccess =>
        sink.finish_line()
        var content = json.JSONArray
        if ok.text.size() > 0 then
          content = content.push(json.JSONObject.update("type", "text").update("text", ok.text))
        end
        for tc in ok.tool_calls.values() do
          content = content.push(json.JSONObject
            .update("type", "tool_use")
            .update("id", tc.id)
            .update("name", tc.name)
            .update("input", tc.input))
        end
        session.log_assistant_message(
          sessions_dir, agent, content, ok.stop_reason,
          ok.in_tokens, ok.out_tokens, ok.cache_read, true)

        if not is_subagent then
          session.last_used_tokens = ok.in_tokens + ok.out_tokens
        end

        if ok.tool_calls.size() == 0 then
          return TurnDone(ok.text, ok.stop_reason)
        end

        // Execute all tool calls sequentially
        for tc in ok.tool_calls.values() do
          if tc.name == "delegate" then
            let target = JHelp.str(tc.input, "agent")
            let brief = JHelp.str(tc.input, "brief")
            Posix.write_out(TermFormat.delegate_start_line(target, brief))
            session.log_tool_use(sessions_dir, agent, tc.id, tc.name, tc.input)

            if (target == agent) or ((target != "explorer") and (target != "planner")) then
              let emsg: String = if target == agent then
                "cannot delegate to self (" + agent + ")"
              else
                "unknown delegate agent: " + target
              end
              Posix.write_out(TermFormat.tool_result_line("error: " + emsg, true))
              session.log_tool_result(sessions_dir, agent, tc.id, true, emsg, false, emsg.size())
              continue
            end

            session.log_delegate_start(sessions_dir, agent, target, tc.id, brief)
            session.log_user_message(sessions_dir, target, brief)

            match run(cfg, session, target, true)
            | let sub_ok: TurnDone =>
              session.log_delegate_end(sessions_dir, agent, target, tc.id, sub_ok.text)
              let char_count = _rune_count(sub_ok.text)
              Posix.write_out(TermFormat.delegate_end_line(char_count))
              session.log_tool_result(sessions_dir, agent, tc.id, false, sub_ok.text, false, sub_ok.text.size())
            | TurnLoopCap =>
              let emsg: String = "sub-agent " + target + " stopped after 50 model round-trips"
              session.log_delegate_end(sessions_dir, agent, target, tc.id, emsg)
              Posix.write_out(TermFormat.delegate_error_line(emsg))
              session.log_tool_result(sessions_dir, agent, tc.id, true, emsg, false, emsg.size())
            | TurnCancelled =>
              Posix.write_out(TermFormat.delegate_cancelled_line())
              session.log_tool_result(sessions_dir, agent, tc.id, true, "[cancelled by user]", false, 19)
              return TurnCancelled
            | let sub_err: TurnError =>
              Posix.write_out(TermFormat.delegate_error_line(sub_err.message))
              session.log_tool_result(sessions_dir, agent, tc.id, true, sub_err.message, false, sub_err.message.size())
              return TurnError(sub_err.message)
            end
          else
            Posix.write_out(TermFormat.tool_call_line(tc.name, TermFormat.arg_summary(tc.name, tc.input)))
            session.log_tool_use(sessions_dir, agent, tc.id, tc.name, tc.input)
            let res = ToolRunner.run(tc.name, tc.input, session)
            let err_style = res.is_error and res.summary.at("error: ", 0)
            Posix.write_out(TermFormat.tool_result_line(res.summary, err_style))
            session.log_tool_result(
              sessions_dir, agent, tc.id, res.is_error, res.content, res.truncated, res.original_bytes)
            if res.cancelled then
              if not is_subagent then
                Posix.write_out(TermFormat.cancelled_line())
              end
              return TurnCancelled
            end
          end
        end
      end
    end

    if not is_subagent then
      Posix.write_out(TermFormat.error_line("stopped after 50 model round-trips"))
    end
    TurnLoopCap

  fun _rune_count(s: String): USize =>
    var n: USize = 0
    for _ in s.runes() do n = n + 1 end
    n

primitive SessionReplayer
  fun replay(session: Session box) =>
    // Replay earlier turns into scrollback in transcript format
    let tool_names = Map[String, String]
    for e in session.entries.values() do
      let typ = JHelp.str(e.obj, "type")
      if typ == "message" then
        let role = JHelp.str(e.obj, "role")
        let agent = JHelp.str(e.obj, "agent", session.initial_agent)
        let txt = recover iso String end
        for blk in JHelp.arr_of(e.obj, "content").values() do
          match blk
          | let bo: json.JSONObject =>
            if JHelp.str(bo, "type") == "text" then
              txt.append(JHelp.str(bo, "text"))
            end
          end
        end
        let txt_val: String = consume txt
        if (role == "user") and (agent == session.initial_agent) then
          Posix.write_out(TermFormat.prompt_str() + txt_val + "\n")
        elseif (role == "assistant") and (txt_val.size() > 0) then
          Posix.write_out(TermFormat.agent_prefix(agent) + txt_val)
          if try txt_val(txt_val.size() - 1)? != '\n' else false end then
            Posix.write_out("\n")
          end
        end
      elseif typ == "tool_use" then
        let name = JHelp.str(e.obj, "name")
        let cid = JHelp.str(e.obj, "call_id")
        let inp = JHelp.obj_of(e.obj, "input")
        tool_names(cid) = name
        if name != "delegate" then
          Posix.write_out(TermFormat.tool_call_line(name, TermFormat.arg_summary(name, inp)))
        end
      elseif typ == "tool_result" then
        let cid = JHelp.str(e.obj, "call_id")
        let name = try tool_names(cid)? else "" end
        if name != "delegate" then
          let is_err = JHelp.bool(e.obj, "is_error")
          let content = JHelp.str(e.obj, "content")
          let summary = if is_err then
            "error: " + TermFormat.first_line_80(content)
          elseif name == "read" then
            TermFormat.count_lines(content).string() + " lines"
          else
            "ok"
          end
          Posix.write_out(TermFormat.tool_result_line(summary, is_err))
        end
      elseif typ == "delegate_start" then
        Posix.write_out(TermFormat.delegate_start_line(
          JHelp.str(e.obj, "to"), JHelp.str(e.obj, "brief")))
      elseif typ == "delegate_end" then
        let sum = JHelp.str(e.obj, "summary")
        var n: USize = 0
        for _ in sum.runes() do n = n + 1 end
        Posix.write_out(TermFormat.delegate_end_line(n))
      end
    end
