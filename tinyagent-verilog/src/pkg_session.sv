package pkg_session;
  import pkg_dpi::*;
  import pkg_util::*;
  import pkg_json::*;
  import pkg_types::*;

  function automatic string sessions_dir();
    return {get_home_dir(), "/.tinyagent/sessions"};
  endfunction

  function automatic void ensure_private_dir(input string dir);
    int rc;
    if (dpi_is_dir(dir) == 0) rc = dpi_mkdir_p(dir, 'o700);
  endfunction

  function automatic string serialize_entry(log_entry_c e);
    string out, inp;
    int i;
    out = "{\"type\":";
    case (e.kind)
      ENT_SESSION_START: begin
        out = {out, "\"session_start\",\"id\":", json_quote(e.id),
               ",\"ts\":", json_quote(e.ts),
               ",\"cwd\":", json_quote(e.cwd),
               ",\"git_branch\":", (e.has_git_branch && e.git_branch.len() > 0) ? json_quote(e.git_branch) : "null",
               ",\"agent\":", json_quote(e.agent),
               ",\"model\":", json_quote(e.model)};
      end
      ENT_MESSAGE: begin
        out = {out, "\"message\",\"id\":", json_quote(e.id),
               ",\"ts\":", json_quote(e.ts),
               ",\"role\":", json_quote(e.role),
               ",\"agent\":", json_quote(e.agent),
               ",\"content\":["};
        for (i = 0; i < e.blocks.size(); i++) begin
          if (i > 0) out = {out, ","};
          case (e.blocks[i].kind)
            BLK_TEXT: out = {out, "{\"type\":\"text\",\"text\":", json_quote(e.blocks[i].text), "}"};
            BLK_TOOL_USE: begin
              inp = (e.blocks[i].input_json.len() > 0) ? e.blocks[i].input_json : "{}";
              out = {out, "{\"type\":\"tool_use\",\"id\":", json_quote(e.blocks[i].id),
                     ",\"name\":", json_quote(e.blocks[i].name), ",\"input\":", inp, "}"};
            end
            BLK_TOOL_RESULT: out = {out, "{\"type\":\"tool_result\",\"tool_use_id\":", json_quote(e.blocks[i].id),
                                    ",\"content\":", json_quote(e.blocks[i].text),
                                    ",\"is_error\":", e.blocks[i].is_error ? "true" : "false", "}"};
            BLK_THINKING: out = {out, "{\"type\":\"thinking\",\"thinking\":", json_quote(e.blocks[i].text), "}"};
          endcase
        end
        out = {out, "]"};
        if (e.usage.present)
          out = {out, $sformatf(",\"usage\":{\"in\":%0d,\"out\":%0d,\"cache_read\":%0d}",
                 e.usage.input_tok, e.usage.output_tok, e.usage.cache_read)};
        if (e.stop_reason.len() > 0)
          out = {out, ",\"stop_reason\":", json_quote(e.stop_reason)};
      end
      ENT_TOOL_USE: begin
        inp = (e.input_json.len() > 0) ? e.input_json : "{}";
        out = {out, "\"tool_use\",\"id\":", json_quote(e.id),
               ",\"ts\":", json_quote(e.ts),
               ",\"agent\":", json_quote(e.agent),
               ",\"call_id\":", json_quote(e.call_id),
               ",\"name\":", json_quote(e.tool_name),
               ",\"input\":", inp};
      end
      ENT_TOOL_RESULT: begin
        out = {out, "\"tool_result\",\"id\":", json_quote(e.id),
               ",\"ts\":", json_quote(e.ts),
               ",\"agent\":", json_quote(e.agent),
               ",\"call_id\":", json_quote(e.call_id),
               ",\"is_error\":", e.is_error ? "true" : "false",
               ",\"content\":", json_quote(e.result_content),
               ",\"truncated\":", e.truncated ? "true" : "false",
               $sformatf(",\"original_bytes\":%0d", e.original_bytes)};
      end
      ENT_DELEGATE_START: begin
        out = {out, "\"delegate_start\",\"id\":", json_quote(e.id),
               ",\"ts\":", json_quote(e.ts),
               ",\"from\":", json_quote(e.from_agent),
               ",\"to\":", json_quote(e.to_agent),
               ",\"parent_call_id\":", json_quote(e.parent_call_id),
               ",\"brief\":", json_quote(e.brief)};
      end
      ENT_DELEGATE_END: begin
        out = {out, "\"delegate_end\",\"id\":", json_quote(e.id),
               ",\"ts\":", json_quote(e.ts),
               ",\"from\":", json_quote(e.from_agent),
               ",\"to\":", json_quote(e.to_agent),
               ",\"parent_call_id\":", json_quote(e.parent_call_id),
               ",\"summary\":", json_quote(e.summary)};
      end
      default: ;
    endcase
    return {out, "}"};
  endfunction

  function automatic log_entry_c parse_log_entry(input string line);
    string trimmed, typ, sv, btype;
    json_doc doc;
    int r, arr_idx, cur, u_idx, inp_idx, iv;
    bit ok, bv;
    log_entry_c e;
    content_block_t blk;

    trimmed = trim_ws(line);
    if (trimmed.len() == 0) return null;
    doc = json_parse(trimmed);
    if (!doc.ok) return null;
    r = doc.root;
    if (doc.nodes[r].kind != J_OBJECT) return null;
    if (!doc.get_str(r, "type", typ)) return null;

    e = new();
    e.raw_line = trimmed;
    ok = doc.get_str(r, "id", e.id);
    ok = doc.get_str(r, "ts", e.ts);

    if (typ == "session_start") begin
      e.kind = ENT_SESSION_START;
      ok = doc.get_str(r, "cwd", e.cwd);
      if (doc.get_str(r, "git_branch", sv) && sv.len() > 0) begin
        e.git_branch = sv; e.has_git_branch = 1'b1;
      end
      ok = doc.get_str(r, "agent", e.agent);
      ok = doc.get_str(r, "model", e.model);
    end else if (typ == "message") begin
      e.kind = ENT_MESSAGE;
      ok = doc.get_str(r, "role", e.role);
      ok = doc.get_str(r, "agent", e.agent);
      ok = doc.get_str(r, "stop_reason", e.stop_reason);
      arr_idx = doc.get_child(r, "content");
      if (arr_idx >= 0 && doc.nodes[arr_idx].kind == J_ARRAY) begin
        cur = doc.nodes[arr_idx].first_child;
        while (cur >= 0) begin
          if (doc.nodes[cur].kind == J_OBJECT && doc.get_str(cur, "type", btype)) begin
            blk = '{BLK_TEXT, "", "", "", "", 1'b0};
            if (btype == "text") begin
              blk.kind = BLK_TEXT;
              ok = doc.get_str(cur, "text", blk.text);
              e.blocks.push_back(blk);
            end else if (btype == "tool_use") begin
              blk.kind = BLK_TOOL_USE;
              ok = doc.get_str(cur, "id", blk.id);
              ok = doc.get_str(cur, "name", blk.name);
              inp_idx = doc.get_child(cur, "input");
              blk.input_json = (inp_idx >= 0) ? doc.serialize(inp_idx) : "{}";
              e.blocks.push_back(blk);
            end else if (btype == "tool_result") begin
              blk.kind = BLK_TOOL_RESULT;
              ok = doc.get_str(cur, "tool_use_id", blk.id);
              ok = doc.get_str(cur, "content", blk.text);
              ok = doc.get_bool(cur, "is_error", blk.is_error);
              e.blocks.push_back(blk);
            end else if (btype == "thinking") begin
              blk.kind = BLK_THINKING;
              ok = doc.get_str(cur, "thinking", blk.text);
              e.blocks.push_back(blk);
            end
          end
          cur = doc.nodes[cur].next_sibling;
        end
      end else if (doc.get_str(r, "content", sv)) begin
        blk = '{BLK_TEXT, sv, "", "", "", 1'b0};
        e.blocks.push_back(blk);
      end
      u_idx = doc.get_child(r, "usage");
      if (u_idx >= 0 && doc.nodes[u_idx].kind == J_OBJECT) begin
        ok = doc.get_int(u_idx, "in", e.usage.input_tok);
        ok = doc.get_int(u_idx, "out", e.usage.output_tok);
        ok = doc.get_int(u_idx, "cache_read", e.usage.cache_read);
        e.usage.present = 1'b1;
      end
    end else if (typ == "tool_use") begin
      e.kind = ENT_TOOL_USE;
      ok = doc.get_str(r, "agent", e.agent);
      ok = doc.get_str(r, "call_id", e.call_id);
      ok = doc.get_str(r, "name", e.tool_name);
      inp_idx = doc.get_child(r, "input");
      e.input_json = (inp_idx >= 0) ? doc.serialize(inp_idx) : "{}";
    end else if (typ == "tool_result") begin
      e.kind = ENT_TOOL_RESULT;
      ok = doc.get_str(r, "agent", e.agent);
      ok = doc.get_str(r, "call_id", e.call_id);
      if (doc.get_bool(r, "is_error", bv)) e.is_error = bv;
      ok = doc.get_str(r, "content", e.result_content);
      if (doc.get_bool(r, "truncated", bv)) e.truncated = bv;
      if (doc.get_int(r, "original_bytes", iv)) e.original_bytes = iv;
    end else if (typ == "delegate_start") begin
      e.kind = ENT_DELEGATE_START;
      ok = doc.get_str(r, "from", e.from_agent);
      ok = doc.get_str(r, "to", e.to_agent);
      ok = doc.get_str(r, "parent_call_id", e.parent_call_id);
      ok = doc.get_str(r, "brief", e.brief);
    end else if (typ == "delegate_end") begin
      e.kind = ENT_DELEGATE_END;
      ok = doc.get_str(r, "from", e.from_agent);
      ok = doc.get_str(r, "to", e.to_agent);
      ok = doc.get_str(r, "parent_call_id", e.parent_call_id);
      ok = doc.get_str(r, "summary", e.summary);
    end else begin
      return null;
    end
    return e;
  endfunction

  class session_c;
    string      id;
    string      path;
    bit         file_created;
    string      cwd;
    string      git_branch;
    bit         has_git_branch;
    agent_e     root_agent;
    string      root_model;
    log_entry_c entries[$];

    function new();
      file_created = 1'b0;
      root_agent = AGENT_CODER;
    endfunction

    function void init_new(input string c, input string gb, input bit hg, input agent_e a, input string m);
      id = generate_ulid();
      path = {sessions_dir(), "/", id, ".jsonl"};
      file_created = 1'b0;
      cwd = c;
      git_branch = gb;
      has_git_branch = hg;
      root_agent = a;
      root_model = m;
    endfunction

    function void append_entry(log_entry_c e);
      string line;
      int rc;
      if (!file_created) begin
        log_entry_c st;
        ensure_private_dir({get_home_dir(), "/.tinyagent"});
        ensure_private_dir(sessions_dir());
        file_created = 1'b1;
        st = new(ENT_SESSION_START);
        st.id = generate_ulid();
        st.ts = now_rfc3339_ms();
        st.cwd = cwd;
        st.git_branch = git_branch;
        st.has_git_branch = has_git_branch;
        st.agent = agent_name(root_agent);
        st.model = root_model;
        st.raw_line = serialize_entry(st);
        rc = dpi_write_file(path, {st.raw_line, "\n"}, 'o600, 1);
        entries.push_back(st);
      end
      if (e.id.len() == 0) e.id = generate_ulid();
      if (e.ts.len() == 0) e.ts = now_rfc3339_ms();
      line = serialize_entry(e);
      e.raw_line = line;
      rc = dpi_write_file(path, {line, "\n"}, 'o600, 1);
      entries.push_back(e);
    endfunction

    function int last_used_tokens(input agent_e agent);
      string aname = agent_name(agent);
      int i;
      for (i = entries.size() - 1; i >= 0; i--) begin
        if (entries[i].kind == ENT_MESSAGE && entries[i].role == "assistant" &&
            entries[i].agent == aname && entries[i].usage.present)
          return entries[i].usage.input_tok + entries[i].usage.output_tok;
      end
      return 0;
    endfunction

    function void build_request(
      input agent_e agent, input int context_window,
      ref req_msg_c msgs[$], output string manifest
    );
      string aname = agent_name(agent);
      int own_idx[$], own_tok[$];
      int i, j, k, depth, last_idx, budget, running, kept_start, first_kept;
      bit has_user;
      content_block_t res_map[string];
      bit seen_use[string];
      bit emitted[string];
      req_msg_c rm;
      string cids[$];
      content_block_t tr;

      msgs.delete();
      last_idx = (entries.size() > 0) ? (entries.size() - 1) : 0;

      depth = 0;
      for (i = 0; i < entries.size(); i++) begin
        if (entries[i].kind == ENT_DELEGATE_START && entries[i].from_agent == aname) begin
          depth++; continue;
        end
        if (entries[i].kind == ENT_DELEGATE_END && entries[i].from_agent == aname) begin
          if (depth > 0) depth--; continue;
        end
        if (depth > 0) continue;
        if (entries[i].agent != aname) continue;
        if (entries[i].kind != ENT_MESSAGE && entries[i].kind != ENT_TOOL_RESULT) continue;
        own_idx.push_back(i);
        own_tok.push_back((entries[i].raw_line.len() + 3) / 4 > 0 ? (entries[i].raw_line.len() + 3) / 4 : 1);
      end

      if (own_idx.size() == 0) begin
        manifest = $sformatf("History: entries 0..%0d are all in context.", last_idx);
        return;
      end

      budget = (context_window * 30) / 100;
      if (budget < 1) budget = 1;
      kept_start = own_idx.size();
      running = 0;
      for (i = own_idx.size() - 1; i >= 0; i--) begin
        if (running + own_tok[i] <= budget) begin
          running += own_tok[i];
          kept_start = i;
        end else break;
      end
      if (kept_start >= own_idx.size()) kept_start = own_idx.size() - 1;

      has_user = 1'b0;
      for (i = kept_start; i < own_idx.size(); i++) begin
        if (entries[own_idx[i]].kind == ENT_MESSAGE && entries[own_idx[i]].role == "user") begin
          has_user = 1'b1; break;
        end
      end
      if (!has_user) begin
        for (i = kept_start - 1; i >= 0; i--) begin
          kept_start = i;
          if (entries[own_idx[i]].kind == ENT_MESSAGE && entries[own_idx[i]].role == "user") break;
        end
      end

      // Rule 0: start at a user turn
      while (kept_start < own_idx.size()) begin
        if (entries[own_idx[kept_start]].kind == ENT_MESSAGE && entries[own_idx[kept_start]].role == "user") break;
        kept_start++;
      end

      if (kept_start <= 0) begin
        manifest = $sformatf("History: entries 0..%0d are all in context.", last_idx);
      end else begin
        first_kept = (kept_start < own_idx.size()) ? own_idx[kept_start] : last_idx;
        k = (first_kept > 0) ? (first_kept - 1) : 0;
        manifest = $sformatf("History: entries 0..%0d are not in context; call read_history to fetch them. Entries %0d..%0d follow.",
                             k, k + 1, last_idx);
      end

      // Pass 1: collect recorded tool_results in kept slice (dedup keeping first)
      for (i = kept_start; i < own_idx.size(); i++) begin
        log_entry_c e = entries[own_idx[i]];
        if (e.kind == ENT_TOOL_RESULT && e.call_id.len() > 0) begin
          if (!res_map.exists(e.call_id)) begin
            res_map[e.call_id] = '{BLK_TOOL_RESULT, e.result_content, e.call_id, "", "", e.is_error};
          end
        end else if (e.kind == ENT_MESSAGE && e.role == "user") begin
          for (j = 0; j < e.blocks.size(); j++) begin
            if (e.blocks[j].kind == BLK_TOOL_RESULT && !res_map.exists(e.blocks[j].id))
              res_map[e.blocks[j].id] = e.blocks[j];
          end
        end
      end

      // Pass 2: pair assistant tool_use with matching or synthetic tool_result (rules 2, 3, 4)
      for (i = kept_start; i < own_idx.size(); i++) begin
        log_entry_c e = entries[own_idx[i]];
        if (e.kind != ENT_MESSAGE) continue;
        if (e.role == "user") begin
          rm = new("user");
          for (j = 0; j < e.blocks.size(); j++) begin
            if (e.blocks[j].kind != BLK_TOOL_RESULT) rm.blocks.push_back(e.blocks[j]);
          end
          if (rm.blocks.size() > 0) msgs.push_back(rm);
        end else if (e.role == "assistant") begin
          rm = new("assistant");
          cids.delete();
          for (j = 0; j < e.blocks.size(); j++) begin
            if (e.blocks[j].kind == BLK_TEXT && e.blocks[j].text.len() > 0) begin
              rm.blocks.push_back(e.blocks[j]);
            end else if (e.blocks[j].kind == BLK_TOOL_USE) begin
              if (seen_use.exists(e.blocks[j].id)) continue;
              seen_use[e.blocks[j].id] = 1'b1;
              rm.blocks.push_back(e.blocks[j]);
              cids.push_back(e.blocks[j].id);
            end
          end
          if (rm.blocks.size() == 0) continue;
          msgs.push_back(rm);

          if (cids.size() > 0) begin
            rm = new("user");
            for (j = 0; j < cids.size(); j++) begin
              if (emitted.exists(cids[j])) continue;
              emitted[cids[j]] = 1'b1;
              if (res_map.exists(cids[j])) tr = res_map[cids[j]];
              else tr = '{BLK_TOOL_RESULT, "[tool call interrupted: no result recorded]", cids[j], "", "", 1'b1};
              rm.blocks.push_back(tr);
            end
            if (rm.blocks.size() > 0) msgs.push_back(rm);
          end
        end
      end
    endfunction
  endclass

  function automatic bit resolve_resume_path(input string spec, output string out_path, output string out_id);
    string sdir, clean, exact, listing, fname, best_name, match_name, fpath;
    int pos, nl_idx, match_cnt;
    longint best_mt, mt;

    out_path = ""; out_id = "";
    sdir = sessions_dir();
    if (dpi_is_dir(sdir) == 0) return 1'b0;

    if (spec != "last") begin
      clean = ends_with(spec, ".jsonl") ? slice_str(spec, 0, spec.len() - 7) : spec;
      exact = {sdir, "/", clean, ".jsonl"};
      if (dpi_is_file(exact) != 0) begin
        out_path = exact; out_id = clean; return 1'b1;
      end
    end

    listing = dpi_list_dir(sdir);
    if (listing.len() == 0) return 1'b0;

    if (spec == "last") begin
      best_name = ""; best_mt = -1; pos = 0;
      while (pos < listing.len()) begin
        nl_idx = str_find(listing, "\n", pos);
        if (nl_idx < 0) begin fname = slice_str(listing, pos, listing.len() - 1); pos = listing.len(); end
        else            begin fname = slice_str(listing, pos, nl_idx - 1); pos = nl_idx + 1; end
        if (!ends_with(fname, ".jsonl")) continue;
        fpath = {sdir, "/", fname};
        if (dpi_is_file(fpath) == 0) continue;
        mt = dpi_file_mtime_ns(fpath);
        if (best_name.len() == 0 || mt > best_mt || (mt == best_mt && fname > best_name)) begin
          best_mt = mt; best_name = fname;
        end
      end
      if (best_name.len() > 0) begin
        out_path = {sdir, "/", best_name};
        out_id = slice_str(best_name, 0, best_name.len() - 7);
        return 1'b1;
      end
    end else begin
      clean = ends_with(spec, ".jsonl") ? slice_str(spec, 0, spec.len() - 7) : spec;
      match_cnt = 0; match_name = ""; pos = 0;
      while (pos < listing.len()) begin
        nl_idx = str_find(listing, "\n", pos);
        if (nl_idx < 0) begin fname = slice_str(listing, pos, listing.len() - 1); pos = listing.len(); end
        else            begin fname = slice_str(listing, pos, nl_idx - 1); pos = nl_idx + 1; end
        if (ends_with(fname, ".jsonl") && starts_with(fname, clean)) begin
          match_cnt++; match_name = fname;
        end
      end
      if (match_cnt == 1) begin
        out_path = {sdir, "/", match_name};
        out_id = slice_str(match_name, 0, match_name.len() - 7);
        return 1'b1;
      end
    end
    return 1'b0;
  endfunction

  function automatic session_c session_load(input string spec, output string err_msg);
    string path, sid, content, line;
    int pos, nl_idx;
    session_c sess;
    log_entry_c e;
    agent_e ak;

    err_msg = "";
    if (!resolve_resume_path(spec, path, sid)) begin
      err_msg = {"session not found: ", spec};
      return null;
    end
    if (!fs_read_file(path, content)) begin
      err_msg = {"failed to read session: ", path};
      return null;
    end

    sess = new();
    sess.id = sid;
    sess.path = path;
    sess.file_created = 1'b1;

    pos = 0;
    while (pos < content.len()) begin
      nl_idx = str_find(content, "\n", pos);
      if (nl_idx < 0) begin line = slice_str(content, pos, content.len() - 1); pos = content.len(); end
      else            begin line = slice_str(content, pos, nl_idx - 1); pos = nl_idx + 1; end
      if (trim_ws(line).len() == 0) continue;
      e = parse_log_entry(line);
      if (e != null) begin
        if (e.kind == ENT_SESSION_START && sess.entries.size() == 0) begin
          sess.cwd = e.cwd;
          sess.git_branch = e.git_branch;
          sess.has_git_branch = e.has_git_branch;
          if (parse_agent_kind(e.agent, ak)) sess.root_agent = ak;
          sess.root_model = e.model;
        end
        sess.entries.push_back(e);
      end
    end
    return sess;
  endfunction

endpackage
