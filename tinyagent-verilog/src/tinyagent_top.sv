module tinyagent_top (
  input  logic clk,
  output logic done,
  output int   exit_code
);
  import pkg_dpi::*;
  import pkg_util::*;
  import pkg_json::*;
  import pkg_types::*;
  import pkg_term::*;
  import pkg_session::*;
  import pkg_tools::*;
  import pkg_provider::*;

  localparam int MAX_ROUND_TRIPS = 50;

  typedef enum logic [2:0] {
    S_BOOT          = 3'd0,
    S_DEBUG_PROMPT  = 3'd1,
    S_HEADLESS_TURN = 3'd2,
    S_REPL_INIT     = 3'd3,
    S_REPL_PROMPT   = 3'd4,
    S_REPL_TURN     = 3'd5,
    S_EXIT          = 3'd6
  } fsm_state_e;

  typedef struct {
    status_e status;
    string   final_text;
    string   error_msg;
  } turn_result_t;

  // Clocked FSM registers
  fsm_state_e   state;
  agent_e       active_agent;
  bit           agent_explicit;
  bit           has_resume;
  string        resume_spec;
  bit           has_prompt;
  string        prompt_text;
  bit           has_debug_prompt;
  string        debug_prompt_text;
  bit           show_help;
  bit           keys_checked;
  int           used_tokens;
  string        cwd;
  string        status_line;
  string        pending_input;

  config_c      cfg;
  session_c     sess;
  line_editor_c ed;

  initial begin
    state = S_BOOT;
    done = 1'b0;
    exit_code = 0;
  end

  // ── Helper functions ───────────────────────────────────────────────────────

  function automatic bit parse_cli(output string emsg);
    int argc, i;
    string a, v;
    agent_e ak;
    emsg = "";
    active_agent = AGENT_CODER;
    agent_explicit = 1'b0;
    has_resume = 1'b0; resume_spec = "";
    has_prompt = 1'b0; prompt_text = "";
    has_debug_prompt = 1'b0; debug_prompt_text = "";
    show_help = 1'b0;

    argc = dpi_argc();
    for (i = 1; i < argc; i++) begin
      a = dpi_argv(i);
      if (a == "-h" || a == "--help") show_help = 1'b1;
      else if (a == "--agent") begin
        if (i + 1 >= argc) begin emsg = "missing value for --agent"; return 1'b0; end
        i++; v = dpi_argv(i);
        if (!parse_agent_kind(v, ak)) begin emsg = {"unknown agent: ", v}; return 1'b0; end
        active_agent = ak; agent_explicit = 1'b1;
      end else if (a == "--resume") begin
        if (i + 1 >= argc) begin emsg = "missing value for --resume"; return 1'b0; end
        i++; resume_spec = dpi_argv(i); has_resume = 1'b1;
      end else if (a == "--prompt") begin
        if (i + 1 >= argc) begin emsg = "missing value for --prompt"; return 1'b0; end
        i++; prompt_text = dpi_argv(i); has_prompt = 1'b1;
      end else if (a == "--debug-prompt") begin
        if (i + 1 >= argc) begin emsg = "missing value for --debug-prompt"; return 1'b0; end
        i++; debug_prompt_text = dpi_argv(i); has_debug_prompt = 1'b1;
      end else begin
        emsg = {"unknown flag: ", a}; return 1'b0;
      end
    end
    return 1'b1;
  endfunction

  function automatic bit load_config(output string emsg);
    string gp, gm, ap, am, bu, pvar, mvar;
    bit has_gp, has_gm, has_ap, has_am, has_bu, has_k;
    provider_e gprov, prov;
    int k;
    agent_e ak;

    emsg = "";
    cfg = new();
    gprov = PROV_OPENAI;
    gp = env_non_empty("TINYAGENT_PROVIDER", has_gp);
    if (has_gp && !parse_provider_kind(gp, gprov)) begin
      emsg = {"unknown provider in TINYAGENT_PROVIDER: ", gp}; return 1'b0;
    end
    gm = env_non_empty("TINYAGENT_MODEL", has_gm);

    for (k = 0; k < 3; k++) begin
      ak = agent_e'(k);
      prov = gprov;
      pvar = {"TINYAGENT_", agent_env_upper(ak), "_PROVIDER"};
      ap = env_non_empty(pvar, has_ap);
      if (has_ap && !parse_provider_kind(ap, prov)) begin
        emsg = {"unknown provider in ", pvar, ": ", ap}; return 1'b0;
      end
      mvar = {"TINYAGENT_", agent_env_upper(ak), "_MODEL"};
      am = env_non_empty(mvar, has_am);
      cfg.agents[k].provider = prov;
      if (has_am)      cfg.agents[k].model = am;
      else if (has_gm) cfg.agents[k].model = gm;
      else             cfg.agents[k].model = default_model(prov, ak);
    end

    cfg.openai_api_key    = env_non_empty("OPENAI_API_KEY", has_k);
    cfg.anthropic_api_key = env_non_empty("ANTHROPIC_API_KEY", has_k);

    bu = env_non_empty("OPENAI_BASE_URL", has_bu);
    cfg.openai_base_url = has_bu ? strip_trailing_slash(bu) : "https://api.openai.com/v1";

    bu = env_non_empty("ANTHROPIC_BASE_URL", has_bu);
    cfg.anthropic_base_url = has_bu ? strip_trailing_slash(bu) : "https://api.anthropic.com";

    cfg.reasoning_effort = (dpi_env_is_set("OPENAI_REASONING_EFFORT") != 0)
      ? dpi_env_get("OPENAI_REASONING_EFFORT") : "none";

    cfg.context_window = parse_env_int("TINYAGENT_CONTEXT_WINDOW", 1000000);
    cfg.idle_timeout_s = parse_env_int("TINYAGENT_IDLE_TIMEOUT", 120);
    return 1'b1;
  endfunction

  function automatic bit validate_keys(output string emsg);
    bit need_o, need_a;
    int k;
    need_o = 1'b0; need_a = 1'b0;
    for (k = 0; k < 3; k++) begin
      if (cfg.agents[k].provider == PROV_OPENAI)    need_o = 1'b1;
      if (cfg.agents[k].provider == PROV_ANTHROPIC) need_a = 1'b1;
    end
    if (need_o && cfg.openai_api_key.len() == 0) begin
      emsg = "missing API key: OPENAI_API_KEY is not set"; return 1'b0;
    end
    if (need_a && cfg.anthropic_api_key.len() == 0) begin
      emsg = "missing API key: ANTHROPIC_API_KEY is not set"; return 1'b0;
    end
    emsg = ""; return 1'b1;
  endfunction

  function automatic bit detect_git_branch(output string out_branch);
    subproc_res_t sr;
    string s;
    dpi_argv_clear();
    dpi_argv_push("git");
    dpi_argv_push("rev-parse");
    dpi_argv_push("--abbrev-ref");
    dpi_argv_push("HEAD");
    sr = run_subproc_merged(5);
    if (sr.spawn_error || sr.timed_out || sr.exit_code != 0) begin out_branch = ""; return 1'b0; end
    s = trim_ws(sr.output_str);
    out_branch = s;
    return (s.len() > 0);
  endfunction

  // ── Agent loop + serial delegation ─────────────────────────────────────────

  function automatic turn_result_t run_agent_loop(input agent_e agent, input bit is_subagent);
    turn_result_t tres;
    string aname, last_text, manifest, task_md, sys_prompt, raw_args, stop_r, arg_sum, rsum;
    req_msg_c msgs[$];
    stream_res_c sres;
    log_entry_c ent, tu_e, tr_e;
    json_doc vdoc;
    tool_result_t tool_res, del_res;
    turn_result_t del_abort;
    bit err_style;
    int round, i;

    aname = agent_name(agent);
    last_text = "";
    tres = '{ST_OK, "", ""};

    for (round = 0; round < MAX_ROUND_TRIPS; round++) begin
      if (dpi_is_interrupted() != 0) begin tres.status = ST_CANCELLED; return tres; end

      sess.build_request(agent, cfg.context_window, msgs, manifest);
      task_md = get_active_task_md(sess);
      sys_prompt = render_system_prompt(agent, cfg.agents[agent].model, sess.cwd,
                                        sess.git_branch, sess.has_git_branch, task_md, manifest);

      sres = provider_stream(cfg, agent, sys_prompt, msgs);

      if (sres.status == ST_CANCELLED) begin
        if (sres.text.len() > 0) begin
          ent = new(ENT_MESSAGE);
          ent.role = "assistant"; ent.agent = aname; ent.stop_reason = "cancelled";
          ent.blocks.push_back('{BLK_TEXT, sres.text, "", "", "", 1'b0});
          sess.append_entry(ent);
        end
        if (!is_subagent) print_cancelled_line();
        tres.status = ST_CANCELLED;
        return tres;
      end

      if (sres.status == ST_IDLE_TIMEOUT || sres.status == ST_ERROR) begin
        if (!is_subagent) print_error_line(sres.error_msg);
        tres.status = ST_ERROR; tres.error_msg = sres.error_msg;
        return tres;
      end

      ent = new(ENT_MESSAGE);
      ent.role = "assistant"; ent.agent = aname; ent.usage = sres.usage;
      if (sres.text.len() > 0) begin
        ent.blocks.push_back('{BLK_TEXT, sres.text, "", "", "", 1'b0});
        last_text = sres.text;
      end
      for (i = 0; i < sres.calls.size(); i++) begin
        raw_args = trim_ws(sres.calls[i].args_str);
        if (raw_args.len() == 0) raw_args = "{}";
        vdoc = json_parse(raw_args);
        if (!vdoc.ok) raw_args = "{}";
        sres.calls[i].args_str = raw_args;
        ent.blocks.push_back('{BLK_TOOL_USE, "", sres.calls[i].call_id, sres.calls[i].name, raw_args, 1'b0});
      end

      stop_r = (sres.calls.size() > 0) ? "tool_use" : sres.stop_reason;
      ent.stop_reason = stop_r;
      if (ent.blocks.size() > 0) sess.append_entry(ent);

      if (sres.calls.size() == 0) begin
        tres.status = (stop_r == "max_tokens") ? ST_MAX_TOKENS : ST_OK;
        tres.final_text = last_text;
        return tres;
      end

      for (i = 0; i < sres.calls.size(); i++) begin
        raw_args = sres.calls[i].args_str;
        tu_e = new(ENT_TOOL_USE);
        tu_e.agent = aname; tu_e.call_id = sres.calls[i].call_id;
        tu_e.tool_name = sres.calls[i].name; tu_e.input_json = raw_args;
        sess.append_entry(tu_e);

        if (sres.calls[i].name == "delegate") begin
          execute_delegate(agent, sres.calls[i].call_id, raw_args, del_res, del_abort);
          if (del_abort.status == ST_CANCELLED) begin
            tr_e = new(ENT_TOOL_RESULT);
            tr_e.agent = aname; tr_e.call_id = sres.calls[i].call_id;
            tr_e.is_error = 1'b1; tr_e.result_content = "[cancelled by user]"; tr_e.original_bytes = 19;
            sess.append_entry(tr_e);
            if (!is_subagent) print_cancelled_line();
            tres.status = ST_CANCELLED; return tres;
          end
          if (del_abort.status == ST_ERROR) begin
            tres.status = ST_ERROR; tres.error_msg = del_abort.error_msg; return tres;
          end
          tr_e = new(ENT_TOOL_RESULT);
          tr_e.agent = aname; tr_e.call_id = sres.calls[i].call_id;
          tr_e.is_error = del_res.is_error; tr_e.result_content = del_res.content;
          tr_e.truncated = del_res.truncated; tr_e.original_bytes = del_res.original_bytes;
          sess.append_entry(tr_e);
          continue;
        end

        arg_sum = format_tool_arg_summary(sres.calls[i].name, raw_args);
        print_tool_call_line(sres.calls[i].name, arg_sum);

        tool_res = dispatch_tool(sess, agent, sres.calls[i].name, raw_args);
        format_tool_result_summary(sres.calls[i].name, tool_res, rsum, err_style);
        print_tool_result_line(rsum, err_style);

        tr_e = new(ENT_TOOL_RESULT);
        tr_e.agent = aname; tr_e.call_id = sres.calls[i].call_id;
        tr_e.is_error = tool_res.is_error; tr_e.result_content = tool_res.content;
        tr_e.truncated = tool_res.truncated; tr_e.original_bytes = tool_res.original_bytes;
        sess.append_entry(tr_e);

        if (tool_res.cancelled || dpi_is_interrupted() != 0) begin
          if (!is_subagent) print_cancelled_line();
          tres.status = ST_CANCELLED; return tres;
        end
      end
    end

    if (!is_subagent) print_error_line("stopped after 50 model round-trips");
    tres.status = ST_LOOP_CAP; tres.error_msg = "stopped after 50 model round-trips";
    return tres;
  endfunction

  function automatic void execute_delegate(
    input agent_e caller, input string call_id, input string input_json,
    output tool_result_t res, output turn_result_t abort_res
  );
    json_doc doc;
    string target_str, brief, msg, summary;
    agent_e target;
    bit ok;
    log_entry_c ds, uent, de;
    turn_result_t sub_res;

    res = '{"", 1'b0, 1'b0, 0, "", 1'b0};
    abort_res = '{ST_OK, "", ""};
    target_str = ""; brief = "";
    doc = json_parse(input_json);
    if (doc.ok) begin
      ok = doc.get_str(doc.root, "agent", target_str);
      ok = doc.get_str(doc.root, "brief", brief);
    end

    print_delegate_start_line(target_str, brief);

    if (!agent_allows_tool_name(caller, "delegate")) begin
      msg = {agent_name(caller), " cannot delegate"};
      print_tool_result_line({"error: ", msg}, 1'b1);
      res.content = msg; res.is_error = 1'b1; res.original_bytes = msg.len(); return;
    end
    if (!parse_agent_kind(target_str, target)) begin
      msg = {"unknown agent: ", target_str};
      print_tool_result_line({"error: ", msg}, 1'b1);
      res.content = msg; res.is_error = 1'b1; res.original_bytes = msg.len(); return;
    end
    if (target == caller) begin
      msg = {"cannot delegate to self (", target_str, ")"};
      print_tool_result_line({"error: ", msg}, 1'b1);
      res.content = msg; res.is_error = 1'b1; res.original_bytes = msg.len(); return;
    end
    if (target == AGENT_CODER) begin
      msg = "cannot delegate to coder (only explorer or planner)";
      print_tool_result_line({"error: ", msg}, 1'b1);
      res.content = msg; res.is_error = 1'b1; res.original_bytes = msg.len(); return;
    end

    ds = new(ENT_DELEGATE_START);
    ds.from_agent = agent_name(caller); ds.to_agent = target_str;
    ds.parent_call_id = call_id; ds.brief = brief;
    sess.append_entry(ds);

    uent = new(ENT_MESSAGE);
    uent.role = "user"; uent.agent = target_str;
    uent.blocks.push_back('{BLK_TEXT, brief, "", "", "", 1'b0});
    sess.append_entry(uent);

    sub_res = run_agent_loop(target, 1'b1);

    if (sub_res.status == ST_CANCELLED) begin
      print_delegate_cancelled_line();
      abort_res.status = ST_CANCELLED;
    end else if (sub_res.status == ST_ERROR) begin
      print_delegate_error_line(sub_res.error_msg);
      abort_res.status = ST_ERROR; abort_res.error_msg = sub_res.error_msg;
    end else if (sub_res.status == ST_LOOP_CAP) begin
      msg = "sub-agent stopped after 50 model round-trips";
      print_delegate_error_line(msg);
      res.content = msg; res.is_error = 1'b1; res.original_bytes = msg.len();
    end else begin
      summary = sub_res.final_text;
      de = new(ENT_DELEGATE_END);
      de.from_agent = agent_name(caller); de.to_agent = target_str;
      de.parent_call_id = call_id; de.summary = summary;
      sess.append_entry(de);
      print_delegate_end_line(summary.len());
      res.content = summary; res.is_error = 1'b0; res.original_bytes = summary.len();
    end
  endfunction

  // ── Clocked top-level FSM ──────────────────────────────────────────────────

  always @(posedge clk) begin
    string err_msg, branch, sys_prompt, raw_json, line, trimmed;
    bit has_branch, got_line;
    int was_ign, rc;
    log_entry_c uent;
    turn_result_t tres;

    case (state)
      S_BOOT: begin
        init_terminal_caps();
        if (!parse_cli(err_msg)) begin
          dpi_write_stderr({"error: ", err_msg, "\n"});
          exit_code <= 2; done <= 1'b1; state <= S_EXIT;
        end else if (show_help) begin
          dpi_write_stdout({
            "tinyagent-verilog — minimal AI coding agent (SystemVerilog / Verilator track)\n\n",
            "Usage:\n  tinyagent-verilog [options]\n\n",
            "Options:\n",
            "  --agent <coder|planner|explorer>  Select session agent (default: coder)\n",
            "  --resume <id|last>                Resume an existing session\n",
            "  --prompt <text>                   Run one headless turn and exit\n",
            "  --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr\n",
            "  -h, --help                        Show this help message\n"
          });
          exit_code <= 0; done <= 1'b1; state <= S_EXIT;
        end else if (!load_config(err_msg)) begin
          dpi_write_stderr({"error: ", err_msg, "\n"});
          exit_code <= 2; done <= 1'b1; state <= S_EXIT;
        end else begin
          was_ign = dpi_install_signals(g_stdin_tty ? 1 : 0);
          if (was_ign != 0)
            dpi_write_stderr("warning: SIGINT is ignored in this process; Ctrl-C will not interrupt turns\n");
          cwd = dpi_getcwd();

          if (has_debug_prompt) begin
            state <= S_DEBUG_PROMPT;
          end else begin
            if (has_resume) begin
              sess = session_load(resume_spec, err_msg);
              if (sess == null) begin
                dpi_write_stderr({"error: ", err_msg, "\n"});
                exit_code <= 2; done <= 1'b1; state <= S_EXIT;
              end else if (agent_explicit && active_agent != sess.root_agent) begin
                dpi_write_stderr({"error: --agent ", agent_name(active_agent),
                                  " conflicts with resumed session agent ", agent_name(sess.root_agent), "\n"});
                exit_code <= 2; done <= 1'b1; state <= S_EXIT;
              end else begin
                active_agent = sess.root_agent;
                if (sess.cwd.len() > 0) begin
                  if (dpi_is_dir(sess.cwd) != 0) begin rc = dpi_chdir(sess.cwd); cwd = sess.cwd; end
                  else begin
                    dpi_write_stderr({"warning: session directory no longer exists: ", sess.cwd, "\n"});
                    sess.cwd = cwd;
                  end
                end else sess.cwd = cwd;
                state <= has_prompt ? S_HEADLESS_TURN : S_REPL_INIT;
              end
            end else begin
              has_branch = detect_git_branch(branch);
              sess = new();
              sess.init_new(cwd, branch, has_branch, active_agent, cfg.agents[active_agent].model);
              state <= has_prompt ? S_HEADLESS_TURN : S_REPL_INIT;
            end
          end
        end
      end

      S_DEBUG_PROMPT: begin
        if (!validate_keys(err_msg)) begin
          dpi_write_stderr({"error: ", err_msg, "\n"});
          exit_code <= 2; done <= 1'b1; state <= S_EXIT;
        end else begin
          has_branch = detect_git_branch(branch);
          sys_prompt = render_system_prompt(AGENT_CODER, cfg.agents[AGENT_CODER].model, cwd,
                                            branch, has_branch, "none", "");
          if (!provider_debug_prompt(cfg, AGENT_CODER, sys_prompt, debug_prompt_text, raw_json, err_msg)) begin
            dpi_write_stderr({"error: ", err_msg, "\n"});
            exit_code <= 1; done <= 1'b1; state <= S_EXIT;
          end else begin
            dpi_write_stderr(raw_json);
            if (raw_json.len() == 0 || ubyte_at(raw_json, raw_json.len() - 1) != 10) dpi_write_stderr("\n");
            exit_code <= 0; done <= 1'b1; state <= S_EXIT;
          end
        end
      end

      S_HEADLESS_TURN: begin
        if (!validate_keys(err_msg)) begin
          dpi_write_stderr({"error: ", err_msg, "\n"});
          exit_code <= 2; done <= 1'b1; state <= S_EXIT;
        end else begin
          uent = new(ENT_MESSAGE);
          uent.role = "user"; uent.agent = agent_name(active_agent);
          uent.blocks.push_back('{BLK_TEXT, prompt_text, "", "", "", 1'b0});
          sess.append_entry(uent);

          dpi_clear_interrupted();
          tres = run_agent_loop(active_agent, 1'b0);
          dpi_write_stderr({"session: ", sess.path, "\n"});
          exit_code <= (tres.status == ST_OK) ? 0 : 1;
          done <= 1'b1;
          state <= S_EXIT;
        end
      end

      S_REPL_INIT: begin
        ed = new();
        keys_checked = 1'b0;
        used_tokens = sess.last_used_tokens(active_agent);
        status_line = format_status_line(cwd, active_agent, cfg.agents[active_agent].model,
                                         used_tokens, cfg.context_window);
        print_status_line(status_line);
        if (has_resume) session_replay_transcript(sess);
        state <= S_REPL_PROMPT;
      end

      S_REPL_PROMPT: begin
        dpi_clear_interrupted();
        got_line = ed.read_line(status_line, line);
        if (!got_line) begin
          dpi_term_restore_exact();
          exit_code <= 0; done <= 1'b1; state <= S_EXIT;
        end else begin
          trimmed = trim_spaces_only(line);
          if (trimmed.len() == 0) begin
            state <= S_REPL_PROMPT;
          end else begin
            ed.add_history(trimmed);
            if (starts_with(trimmed, "/")) begin
              if (trimmed == "/help") begin
                dpi_write_stdout("/help\n/exit\n/quit\n");
                state <= S_REPL_PROMPT;
              end else if (trimmed == "/exit" || trimmed == "/quit") begin
                dpi_term_restore_exact();
                exit_code <= 0; done <= 1'b1; state <= S_EXIT;
              end else begin
                dpi_write_stdout({"unknown command: ", trimmed, "  (try /help)\n"});
                state <= S_REPL_PROMPT;
              end
            end else if (!keys_checked && !validate_keys(err_msg)) begin
              dpi_term_restore_exact();
              dpi_write_stderr({"error: ", err_msg, "\n"});
              exit_code <= 2; done <= 1'b1; state <= S_EXIT;
            end else begin
              keys_checked = 1'b1;
              pending_input = trimmed;
              state <= S_REPL_TURN;
            end
          end
        end
      end

      S_REPL_TURN: begin
        dpi_term_enter_cooked_turn();
        uent = new(ENT_MESSAGE);
        uent.role = "user"; uent.agent = agent_name(active_agent);
        uent.blocks.push_back('{BLK_TEXT, pending_input, "", "", "", 1'b0});
        sess.append_entry(uent);

        dpi_clear_interrupted();
        tres = run_agent_loop(active_agent, 1'b0);
        if (tres.status != ST_CANCELLED)
          used_tokens = sess.last_used_tokens(active_agent);
        status_line = format_status_line(cwd, active_agent, cfg.agents[active_agent].model,
                                         used_tokens, cfg.context_window);
        print_status_line(status_line);
        state <= S_REPL_PROMPT;
      end

      S_EXIT: begin
        done <= 1'b1;
      end
      default: begin
        done <= 1'b1;
      end
    endcase
  end

endmodule
