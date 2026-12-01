package pkg_tools;
  import prompts_rom::*;
  import pkg_dpi::*;
  import pkg_util::*;
  import pkg_json::*;
  import pkg_types::*;
  import pkg_term::*;
  import pkg_session::*;

  localparam int MAX_TOOL_BYTES = 102400;
  localparam int MAX_TOOL_LINES = 2000;

  typedef struct {
    string name;
    string description;
    string input_schema;
  } tool_def_t;

  typedef struct {
    string output_str;
    int    exit_code;
    bit    timed_out;
    bit    cancelled;
    bit    spawn_error;
    string err_msg;
  } subproc_res_t;

  function automatic tool_def_t get_tool_def(input int idx);
    tool_def_t td;
    case (idx)
      0: begin
        td.name = "bash";
        td.description = "Run a shell command with bash -c. Returns stdout+stderr and exit status.";
        td.input_schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Shell command to execute\"},\"timeout_s\":{\"type\":\"integer\",\"description\":\"Timeout in seconds (default 120)\"}},\"required\":[\"command\"]}";
      end
      1: begin
        td.name = "grep";
        td.description = "Search files using ripgrep (rg), respecting .gitignore.";
        td.input_schema = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\",\"description\":\"Regex pattern to search for\"},\"path\":{\"type\":\"string\",\"description\":\"Optional file or directory path\"},\"glob\":{\"type\":\"string\",\"description\":\"Optional glob filter\"},\"case_insensitive\":{\"type\":\"boolean\",\"description\":\"Case-insensitive search\"}},\"required\":[\"pattern\"]}";
      end
      2: begin
        td.name = "read";
        td.description = "Read a text file with optional line offset and limit (default 2000 lines). Rejects binary files.";
        td.input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path to read\"},\"offset\":{\"type\":\"integer\",\"description\":\"Line offset to start reading from (0-based)\"},\"limit\":{\"type\":\"integer\",\"description\":\"Maximum number of lines to read (default 2000)\"}},\"required\":[\"path\"]}";
      end
      3: begin
        td.name = "write";
        td.description = "Write content to a file, creating parent directories and overwriting if it exists.";
        td.input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path to write\"},\"content\":{\"type\":\"string\",\"description\":\"Full file contents\"}},\"required\":[\"path\",\"content\"]}";
      end
      4: begin
        td.name = "read_history";
        td.description = "Read rendered summaries of earlier session log entries, or expand a single entry by index.";
        td.input_schema = "{\"type\":\"object\",\"properties\":{\"offset\":{\"type\":\"integer\",\"description\":\"0-based entry index to start scanning from (default 0)\"},\"limit\":{\"type\":\"integer\",\"description\":\"Max entries to return (default 20)\"},\"types\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Filter by entry types\"},\"role\":{\"type\":\"string\",\"description\":\"Filter message entries by role\"},\"query\":{\"type\":\"string\",\"description\":\"Case-insensitive substring filter\"},\"expand_index\":{\"type\":\"integer\",\"description\":\"Return full JSON of this single 0-based entry index\"}}}";
      end
      5: begin
        td.name = "task_create";
        td.description = "Create a new active task list for this session, archiving any existing active task list.";
        td.input_schema = "{\"type\":\"object\",\"properties\":{\"title\":{\"type\":\"string\",\"description\":\"Task list title\"},\"items\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Task item descriptions\"}},\"required\":[\"title\",\"items\"]}";
      end
      6: begin
        td.name = "task_update";
        td.description = "Update the status or text of an item in the active task list.";
        td.input_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\",\"description\":\"Task item id (e.g. t1)\"},\"status\":{\"type\":\"string\",\"enum\":[\"pending\",\"in_progress\",\"done\",\"skipped\"],\"description\":\"New status\"},\"text\":{\"type\":\"string\",\"description\":\"New text\"}},\"required\":[\"id\"]}";
      end
      7: begin
        td.name = "task_list";
        td.description = "Return the active task list formatted as markdown.";
        td.input_schema = "{\"type\":\"object\",\"properties\":{}}";
      end
      8: begin
        td.name = "task_get_active";
        td.description = "Return the active task list JSON verbatim, or null if none exists.";
        td.input_schema = "{\"type\":\"object\",\"properties\":{}}";
      end
      9: begin
        td.name = "delegate";
        td.description = "Delegate a task to a specialist sub-agent (explorer or planner) and return its final summary.";
        td.input_schema = "{\"type\":\"object\",\"properties\":{\"agent\":{\"type\":\"string\",\"enum\":[\"explorer\",\"planner\"],\"description\":\"Target specialist agent\"},\"brief\":{\"type\":\"string\",\"description\":\"Clear brief describing what the sub-agent should do\"}},\"required\":[\"agent\",\"brief\"]}";
      end
    endcase
    return td;
  endfunction

  function automatic bit agent_allows_tool_name(input agent_e agent, input string name);
    int i;
    tool_def_t td;
    for (i = 0; i < N_TOOLS; i++) begin
      td = get_tool_def(i);
      if (td.name == name) return TOOL_MASK[agent][i];
    end
    return 1'b0;
  endfunction

  function automatic string format_tools_markdown(input agent_e agent);
    string out;
    int i;
    bit first;
    tool_def_t td;
    out = ""; first = 1'b1;
    for (i = 0; i < N_TOOLS; i++) begin
      if (!TOOL_MASK[agent][i]) continue;
      td = get_tool_def(i);
      if (!first) out = {out, "\n"};
      first = 1'b0;
      out = {out, "- `", td.name, "`: ", td.description};
    end
    return out;
  endfunction

  function automatic string render_system_prompt(
    input agent_e agent, input string model, input string cwd,
    input string git_branch, input bit has_git, input string task_md, input string manifest
  );
    string s, branch_str, task_str;
    case (agent)
      AGENT_EXPLORER: s = PROMPT_EXPLORER;
      AGENT_PLANNER:  s = PROMPT_PLANNER;
      default:        s = PROMPT_CODER;
    endcase
    branch_str = (has_git && git_branch.len() > 0) ? git_branch : "no git branch";
    task_str   = (task_md.len() > 0) ? task_md : "none";

    s = replace_all(s, "{{pwd}}", cwd);
    s = replace_all(s, "{{git_branch}}", branch_str);
    s = replace_all(s, "{{date}}", today_iso());
    s = replace_all(s, "{{model}}", model);
    s = replace_all(s, "{{tools}}", format_tools_markdown(agent));
    s = replace_all(s, "{{task}}", task_str);
    s = replace_all(s, "{{observations}}", "");
    return (manifest.len() > 0) ? {s, "\n\n", manifest} : s;
  endfunction

  // ── Subprocess execution ───────────────────────────────────────────────────

  function automatic subproc_res_t run_subproc_merged(input int timeout_s);
    subproc_res_t res;
    int pid, out_fd, n;
    longint start_ms, limit_ms;
    string out_s;

    res = '{"", 0, 1'b0, 1'b0, 1'b0, ""};
    pid = dpi_spawn_merged(out_fd);
    if (pid < 0) begin
      res.spawn_error = 1'b1;
      res.err_msg = "failed to spawn subprocess";
      return res;
    end
    dpi_set_active_pgid(pid);
    start_ms = dpi_monotonic_ms();
    limit_ms = longint'(timeout_s) * 64'd1000;
    out_s = "";

    while (1) begin
      if (dpi_is_interrupted() != 0) begin
        dpi_kill_group_and_reap(pid, 500);
        dpi_set_active_pgid(0);
        dpi_close_fd(out_fd);
        res.output_str = out_s;
        res.cancelled = 1'b1;
        return res;
      end
      if (timeout_s > 0 && (dpi_monotonic_ms() - start_ms) >= limit_ms) begin
        dpi_kill_group_and_reap(pid, 2000);
        dpi_set_active_pgid(0);
        dpi_close_fd(out_fd);
        res.output_str = out_s;
        res.timed_out = 1'b1;
        return res;
      end

      n = dpi_poll_read(out_fd, 50);
      if (n == -2) begin
        dpi_kill_group_and_reap(pid, 500);
        dpi_set_active_pgid(0);
        dpi_close_fd(out_fd);
        res.output_str = out_s;
        res.cancelled = 1'b1;
        return res;
      end else if (n == -1) begin
        break;
      end else if (n > 0) begin
        if (out_s.len() < 16 * 1024 * 1024) out_s = {out_s, dpi_last_chunk()};
      end
    end

    dpi_set_active_pgid(0);
    dpi_close_fd(out_fd);
    res.exit_code = dpi_reap_child(pid);
    res.output_str = out_s;
    return res;
  endfunction

  function automatic void truncate_output(
    input string raw, output string text, output bit truncated, output int orig_bytes
  );
    int byte_lim, lines, cut, i;
    orig_bytes = raw.len();
    truncated = 1'b0;
    byte_lim = orig_bytes;
    if (byte_lim > MAX_TOOL_BYTES) begin
      byte_lim = MAX_TOOL_BYTES;
      truncated = 1'b1;
    end
    lines = 0; cut = byte_lim;
    for (i = 0; i < byte_lim; i++) begin
      if (ubyte_at(raw, i) == 10) begin
        lines++;
        if (lines >= MAX_TOOL_LINES) begin
          cut = i + 1;
          if (cut < orig_bytes) truncated = 1'b1;
          break;
        end
      end
    end
    if (truncated)
      text = {slice_str(raw, 0, cut - 1), $sformatf("\n[output truncated: %0d bytes total]", orig_bytes)};
    else
      text = raw;
  endfunction

  // ── Transcript summary formatters ──────────────────────────────────────────

  function automatic string format_tool_arg_summary(input string tool_name, input string input_json);
    json_doc doc;
    int r, ei, off, lim;
    string raw, pat, p, id, st;
    bit ok;

    doc = json_parse(input_json);
    if (!doc.ok) return "";
    r = doc.root;
    raw = "";
    if (tool_name == "bash") ok = doc.get_str(r, "command", raw);
    else if (tool_name == "read" || tool_name == "write") ok = doc.get_str(r, "path", raw);
    else if (tool_name == "grep") begin
      ok = doc.get_str(r, "pattern", pat);
      if (doc.get_str(r, "path", p) && p.len() > 0) raw = {pat, " in ", p};
      else raw = pat;
    end else if (tool_name == "read_history") begin
      if (doc.get_int(r, "expand_index", ei)) raw = $sformatf("expand %0d", ei);
      else begin
        if (!doc.get_int(r, "offset", off)) off = 0;
        if (!doc.get_int(r, "limit", lim) || lim <= 0) lim = 20;
        raw = $sformatf("%0d+%0d", off, lim);
      end
    end else if (tool_name == "task_create") ok = doc.get_str(r, "title", raw);
    else if (tool_name == "task_update") begin
      ok = doc.get_str(r, "id", id);
      if (doc.get_str(r, "status", st) && st.len() > 0) raw = {id, " ", st};
      else raw = {id, " text"};
    end
    return truncate_chars(raw, 80, 1'b1);
  endfunction

  function automatic void format_tool_result_summary(
    input string tool_name, input tool_result_t res,
    output string summary, output bit is_err_style
  );
    string content, exit_str, body, tr;
    int idx, n, lines;
    json_doc doc;

    is_err_style = 1'b0;
    content = res.content;
    if (res.cancelled || content == "[cancelled by user]") begin
      summary = "cancelled"; return;
    end
    if (res.summary_hint.len() > 0) begin
      summary = res.summary_hint; return;
    end
    if (tool_name == "bash") begin
      if (starts_with(content, "killed after ")) begin
        summary = first_line_truncated(content, 80); return;
      end
      exit_str = "exit=0"; body = content;
      idx = str_rfind(content, "\nexit=");
      if (idx >= 0) begin
        exit_str = slice_str(content, idx + 1, content.len() - 1);
        body = slice_str(content, 0, idx);
      end else if (starts_with(content, "exit=")) begin
        exit_str = content; body = "";
      end
      lines = count_lines_spec(body);
      summary = {trim_ws(exit_str), " ", SYM_DOT, $sformatf(" %0d lines", lines)};
      return;
    end
    if (res.is_error) begin
      summary = {"error: ", first_line_truncated(content, 80)};
      is_err_style = 1'b1;
      return;
    end
    if (tool_name == "read") begin
      summary = $sformatf("%0d lines", count_lines_spec(content));
    end else if (tool_name == "write") begin
      doc = json_parse(content);
      if (doc.ok && doc.get_int(doc.root, "bytes_written", n)) summary = $sformatf("%0d bytes", n);
      else summary = $sformatf("%0d bytes", res.original_bytes);
    end else if (tool_name == "grep") begin
      n = count_lines_spec(content);
      summary = (n == 0 || trim_ws(content).len() == 0) ? "no matches" : $sformatf("%0d matches", n);
    end else if (tool_name == "read_history") begin
      tr = trim_ws(content);
      summary = starts_with(tr, "{") ? "1 entries" : $sformatf("%0d entries", count_lines_spec(content));
    end else begin
      summary = "ok";
    end
  endfunction

  function automatic void session_replay_transcript(session_c s);
    string tool_names[string];
    int i, j;
    string txt, tname, rsum;
    bit err_style, ok;
    agent_e ak;
    tool_result_t tr;

    for (i = 0; i < s.entries.size(); i++) begin
      log_entry_c e = s.entries[i];
      case (e.kind)
        ENT_MESSAGE: begin
          if (e.role == "user") begin
            if (e.agent != agent_name(s.root_agent)) continue;
            txt = "";
            for (j = 0; j < e.blocks.size(); j++)
              if (e.blocks[j].kind == BLK_TEXT) txt = {txt, e.blocks[j].text};
            if (g_use_color) dpi_write_stdout({"\x1b[1m>\x1b[0m ", txt, "\n"});
            else             dpi_write_stdout({"> ", txt, "\n"});
          end else if (e.role == "assistant") begin
            ok = parse_agent_kind(e.agent, ak);
            txt = "";
            for (j = 0; j < e.blocks.size(); j++)
              if (e.blocks[j].kind == BLK_TEXT) txt = {txt, e.blocks[j].text};
            if (txt.len() > 0) begin
              print_agent_prefix(ak);
              dpi_write_stdout(txt);
              if (ubyte_at(txt, txt.len() - 1) != 10) dpi_write_stdout("\n");
            end
            if (e.stop_reason == "cancelled") print_cancelled_line();
          end
        end
        ENT_TOOL_USE: begin
          tool_names[e.call_id] = e.tool_name;
          if (e.tool_name == "delegate") continue;
          print_tool_call_line(e.tool_name, format_tool_arg_summary(e.tool_name, e.input_json));
        end
        ENT_TOOL_RESULT: begin
          tname = tool_names.exists(e.call_id) ? tool_names[e.call_id] : "";
          if (tname == "delegate") continue;
          tr = '{e.result_content, e.is_error, e.truncated, e.original_bytes, "", 1'b0};
          format_tool_result_summary(tname, tr, rsum, err_style);
          print_tool_result_line(rsum, err_style);
        end
        ENT_DELEGATE_START: print_delegate_start_line(e.to_agent, e.brief);
        ENT_DELEGATE_END:   print_delegate_end_line(e.summary.len());
        default: ;
      endcase
    end
  endfunction

  // ── Task list helpers ──────────────────────────────────────────────────────

  function automatic string session_task_dir(session_c s);
    return {sessions_dir(), "/", s.id};
  endfunction

  function automatic bit find_active_task_file(session_c s, output string out_path);
    string tdir, listing, fname, best;
    int pos, nl_idx;
    out_path = "";
    tdir = session_task_dir(s);
    if (dpi_is_dir(tdir) == 0) return 1'b0;
    listing = dpi_list_dir(tdir);
    best = ""; pos = 0;
    while (pos < listing.len()) begin
      nl_idx = str_find(listing, "\n", pos);
      if (nl_idx < 0) begin fname = slice_str(listing, pos, listing.len() - 1); pos = listing.len(); end
      else            begin fname = slice_str(listing, pos, nl_idx - 1); pos = nl_idx + 1; end
      if (starts_with(fname, "tasks-") && ends_with(fname, ".json") && dpi_is_file({tdir, "/", fname}) != 0)
        best = fname;
    end
    if (best.len() > 0) begin out_path = {tdir, "/", best}; return 1'b1; end
    return 1'b0;
  endfunction

  function automatic string serialize_task_list(task_list_c tl);
    string out;
    int i;
    out = {"{\n  \"id\": ", json_quote(tl.id),
           ",\n  \"session_id\": ", json_quote(tl.session_id),
           ",\n  \"created_at\": ", json_quote(tl.created_at),
           ",\n  \"updated_at\": ", json_quote(tl.updated_at),
           ",\n  \"title\": ", json_quote(tl.title),
           ",\n  \"items\": [\n"};
    for (i = 0; i < tl.items.size(); i++) begin
      out = {out, "    { \"id\": ", json_quote(tl.items[i].id),
             ", \"status\": ", json_quote(tl.items[i].status),
             ", \"text\": ", json_quote(tl.items[i].text),
             (i + 1 < tl.items.size()) ? " },\n" : " }\n"};
    end
    return {out, "  ]\n}\n"};
  endfunction

  function automatic task_list_c parse_task_list(input string data);
    json_doc doc;
    task_list_c tl;
    int r, arr_idx, cur;
    bit ok;
    task_item_t it;
    doc = json_parse(data);
    if (!doc.ok || doc.nodes[doc.root].kind != J_OBJECT) return null;
    r = doc.root;
    tl = new();
    ok = doc.get_str(r, "id", tl.id);
    ok = doc.get_str(r, "session_id", tl.session_id);
    ok = doc.get_str(r, "created_at", tl.created_at);
    ok = doc.get_str(r, "updated_at", tl.updated_at);
    ok = doc.get_str(r, "title", tl.title);
    arr_idx = doc.get_child(r, "items");
    if (arr_idx >= 0 && doc.nodes[arr_idx].kind == J_ARRAY) begin
      cur = doc.nodes[arr_idx].first_child;
      while (cur >= 0) begin
        if (doc.nodes[cur].kind == J_OBJECT) begin
          ok = doc.get_str(cur, "id", it.id);
          ok = doc.get_str(cur, "status", it.status);
          ok = doc.get_str(cur, "text", it.text);
          tl.items.push_back(it);
        end
        cur = doc.nodes[cur].next_sibling;
      end
    end
    return tl;
  endfunction

  function automatic string format_task_list_md(task_list_c tl);
    string out, mark;
    int i;
    out = "";
    for (i = 0; i < tl.items.size(); i++) begin
      if (i > 0) out = {out, "\n"};
      if (tl.items[i].status == "done")             mark = "x";
      else if (tl.items[i].status == "in_progress") mark = "~";
      else if (tl.items[i].status == "skipped")     mark = "-";
      else                                          mark = " ";
      out = {out, "- [", mark, "] ", tl.items[i].id, " ", tl.items[i].text};
    end
    return out;
  endfunction

  function automatic string get_active_task_md(session_c s);
    string path, content;
    task_list_c tl;
    if (!find_active_task_file(s, path)) return "none";
    if (!fs_read_file(path, content)) return "none";
    tl = parse_task_list(content);
    if (tl == null) return "none";
    return format_task_list_md(tl);
  endfunction

  // ── Tool implementations ───────────────────────────────────────────────────

  function automatic tool_result_t tool_bash(json_doc doc, input int root);
    tool_result_t res;
    string cmd, body, msg;
    int timeout_s, lines, orig;
    bit trunc;
    subproc_res_t sr;

    res = '{"", 1'b0, 1'b0, 0, "", 1'b0};
    if (!doc.get_str(root, "command", cmd) || cmd.len() == 0) begin
      res.content = "missing required parameter: command"; res.is_error = 1'b1; return res;
    end
    if (!doc.get_int(root, "timeout_s", timeout_s) || timeout_s <= 0) timeout_s = 120;

    dpi_argv_clear();
    dpi_argv_push("bash");
    dpi_argv_push("-c");
    dpi_argv_push(cmd);
    sr = run_subproc_merged(timeout_s);

    if (sr.spawn_error) begin res.content = sr.err_msg; res.is_error = 1'b1; return res; end
    if (sr.cancelled)   begin res.content = "[cancelled by user]"; res.is_error = 1'b1; res.cancelled = 1'b1; return res; end
    if (sr.timed_out)   begin
      msg = $sformatf("killed after %0ds timeout", timeout_s);
      res.content = msg; res.is_error = 1'b1; res.summary_hint = msg; return res;
    end

    truncate_output(sr.output_str, body, trunc, orig);
    lines = count_lines_spec(sr.output_str);
    if (body.len() == 0) res.content = $sformatf("exit=%0d", sr.exit_code);
    else if (ubyte_at(body, body.len() - 1) == 10) res.content = {body, $sformatf("exit=%0d", sr.exit_code)};
    else res.content = {body, $sformatf("\nexit=%0d", sr.exit_code)};
    res.is_error = 1'b0;
    res.truncated = trunc;
    res.original_bytes = orig;
    res.summary_hint = {$sformatf("exit=%0d ", sr.exit_code), SYM_DOT, $sformatf(" %0d lines", lines)};
    return res;
  endfunction

  function automatic tool_result_t tool_grep(json_doc doc, input int root);
    tool_result_t res;
    string pat, path_arg, glob_arg, body, msg;
    bit has_path, has_glob, ci, trunc;
    int orig;
    subproc_res_t sr;

    res = '{"", 1'b0, 1'b0, 0, "", 1'b0};
    if (!doc.get_str(root, "pattern", pat) || pat.len() == 0) begin
      res.content = "missing required parameter: pattern"; res.is_error = 1'b1; return res;
    end
    has_path = doc.get_str(root, "path", path_arg) && path_arg.len() > 0;
    has_glob = doc.get_str(root, "glob", glob_arg) && glob_arg.len() > 0;
    if (!doc.get_bool(root, "case_insensitive", ci)) ci = 1'b0;

    dpi_argv_clear();
    dpi_argv_push("rg");
    dpi_argv_push("--line-number");
    dpi_argv_push("--no-heading");
    dpi_argv_push("--color=never");
    if (ci) dpi_argv_push("-i");
    if (has_glob) begin dpi_argv_push("-g"); dpi_argv_push(glob_arg); end
    dpi_argv_push("--");
    dpi_argv_push(pat);
    if (has_path) dpi_argv_push(path_arg);
    sr = run_subproc_merged(60);

    if (sr.exit_code == 127) begin
      dpi_argv_clear();
      dpi_argv_push("grep");
      dpi_argv_push("-R");
      dpi_argv_push("-n");
      if (ci) dpi_argv_push("-i");
      if (has_glob) dpi_argv_push({"--include=", glob_arg});
      dpi_argv_push("--");
      dpi_argv_push(pat);
      dpi_argv_push(has_path ? path_arg : ".");
      sr = run_subproc_merged(60);
    end

    if (sr.cancelled) begin res.content = "[cancelled by user]"; res.is_error = 1'b1; res.cancelled = 1'b1; return res; end
    if (sr.timed_out) begin res.content = "grep timed out"; res.is_error = 1'b1; return res; end
    if (sr.exit_code >= 2) begin
      msg = trim_ws(sr.output_str);
      if (msg.len() == 0) msg = $sformatf("grep failed with exit %0d", sr.exit_code);
      res.content = msg; res.is_error = 1'b1; return res;
    end
    truncate_output(sr.output_str, body, trunc, orig);
    res.content = body; res.is_error = 1'b0; res.truncated = trunc; res.original_bytes = orig;
    return res;
  endfunction

  function automatic tool_result_t tool_read(json_doc doc, input int root);
    tool_result_t res;
    string path, content, out;
    int offset, limit, total_lines, cur_line, pos, nl_idx;
    bit had_nl;

    res = '{"", 1'b0, 1'b0, 0, "", 1'b0};
    if (!doc.get_str(root, "path", path) || path.len() == 0) begin
      res.content = "missing required parameter: path"; res.is_error = 1'b1; return res;
    end
    if (!doc.get_int(root, "offset", offset) || offset < 0) offset = 0;
    if (!doc.get_int(root, "limit", limit) || limit <= 0) limit = 2000;

    if (dpi_is_dir(path) != 0) begin res.content = {"cannot read directory: ", path}; res.is_error = 1'b1; return res; end
    if (dpi_is_file(path) == 0) begin res.content = {"failed to read ", path}; res.is_error = 1'b1; return res; end
    if (dpi_file_has_nul(path) != 0) begin res.content = {"cannot read binary file: ", path}; res.is_error = 1'b1; return res; end
    if (!fs_read_file(path, content)) begin res.content = {"failed to read ", path}; res.is_error = 1'b1; return res; end

    res.original_bytes = content.len();
    if (content.len() == 0) return res;

    total_lines = count_lines_spec(content);
    had_nl = (ubyte_at(content, content.len() - 1) == 10);
    if (offset >= total_lines) return res;

    out = ""; pos = 0; cur_line = 0;
    while (pos < content.len()) begin
      nl_idx = str_find(content, "\n", pos);
      if (nl_idx < 0) begin
        if (cur_line >= offset && cur_line < offset + limit)
          out = {out, slice_str(content, pos, content.len() - 1)};
        cur_line++;
        break;
      end else begin
        if (cur_line >= offset && cur_line < offset + limit) begin
          if (cur_line == offset + limit - 1 && !had_nl && nl_idx + 1 >= content.len())
            out = {out, slice_str(content, pos, nl_idx - 1)};
          else
            out = {out, slice_str(content, pos, nl_idx)};
        end
        cur_line++;
        pos = nl_idx + 1;
      end
    end
    res.content = out;
    res.truncated = (offset + limit < total_lines);
    return res;
  endfunction

  function automatic tool_result_t tool_write(json_doc doc, input int root);
    tool_result_t res;
    string path, content, parent;
    int rc;

    res = '{"", 1'b0, 1'b0, 0, "", 1'b0};
    if (!doc.get_str(root, "path", path) || path.len() == 0) begin
      res.content = "missing required parameter: path"; res.is_error = 1'b1; return res;
    end
    if (!doc.get_str(root, "content", content)) begin
      res.content = "missing required parameter: content"; res.is_error = 1'b1; return res;
    end
    parent = path_dirname(path);
    if (parent.len() > 0 && parent != "." && parent != "/" && dpi_is_dir(parent) == 0)
      rc = dpi_mkdir_p(parent, 'o755);
    if (dpi_write_file(path, content, 'o644, 0) != 0) begin
      res.content = {"failed to write ", path}; res.is_error = 1'b1; return res;
    end
    res.content = $sformatf("{\"bytes_written\":%0d}", content.len());
    res.original_bytes = content.len();
    return res;
  endfunction

  function automatic string render_history_line(input int idx0, log_entry_c e, const ref string tool_names[string]);
    string who, preview, tn;
    int j;
    who = "-"; preview = "";
    case (e.kind)
      ENT_SESSION_START: begin
        who = "-";
        preview = {"cwd=", e.cwd, " agent=", e.agent, " model=", e.model};
      end
      ENT_MESSAGE: begin
        who = {e.agent, "/", e.role};
        for (j = 0; j < e.blocks.size(); j++) begin
          if (e.blocks[j].kind == BLK_TEXT) begin
            if (preview.len() > 0) preview = {preview, " "};
            preview = {preview, e.blocks[j].text};
          end else if (e.blocks[j].kind == BLK_TOOL_USE) begin
            if (preview.len() > 0) preview = {preview, " "};
            preview = {preview, "[tool_use ", e.blocks[j].name, "]"};
          end else if (e.blocks[j].kind == BLK_TOOL_RESULT) begin
            if (preview.len() > 0) preview = {preview, " "};
            preview = {preview, e.blocks[j].text};
          end
        end
      end
      ENT_TOOL_USE: begin
        who = {e.agent, "/", e.tool_name};
        preview = e.input_json;
      end
      ENT_TOOL_RESULT: begin
        tn = tool_names.exists(e.call_id) ? tool_names[e.call_id] : "tool";
        who = {e.agent, "/", tn};
        preview = e.result_content;
      end
      ENT_DELEGATE_START: begin
        who = {e.from_agent, SYM_ARROW, e.to_agent};
        preview = e.brief;
      end
      ENT_DELEGATE_END: begin
        who = {e.from_agent, SYM_ARROW, e.to_agent};
        preview = e.summary;
      end
      default: ;
    endcase
    return {$sformatf("[%0d] ", idx0), e.ts, " ", entry_type_name(e.kind), " ", who, ": ", truncate_chars(preview, 200, 1'b1)};
  endfunction

  function automatic tool_result_t tool_read_history(session_c s, json_doc doc, input int root);
    tool_result_t res;
    int ei, offset, limit, i, j, arr_idx, cur, matched;
    string role_f, query_f, q_low, tname, rendered, out;
    string types_f[$];
    string tool_names[string];
    bit found;

    res = '{"", 1'b0, 1'b0, 0, "", 1'b0};
    if (doc.get_int(root, "expand_index", ei)) begin
      if (ei < 0 || ei >= s.entries.size()) begin
        res.content = $sformatf("expand_index %0d out of range", ei); res.is_error = 1'b1; return res;
      end
      res.content = s.entries[ei].raw_line;
      res.original_bytes = res.content.len();
      return res;
    end
    if (!doc.get_int(root, "offset", offset) || offset < 0) offset = 0;
    if (!doc.get_int(root, "limit", limit) || limit <= 0) limit = 20;
    if (!doc.get_str(root, "role", role_f)) role_f = "";
    if (!doc.get_str(root, "query", query_f)) query_f = "";
    q_low = to_lower_ascii(query_f);

    arr_idx = doc.get_child(root, "types");
    if (arr_idx >= 0 && doc.nodes[arr_idx].kind == J_ARRAY) begin
      cur = doc.nodes[arr_idx].first_child;
      while (cur >= 0) begin
        if (doc.nodes[cur].kind == J_STR) types_f.push_back(doc.nodes[cur].sval);
        cur = doc.nodes[cur].next_sibling;
      end
    end

    for (i = 0; i < s.entries.size(); i++) begin
      if (s.entries[i].kind == ENT_TOOL_USE && s.entries[i].call_id.len() > 0)
        tool_names[s.entries[i].call_id] = s.entries[i].tool_name;
    end

    out = ""; matched = 0;
    for (i = offset; i < s.entries.size() && matched < limit; i++) begin
      log_entry_c e = s.entries[i];
      if (types_f.size() > 0) begin
        tname = entry_type_name(e.kind);
        found = 1'b0;
        for (j = 0; j < types_f.size(); j++) if (types_f[j] == tname) begin found = 1'b1; break; end
        if (!found) continue;
      end
      if (role_f.len() > 0 && (e.kind != ENT_MESSAGE || e.role != role_f)) continue;
      rendered = render_history_line(i, e, tool_names);
      if (q_low.len() > 0 && str_find(to_lower_ascii(rendered), q_low) < 0) continue;
      if (matched > 0) out = {out, "\n"};
      out = {out, rendered};
      matched++;
    end
    res.content = out;
    res.original_bytes = out.len();
    return res;
  endfunction

  function automatic tool_result_t tool_task_create(session_c s, json_doc doc, input int root);
    tool_result_t res;
    string title, tdir, old_path, arch_dir, new_path, md;
    int arr_idx, cur, idx, rc;
    task_list_c tl;
    task_item_t it;

    res = '{"", 1'b0, 1'b0, 0, "", 1'b0};
    if (!doc.get_str(root, "title", title) || title.len() == 0) begin
      res.content = "missing required parameter: title"; res.is_error = 1'b1; return res;
    end
    arr_idx = doc.get_child(root, "items");
    if (arr_idx < 0 || doc.nodes[arr_idx].kind != J_ARRAY) begin
      res.content = "missing required parameter: items"; res.is_error = 1'b1; return res;
    end

    tdir = session_task_dir(s);
    ensure_private_dir(tdir);
    if (find_active_task_file(s, old_path)) begin
      arch_dir = {tdir, "/archive"};
      ensure_private_dir(arch_dir);
      rc = dpi_rename(old_path, {arch_dir, "/", path_basename(old_path)});
    end

    tl = new();
    tl.id = generate_uuid();
    tl.session_id = s.id;
    tl.created_at = now_rfc3339_ms();
    tl.updated_at = tl.created_at;
    tl.title = title;
    cur = doc.nodes[arr_idx].first_child;
    idx = 0;
    while (cur >= 0) begin
      if (doc.nodes[cur].kind == J_STR) begin
        idx++;
        it = '{$sformatf("t%0d", idx), "pending", doc.nodes[cur].sval};
        tl.items.push_back(it);
      end
      cur = doc.nodes[cur].next_sibling;
    end

    new_path = {tdir, "/tasks-", tl.id, ".json"};
    if (dpi_write_file(new_path, serialize_task_list(tl), 'o600, 0) != 0) begin
      res.content = "failed to write task file"; res.is_error = 1'b1; return res;
    end
    md = format_task_list_md(tl);
    res.content = md; res.original_bytes = md.len();
    return res;
  endfunction

  function automatic tool_result_t tool_task_update(session_c s, json_doc doc, input int root);
    tool_result_t res;
    string id, path, content, st_str, tx_str, md;
    task_list_c tl;
    int i, idx;

    res = '{"", 1'b0, 1'b0, 0, "", 1'b0};
    if (!doc.get_str(root, "id", id) || id.len() == 0) begin
      res.content = "missing required parameter: id"; res.is_error = 1'b1; return res;
    end
    if (!find_active_task_file(s, path)) begin res.content = "no active task list"; res.is_error = 1'b1; return res; end
    if (!fs_read_file(path, content)) begin res.content = "failed to read active task list"; res.is_error = 1'b1; return res; end
    tl = parse_task_list(content);
    if (tl == null) begin res.content = "corrupt active task list"; res.is_error = 1'b1; return res; end

    idx = -1;
    for (i = 0; i < tl.items.size(); i++) if (tl.items[i].id == id) begin idx = i; break; end
    if (idx < 0) begin res.content = {"task not found: ", id}; res.is_error = 1'b1; return res; end

    if (doc.get_str(root, "status", st_str) && st_str.len() > 0) begin
      if (st_str != "pending" && st_str != "in_progress" && st_str != "done" && st_str != "skipped") begin
        res.content = {"invalid status: ", st_str}; res.is_error = 1'b1; return res;
      end
      tl.items[idx].status = st_str;
    end
    if (doc.get_str(root, "text", tx_str) && tx_str.len() > 0) tl.items[idx].text = tx_str;
    tl.updated_at = now_rfc3339_ms();
    if (dpi_write_file(path, serialize_task_list(tl), 'o600, 0) != 0) begin
      res.content = "failed to save task list"; res.is_error = 1'b1; return res;
    end
    md = format_task_list_md(tl);
    res.content = md; res.original_bytes = md.len();
    return res;
  endfunction

  function automatic tool_result_t tool_task_list(session_c s);
    tool_result_t res;
    string path, content, md;
    task_list_c tl;
    res = '{"", 1'b0, 1'b0, 0, "", 1'b0};
    if (!find_active_task_file(s, path)) begin res.content = "no active task list"; return res; end
    if (!fs_read_file(path, content)) begin res.content = "failed to read active task list"; res.is_error = 1'b1; return res; end
    tl = parse_task_list(content);
    if (tl == null) begin res.content = "corrupt active task list"; res.is_error = 1'b1; return res; end
    md = format_task_list_md(tl);
    res.content = md; res.original_bytes = md.len();
    return res;
  endfunction

  function automatic tool_result_t tool_task_get_active(session_c s);
    tool_result_t res;
    string path, content;
    res = '{"", 1'b0, 1'b0, 0, "", 1'b0};
    if (!find_active_task_file(s, path)) begin res.content = "null"; res.original_bytes = 4; return res; end
    if (!fs_read_file(path, content)) begin res.content = "failed to read active task list"; res.is_error = 1'b1; return res; end
    res.content = content; res.original_bytes = content.len();
    return res;
  endfunction

  function automatic tool_result_t dispatch_tool(
    session_c s, input agent_e agent, input string tool_name, input string input_json
  );
    json_doc doc;
    if (!agent_allows_tool_name(agent, tool_name))
      return '{"unknown or disallowed tool: " , 1'b1, 1'b0, 0, "", 1'b0};
    doc = json_parse(input_json);
    if (!doc.ok) doc = json_parse("{}");
    if (tool_name == "bash")            return tool_bash(doc, doc.root);
    if (tool_name == "grep")            return tool_grep(doc, doc.root);
    if (tool_name == "read")            return tool_read(doc, doc.root);
    if (tool_name == "write")           return tool_write(doc, doc.root);
    if (tool_name == "read_history")    return tool_read_history(s, doc, doc.root);
    if (tool_name == "task_create")     return tool_task_create(s, doc, doc.root);
    if (tool_name == "task_update")     return tool_task_update(s, doc, doc.root);
    if (tool_name == "task_list")       return tool_task_list(s);
    if (tool_name == "task_get_active") return tool_task_get_active(s);
    return '{{"unknown tool: ", tool_name}, 1'b1, 1'b0, 0, "", 1'b0};
  endfunction

endpackage
