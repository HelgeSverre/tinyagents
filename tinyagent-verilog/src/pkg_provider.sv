package pkg_provider;
  import pkg_dpi::*;
  import pkg_util::*;
  import pkg_json::*;
  import pkg_types::*;
  import pkg_term::*;
  import pkg_session::*;
  import pkg_tools::*;

  typedef struct {
    string call_id;
    string name;
    string args_str;
  } pending_call_t;

  class stream_res_c;
    status_e       status;
    string         error_msg;
    string         stop_reason;
    usage_t        usage;
    string         text;
    pending_call_t calls[$];

    function new();
      status = ST_OK;
      stop_reason = "end_turn";
      usage = '{0, 0, 0, 1'b0};
    endfunction
  endclass

  function automatic string curl_quote(input string s);
    string out;
    int i;
    int unsigned c;
    out = "\"";
    for (i = 0; i < s.len(); i++) begin
      c = ubyte_at(s, i);
      if (c == 92 || c == 34) out = {out, "\\"};
      out = {out, slice_str(s, i, i)};
    end
    return {out, "\""};
  endfunction

  function automatic string build_openai_payload(
    config_c cfg, input agent_e agent, input string model, input string sys_prompt,
    const ref req_msg_c msgs[$], input bit stream, input int max_tok
  );
    string out, txt, args_s;
    int i, j, k;
    int tc_idx[$];
    bit first_tool;
    tool_def_t td;

    out = {"{\"model\":", json_quote(model),
           ",\"stream\":", stream ? "true,\"stream_options\":{\"include_usage\":true}" : "false",
           $sformatf(",\"max_completion_tokens\":%0d", max_tok)};
    if (cfg.reasoning_effort.len() > 0)
      out = {out, ",\"reasoning_effort\":", json_quote(cfg.reasoning_effort)};

    out = {out, ",\"messages\":[{\"role\":\"system\",\"content\":", json_quote(sys_prompt), "}"};

    for (i = 0; i < msgs.size(); i++) begin
      req_msg_c m = msgs[i];
      if (m.role == "user") begin
        txt = "";
        for (j = 0; j < m.blocks.size(); j++) begin
          if (m.blocks[j].kind == BLK_TOOL_RESULT) begin
            out = {out, ",{\"role\":\"tool\",\"tool_call_id\":", json_quote(m.blocks[j].id),
                   ",\"content\":", json_quote(m.blocks[j].is_error ? {"Error: ", m.blocks[j].text} : m.blocks[j].text), "}"};
          end else if (m.blocks[j].kind == BLK_TEXT) begin
            txt = {txt, m.blocks[j].text};
          end
        end
        if (txt.len() > 0) out = {out, ",{\"role\":\"user\",\"content\":", json_quote(txt), "}"};
      end else if (m.role == "assistant") begin
        txt = ""; tc_idx.delete();
        for (j = 0; j < m.blocks.size(); j++) begin
          if (m.blocks[j].kind == BLK_TEXT) txt = {txt, m.blocks[j].text};
          else if (m.blocks[j].kind == BLK_TOOL_USE) tc_idx.push_back(j);
        end
        out = {out, ",{\"role\":\"assistant\",\"content\":",
               (txt.len() > 0) ? json_quote(txt) : ((tc_idx.size() > 0) ? "null" : "\"\"")};
        if (tc_idx.size() > 0) begin
          out = {out, ",\"tool_calls\":["};
          for (k = 0; k < tc_idx.size(); k++) begin
            j = tc_idx[k];
            if (k > 0) out = {out, ","};
            args_s = (m.blocks[j].input_json.len() > 0) ? m.blocks[j].input_json : "{}";
            out = {out, "{\"id\":", json_quote(m.blocks[j].id),
                   ",\"type\":\"function\",\"function\":{\"name\":", json_quote(m.blocks[j].name),
                   ",\"arguments\":", json_quote(args_s), "}}"};
          end
          out = {out, "]"};
        end
        out = {out, "}"};
      end
    end

    out = {out, "],\"tools\":["};
    first_tool = 1'b1;
    for (i = 0; i < N_TOOLS; i++) begin
      if (!TOOL_MASK[agent][i]) continue;
      td = get_tool_def(i);
      if (!first_tool) out = {out, ","};
      first_tool = 1'b0;
      out = {out, "{\"type\":\"function\",\"function\":{\"name\":", json_quote(td.name),
             ",\"description\":", json_quote(td.description),
             ",\"parameters\":", td.input_schema, "}}"};
    end
    return {out, "]}"};
  endfunction

  function automatic string build_anthropic_payload(
    input agent_e agent, input string model, input string sys_prompt,
    const ref req_msg_c msgs[$], input bit stream, input int max_tok
  );
    req_msg_c merged[$];
    req_msg_c nm;
    string out, inp;
    int i, j, pass;
    bit first_blk, first_tool;
    tool_def_t td;

    for (i = 0; i < msgs.size(); i++) begin
      if (msgs[i].blocks.size() == 0) continue;
      if (merged.size() > 0 && merged[merged.size() - 1].role == msgs[i].role) begin
        for (j = 0; j < msgs[i].blocks.size(); j++)
          merged[merged.size() - 1].blocks.push_back(msgs[i].blocks[j]);
      end else begin
        nm = new(msgs[i].role);
        for (j = 0; j < msgs[i].blocks.size(); j++) nm.blocks.push_back(msgs[i].blocks[j]);
        merged.push_back(nm);
      end
    end

    out = {"{\"model\":", json_quote(model),
           $sformatf(",\"max_tokens\":%0d", max_tok),
           ",\"stream\":", stream ? "true" : "false",
           ",\"system\":", json_quote(sys_prompt),
           ",\"messages\":["};

    for (i = 0; i < merged.size(); i++) begin
      if (i > 0) out = {out, ","};
      out = {out, "{\"role\":", json_quote(merged[i].role), ",\"content\":["};
      first_blk = 1'b1;
      for (pass = 0; pass < 2; pass++) begin
        if (merged[i].role != "user" && pass == 1) break;
        for (j = 0; j < merged[i].blocks.size(); j++) begin
          content_block_t blk = merged[i].blocks[j];
          if (merged[i].role == "user") begin
            if (pass == 0 && blk.kind != BLK_TOOL_RESULT) continue;
            if (pass == 1 && blk.kind == BLK_TOOL_RESULT) continue;
          end
          case (blk.kind)
            BLK_TEXT: begin
              if (blk.text.len() == 0) continue;
              if (!first_blk) out = {out, ","};
              first_blk = 1'b0;
              out = {out, "{\"type\":\"text\",\"text\":", json_quote(blk.text), "}"};
            end
            BLK_TOOL_USE: begin
              if (!first_blk) out = {out, ","};
              first_blk = 1'b0;
              inp = (blk.input_json.len() > 0) ? blk.input_json : "{}";
              out = {out, "{\"type\":\"tool_use\",\"id\":", json_quote(blk.id),
                     ",\"name\":", json_quote(blk.name), ",\"input\":", inp, "}"};
            end
            BLK_TOOL_RESULT: begin
              if (!first_blk) out = {out, ","};
              first_blk = 1'b0;
              out = {out, "{\"type\":\"tool_result\",\"tool_use_id\":", json_quote(blk.id),
                     ",\"content\":", json_quote(blk.text),
                     ",\"is_error\":", blk.is_error ? "true" : "false", "}"};
            end
            default: ;
          endcase
        end
      end
      out = {out, "]}"};
    end

    out = {out, "],\"tools\":["};
    first_tool = 1'b1;
    for (i = 0; i < N_TOOLS; i++) begin
      if (!TOOL_MASK[agent][i]) continue;
      td = get_tool_def(i);
      if (!first_tool) out = {out, ","};
      first_tool = 1'b0;
      out = {out, "{\"name\":", json_quote(td.name),
             ",\"description\":", json_quote(td.description),
             ",\"input_schema\":", td.input_schema, "}"};
    end
    return {out, "]}"};
  endfunction

  function automatic string build_curl_config(config_c cfg, input provider_e prov, input string body_path);
    string url, out;
    url = (prov == PROV_ANTHROPIC) ? {cfg.anthropic_base_url, "/v1/messages"}
                                   : {cfg.openai_base_url, "/chat/completions"};
    out = {"url = ", curl_quote(url), "\n",
           "header = \"Content-Type: application/json\"\n",
           "header = \"Expect:\"\n"};
    if (prov == PROV_ANTHROPIC)
      out = {out, "header = ", curl_quote({"x-api-key: ", cfg.anthropic_api_key}), "\n",
             "header = \"anthropic-version: 2023-06-01\"\n"};
    else
      out = {out, "header = ", curl_quote({"Authorization: Bearer ", cfg.openai_api_key}), "\n"};
    return {out, "data-binary = ", curl_quote({"@", body_path}), "\n"};
  endfunction

  function automatic bit write_temp_body(input string payload, output string out_path);
    string base = {get_home_dir(), "/.tinyagent"};
    ensure_private_dir(base);
    out_path = {base, "/.req-", generate_uuid(), ".json"};
    return (dpi_write_file(out_path, payload, 'o600, 0) == 0);
  endfunction

  function automatic string read_all_pipe(input int fd);
    string out;
    int n;
    out = "";
    while (1) begin
      n = dpi_poll_read(fd, 5000);
      if (n <= 0) break;
      out = {out, dpi_last_chunk()};
    end
    return out;
  endfunction

  function automatic bit find_header_end(input string s, output int hend, output int bstart);
    int icrlf, ilf;
    icrlf = str_find(s, "\r\n\r\n");
    ilf   = str_find(s, "\n\n");
    if (icrlf >= 0 && (ilf < 0 || icrlf < ilf)) begin
      hend = icrlf; bstart = icrlf + 4; return 1'b1;
    end
    if (ilf >= 0) begin
      hend = ilf; bstart = ilf + 2; return 1'b1;
    end
    hend = 0; bstart = 0; return 1'b0;
  endfunction

  function automatic int parse_http_status(input string hdr);
    int nl_i, sp1, sp2, v;
    string line, rest, cstr;
    nl_i = str_find(hdr, "\n");
    line = (nl_i >= 0) ? slice_str(hdr, 0, nl_i - 1) : hdr;
    sp1 = str_find(line, " ");
    if (sp1 < 0) return 0;
    rest = trim_ws(slice_str(line, sp1 + 1, line.len() - 1));
    sp2 = str_find(rest, " ");
    cstr = (sp2 >= 0) ? slice_str(rest, 0, sp2 - 1) : rest;
    return parse_int_strict(cstr, v) ? v : 0;
  endfunction

  function automatic string extract_http_error(input int status_code, input string body);
    string trimmed, msg;
    json_doc doc;
    int err_i;
    trimmed = trim_ws(body);
    if (trimmed.len() > 0) begin
      doc = json_parse(trimmed);
      if (doc.ok && doc.nodes[doc.root].kind == J_OBJECT) begin
        err_i = doc.get_child(doc.root, "error");
        if (err_i >= 0 && doc.get_str(err_i, "message", msg) && msg.len() > 0) return msg;
        if (doc.get_str(doc.root, "message", msg) && msg.len() > 0) return msg;
      end
      return {$sformatf("HTTP %0d: ", status_code), first_line_truncated(trimmed, 200)};
    end
    return $sformatf("HTTP %0d", status_code);
  endfunction

  function automatic bit provider_debug_prompt(
    config_c cfg, input agent_e agent, input string sys_prompt, input string user_text,
    output string raw_json, output string err_msg
  );
    req_msg_c msgs[$];
    req_msg_c um;
    provider_e prov;
    string payload, body_path, curl_cfg, raw_out, raw_err, rem;
    int pid, out_fd, err_fd, code, rc, hend, bstart, http_st;

    raw_json = ""; err_msg = "";
    prov = cfg.agents[agent].provider;
    um = new("user");
    um.blocks.push_back('{BLK_TEXT, user_text, "", "", "", 1'b0});
    msgs.push_back(um);

    payload = (prov == PROV_ANTHROPIC)
      ? build_anthropic_payload(agent, cfg.agents[agent].model, sys_prompt, msgs, 1'b0, 1024)
      : build_openai_payload(cfg, agent, cfg.agents[agent].model, sys_prompt, msgs, 1'b0, 1024);

    if (!write_temp_body(payload, body_path)) begin err_msg = "failed to write temp request body"; return 1'b0; end
    curl_cfg = build_curl_config(cfg, prov, body_path);
    pid = dpi_spawn_curl(curl_cfg, out_fd, err_fd);
    if (pid < 0) begin rc = dpi_remove(body_path); err_msg = "failed to spawn curl"; return 1'b0; end

    raw_out = read_all_pipe(out_fd);
    raw_err = read_all_pipe(err_fd);
    dpi_close_fd(out_fd);
    dpi_close_fd(err_fd);
    code = dpi_reap_child(pid);
    rc = dpi_remove(body_path);

    if (code != 0) begin
      err_msg = trim_ws(raw_err);
      if (err_msg.len() == 0) err_msg = $sformatf("curl exited with %0d", code);
      return 1'b0;
    end

    rem = raw_out; http_st = 0;
    while (find_header_end(rem, hend, bstart)) begin
      http_st = parse_http_status(slice_str(rem, 0, hend - 1));
      rem = slice_str(rem, bstart, rem.len() - 1);
      if (http_st >= 100 && http_st < 200) continue;
      break;
    end
    if (http_st < 200 || http_st >= 300) begin
      err_msg = extract_http_error(http_st, rem);
      return 1'b0;
    end
    raw_json = rem;
    return 1'b1;
  endfunction

  // SSE stream helper class
  class sse_runner_c;
    stream_res_c sres;
    provider_e   prov;
    agent_e      agent;
    bit          done_seen;
    bit          prefix_printed;
    bit          ended_nl;
    string       cur_event;
    string       data_buf;
    string       cid_by_idx[int];

    function new(input provider_e p, input agent_e a);
      sres = new();
      prov = p;
      agent = a;
      done_seen = 1'b0;
      prefix_printed = 1'b0;
      ended_nl = 1'b0;
    endfunction

    function void emit_text(input string txt);
      if (txt.len() == 0) return;
      if (!prefix_printed) begin
        print_agent_prefix(agent);
        prefix_printed = 1'b1;
      end
      dpi_write_stdout(txt);
      sres.text = {sres.text, txt};
      ended_nl = (ubyte_at(txt, txt.len() - 1) == 10);
    endfunction

    function void reg_tool(input int t_idx, input string cid, input string tname);
      int k;
      cid_by_idx[t_idx] = cid;
      for (k = 0; k < sres.calls.size(); k++)
        if (sres.calls[k].call_id == cid) return;
      sres.calls.push_back('{cid, tname, ""});
    endfunction

    function void append_tool_args(input int t_idx, input string chunk_s);
      string cid;
      int k;
      if (chunk_s.len() == 0 || !cid_by_idx.exists(t_idx)) return;
      cid = cid_by_idx[t_idx];
      for (k = 0; k < sres.calls.size(); k++) begin
        if (sres.calls[k].call_id == cid) begin
          sres.calls[k].args_str = {sres.calls[k].args_str, chunk_s};
          return;
        end
      end
    endfunction

    function void handle_frame(input string ev_name, input string data_str);
      string trimmed, emsg, fr, txt, cid, fn_name, achunk, ev, cbt, dt, sr_s;
      json_doc doc;
      int r, err_i, u_i, det_i, ch_i, c0, d_i, tcs_i, cur, idx_v, fn_i, msg_i, cb_i, iv;
      bit ok;

      trimmed = trim_ws(data_str);
      if (trimmed.len() == 0) return;

      if (prov == PROV_OPENAI) begin
        if (trimmed == "[DONE]") begin done_seen = 1'b1; return; end
        doc = json_parse(trimmed);
        if (!doc.ok || doc.nodes[doc.root].kind != J_OBJECT) return;
        r = doc.root;

        err_i = doc.get_child(r, "error");
        if (err_i >= 0 && doc.get_str(err_i, "message", emsg)) begin
          sres.status = ST_ERROR; sres.error_msg = emsg; return;
        end

        u_i = doc.get_child(r, "usage");
        if (u_i >= 0 && doc.nodes[u_i].kind == J_OBJECT) begin
          if (doc.get_int(u_i, "prompt_tokens", iv))     begin sres.usage.input_tok = iv;  sres.usage.present = 1'b1; end
          if (doc.get_int(u_i, "completion_tokens", iv)) begin sres.usage.output_tok = iv; sres.usage.present = 1'b1; end
          det_i = doc.get_child(u_i, "prompt_tokens_details");
          if (det_i >= 0 && doc.get_int(det_i, "cached_tokens", iv)) sres.usage.cache_read = iv;
        end

        ch_i = doc.get_child(r, "choices");
        c0 = doc.array_item(ch_i, 0);
        if (c0 >= 0 && doc.nodes[c0].kind == J_OBJECT) begin
          if (doc.get_str(c0, "finish_reason", fr) && fr.len() > 0) begin
            if (fr == "stop")            sres.stop_reason = "end_turn";
            else if (fr == "tool_calls") sres.stop_reason = "tool_use";
            else if (fr == "length")     sres.stop_reason = "max_tokens";
            else                         sres.stop_reason = "end_turn";
          end
          d_i = doc.get_child(c0, "delta");
          if (d_i >= 0 && doc.nodes[d_i].kind == J_OBJECT) begin
            if (doc.get_str(d_i, "content", txt) && txt.len() > 0) emit_text(txt);
            tcs_i = doc.get_child(d_i, "tool_calls");
            if (tcs_i >= 0 && doc.nodes[tcs_i].kind == J_ARRAY) begin
              cur = doc.nodes[tcs_i].first_child;
              while (cur >= 0) begin
                if (doc.nodes[cur].kind == J_OBJECT) begin
                  if (!doc.get_int(cur, "index", idx_v)) idx_v = 0;
                  fn_i = doc.get_child(cur, "function");
                  if (doc.get_str(cur, "id", cid) && cid.len() > 0) begin
                    fn_name = "";
                    if (fn_i >= 0) ok = doc.get_str(fn_i, "name", fn_name);
                    reg_tool(idx_v, cid, fn_name);
                  end
                  if (fn_i >= 0 && doc.get_str(fn_i, "arguments", achunk) && achunk.len() > 0)
                    append_tool_args(idx_v, achunk);
                end
                cur = doc.nodes[cur].next_sibling;
              end
            end
          end
        end
      end else begin
        doc = json_parse(trimmed);
        if (!doc.ok || doc.nodes[doc.root].kind != J_OBJECT) return;
        r = doc.root;
        ev = ev_name;
        if (ev.len() == 0) ok = doc.get_str(r, "type", ev);

        if (ev == "error") begin
          err_i = doc.get_child(r, "error");
          if (err_i >= 0 && doc.get_str(err_i, "message", emsg)) begin sres.status = ST_ERROR; sres.error_msg = emsg; end
          else begin sres.status = ST_ERROR; sres.error_msg = "anthropic stream error"; end
        end else if (ev == "message_start") begin
          msg_i = doc.get_child(r, "message");
          if (msg_i >= 0) begin
            u_i = doc.get_child(msg_i, "usage");
            if (u_i >= 0) begin
              if (doc.get_int(u_i, "input_tokens", iv))            begin sres.usage.input_tok = iv;  sres.usage.present = 1'b1; end
              if (doc.get_int(u_i, "output_tokens", iv))           begin sres.usage.output_tok = iv; sres.usage.present = 1'b1; end
              if (doc.get_int(u_i, "cache_read_input_tokens", iv)) sres.usage.cache_read = iv;
            end
          end
        end else if (ev == "content_block_start") begin
          if (!doc.get_int(r, "index", idx_v)) idx_v = 0;
          cb_i = doc.get_child(r, "content_block");
          if (cb_i >= 0 && doc.get_str(cb_i, "type", cbt)) begin
            if (cbt == "tool_use") begin
              ok = doc.get_str(cb_i, "id", cid);
              ok = doc.get_str(cb_i, "name", fn_name);
              reg_tool(idx_v, cid, fn_name);
            end else if (cbt == "text") begin
              if (doc.get_str(cb_i, "text", txt) && txt.len() > 0) emit_text(txt);
            end
          end
        end else if (ev == "content_block_delta") begin
          if (!doc.get_int(r, "index", idx_v)) idx_v = 0;
          d_i = doc.get_child(r, "delta");
          if (d_i >= 0 && doc.get_str(d_i, "type", dt)) begin
            if (dt == "text_delta" && doc.get_str(d_i, "text", txt) && txt.len() > 0) emit_text(txt);
            else if (dt == "input_json_delta" && doc.get_str(d_i, "partial_json", achunk) && achunk.len() > 0)
              append_tool_args(idx_v, achunk);
          end
        end else if (ev == "message_delta") begin
          d_i = doc.get_child(r, "delta");
          if (d_i >= 0 && doc.get_str(d_i, "stop_reason", sr_s) && sr_s.len() > 0) sres.stop_reason = sr_s;
          u_i = doc.get_child(r, "usage");
          if (u_i >= 0) begin
            if (doc.get_int(u_i, "output_tokens", iv)) begin sres.usage.output_tok = iv; sres.usage.present = 1'b1; end
            if (doc.get_int(u_i, "input_tokens", iv))  begin sres.usage.input_tok = iv;  sres.usage.present = 1'b1; end
          end
        end else if (ev == "message_stop") begin
          done_seen = 1'b1;
        end
      end
    endfunction

    function void drain_lines(inout string raw_buf);
      int nl_i;
      string line, val;
      while (1) begin
        nl_i = str_find(raw_buf, "\n");
        if (nl_i < 0) break;
        line = slice_str(raw_buf, 0, nl_i - 1);
        if (line.len() > 0 && ubyte_at(line, line.len() - 1) == 13)
          line = slice_str(line, 0, line.len() - 2);
        raw_buf = slice_str(raw_buf, nl_i + 1, raw_buf.len() - 1);

        if (line.len() == 0) begin
          if (data_buf.len() > 0) begin
            handle_frame(cur_event, data_buf);
            data_buf = "";
          end
          cur_event = "";
          if (sres.status != ST_OK || done_seen) return;
        end else if (starts_with(line, "event:")) begin
          cur_event = trim_ws(slice_str(line, 6, line.len() - 1));
        end else if (starts_with(line, "data:")) begin
          val = slice_str(line, 5, line.len() - 1);
          if (val.len() > 0 && ubyte_at(val, 0) == 32) val = slice_str(val, 1, val.len() - 1);
          if (data_buf.len() > 0) data_buf = {data_buf, "\n"};
          data_buf = {data_buf, val};
        end
      end
    endfunction
  endclass

  function automatic stream_res_c provider_stream(
    config_c cfg, input agent_e agent, input string sys_prompt, const ref req_msg_c msgs[$]
  );
    provider_e prov;
    string payload, body_path, curl_cfg, raw_buf, err_body, raw_err;
    int pid, out_fd, err_fd, n, code, rc, hend, bstart, http_st;
    longint last_data_ms, idle_limit_ms;
    bit in_headers;
    sse_runner_c runner;

    prov = cfg.agents[agent].provider;
    runner = new(prov, agent);

    payload = (prov == PROV_ANTHROPIC)
      ? build_anthropic_payload(agent, cfg.agents[agent].model, sys_prompt, msgs, 1'b1, 32000)
      : build_openai_payload(cfg, agent, cfg.agents[agent].model, sys_prompt, msgs, 1'b1, 32000);

    if (!write_temp_body(payload, body_path)) begin
      runner.sres.status = ST_ERROR; runner.sres.error_msg = "failed to write temp request body";
      return runner.sres;
    end
    curl_cfg = build_curl_config(cfg, prov, body_path);
    pid = dpi_spawn_curl(curl_cfg, out_fd, err_fd);
    if (pid < 0) begin
      rc = dpi_remove(body_path);
      runner.sres.status = ST_ERROR; runner.sres.error_msg = "failed to spawn curl";
      return runner.sres;
    end
    dpi_set_active_pgid(pid);

    in_headers = 1'b1; http_st = 0; raw_buf = ""; err_body = "";
    last_data_ms = dpi_monotonic_ms();
    idle_limit_ms = longint'(cfg.idle_timeout_s) * 64'd1000;

    while (1) begin
      if (dpi_is_interrupted() != 0) begin
        dpi_kill_group_and_reap(pid, 200);
        runner.sres.status = ST_CANCELLED;
        break;
      end
      n = dpi_poll_read(out_fd, 100);
      if (n == -2 || dpi_is_interrupted() != 0) begin
        dpi_kill_group_and_reap(pid, 200);
        runner.sres.status = ST_CANCELLED;
        break;
      end else if (n == 0) begin
        if ((dpi_monotonic_ms() - last_data_ms) >= idle_limit_ms) begin
          dpi_kill_group_and_reap(pid, 200);
          runner.sres.status = ST_IDLE_TIMEOUT;
          runner.sres.error_msg = $sformatf("no data from %s for %0ds", provider_name(prov), cfg.idle_timeout_s);
          break;
        end
        continue;
      end else if (n < 0) begin
        break; // EOF
      end

      last_data_ms = dpi_monotonic_ms();
      raw_buf = {raw_buf, dpi_last_chunk()};

      if (in_headers) begin
        while (in_headers && find_header_end(raw_buf, hend, bstart)) begin
          http_st = parse_http_status(slice_str(raw_buf, 0, hend - 1));
          raw_buf = slice_str(raw_buf, bstart, raw_buf.len() - 1);
          if (http_st >= 100 && http_st < 200) continue;
          in_headers = 1'b0;
        end
      end

      if (!in_headers) begin
        if (http_st < 200 || http_st >= 300) begin
          err_body = {err_body, raw_buf};
          raw_buf = "";
        end else begin
          runner.drain_lines(raw_buf);
          if (runner.sres.status != ST_OK || runner.done_seen) begin
            if (runner.sres.status != ST_OK) dpi_kill_group_and_reap(pid, 200);
            break;
          end
        end
      end
    end

    if (runner.sres.status == ST_OK && !in_headers && http_st >= 200 && http_st < 300 && !runner.done_seen) begin
      if (raw_buf.len() > 0) begin raw_buf = {raw_buf, "\n"}; runner.drain_lines(raw_buf); end
      if (runner.data_buf.len() > 0) begin runner.handle_frame(runner.cur_event, runner.data_buf); runner.data_buf = ""; end
    end

    if (runner.prefix_printed && !runner.ended_nl) dpi_write_stdout("\n");

    dpi_set_active_pgid(0);
    raw_err = read_all_pipe(err_fd);
    dpi_close_fd(out_fd);
    dpi_close_fd(err_fd);
    code = (runner.sres.status == ST_OK) ? dpi_reap_child(pid) : 0;
    rc = dpi_remove(body_path);

    if (runner.sres.status == ST_OK) begin
      if (dpi_is_interrupted() != 0) runner.sres.status = ST_CANCELLED;
      else if (!in_headers && (http_st < 200 || http_st >= 300)) begin
        runner.sres.status = ST_ERROR;
        runner.sres.error_msg = extract_http_error(http_st, err_body);
      end else if (in_headers || (code != 0 && !runner.done_seen)) begin
        runner.sres.status = ST_ERROR;
        runner.sres.error_msg = trim_ws(raw_err);
        if (runner.sres.error_msg.len() == 0)
          runner.sres.error_msg = $sformatf("transport error (curl exit %0d)", code);
      end
    end
    return runner.sres;
  endfunction

endpackage
