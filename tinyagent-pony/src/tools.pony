use "collections"
use json = "json"

class val ToolSpec
  let name: String
  let description: String
  let input_schema: json.JSONObject

  new val create(name': String, description': String, input_schema': json.JSONObject) =>
    name = name'
    description = description'
    input_schema = input_schema'

class val ToolResult
  let content: String
  let is_error: Bool
  let truncated: Bool
  let original_bytes: USize
  let summary: String
  let cancelled: Bool

  new val create(
    content': String,
    is_error': Bool = false,
    truncated': Bool = false,
    original_bytes': USize = 0,
    summary': String = "ok",
    cancelled': Bool = false)
  =>
    content = content'
    is_error = is_error'
    truncated = truncated'
    original_bytes = if original_bytes' > 0 then original_bytes' else content'.size() end
    summary = summary'
    cancelled = cancelled'

primitive ToolRegistry
  fun tools_for(agent: String): Array[ToolSpec] val =>
    let all = _all_map()
    let names: Array[String] val = match agent
      | "explorer" => ["bash"; "grep"; "read"; "read_history"]
      | "planner" => ["grep"; "read"; "read_history"; "task_create"; "task_update"; "task_list"; "task_get_active"; "delegate"]
      else ["bash"; "grep"; "read"; "write"; "read_history"; "task_create"; "task_update"; "task_list"; "task_get_active"; "delegate"]
      end
    let out = recover iso Array[ToolSpec] end
    for n in names.values() do
      try out.push(all(n)?) end
    end
    consume out

  fun format_tools_markdown(agent: String): String =>
    let out = recover iso String end
    for t in tools_for(agent).values() do
      out.append("- `" + t.name + "`: " + t.description + "\n")
    end
    consume out

  fun _prop(typ: String, desc: String): json.JSONObject =>
    json.JSONObject.update("type", typ).update("description", desc)

  fun _schema(props: json.JSONObject, required: Array[String] val): json.JSONObject =>
    var req = json.JSONArray
    for r in required.values() do req = req.push(r) end
    json.JSONObject
      .update("type", "object")
      .update("properties", props)
      .update("required", req)

  fun _all_map(): Map[String, ToolSpec] val =>
    recover val
      let m = Map[String, ToolSpec]

      m("bash") = ToolSpec(
        "bash",
        "Run a shell command via bash -c and return stdout+stderr and exit status.",
        _schema(
          json.JSONObject
            .update("command", _prop("string", "Shell command to execute"))
            .update("timeout_s", _prop("integer", "Timeout in seconds (default 120)")),
          ["command"]))

      m("grep") = ToolSpec(
        "grep",
        "Search files using ripgrep (or grep fallback).",
        _schema(
          json.JSONObject
            .update("pattern", _prop("string", "Regex pattern to search for"))
            .update("path", _prop("string", "Directory or file path (default .)"))
            .update("glob", _prop("string", "Glob filter (e.g. *.pony)"))
            .update("case_insensitive", _prop("boolean", "Case-insensitive search")),
          ["pattern"]))

      m("read") = ToolSpec(
        "read",
        "Read lines from a text file.",
        _schema(
          json.JSONObject
            .update("path", _prop("string", "File path to read"))
            .update("offset", _prop("integer", "Starting line offset (0-based)"))
            .update("limit", _prop("integer", "Maximum lines to read (default 2000)")),
          ["path"]))

      m("write") = ToolSpec(
        "write",
        "Write content to a file, creating parent directories if needed.",
        _schema(
          json.JSONObject
            .update("path", _prop("string", "File path to write"))
            .update("content", _prop("string", "Full file content")),
          ["path"; "content"]))

      m("read_history") = ToolSpec(
        "read_history",
        "Read rendered summaries of session history entries, or expand a single entry by index.",
        _schema(
          json.JSONObject
            .update("offset", _prop("integer", "0-based entry index to start from"))
            .update("limit", _prop("integer", "Max entries to return (default 20)"))
            .update("types", json.JSONObject
              .update("type", "array")
              .update("items", json.JSONObject.update("type", "string"))
              .update("description", "Filter by entry types"))
            .update("role", _prop("string", "Filter message entries by role"))
            .update("query", _prop("string", "Case-insensitive substring filter"))
            .update("expand_index", _prop("integer", "Return full JSON of this 0-based entry index")),
          recover val Array[String] end))

      m("task_create") = ToolSpec(
        "task_create",
        "Create a new active task list for this session, archiving any prior task list.",
        _schema(
          json.JSONObject
            .update("title", _prop("string", "Task list title"))
            .update("items", json.JSONObject
              .update("type", "array")
              .update("items", json.JSONObject.update("type", "string"))
              .update("description", "List of task item descriptions")),
          ["title"; "items"]))

      m("task_update") = ToolSpec(
        "task_update",
        "Update a task item's status (pending|in_progress|done|skipped) or text.",
        _schema(
          json.JSONObject
            .update("id", _prop("string", "Task item id (e.g. t1)"))
            .update("status", _prop("string", "New status: pending, in_progress, done, or skipped"))
            .update("text", _prop("string", "Updated task description")),
          ["id"]))

      m("task_list") = ToolSpec(
        "task_list",
        "Return the active task list formatted as markdown.",
        _schema(json.JSONObject, recover val Array[String] end))

      m("task_get_active") = ToolSpec(
        "task_get_active",
        "Return the active task list JSON verbatim, or null.",
        _schema(json.JSONObject, recover val Array[String] end))

      m("delegate") = ToolSpec(
        "delegate",
        "Delegate a task to a specialist sub-agent (explorer or planner) and return its summary.",
        _schema(
          json.JSONObject
            .update("agent", json.JSONObject
              .update("type", "string")
              .update("enum", json.JSONArray.push("explorer").push("planner"))
              .update("description", "Target sub-agent"))
            .update("brief", _prop("string", "Clear instructions for the sub-agent")),
          ["agent"; "brief"]))

      m
    end

primitive TaskStore
  fun active_file_path(session: Session box): (String | None) =>
    if not Posix.is_dir(session.dir_path) then return None end
    let files = Posix.list_dir(session.dir_path)
    var best: String = ""
    for f in (consume files).values() do
      if f.at("tasks-", 0) and (f.size() > 11) and f.at(".json", f.size().isize() - 5) then
        if f > best then best = f end
      end
    end
    if best.size() > 0 then session.dir_path + "/" + best else None end

  fun get_active_json(session: Session box): String =>
    match active_file_path(session)
    | let p: String =>
      match Posix.read_file(p)
      | let s: String => s
      else "null"
      end
    else "null"
    end

  fun render_markdown(session: Session box): (String | None) =>
    match active_file_path(session)
    | let p: String =>
      match Posix.read_file(p)
      | let s: String =>
        match JHelp.parse_obj(s)
        | let obj: json.JSONObject =>
          let items = JHelp.arr_of(obj, "items")
          let out = recover iso String end
          var first = true
          for it in items.values() do
            match it
            | let io: json.JSONObject =>
              let id = JHelp.str(io, "id")
              let st = JHelp.str(io, "status", "pending")
              let txt = JHelp.str(io, "text")
              let box_ch = match st
                | "done" => "x"
                | "in_progress" => "~"
                | "skipped" => "-"
                else " "
                end
              if not first then out.push('\n') end
              first = false
              out.append("- [" + box_ch + "] " + id + " " + txt)
            end
          end
          consume out
        else None
        end
      else None
      end
    else None
    end

  fun create_tasks(session: Session box, title: String, items_arr: json.JSONArray): ToolResult =>
    if not Posix.mkdir_0700(session.dir_path) then
      return ToolResult("failed to create session task directory", true, false, 0, "error: failed to create task dir")
    end
    // Archive any existing active task files
    let existing = Posix.list_dir(session.dir_path)
    let archive_dir: String = session.dir_path + "/archive"
    for f in (consume existing).values() do
      if f.at("tasks-", 0) and (f.size() > 11) and f.at(".json", f.size().isize() - 5) then
        Posix.mkdir_0700(archive_dir)
        Posix.rename(session.dir_path + "/" + f, archive_dir + "/" + f)
      end
    end

    let tid = Posix.ulid()
    let now = Posix.now_rfc3339()
    var json_items = json.JSONArray
    var n: USize = 1
    for item in items_arr.values() do
      let txt: String = match item
        | let s: String => s
        | let o: json.JSONObject => JHelp.str(o, "text")
        else ""
        end
      json_items = json_items.push(
        json.JSONObject
          .update("id", "t" + n.string())
          .update("status", "pending")
          .update("text", txt))
      n = n + 1
    end

    let doc = json.JSONObject
      .update("id", tid)
      .update("session_id", session.id)
      .update("created_at", now)
      .update("updated_at", now)
      .update("title", title)
      .update("items", json_items)
    let raw: String = doc.pretty_print() + "\n"
    let fpath: String = session.dir_path + "/tasks-" + tid + ".json"
    if not Posix.write_file(fpath, raw, 0x180) then
      return ToolResult("failed to write task file", true, false, 0, "error: failed to write task file")
    end
    ToolResult(raw, false, false, raw.size(), "ok")

  fun update_task(session: Session box, target_id: String, new_status: (String | None), new_text: (String | None)): ToolResult =>
    let p = match active_file_path(session)
      | let path: String => path
      else
        let msg = "no active task list"
        return ToolResult(msg, true, false, msg.size(), "error: " + msg)
      end
    let raw = match Posix.read_file(p)
      | let s: String => s
      else
        let msg = "failed to read active task list"
        return ToolResult(msg, true, false, msg.size(), "error: " + msg)
      end
    let doc = match JHelp.parse_obj(raw)
      | let o: json.JSONObject => o
      else
        let msg = "corrupt task file"
        return ToolResult(msg, true, false, msg.size(), "error: " + msg)
      end

    var found = false
    var new_items = json.JSONArray
    for it in JHelp.arr_of(doc, "items").values() do
      match it
      | let io: json.JSONObject =>
        if JHelp.str(io, "id") == target_id then
          found = true
          var updated = io
          match new_status
          | let st: String if st.size() > 0 =>
            if (st != "pending") and (st != "in_progress") and (st != "done") and (st != "skipped") then
              let msg: String = "invalid status: " + st
              return ToolResult(msg, true, false, msg.size(), "error: " + msg)
            end
            updated = updated.update("status", st)
          end
          match new_text
          | let tx: String if tx.size() > 0 =>
            updated = updated.update("text", tx)
          end
          new_items = new_items.push(updated)
        else
          new_items = new_items.push(io)
        end
      end
    end

    if not found then
      let msg: String = "task id not found: " + target_id
      return ToolResult(msg, true, false, msg.size(), "error: " + msg)
    end

    let updated_doc = doc
      .update("updated_at", Posix.now_rfc3339())
      .update("items", new_items)
    let out: String = updated_doc.pretty_print() + "\n"
    if not Posix.write_file(p, out, 0x180) then
      let msg = "failed to write task file"
      return ToolResult(msg, true, false, msg.size(), "error: " + msg)
    end
    ToolResult(out, false, false, out.size(), "ok")

primitive ToolRunner
  fun run(name: String, input: json.JSONObject, session: Session box): ToolResult =>
    match name
    | "bash" => _run_bash(input)
    | "grep" => _run_grep(input)
    | "read" => _run_read(input)
    | "write" => _run_write(input)
    | "read_history" => _run_read_history(input, session)
    | "task_create" =>
      TaskStore.create_tasks(session, JHelp.str(input, "title"), JHelp.arr_of(input, "items"))
    | "task_update" =>
      TaskStore.update_task(
        session,
        JHelp.str(input, "id"),
        JHelp.opt_str(input, "status"),
        JHelp.opt_str(input, "text"))
    | "task_list" =>
      match TaskStore.render_markdown(session)
      | let md: String => ToolResult(md, false, false, md.size(), "ok")
      else ToolResult("no active task list", false, false, 19, "ok")
      end
    | "task_get_active" =>
      let j = TaskStore.get_active_json(session)
      ToolResult(j, false, false, j.size(), "ok")
    else
      let msg: String = "unknown tool: " + name
      ToolResult(msg, true, false, msg.size(), "error: " + msg)
    end

  fun _run_bash(input: json.JSONObject): ToolResult =>
    let cmd = JHelp.str(input, "command")
    let timeout_s = JHelp.i64(input, "timeout_s", 120)
    var out_ptr = Pointer[U8]
    var out_len: USize = 0
    var exit_code: I64 = -1
    var timed_out: I64 = 0
    var cancelled: I64 = 0
    var truncated: I64 = 0
    var orig_bytes: USize = 0

    let rc = @ta_run_bash(
      cmd.cstring(),
      timeout_s,
      addressof out_ptr,
      addressof out_len,
      addressof exit_code,
      addressof timed_out,
      addressof cancelled,
      addressof truncated,
      addressof orig_bytes)

    let output = Posix.take_cbytes(out_ptr, out_len)

    if rc != 0 then
      let msg = "failed to spawn bash"
      return ToolResult(msg, true, false, msg.size(), "error: " + msg)
    end
    if cancelled != 0 then
      return ToolResult("[cancelled by user]", true, false, 19, "cancelled", true)
    end
    if timed_out != 0 then
      let tmsg: String = "killed after " + timeout_s.string() + "s timeout"
      let body: String = if output.size() > 0 then output + "\n" + tmsg else tmsg end
      return ToolResult(body, true, truncated != 0, orig_bytes, tmsg)
    end

    let lines = TermFormat.count_lines(output)
    let content: String = if output.size() > 0 then
      if try output(output.size() - 1)? == '\n' else false end then
        output + "exit=" + exit_code.string()
      else
        output + "\nexit=" + exit_code.string()
      end
    else
      "exit=" + exit_code.string()
    end
    let summary: String = "exit=" + exit_code.string() + " · " + lines.string() + " lines"
    ToolResult(content, false, truncated != 0, orig_bytes, summary)

  fun _run_grep(input: json.JSONObject): ToolResult =>
    let pattern = JHelp.str(input, "pattern")
    let path = JHelp.str(input, "path")
    let glob_pat = JHelp.str(input, "glob")
    let ci: I64 = if JHelp.bool(input, "case_insensitive", false) then 1 else 0 end

    var out_ptr = Pointer[U8]
    var out_len: USize = 0
    var exit_code: I64 = -1
    var cancelled: I64 = 0
    var truncated: I64 = 0
    var orig_bytes: USize = 0

    let rc = @ta_run_grep(
      pattern.cstring(),
      path.cstring(),
      glob_pat.cstring(),
      ci,
      addressof out_ptr,
      addressof out_len,
      addressof exit_code,
      addressof cancelled,
      addressof truncated,
      addressof orig_bytes)

    let output = Posix.take_cbytes(out_ptr, out_len)
    if rc != 0 then
      let msg = "failed to spawn grep"
      return ToolResult(msg, true, false, msg.size(), "error: " + msg)
    end
    if cancelled != 0 then
      return ToolResult("[cancelled by user]", true, false, 19, "cancelled", true)
    end
    if exit_code == 1 then
      return ToolResult("", false, false, 0, "no matches")
    elseif exit_code != 0 then
      let msg = if output.size() > 0 then output else "grep exited with status " + exit_code.string() end
      return ToolResult(msg, true, truncated != 0, orig_bytes, "error: " + TermFormat.first_line_80(msg))
    end
    let k = TermFormat.count_lines(output)
    let summary = if k == 0 then "no matches" else k.string() + " matches" end
    ToolResult(output, false, truncated != 0, orig_bytes, summary)

  fun _run_read(input: json.JSONObject): ToolResult =>
    let path = JHelp.str(input, "path")
    let offset_i = JHelp.i64(input, "offset", 0)
    let limit_i = JHelp.i64(input, "limit", 2000)
    let offset: USize = if offset_i > 0 then offset_i.usize() else 0 end
    let limit: USize = if limit_i > 0 then limit_i.usize() else 2000 end

    let content = match Posix.read_file(path)
      | let s: String => s
      | let err: I64 =>
        let msg: String = "cannot read " + path + " (errno " + err.string() + ")"
        return ToolResult(msg, true, false, msg.size(), "error: " + TermFormat.first_line_80(msg))
      end

    // Reject binary files (NUL byte in first 8192 bytes)
    let check_len = if content.size() < 8192 then content.size() else 8192 end
    var bi: USize = 0
    while bi < check_len do
      if try content(bi)? == 0 else false end then
        let msg: String = "binary file not supported: " + path
        return ToolResult(msg, true, false, msg.size(), "error: " + TermFormat.first_line_80(msg))
      end
      bi = bi + 1
    end

    if (offset == 0) and (TermFormat.count_lines(content) <= limit) then
      let k = TermFormat.count_lines(content)
      return ToolResult(content, false, false, content.size(), k.string() + " lines")
    end

    // Slice by lines
    let out = recover iso String end
    var line_idx: USize = 0
    var kept: USize = 0
    var start_byte: USize = 0
    var i: USize = 0
    while i < content.size() do
      if try content(i)? == '\n' else false end then
        if (line_idx >= offset) and (kept < limit) then
          out.append(content.substring(start_byte.isize(), (i + 1).isize()))
          kept = kept + 1
        end
        line_idx = line_idx + 1
        start_byte = i + 1
      end
      i = i + 1
    end
    if (start_byte < content.size()) and (line_idx >= offset) and (kept < limit) then
      out.append(content.substring(start_byte.isize()))
      kept = kept + 1
    end
    let sliced: String = consume out
    let k = TermFormat.count_lines(sliced)
    ToolResult(sliced, false, sliced.size() < content.size(), content.size(), k.string() + " lines")

  fun _run_write(input: json.JSONObject): ToolResult =>
    let path = JHelp.str(input, "path")
    let content = JHelp.str(input, "content")
    // Create parent directory if path has a slash
    match _parent_dir(path)
    | let parent: String if parent.size() > 0 =>
      if not Posix.mkdir_p(parent) then
        let msg: String = "failed to create parent directory: " + parent
        return ToolResult(msg, true, false, msg.size(), "error: " + TermFormat.first_line_80(msg))
      end
    end
    if not Posix.write_file(path, content, 0x1A4) then
      let msg: String = "failed to write file: " + path
      return ToolResult(msg, true, false, msg.size(), "error: " + TermFormat.first_line_80(msg))
    end
    let res_json: String = json.JSONObject.update("bytes_written", content.size().i64()).print()
    ToolResult(res_json, false, false, res_json.size(), content.size().string() + " bytes")

  fun _parent_dir(path: String): (String | None) =>
    var i = path.size()
    while i > 0 do
      i = i - 1
      if try path(i)? == '/' else false end then
        if i == 0 then return "/" else return path.substring(0, i.isize()) end
      end
    end
    None

  fun _run_read_history(input: json.JSONObject, session: Session box): ToolResult =>
    let offset_i = JHelp.i64(input, "offset", 0)
    let limit_i = JHelp.i64(input, "limit", 20)
    let offset: USize = if offset_i > 0 then offset_i.usize() else 0 end
    let limit: USize = if limit_i > 0 then limit_i.usize() else 20 end
    let types_opt: (Array[String] val | None) = match input.get_or_else("types", None)
      | let a: json.JSONArray if a.size() > 0 =>
        let arr = recover iso Array[String] end
        for v in a.values() do
          match v | let s: String => arr.push(s) end
        end
        consume arr
      else None
      end
    let role_opt = JHelp.opt_str(input, "role")
    let query_opt = JHelp.opt_str(input, "query")
    let expand_opt: (USize | None) = match input.get_or_else("expand_index", None)
      | let n: I64 if n >= 0 => n.usize()
      | let f: F64 if f >= 0 => f.usize()
      else None
      end
    (let body, let is_err) = session.read_history(offset, limit, types_opt, role_opt, query_opt, expand_opt)
    if is_err then
      return ToolResult(body, true, false, body.size(), "error: " + TermFormat.first_line_80(body))
    end
    let count: USize = match expand_opt
      | let _: USize => 1
      else TermFormat.count_lines(body)
      end
    ToolResult(body, false, false, body.size(), count.string() + " entries")
