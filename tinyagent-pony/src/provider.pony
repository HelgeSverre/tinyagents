use "collections"
use json = "json"

interface TextSink
  fun ref on_text(chunk: String)

class val ProviderSuccess
  let text: String
  let tool_calls: Array[ReqToolCall] val
  let stop_reason: String
  let in_tokens: U64
  let out_tokens: U64
  let cache_read: U64

  new val create(
    text': String,
    tool_calls': Array[ReqToolCall] val,
    stop_reason': String,
    in_tokens': U64,
    out_tokens': U64,
    cache_read': U64)
  =>
    text = text'
    tool_calls = tool_calls'
    stop_reason = stop_reason'
    in_tokens = in_tokens'
    out_tokens = out_tokens'
    cache_read = cache_read'

class val ProviderCancelled
  let partial_text: String
  new val create(partial_text': String) => partial_text = partial_text'

class val ProviderError
  let message: String
  new val create(message': String) => message = message'

type ProviderOutcome is (ProviderSuccess | ProviderCancelled | ProviderError)

class _PendingToolCall
  var id: String
  var name: String
  let args: String ref

  new create(id': String = "", name': String = "") =>
    id = id'
    name = name'
    args = String

primitive ProviderClient
  fun debug_prompt(
    cfg: AppConfig,
    agent_cfg: AgentConfig,
    system_prompt: String,
    user_text: String,
    tools: Array[ToolSpec] val): (String, Bool)
  =>
    let turns = recover val [ReqTurn("user", user_text)] end
    (let url, let headers, let body) =
      if agent_cfg.provider == "anthropic" then
        _build_anthropic_req(cfg, agent_cfg, system_prompt, turns, tools, false, 1024)
      else
        _build_openai_req(cfg, agent_cfg, system_prompt, turns, tools, false, 1024)
      end

    let h = @ta_http_start(url.cstring(), headers.cstring(), body.cstring(), body.size(), cfg.idle_timeout_s)
    if h.is_null() then
      return ("failed to start curl", false)
    end

    let raw = String
    let chunk_buf = Array[U8].init(0, 8192)
    var aborted = false
    while true do
      let n = @ta_http_read_chunk(h, chunk_buf.cpointer(), chunk_buf.size())
      if n > 0 then
        var i: USize = 0
        while i < n.usize() do
          try raw.push(chunk_buf(i)?) end
          i = i + 1
        end
      elseif n == 0 then
        break
      else
        aborted = true
        break
      end
    end
    var err_ptr = Pointer[U8]
    let curl_rc = @ta_http_finish(h, if aborted then I64(1) else I64(0) end, addressof err_ptr)
    let curl_err = match Posix.take_cstr(err_ptr) | let s: String => s else "" end

    let raw_val: String = raw.clone()
    (let status, let resp_body) = _split_http_headers(raw_val)
    if status == 0 then
      let msg = if curl_err.size() > 0 then curl_err else "transport error (curl exit " + curl_rc.string() + ")" end
      return (msg, false)
    end
    (resp_body, (status >= 200) and (status < 300))

  fun stream_turn(
    cfg: AppConfig,
    agent_cfg: AgentConfig,
    system_prompt: String,
    turns: Array[ReqTurn] val,
    tools: Array[ToolSpec] val,
    sink: TextSink): ProviderOutcome
  =>
    (let url, let headers, let body) =
      if agent_cfg.provider == "anthropic" then
        _build_anthropic_req(cfg, agent_cfg, system_prompt, turns, tools, true, 32000)
      else
        _build_openai_req(cfg, agent_cfg, system_prompt, turns, tools, true, 32000)
      end

    let h = @ta_http_start(url.cstring(), headers.cstring(), body.cstring(), body.size(), cfg.idle_timeout_s)
    if h.is_null() then
      return ProviderError("failed to start curl")
    end

    let is_anthropic = agent_cfg.provider == "anthropic"
    let chunk_buf = Array[U8].init(0, 8192)
    let header_acc = String
    var headers_done = false
    var http_status: I64 = 0
    let err_body = String
    let line_buf = String

    let text_acc = String
    let pending_tools = Map[I64, _PendingToolCall]
    let tool_order = Array[I64]
    var stop_reason: String = "end_turn"
    var in_tok: U64 = 0
    var out_tok: U64 = 0
    var cache_read: U64 = 0
    var current_event: String = ""
    var stream_err: (String | None) = None
    var cancelled = false
    var idle_timed_out = false
    var stream_done = false

    while not stream_done do
      let n = @ta_http_read_chunk(h, chunk_buf.cpointer(), chunk_buf.size())
      if n == -1 then
        cancelled = true
        break
      elseif n == -2 then
        idle_timed_out = true
        break
      elseif n < 0 then
        stream_err = "transport read error"
        break
      elseif n == 0 then
        break
      end

      let piece = recover iso String(n.usize()) end
      var i: USize = 0
      while i < n.usize() do
        try piece.push(chunk_buf(i)?) end
        i = i + 1
      end
      let piece_val: String = consume piece

      if not headers_done then
        header_acc.append(piece_val)
        while not headers_done do
          (let found, let st, let rest) = _try_pop_header_block(header_acc.clone())
          if not found then break end
          if st == 100 then
            // 100 Continue — keep waiting for real response headers
            header_acc.clear()
            header_acc.append(rest)
            continue
          end
          http_status = st
          headers_done = true
          if (http_status < 200) or (http_status >= 300) then
            err_body.append(rest)
          else
            line_buf.append(rest)
          end
        end
      else
        if (http_status < 200) or (http_status >= 300) then
          err_body.append(piece_val)
        else
          line_buf.append(piece_val)
        end
      end

      if headers_done and (http_status >= 200) and (http_status < 300) then
        while true do
          try
            let nl = line_buf.find("\n")?
            var line: String = line_buf.substring(0, nl)
            let rem: String = line_buf.substring(nl + 1)
            line_buf.clear()
            line_buf.append(rem)
            if (line.size() > 0) and (try line(line.size() - 1)? == '\r' else false end) then
              line = line.substring(0, (line.size() - 1).isize())
            end
            if is_anthropic then
              match _process_anthropic_line(
                line, current_event, text_acc, pending_tools, tool_order, sink)
              | (let ev: String, let sr: (String | None), let it: (U64 | None), let ot: (U64 | None), let cr: (U64 | None), let er: (String | None), let dn: Bool) =>
                current_event = ev
                match sr | let s: String => stop_reason = s end
                match it | let v: U64 => in_tok = v end
                match ot | let v: U64 => out_tok = v end
                match cr | let v: U64 => cache_read = v end
                match er | let e: String => stream_err = e; stream_done = true end
                if dn then stream_done = true end
              end
            else
              match _process_openai_line(
                line, text_acc, pending_tools, tool_order, sink)
              | (let sr: (String | None), let it: (U64 | None), let ot: (U64 | None), let cr: (U64 | None), let er: (String | None), let dn: Bool) =>
                match sr | let s: String => stop_reason = s end
                match it | let v: U64 => in_tok = v end
                match ot | let v: U64 => out_tok = v end
                match cr | let v: U64 => cache_read = v end
                match er | let e: String => stream_err = e; stream_done = true end
                if dn then stream_done = true end
              end
            end
            if stream_done then break end
          else
            break
          end
        end
      end
    end

    let abort_curl: I64 = if cancelled or idle_timed_out or stream_done then 1 else 0 end
    var err_ptr = Pointer[U8]
    let curl_rc = @ta_http_finish(h, abort_curl, addressof err_ptr)
    let curl_err = match Posix.take_cstr(err_ptr) | let s: String => s else "" end

    if cancelled or Posix.sigint_check() then
      return ProviderCancelled(text_acc.clone())
    end
    if idle_timed_out then
      return ProviderError("no data from " + agent_cfg.provider + " for " + cfg.idle_timeout_s.string() + "s")
    end
    match stream_err
    | let e: String => return ProviderError(e)
    end
    if not headers_done then
      let msg = if curl_err.size() > 0 then _trim_str(curl_err) else "HTTP request failed (curl exit " + curl_rc.string() + ")" end
      return ProviderError(msg)
    end
    if (http_status < 200) or (http_status >= 300) then
      return ProviderError(_extract_http_error(http_status, err_body.clone()))
    end

    // Finalize tool calls
    let calls = recover iso Array[ReqToolCall] end
    for idx in tool_order.values() do
      try
        let ptc = pending_tools(idx)?
        let args_str: String = ptc.args.clone()
        let parsed_args =
          if args_str.size() > 0 then
            match JHelp.parse_obj(args_str)
            | let o: json.JSONObject => o
            else json.JSONObject
            end
          else
            json.JSONObject
          end
        calls.push(ReqToolCall(ptc.id, ptc.name, parsed_args))
      end
    end

    ProviderSuccess(text_acc.clone(), consume calls, stop_reason, in_tok, out_tok, cache_read)

  fun _process_openai_line(
    line: String,
    text_acc: String ref,
    pending_tools: Map[I64, _PendingToolCall],
    tool_order: Array[I64],
    sink: TextSink): ((String | None), (U64 | None), (U64 | None), (U64 | None), (String | None), Bool)
  =>
    if not line.at("data: ", 0) then
      return (None, None, None, None, None, false)
    end
    let payload: String = line.substring(6)
    if payload == "[DONE]" then
      return (None, None, None, None, None, true)
    end
    let obj = match JHelp.parse_obj(payload)
      | let o: json.JSONObject => o
      else return (None, None, None, None, None, false)
      end

    if obj.contains("error") then
      let eo = JHelp.obj_of(obj, "error")
      let msg = JHelp.str(eo, "message", "provider error")
      return (None, None, None, None, msg, true)
    end

    var sr: (String | None) = None
    var it: (U64 | None) = None
    var ot: (U64 | None) = None
    var cr: (U64 | None) = None

    match obj.get_or_else("usage", None)
    | let u: json.JSONObject =>
      it = JHelp.i64(u, "prompt_tokens").u64()
      ot = JHelp.i64(u, "completion_tokens").u64()
      let det = JHelp.obj_of(u, "prompt_tokens_details")
      cr = JHelp.i64(det, "cached_tokens").u64()
    end

    let choices = JHelp.arr_of(obj, "choices")
    if choices.size() > 0 then
      try
        match choices(0)?
        | let ch: json.JSONObject =>
          let delta = JHelp.obj_of(ch, "delta")
          match delta.get_or_else("content", None)
          | let txt: String if txt.size() > 0 =>
            text_acc.append(txt)
            sink.on_text(txt)
          end
          let tcs = JHelp.arr_of(delta, "tool_calls")
          for tc_v in tcs.values() do
            match tc_v
            | let tc: json.JSONObject =>
              let idx = JHelp.i64(tc, "index", 0)
              let entry = try
                pending_tools(idx)?
              else
                let n = _PendingToolCall
                pending_tools(idx) = n
                tool_order.push(idx)
                n
              end
              let cid = JHelp.str(tc, "id")
              if cid.size() > 0 then entry.id = cid end
              let fn_obj = JHelp.obj_of(tc, "function")
              let fname = JHelp.str(fn_obj, "name")
              if fname.size() > 0 then entry.name = fname end
              let fargs = JHelp.str(fn_obj, "arguments")
              if fargs.size() > 0 then entry.args.append(fargs) end
            end
          end
          match ch.get_or_else("finish_reason", None)
          | let fr: String if fr.size() > 0 =>
            sr = match fr
              | "tool_calls" => "tool_use"
              | "length" => "max_tokens"
              else "end_turn"
              end
          end
        end
      end
    end

    (sr, it, ot, cr, None, false)

  fun _process_anthropic_line(
    line: String,
    current_event: String,
    text_acc: String ref,
    pending_tools: Map[I64, _PendingToolCall],
    tool_order: Array[I64],
    sink: TextSink): (String, (String | None), (U64 | None), (U64 | None), (U64 | None), (String | None), Bool)
  =>
    if line.at("event: ", 0) then
      return (line.substring(7), None, None, None, None, None, false)
    end
    if not line.at("data: ", 0) then
      return (current_event, None, None, None, None, None, false)
    end
    let payload: String = line.substring(6)
    let obj = match JHelp.parse_obj(payload)
      | let o: json.JSONObject => o
      else return (current_event, None, None, None, None, None, false)
      end

    let ev_type = JHelp.str(obj, "type", current_event)
    var sr: (String | None) = None
    var it: (U64 | None) = None
    var ot: (U64 | None) = None
    var cr: (U64 | None) = None

    match ev_type
    | "message_start" =>
      let msg = JHelp.obj_of(obj, "message")
      let u = JHelp.obj_of(msg, "usage")
      it = JHelp.i64(u, "input_tokens").u64()
      cr = JHelp.i64(u, "cache_read_input_tokens").u64()
    | "content_block_start" =>
      let idx = JHelp.i64(obj, "index", 0)
      let cb = JHelp.obj_of(obj, "content_block")
      if JHelp.str(cb, "type") == "tool_use" then
        let ptc = _PendingToolCall(JHelp.str(cb, "id"), JHelp.str(cb, "name"))
        pending_tools(idx) = ptc
        tool_order.push(idx)
      end
    | "content_block_delta" =>
      let idx = JHelp.i64(obj, "index", 0)
      let delta = JHelp.obj_of(obj, "delta")
      let dt = JHelp.str(delta, "type")
      if dt == "text_delta" then
        let txt = JHelp.str(delta, "text")
        if txt.size() > 0 then
          text_acc.append(txt)
          sink.on_text(txt)
        end
      elseif dt == "input_json_delta" then
        let pj = JHelp.str(delta, "partial_json")
        if pj.size() > 0 then
          try pending_tools(idx)?.args.append(pj) end
        end
      end
    | "message_delta" =>
      let delta = JHelp.obj_of(obj, "delta")
      let r = JHelp.str(delta, "stop_reason")
      if r.size() > 0 then sr = r end
      let u = JHelp.obj_of(obj, "usage")
      if u.contains("output_tokens") then
        ot = JHelp.i64(u, "output_tokens").u64()
      end
    | "error" =>
      let eo = JHelp.obj_of(obj, "error")
      let emsg = JHelp.str(eo, "message", "anthropic error")
      return (current_event, sr, it, ot, cr, emsg, true)
    | "message_stop" =>
      return (current_event, sr, it, ot, cr, None, true)
    end

    (current_event, sr, it, ot, cr, None, false)

  fun _build_openai_req(
    cfg: AppConfig,
    agent_cfg: AgentConfig,
    system_prompt: String,
    turns: Array[ReqTurn] val,
    tools: Array[ToolSpec] val,
    stream: Bool,
    max_tokens: I64): (String, String, String)
  =>
    let url = cfg.openai_base_url + "/chat/completions"
    let key = cfg.api_key_for("openai")
    let headers = "header = \"Content-Type: application/json\"\n" +
      "header = \"Authorization: Bearer " + key + "\"\n"

    var msgs = json.JSONArray.push(
      json.JSONObject.update("role", "system").update("content", system_prompt))

    for t in turns.values() do
      if t.role == "user" then
        msgs = msgs.push(json.JSONObject.update("role", "user").update("content", t.text))
      elseif t.role == "assistant" then
        let content_v: json.JSONValue = if t.text.size() > 0 then t.text else None end
        var aobj = json.JSONObject.update("role", "assistant").update("content", content_v)
        if t.tool_calls.size() > 0 then
          var tcs = json.JSONArray
          for tc in t.tool_calls.values() do
            let fn_obj = json.JSONObject
              .update("name", tc.name)
              .update("arguments", tc.input.print())
            tcs = tcs.push(json.JSONObject
              .update("id", tc.id)
              .update("type", "function")
              .update("function", fn_obj))
          end
          aobj = aobj.update("tool_calls", tcs)
        end
        msgs = msgs.push(aobj)
      elseif t.role == "tool_results" then
        for tr in t.tool_results.values() do
          let body_txt = if tr.is_error then "Error: " + tr.content else tr.content end
          msgs = msgs.push(json.JSONObject
            .update("role", "tool")
            .update("tool_call_id", tr.call_id)
            .update("content", body_txt))
        end
      end
    end

    var tools_arr = json.JSONArray
    for ts in tools.values() do
      let fn_obj = json.JSONObject
        .update("name", ts.name)
        .update("description", ts.description)
        .update("parameters", ts.input_schema)
      tools_arr = tools_arr.push(json.JSONObject
        .update("type", "function")
        .update("function", fn_obj))
    end

    var req = json.JSONObject
      .update("model", agent_cfg.model)
      .update("stream", stream)
      .update("max_completion_tokens", max_tokens)
      .update("messages", msgs)
      .update("tools", tools_arr)

    if stream then
      req = req.update("stream_options", json.JSONObject.update("include_usage", true))
    end
    match cfg.openai_reasoning_effort
    | let eff: String =>
      req = req.update("reasoning_effort", eff)
    end

    (url, headers, req.print())

  fun _build_anthropic_req(
    cfg: AppConfig,
    agent_cfg: AgentConfig,
    system_prompt: String,
    turns: Array[ReqTurn] val,
    tools: Array[ToolSpec] val,
    stream: Bool,
    max_tokens: I64): (String, String, String)
  =>
    let url = cfg.anthropic_base_url + "/v1/messages"
    let key = cfg.api_key_for("anthropic")
    let headers = "header = \"Content-Type: application/json\"\n" +
      "header = \"x-api-key: " + key + "\"\n" +
      "header = \"anthropic-version: 2023-06-01\"\n"

    // Build messages, merging consecutive same-role turns and putting tool_results before text
    let roles = Array[String]
    let blocks_list = Array[Array[json.JSONObject]]

    for t in turns.values() do
      let eff_role: String = if t.role == "assistant" then "assistant" else "user" end
      let new_blocks = Array[json.JSONObject]
      if t.role == "user" then
        new_blocks.push(json.JSONObject.update("type", "text").update("text", t.text))
      elseif t.role == "tool_results" then
        for tr in t.tool_results.values() do
          new_blocks.push(json.JSONObject
            .update("type", "tool_result")
            .update("tool_use_id", tr.call_id)
            .update("content", tr.content)
            .update("is_error", tr.is_error))
        end
      elseif t.role == "assistant" then
        if t.text.size() > 0 then
          new_blocks.push(json.JSONObject.update("type", "text").update("text", t.text))
        end
        for tc in t.tool_calls.values() do
          new_blocks.push(json.JSONObject
            .update("type", "tool_use")
            .update("id", tc.id)
            .update("name", tc.name)
            .update("input", tc.input))
        end
      end

      if (roles.size() > 0) and (try roles(roles.size() - 1)? == eff_role else false end) then
        try
          let prev = blocks_list(blocks_list.size() - 1)?
          if t.role == "tool_results" then
            // tool_result blocks go before any text blocks in a merged user message
            let merged = Array[json.JSONObject]
            for b in new_blocks.values() do merged.push(b) end
            for b in prev.values() do merged.push(b) end
            blocks_list(blocks_list.size() - 1)? = merged
          else
            for b in new_blocks.values() do prev.push(b) end
          end
        end
      else
        roles.push(eff_role)
        blocks_list.push(new_blocks)
      end
    end

    var msgs = json.JSONArray
    var i: USize = 0
    while i < roles.size() do
      try
        let r = roles(i)?
        let blks = blocks_list(i)?
        var barr = json.JSONArray
        for b in blks.values() do barr = barr.push(b) end
        msgs = msgs.push(json.JSONObject.update("role", r).update("content", barr))
      end
      i = i + 1
    end

    var tools_arr = json.JSONArray
    for ts in tools.values() do
      tools_arr = tools_arr.push(json.JSONObject
        .update("name", ts.name)
        .update("description", ts.description)
        .update("input_schema", ts.input_schema))
    end

    let req = json.JSONObject
      .update("model", agent_cfg.model)
      .update("max_tokens", max_tokens)
      .update("system", system_prompt)
      .update("stream", stream)
      .update("messages", msgs)
      .update("tools", tools_arr)

    (url, headers, req.print())

  fun _try_pop_header_block(raw: String): (Bool, I64, String) =>
    var sep_pos: ISize = -1
    var sep_len: ISize = 0
    try
      sep_pos = raw.find("\r\n\r\n")?
      sep_len = 4
    else
      try
        sep_pos = raw.find("\n\n")?
        sep_len = 2
      else
        return (false, 0, raw)
      end
    end
    let head: String = raw.substring(0, sep_pos)
    let rest: String = raw.substring(sep_pos + sep_len)
    let status = _parse_status_line(head)
    (true, status, rest)

  fun _split_http_headers(raw: String): (I64, String) =>
    var cur = raw
    var last_status: I64 = 0
    while true do
      (let found, let st, let rest) = _try_pop_header_block(cur)
      if not found then break end
      last_status = st
      cur = rest
      if st != 100 then break end
    end
    (last_status, cur)

  fun _parse_status_line(head: String): I64 =>
    // "HTTP/1.1 200 OK..."
    try
      let sp1 = head.find(" ")?
      let after = head.substring(sp1 + 1)
      var end_i: ISize = 0
      while end_i < after.size().isize() do
        let c = after(end_i.usize())?
        if (c < '0') or (c > '9') then break end
        end_i = end_i + 1
      end
      if end_i > 0 then
        after.substring(0, end_i).i64()?
      else
        0
      end
    else
      0
    end

  fun _extract_http_error(status: I64, body: String): String =>
    match JHelp.parse_obj(body)
    | let o: json.JSONObject =>
      match o.get_or_else("error", None)
      | let eo: json.JSONObject =>
        let m = JHelp.str(eo, "message")
        if m.size() > 0 then return m end
      | let es: String if es.size() > 0 => return es
      end
      let m2 = JHelp.str(o, "message")
      if m2.size() > 0 then return m2 end
    end
    let t = _trim_str(body)
    if t.size() > 0 then t else "HTTP " + status.string() end

  fun _trim_str(s: String): String =>
    var a: USize = 0
    var b: USize = s.size()
    while (a < b) and (try let c = s(a)?; (c == ' ') or (c == '\n') or (c == '\r') or (c == '\t') else false end) do
      a = a + 1
    end
    while (b > a) and (try let c = s(b - 1)?; (c == ' ') or (c == '\n') or (c == '\r') or (c == '\t') else false end) do
      b = b - 1
    end
    s.substring(a.isize(), b.isize())
