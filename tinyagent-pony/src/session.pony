use "collections"
use json = "json"

primitive JHelp
  fun str(obj: json.JSONObject, key: String, default: String = ""): String =>
    match obj.get_or_else(key, None)
    | let s: String => s
    else default
    end

  fun opt_str(obj: json.JSONObject, key: String): (String | None) =>
    match obj.get_or_else(key, None)
    | let s: String => s
    else None
    end

  fun i64(obj: json.JSONObject, key: String, default: I64 = 0): I64 =>
    match obj.get_or_else(key, None)
    | let n: I64 => n
    | let f: F64 => f.i64()
    else default
    end

  fun bool(obj: json.JSONObject, key: String, default: Bool = false): Bool =>
    match obj.get_or_else(key, None)
    | let b: Bool => b
    else default
    end

  fun obj_of(obj: json.JSONObject, key: String): json.JSONObject =>
    match obj.get_or_else(key, None)
    | let o: json.JSONObject => o
    else json.JSONObject
    end

  fun arr_of(obj: json.JSONObject, key: String): json.JSONArray =>
    match obj.get_or_else(key, None)
    | let a: json.JSONArray => a
    else json.JSONArray
    end

  fun parse_obj(s: String): (json.JSONObject | None) =>
    match json.JSONParser.parse(s)
    | let o: json.JSONObject => o
    else None
    end

class val ReqToolCall
  let id: String
  let name: String
  let input: json.JSONObject

  new val create(id': String, name': String, input': json.JSONObject) =>
    id = id'
    name = name'
    input = input'

class val ReqToolResult
  let call_id: String
  let content: String
  let is_error: Bool

  new val create(call_id': String, content': String, is_error': Bool) =>
    call_id = call_id'
    content = content'
    is_error = is_error'

class val ReqTurn
  let role: String // "user" | "assistant" | "tool_results"
  let text: String
  let tool_calls: Array[ReqToolCall] val
  let tool_results: Array[ReqToolResult] val

  new val create(
    role': String,
    text': String = "",
    tool_calls': Array[ReqToolCall] val = recover val Array[ReqToolCall] end,
    tool_results': Array[ReqToolResult] val = recover val Array[ReqToolResult] end)
  =>
    role = role'
    text = text'
    tool_calls = tool_calls'
    tool_results = tool_results'

class val SessionEntry
  let index: USize
  let raw: String
  let obj: json.JSONObject

  new val create(index': USize, raw': String, obj': json.JSONObject) =>
    index = index'
    raw = raw'
    obj = obj'

class Session
  let id: String
  let path: String
  let dir_path: String
  let entries: Array[SessionEntry]
  var created_on_disk: Bool
  var initial_cwd: String
  var initial_git_branch: (String | None)
  var initial_agent: String
  var initial_model: String
  var last_used_tokens: U64

  new create_new(
    sessions_dir: String,
    cwd': String,
    git_branch': (String | None),
    agent': String,
    model': String)
  =>
    id = Posix.ulid()
    path = sessions_dir + "/" + id + ".jsonl"
    dir_path = sessions_dir + "/" + id
    entries = Array[SessionEntry]
    created_on_disk = false
    initial_cwd = cwd'
    initial_git_branch = git_branch'
    initial_agent = agent'
    initial_model = model'
    last_used_tokens = 0

  new create_loaded(id': String, path': String, dir_path': String) =>
    id = id'
    path = path'
    dir_path = dir_path'
    entries = Array[SessionEntry]
    created_on_disk = true
    initial_cwd = Posix.getcwd()
    initial_git_branch = None
    initial_agent = "coder"
    initial_model = "gpt-6-luna"
    last_used_tokens = 0

  fun ref ensure_started(sessions_dir: String): Bool =>
    if created_on_disk then return true end
    if not Posix.mkdir_0700(sessions_dir) then return false end
    let branch_val: json.JSONValue = match initial_git_branch
      | let b: String => b
      else None
      end
    let start_obj = json.JSONObject
      .update("type", "session_start")
      .update("id", Posix.ulid())
      .update("ts", Posix.now_rfc3339())
      .update("cwd", initial_cwd)
      .update("git_branch", branch_val)
      .update("agent", initial_agent)
      .update("model", initial_model)
    created_on_disk = true
    append_obj(start_obj)

  fun ref append_obj(obj: json.JSONObject): Bool =>
    let raw: String = obj.print()
    let idx = entries.size()
    entries.push(SessionEntry(idx, raw, obj))
    Posix.append_file_0600(path, raw + "\n")

  fun ref log_user_message(sessions_dir: String, agent: String, text: String): Bool =>
    if not ensure_started(sessions_dir) then return false end
    let content = json.JSONArray.push(
      json.JSONObject.update("type", "text").update("text", text))
    let obj = json.JSONObject
      .update("type", "message")
      .update("id", Posix.ulid())
      .update("ts", Posix.now_rfc3339())
      .update("role", "user")
      .update("agent", agent)
      .update("content", content)
    append_obj(obj)

  fun ref log_assistant_message(
    sessions_dir: String,
    agent: String,
    content: json.JSONArray,
    stop_reason: String,
    in_tok: U64,
    out_tok: U64,
    cache_read: U64,
    include_usage: Bool): Bool
  =>
    if not ensure_started(sessions_dir) then return false end
    var obj = json.JSONObject
      .update("type", "message")
      .update("id", Posix.ulid())
      .update("ts", Posix.now_rfc3339())
      .update("role", "assistant")
      .update("agent", agent)
      .update("content", content)
      .update("stop_reason", stop_reason)
    if include_usage then
      let usage = json.JSONObject
        .update("in", in_tok.i64())
        .update("out", out_tok.i64())
        .update("cache_read", cache_read.i64())
      obj = obj.update("usage", usage)
    end
    append_obj(obj)

  fun ref log_tool_use(
    sessions_dir: String,
    agent: String,
    call_id: String,
    name: String,
    input: json.JSONObject): Bool
  =>
    if not ensure_started(sessions_dir) then return false end
    let obj = json.JSONObject
      .update("type", "tool_use")
      .update("id", Posix.ulid())
      .update("ts", Posix.now_rfc3339())
      .update("agent", agent)
      .update("call_id", call_id)
      .update("name", name)
      .update("input", input)
    append_obj(obj)

  fun ref log_tool_result(
    sessions_dir: String,
    agent: String,
    call_id: String,
    is_error: Bool,
    content: String,
    truncated: Bool,
    original_bytes: USize): Bool
  =>
    if not ensure_started(sessions_dir) then return false end
    let obj = json.JSONObject
      .update("type", "tool_result")
      .update("id", Posix.ulid())
      .update("ts", Posix.now_rfc3339())
      .update("agent", agent)
      .update("call_id", call_id)
      .update("is_error", is_error)
      .update("content", content)
      .update("truncated", truncated)
      .update("original_bytes", original_bytes.i64())
    append_obj(obj)

  fun ref log_delegate_start(
    sessions_dir: String,
    from_agent: String,
    to_agent: String,
    parent_call_id: String,
    brief: String): Bool
  =>
    if not ensure_started(sessions_dir) then return false end
    let obj = json.JSONObject
      .update("type", "delegate_start")
      .update("id", Posix.ulid())
      .update("ts", Posix.now_rfc3339())
      .update("from", from_agent)
      .update("to", to_agent)
      .update("parent_call_id", parent_call_id)
      .update("brief", brief)
    append_obj(obj)

  fun ref log_delegate_end(
    sessions_dir: String,
    from_agent: String,
    to_agent: String,
    parent_call_id: String,
    summary: String): Bool
  =>
    if not ensure_started(sessions_dir) then return false end
    let obj = json.JSONObject
      .update("type", "delegate_end")
      .update("id", Posix.ulid())
      .update("ts", Posix.now_rfc3339())
      .update("from", from_agent)
      .update("to", to_agent)
      .update("parent_call_id", parent_call_id)
      .update("summary", summary)
    append_obj(obj)

  fun build_request(agent: String, budget_tokens: U64): (Array[ReqTurn] val, String) =>
    // Step 1: collect active agent's request-relevant entries (message, tool_result),
    // skipping standalone tool_use and anything nested inside delegate_start..delegate_end
    // when this agent is the caller.
    let agent_entries = Array[SessionEntry]
    var delegate_depth: USize = 0
    for e in entries.values() do
      let typ = JHelp.str(e.obj, "type")
      if typ == "delegate_start" then
        let from_a = JHelp.str(e.obj, "from")
        if (from_a == agent) or (delegate_depth > 0) then
          delegate_depth = delegate_depth + 1
        end
        continue
      elseif typ == "delegate_end" then
        if delegate_depth > 0 then
          delegate_depth = delegate_depth - 1
        end
        continue
      end
      if delegate_depth > 0 then
        continue
      end
      if (typ == "message") or (typ == "tool_result") then
        let ea = JHelp.str(e.obj, "agent", initial_agent)
        if ea == agent then
          agent_entries.push(e)
        end
      end
    end

    // Step 2: safe buffer — walk backwards from newest entry until token budget
    var kept_start: USize = agent_entries.size()
    var running_tok: U64 = 0
    var i: USize = agent_entries.size()
    while i > 0 do
      i = i - 1
      try
        let e = agent_entries(i)?
        let tok: U64 = (e.raw.size().u64() + 3) / 4
        if (kept_start < agent_entries.size()) and ((running_tok + tok) > budget_tokens) then
          break
        end
        running_tok = running_tok + tok
        kept_start = i
      end
    end

    // Ensure the newest user turn is always kept even if it exceeded budget
    var has_user = false
    var j: USize = kept_start
    while j < agent_entries.size() do
      try
        let e = agent_entries(j)?
        if (JHelp.str(e.obj, "type") == "message") and (JHelp.str(e.obj, "role") == "user") then
          has_user = true
          break
        end
      end
      j = j + 1
    end
    if (not has_user) and (agent_entries.size() > 0) then
      var k: USize = agent_entries.size()
      while k > 0 do
        k = k - 1
        try
          let e = agent_entries(k)?
          if (JHelp.str(e.obj, "type") == "message") and (JHelp.str(e.obj, "role") == "user") then
            kept_start = k
            break
          end
        end
      end
    end

    // Step 3: Repair rule 0 — drop leading non-user entries
    while kept_start < agent_entries.size() do
      try
        let e = agent_entries(kept_start)?
        if (JHelp.str(e.obj, "type") == "message") and (JHelp.str(e.obj, "role") == "user") then
          break
        end
      end
      kept_start = kept_start + 1
    end

    // Compute history manifest
    let last_idx: USize = if entries.size() > 0 then entries.size() - 1 else 0 end
    let manifest: String =
      if kept_start == 0 then
        "History: entries 0.." + last_idx.string() + " are all in context."
      else
        let first_kept_log_idx: USize =
          try agent_entries(kept_start)?.index else 0 end
        let k_val: USize = if first_kept_log_idx > 0 then first_kept_log_idx - 1 else 0 end
        "History: entries 0.." + k_val.string() +
          " are not in context; call read_history to fetch them. Entries " +
          (k_val + 1).string() + ".." + last_idx.string() + " follow."
      end

    // Step 4: Repair tool_use / tool_result pairing (rules 2, 3, 4)
    // Index all tool_results in the kept slice by call_id (keep first on duplicate)
    let results_by_id = Map[String, ReqToolResult]
    var idx = kept_start
    while idx < agent_entries.size() do
      try
        let e = agent_entries(idx)?
        if JHelp.str(e.obj, "type") == "tool_result" then
          let cid = JHelp.str(e.obj, "call_id")
          if (cid.size() > 0) and (not results_by_id.contains(cid)) then
            results_by_id(cid) = ReqToolResult(
              cid,
              JHelp.str(e.obj, "content"),
              JHelp.bool(e.obj, "is_error"))
          end
        end
      end
      idx = idx + 1
    end

    let turns = recover iso Array[ReqTurn] end
    let seen_calls = Set[String]
    idx = kept_start
    while idx < agent_entries.size() do
      try
        let e = agent_entries(idx)?
        if JHelp.str(e.obj, "type") == "message" then
          let role = JHelp.str(e.obj, "role")
          let content_arr = JHelp.arr_of(e.obj, "content")
          if role == "user" then
            let txt = recover iso String end
            for blk in content_arr.values() do
              match blk
              | let bo: json.JSONObject =>
                if JHelp.str(bo, "type") == "text" then
                  txt.append(JHelp.str(bo, "text"))
                end
              end
            end
            turns.push(ReqTurn("user", consume txt))
          elseif role == "assistant" then
            let txt = recover iso String end
            let tcalls = recover iso Array[ReqToolCall] end
            let tcall_ids = Array[String]
            for blk in content_arr.values() do
              match blk
              | let bo: json.JSONObject =>
                let bt = JHelp.str(bo, "type")
                if bt == "text" then
                  txt.append(JHelp.str(bo, "text"))
                elseif bt == "tool_use" then
                  let cid = JHelp.str(bo, "id")
                  if (cid.size() > 0) and (not seen_calls.contains(cid)) then
                    seen_calls.set(cid)
                    let name = JHelp.str(bo, "name")
                    let inp = JHelp.obj_of(bo, "input")
                    tcalls.push(ReqToolCall(cid, name, inp))
                    tcall_ids.push(cid)
                  end
                end
              end
            end
            let txt_val: String = consume txt
            let tcalls_val: Array[ReqToolCall] val = consume tcalls
            if (txt_val.size() > 0) or (tcalls_val.size() > 0) then
              turns.push(ReqTurn("assistant", txt_val, tcalls_val))
              if tcall_ids.size() > 0 then
                let res_arr = recover iso Array[ReqToolResult] end
                for cid in tcall_ids.values() do
                  try
                    res_arr.push(results_by_id(cid)?)
                  else
                    res_arr.push(ReqToolResult(
                      cid,
                      "[tool call interrupted: no result recorded]",
                      true))
                  end
                end
                turns.push(ReqTurn("tool_results", "", recover val Array[ReqToolCall] end, consume res_arr))
              end
            end
          end
        end
      end
      idx = idx + 1
    end

    (consume turns, manifest)

  fun read_history(
    offset: USize,
    limit: USize,
    types: (Array[String] val | None),
    role_filter: (String | None),
    query: (String | None),
    expand_index: (USize | None)): (String, Bool)
  =>
    match expand_index
    | let ei: USize =>
      try
        return (entries(ei)?.raw, false)
      else
        return ("entry index " + ei.string() + " out of range (0.." +
          (if entries.size() > 0 then (entries.size() - 1).string() else "0" end) + ")", true)
      end
    end

    let q_lower: (String | None) = match query
      | let q: String if q.size() > 0 => q.lower()
      else None
      end

    let out = recover iso String end
    var count: USize = 0
    var i = offset
    while (i < entries.size()) and (count < limit) do
      try
        let e = entries(i)?
        let typ = JHelp.str(e.obj, "type")
        var keep = true
        match types
        | let ts: Array[String] val if ts.size() > 0 =>
          var found = false
          for t in ts.values() do
            if t == typ then found = true; break end
          end
          if not found then keep = false end
        end
        match role_filter
        | let rf: String if rf.size() > 0 =>
          if JHelp.str(e.obj, "role") != rf then keep = false end
        end
        if keep then
          let line = _format_history_line(e)
          match q_lower
          | let ql: String =>
            if not line.lower().contains(ql) then keep = false end
          end
          if keep then
            if count > 0 then out.push('\n') end
            out.append(line)
            count = count + 1
          end
        end
      end
      i = i + 1
    end
    (consume out, false)

  fun _format_history_line(e: SessionEntry): String =>
    let typ = JHelp.str(e.obj, "type")
    let ts = JHelp.str(e.obj, "ts")
    let agent = JHelp.str(e.obj, "agent")
    let who: String =
      if typ == "session_start" then
        "-"
      elseif typ == "message" then
        agent + "/" + JHelp.str(e.obj, "role")
      elseif typ == "tool_use" then
        agent + "/" + JHelp.str(e.obj, "name")
      elseif typ == "tool_result" then
        agent + "/" + JHelp.str(e.obj, "call_id")
      elseif (typ == "delegate_start") or (typ == "delegate_end") then
        JHelp.str(e.obj, "from") + "→" + JHelp.str(e.obj, "to")
      else
        "-"
      end

    let raw_preview: String =
      if typ == "session_start" then
        JHelp.str(e.obj, "agent") + " " + JHelp.str(e.obj, "model") + " in " + JHelp.str(e.obj, "cwd")
      elseif typ == "message" then
        let buf = recover iso String end
        for blk in JHelp.arr_of(e.obj, "content").values() do
          match blk
          | let bo: json.JSONObject =>
            let bt = JHelp.str(bo, "type")
            if bt == "text" then
              buf.append(JHelp.str(bo, "text"))
            elseif bt == "tool_use" then
              if buf.size() > 0 then buf.push(' ') end
              buf.append("[tool_use:" + JHelp.str(bo, "name") + "]")
            end
          end
        end
        consume buf
      elseif typ == "tool_use" then
        JHelp.obj_of(e.obj, "input").print()
      elseif typ == "tool_result" then
        JHelp.str(e.obj, "content")
      elseif typ == "delegate_start" then
        JHelp.str(e.obj, "brief")
      elseif typ == "delegate_end" then
        JHelp.str(e.obj, "summary")
      else
        e.raw
      end

    let clean = _single_line_trunc(raw_preview, 200)
    "[" + e.index.string() + "] " + ts + " " + typ + " " + who + ": " + clean

  fun _single_line_trunc(s: String, max_chars: USize): String =>
    let out = recover iso String end
    var count: USize = 0
    for cp in s.runes() do
      if count >= max_chars then break end
      if (cp == '\n') or (cp == '\r') then
        out.push(' ')
      else
        out.push_utf32(cp)
      end
      count = count + 1
    end
    consume out

primitive SessionLoader
  fun load(sessions_dir: String, id_or_last: String): (Session | String) =>
    let target_id: String =
      if id_or_last == "last" then
        match _find_last_id(sessions_dir)
        | let sid: String => sid
        else return "no sessions found to resume"
        end
      else
        id_or_last
      end

    let path: String = sessions_dir + "/" + target_id + ".jsonl"
    if not Posix.file_exists(path) then
      return "session not found: " + target_id
    end
    let content = match Posix.read_file(path)
      | let s: String => s
      | let err: I64 => return "failed to read session " + path + " (errno " + err.string() + ")"
      end

    let sess = Session.create_loaded(target_id, path, sessions_dir + "/" + target_id)
    for line in content.split_by("\n").values() do
      if line.size() == 0 then continue end
      match JHelp.parse_obj(line)
      | let obj: json.JSONObject =>
        let idx = sess.entries.size()
        sess.entries.push(SessionEntry(idx, line, obj))
        let typ = JHelp.str(obj, "type")
        if (idx == 0) and (typ == "session_start") then
          sess.initial_cwd = JHelp.str(obj, "cwd", sess.initial_cwd)
          sess.initial_git_branch = JHelp.opt_str(obj, "git_branch")
          sess.initial_agent = JHelp.str(obj, "agent", "coder")
          sess.initial_model = JHelp.str(obj, "model", "gpt-6-luna")
        elseif (typ == "message") and (JHelp.str(obj, "role") == "assistant") then
          let ea = JHelp.str(obj, "agent", sess.initial_agent)
          if ea == sess.initial_agent then
            match obj.get_or_else("usage", None)
            | let u: json.JSONObject =>
              let in_t = JHelp.i64(u, "in").u64()
              let out_t = JHelp.i64(u, "out").u64()
              sess.last_used_tokens = in_t + out_t
            end
          end
        end
      end
    end
    sess

  fun _find_last_id(sessions_dir: String): (String | None) =>
    let files = Posix.list_dir(sessions_dir)
    var best: String = ""
    for f in (consume files).values() do
      if f.at(".jsonl", f.size().isize() - 6) then
        let id: String = f.substring(0, (f.size() - 6).isize())
        // ULIDs are lexicographically sortable by timestamp!
        if id > best then best = id end
      end
    end
    if best.size() > 0 then best else None end
