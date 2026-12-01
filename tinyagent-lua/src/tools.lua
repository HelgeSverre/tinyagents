local util = require("util")
local json = require("json")
local term = require("term")

local M = {}

local MAX_BYTES = 102400
local MAX_LINES = 2000

local function truncate_output(raw)
  local orig = #raw
  local truncated = false
  local out = raw
  if #out > MAX_BYTES then
    out = out:sub(1, MAX_BYTES)
    truncated = true
  end
  local lines = {}
  local count = 0
  for line in (out .. "\n"):gmatch("(.-)\n") do
    count = count + 1
    if count <= MAX_LINES then
      lines[count] = line
    else
      truncated = true
      break
    end
  end
  if truncated then
    out = table.concat(lines, "\n") .. "\n[truncated]"
  end
  return out, truncated, orig
end

local function drain_process(pid, fd, timeout_ms, grace_ms)
  ta.set_active_child(pid)
  local chunks = {}
  local deadline = ta.now_ms() + timeout_ms
  local cancelled = false
  local timed_out = false
  while true do
    if ta.sigint_flag() then
      cancelled = true
      ta.kill_pgrp(pid, 500)
      break
    end
    local now = ta.now_ms()
    if now >= deadline then
      timed_out = true
      ta.kill_pgrp(pid, grace_ms or 2000)
      break
    end
    local st, data = ta.poll_read(fd, math.min(50, deadline - now))
    if st == "data" then
      chunks[#chunks + 1] = data
    elseif st == "eof" then
      break
    end
  end
  ta.close_fd(fd)
  ta.set_active_child(0)
  if cancelled then
    return nil, true, false, nil
  end
  if timed_out then
    return nil, false, true, nil
  end
  local code = ta.waitpid(pid)
  return table.concat(chunks), false, false, code
end

-- Task file helpers
local function find_active_task_file(session)
  if not ta.is_dir(session.dir) then return nil, nil end
  local names = ta.list_dir(session.dir)
  table.sort(names)
  for _, name in ipairs(names) do
    if name:match("^tasks%-.*%.json$") then
      return session.dir .. "/" .. name, name
    end
  end
  return nil, nil
end

local STATUS_MARK = {
  done = "x",
  pending = " ",
  in_progress = "~",
  skipped = "-",
}

local function format_task_markdown(task)
  if not task or type(task.items) ~= "table" then
    return "no active task list"
  end
  local lines = {}
  for _, item in ipairs(task.items) do
    local mark = STATUS_MARK[item.status] or " "
    lines[#lines + 1] = string.format("- [%s] %s %s", mark, item.id or "", item.text or "")
  end
  if #lines == 0 then return "no active task list" end
  return table.concat(lines, "\n")
end

function M.task_markdown_for_prompt(session)
  local path = find_active_task_file(session)
  if not path then return "none" end
  local raw = ta.read_file_bytes(path)
  if not raw then return "none" end
  local task = json.decode(raw)
  if type(task) ~= "table" then return "none" end
  local md = format_task_markdown(task)
  if md == "no active task list" then return "none" end
  return md
end

-- Tool implementations
local function run_bash(input)
  local cmd = input.command
  if type(cmd) ~= "string" or #cmd == 0 then
    return { content = "bash: missing command", is_error = true, truncated = false, original_bytes = 0 }
  end
  local timeout_s = math.floor(tonumber(input.timeout_s) or 120)
  if timeout_s < 1 then timeout_s = 1 end
  local pid, fd = ta.spawn_bash(cmd)
  if not pid then
    return { content = "bash: failed to spawn process", is_error = true, truncated = false, original_bytes = 0 }
  end
  local raw, cancelled, timed_out, exit_code = drain_process(pid, fd, timeout_s * 1000, 2000)
  if cancelled then
    return { content = "[cancelled by user]", is_error = true, truncated = false, original_bytes = 0, cancelled = true }
  end
  if timed_out then
    local msg = string.format("killed after %ds timeout", timeout_s)
    return { content = msg, is_error = true, truncated = false, original_bytes = 0, timed_out = timeout_s }
  end
  local out_lines = util.count_lines(raw)
  local body, truncated, orig = truncate_output(raw)
  local content
  if #body == 0 then
    content = string.format("exit=%d", exit_code)
  elseif body:sub(-1) == "\n" then
    content = body .. string.format("exit=%d", exit_code)
  else
    content = body .. string.format("\nexit=%d", exit_code)
  end
  return {
    content = content,
    is_error = false,
    truncated = truncated,
    original_bytes = orig,
    exit_code = exit_code,
    line_count = out_lines,
  }
end

local function run_grep(input)
  local pattern = input.pattern
  if type(pattern) ~= "string" or #pattern == 0 then
    return { content = "grep: missing pattern", is_error = true, truncated = false, original_bytes = 0 }
  end
  local path = (type(input.path) == "string" and #input.path > 0) and input.path or nil
  local glob = (type(input.glob) == "string" and #input.glob > 0) and input.glob or nil
  local ci = input.case_insensitive == true

  local argv = {}
  local has_rg = util.find_in_path("rg") ~= nil
  if has_rg then
    argv[#argv + 1] = "rg"
    argv[#argv + 1] = "--no-heading"
    argv[#argv + 1] = "--line-number"
    argv[#argv + 1] = "--color"
    argv[#argv + 1] = "never"
    if ci then argv[#argv + 1] = "-i" end
    if glob then
      argv[#argv + 1] = "--glob"
      argv[#argv + 1] = glob
    end
    argv[#argv + 1] = "--"
    argv[#argv + 1] = pattern
    if path then argv[#argv + 1] = path end
  else
    argv[#argv + 1] = "grep"
    argv[#argv + 1] = "-R"
    argv[#argv + 1] = "-n"
    if ci then argv[#argv + 1] = "-i" end
    if glob then argv[#argv + 1] = "--include=" .. glob end
    argv[#argv + 1] = "--"
    argv[#argv + 1] = pattern
    argv[#argv + 1] = path or "."
  end

  local pid, fd = ta.spawn_argv(argv)
  if not pid then
    return { content = "grep: failed to spawn search tool", is_error = true, truncated = false, original_bytes = 0 }
  end
  local raw, cancelled, timed_out, code = drain_process(pid, fd, 30000, 1000)
  if cancelled then
    return { content = "[cancelled by user]", is_error = true, truncated = false, original_bytes = 0, cancelled = true }
  end
  if timed_out then
    return { content = "grep: timed out", is_error = true, truncated = false, original_bytes = 0 }
  end
  if code == 1 and #raw == 0 then
    return { content = "no matches", is_error = false, truncated = false, original_bytes = 0, match_count = 0 }
  end
  if code ~= 0 and code ~= 1 then
    return { content = raw ~= "" and raw or ("grep failed with exit " .. tostring(code)), is_error = true, truncated = false, original_bytes = #raw }
  end
  local matches = util.count_lines(raw)
  local body, truncated, orig = truncate_output(raw)
  return {
    content = body,
    is_error = false,
    truncated = truncated,
    original_bytes = orig,
    match_count = matches,
  }
end

local function run_read(input)
  local path = input.path
  if type(path) ~= "string" or #path == 0 then
    return { content = "read: missing path", is_error = true, truncated = false, original_bytes = 0 }
  end
  local raw, err = ta.read_file_bytes(path)
  if not raw then
    return { content = "read: " .. tostring(err), is_error = true, truncated = false, original_bytes = 0 }
  end
  -- Reject binary files (NUL byte in first 8KB)
  if raw:sub(1, 8192):find("\0", 1, true) then
    return { content = "read: binary file rejected: " .. path, is_error = true, truncated = false, original_bytes = #raw }
  end
  local offset = math.floor(tonumber(input.offset) or 0)
  if offset < 0 then offset = 0 end
  local limit = math.floor(tonumber(input.limit) or 2000)
  if limit < 1 then limit = 1 end

  local lines = {}
  local pos = 1
  local len = #raw
  while pos <= len do
    local nl = raw:find("\n", pos, true)
    if nl then
      lines[#lines + 1] = raw:sub(pos, nl)
      pos = nl + 1
    else
      lines[#lines + 1] = raw:sub(pos, len)
      break
    end
  end

  local start_i = offset + 1
  local end_i = math.min(#lines, offset + limit)
  local out = {}
  for i = start_i, end_i do
    out[#out + 1] = lines[i]
  end
  local content = table.concat(out)
  local truncated = (end_i < #lines) or (start_i > 1)
  return {
    content = content,
    is_error = false,
    truncated = truncated,
    original_bytes = #raw,
    line_count = util.count_lines(content),
  }
end

local function run_write(input)
  local path = input.path
  local content = input.content
  if type(path) ~= "string" or #path == 0 then
    return { content = "write: missing path", is_error = true, truncated = false, original_bytes = 0 }
  end
  if type(content) ~= "string" then
    return { content = "write: missing content", is_error = true, truncated = false, original_bytes = 0 }
  end
  local dir = util.dirname(path)
  if dir and dir ~= "." and dir ~= "" then
    ta.mkdir_p(dir, 0x1ed) -- 0755
  end
  local ok, err = ta.write_file_mode(path, content, 0x1a4) -- 0644
  if not ok then
    return { content = "write: " .. tostring(err), is_error = true, truncated = false, original_bytes = 0 }
  end
  local res_json = json.encode({ bytes_written = #content })
  return {
    content = res_json,
    is_error = false,
    truncated = false,
    original_bytes = #res_json,
    bytes_written = #content,
  }
end

local function entry_preview(e)
  local et = e.type
  if et == "session_start" then
    return string.format("cwd=%s agent=%s model=%s", tostring(e.cwd or ""), tostring(e.agent or ""), tostring(e.model or ""))
  elseif et == "message" then
    local parts = {}
    if type(e.content) == "table" then
      for _, blk in ipairs(e.content) do
        if type(blk) == "table" then
          if blk.type == "text" and type(blk.text) == "string" then
            parts[#parts + 1] = blk.text
          elseif blk.type == "tool_use" then
            parts[#parts + 1] = "[tool_use " .. tostring(blk.name or "") .. "]"
          end
        end
      end
    elseif type(e.content) == "string" then
      parts[#parts + 1] = e.content
    end
    return util.utf8_truncate(util.flatten_ws(table.concat(parts, " ")), 200, false)
  elseif et == "tool_use" then
    return util.utf8_truncate(util.flatten_ws(json.encode(e.input or json.object({}))), 200, false)
  elseif et == "tool_result" then
    return util.utf8_truncate(util.flatten_ws(tostring(e.content or "")), 200, false)
  elseif et == "delegate_start" then
    return util.utf8_truncate(util.flatten_ws(tostring(e.brief or "")), 200, false)
  elseif et == "delegate_end" then
    return util.utf8_truncate(util.flatten_ws(tostring(e.summary or "")), 200, false)
  end
  return ""
end

local function run_read_history(input, session)
  if input.expand_index ~= nil and not json.is_null(input.expand_index) then
    local idx0 = math.floor(tonumber(input.expand_index) or -1)
    local e = session.entries[idx0 + 1]
    if not e then
      return { content = "read_history: index out of range: " .. tostring(idx0), is_error = true, truncated = false, original_bytes = 0 }
    end
    local js = json.encode(e)
    return { content = js, is_error = false, truncated = false, original_bytes = #js, entry_count = 1 }
  end

  local offset = math.floor(tonumber(input.offset) or 0)
  if offset < 0 then offset = 0 end
  local limit = math.floor(tonumber(input.limit) or 20)
  if limit < 1 then limit = 1 end

  local type_set = nil
  if type(input.types) == "table" and #input.types > 0 then
    type_set = {}
    for _, t in ipairs(input.types) do type_set[t] = true end
  end
  local role_filter = (type(input.role) == "string" and #input.role > 0) and input.role or nil
  local query_filter = (type(input.query) == "string" and #input.query > 0) and input.query:lower() or nil

  -- Map call_id -> tool name for tool_result <who>
  local call_names = {}
  for _, e in ipairs(session.entries) do
    if e.type == "tool_use" and e.call_id and e.name then
      call_names[e.call_id] = e.name
    end
  end

  local out = {}
  for i = offset + 1, #session.entries do
    if #out >= limit then break end
    local e = session.entries[i]
    local ok = true
    if type_set and not type_set[e.type] then ok = false end
    if ok and role_filter and e.role ~= role_filter then ok = false end
    if ok then
      local who
      if e.type == "session_start" then
        who = "-"
      elseif e.type == "message" then
        who = tostring(e.agent or "-") .. "/" .. tostring(e.role or "-")
      elseif e.type == "tool_use" then
        who = tostring(e.agent or "-") .. "/" .. tostring(e.name or "-")
      elseif e.type == "tool_result" then
        local tn = call_names[e.call_id] or "tool"
        who = tostring(e.agent or "-") .. "/" .. tn
      elseif e.type == "delegate_start" or e.type == "delegate_end" then
        who = tostring(e.from or "-") .. "→" .. tostring(e.to or "-")
      else
        who = "-"
      end
      local line = string.format("[%d] %s %s %s: %s", i - 1, tostring(e.ts or ""), tostring(e.type or ""), who, entry_preview(e))
      if not query_filter or line:lower():find(query_filter, 1, true) then
        out[#out + 1] = line
      end
    end
  end
  local content = table.concat(out, "\n")
  return {
    content = content,
    is_error = false,
    truncated = false,
    original_bytes = #content,
    entry_count = #out,
  }
end

local function run_task_create(input, session)
  local title = input.title
  local items_in = input.items
  if type(title) ~= "string" or #title == 0 then
    return { content = "task_create: missing title", is_error = true, truncated = false, original_bytes = 0 }
  end
  if type(items_in) ~= "table" then
    return { content = "task_create: missing items", is_error = true, truncated = false, original_bytes = 0 }
  end

  session:ensure_started()
  ta.mkdir_p(session.dir, 0x1c0) -- 0700

  local old_path, old_name = find_active_task_file(session)
  if old_path then
    local arch_dir = session.dir .. "/archive"
    ta.mkdir_p(arch_dir, 0x1c0)
    ta.rename(old_path, arch_dir .. "/" .. old_name)
  end

  local now = ta.now_rfc3339()
  local tid = util.uuid4()
  local items = json.array({})
  for i, it in ipairs(items_in) do
    local txt = type(it) == "table" and tostring(it.text or "") or tostring(it)
    items[i] = {
      id = "t" .. tostring(i),
      status = "pending",
      text = txt,
    }
  end
  local task = {
    id = tid,
    session_id = session.id,
    created_at = now,
    updated_at = now,
    title = title,
    items = items,
  }
  local encoded = json.encode(task)
  local path = session.dir .. "/tasks-" .. tid .. ".json"
  local ok, err = ta.write_file_mode(path, encoded .. "\n", 0x180) -- 0600
  if not ok then
    return { content = "task_create: " .. tostring(err), is_error = true, truncated = false, original_bytes = 0 }
  end
  local md = format_task_markdown(task)
  return { content = md, is_error = false, truncated = false, original_bytes = #md }
end

local VALID_STATUS = { pending = true, in_progress = true, done = true, skipped = true }

local function run_task_update(input, session)
  local id = input.id
  if type(id) ~= "string" or #id == 0 then
    return { content = "task_update: missing id", is_error = true, truncated = false, original_bytes = 0 }
  end
  local path = find_active_task_file(session)
  if not path then
    return { content = "no active task list", is_error = true, truncated = false, original_bytes = 0 }
  end
  local raw = ta.read_file_bytes(path)
  local task = raw and json.decode(raw)
  if type(task) ~= "table" or type(task.items) ~= "table" then
    return { content = "task_update: invalid task file", is_error = true, truncated = false, original_bytes = 0 }
  end
  local found = nil
  for _, it in ipairs(task.items) do
    if it.id == id then found = it; break end
  end
  if not found then
    return { content = "task_update: unknown task id: " .. id, is_error = true, truncated = false, original_bytes = 0 }
  end
  if input.status ~= nil and not json.is_null(input.status) then
    if not VALID_STATUS[input.status] then
      return { content = "task_update: invalid status: " .. tostring(input.status), is_error = true, truncated = false, original_bytes = 0 }
    end
    found.status = input.status
  end
  if input.text ~= nil and not json.is_null(input.text) then
    found.text = tostring(input.text)
  end
  task.updated_at = ta.now_rfc3339()
  local encoded = json.encode(task)
  ta.write_file_mode(path, encoded .. "\n", 0x180)
  local md = format_task_markdown(task)
  return { content = md, is_error = false, truncated = false, original_bytes = #md }
end

local function run_task_list(_, session)
  local path = find_active_task_file(session)
  if not path then
    return { content = "no active task list", is_error = false, truncated = false, original_bytes = 19 }
  end
  local raw = ta.read_file_bytes(path)
  local task = raw and json.decode(raw)
  local md = format_task_markdown(task)
  return { content = md, is_error = false, truncated = false, original_bytes = #md }
end

local function run_task_get_active(_, session)
  local path = find_active_task_file(session)
  if not path then
    return { content = "null", is_error = false, truncated = false, original_bytes = 4 }
  end
  local raw = ta.read_file_bytes(path)
  if not raw then
    return { content = "null", is_error = false, truncated = false, original_bytes = 4 }
  end
  local trimmed = util.trim(raw)
  return { content = trimmed, is_error = false, truncated = false, original_bytes = #trimmed }
end

-- Declarative tool catalog
M.catalog = {
  bash = {
    name = "bash",
    description = "Run a shell command with bash -c and return combined stdout+stderr and exit status.",
    input_schema = {
      type = "object",
      properties = {
        command = { type = "string", description = "Shell command to execute" },
        timeout_s = { type = "integer", description = "Timeout in seconds (default 120)" },
      },
      required = json.array({ "command" }),
    },
    run = run_bash,
  },
  grep = {
    name = "grep",
    description = "Search files for a regex pattern using ripgrep (or grep -R fallback).",
    input_schema = {
      type = "object",
      properties = {
        pattern = { type = "string", description = "Regex pattern to search for" },
        path = { type = "string", description = "Directory or file path to search" },
        glob = { type = "string", description = "Optional filename glob filter" },
        case_insensitive = { type = "boolean", description = "Case-insensitive search" },
      },
      required = json.array({ "pattern" }),
    },
    run = run_grep,
  },
  read = {
    name = "read",
    description = "Read lines from a text file. Binary files are rejected.",
    input_schema = {
      type = "object",
      properties = {
        path = { type = "string", description = "Path to the file" },
        offset = { type = "integer", description = "0-based line offset (default 0)" },
        limit = { type = "integer", description = "Maximum lines to read (default 2000)" },
      },
      required = json.array({ "path" }),
    },
    run = run_read,
  },
  write = {
    name = "write",
    description = "Write content to a file, creating parent directories and overwriting if needed.",
    input_schema = {
      type = "object",
      properties = {
        path = { type = "string", description = "Destination file path" },
        content = { type = "string", description = "Full text content to write" },
      },
      required = json.array({ "path", "content" }),
    },
    run = run_write,
  },
  read_history = {
    name = "read_history",
    description = "Read summaries of earlier session JSONL entries or expand a single entry by index.",
    input_schema = {
      type = "object",
      properties = {
        offset = { type = "integer", description = "0-based entry index to start scanning from" },
        limit = { type = "integer", description = "Maximum entries to return (default 20)" },
        types = { type = "array", items = { type = "string" }, description = "Filter by entry types" },
        role = { type = "string", description = "Filter message entries by role" },
        query = { type = "string", description = "Case-insensitive substring filter" },
        expand_index = { type = "integer", description = "Return full JSON for this 0-based entry index" },
      },
    },
    run = run_read_history,
  },
  task_create = {
    name = "task_create",
    description = "Create a new active task list (archives any previous list).",
    input_schema = {
      type = "object",
      properties = {
        title = { type = "string", description = "Title of the task list" },
        items = { type = "array", items = { type = "string" }, description = "List of task descriptions" },
      },
      required = json.array({ "title", "items" }),
    },
    run = run_task_create,
  },
  task_update = {
    name = "task_update",
    description = "Update a task item's status or text.",
    input_schema = {
      type = "object",
      properties = {
        id = { type = "string", description = "Task item id (e.g. t1)" },
        status = { type = "string", enum = json.array({ "pending", "in_progress", "done", "skipped" }) },
        text = { type = "string", description = "Updated task text" },
      },
      required = json.array({ "id" }),
    },
    run = run_task_update,
  },
  task_list = {
    name = "task_list",
    description = "Return the active task list as markdown.",
    input_schema = {
      type = "object",
      properties = json.object({}),
    },
    run = run_task_list,
  },
  task_get_active = {
    name = "task_get_active",
    description = "Return the active task file JSON verbatim, or null.",
    input_schema = {
      type = "object",
      properties = json.object({}),
    },
    run = run_task_get_active,
  },
  delegate = {
    name = "delegate",
    description = "Delegate a focused sub-task to another specialist agent (explorer or planner).",
    input_schema = {
      type = "object",
      properties = {
        agent = { type = "string", enum = json.array({ "explorer", "planner" }), description = "Target specialist agent" },
        brief = { type = "string", description = "Clear, self-contained task brief" },
      },
      required = json.array({ "agent", "brief" }),
    },
    run = nil, -- handled by agent.lua
  },
}

M.agent_tool_names = {
  explorer = { "bash", "grep", "read", "read_history" },
  planner = { "grep", "read", "read_history", "task_create", "task_update", "task_list", "task_get_active", "delegate" },
  coder = { "bash", "grep", "read", "write", "read_history", "task_create", "task_update", "task_list", "task_get_active", "delegate" },
}

function M.tools_for(agent)
  local names = M.agent_tool_names[agent] or {}
  local list = {}
  for _, n in ipairs(names) do
    list[#list + 1] = M.catalog[n]
  end
  return list
end

function M.agent_has_tool(agent, name)
  local names = M.agent_tool_names[agent] or {}
  for _, n in ipairs(names) do
    if n == name then return true end
  end
  return false
end

function M.tools_markdown(agent)
  local list = M.tools_for(agent)
  local lines = {}
  for _, t in ipairs(list) do
    lines[#lines + 1] = string.format("- `%s`: %s", t.name, t.description)
  end
  return table.concat(lines, "\n")
end

-- Formatting helpers matching SPECIFICATION.md -> Transcript format
function M.arg_summary(name, input)
  input = type(input) == "table" and input or {}
  local raw = ""
  if name == "bash" then
    raw = tostring(input.command or "")
  elseif name == "read" or name == "write" then
    raw = tostring(input.path or "")
  elseif name == "grep" then
    raw = tostring(input.pattern or "")
    if type(input.path) == "string" and #input.path > 0 then
      raw = raw .. " in " .. input.path
    end
  elseif name == "read_history" then
    if input.expand_index ~= nil and not json.is_null(input.expand_index) then
      raw = "expand " .. tostring(math.floor(tonumber(input.expand_index) or 0))
    else
      local off = math.floor(tonumber(input.offset) or 0)
      local lim = math.floor(tonumber(input.limit) or 20)
      raw = tostring(off) .. "+" .. tostring(lim)
    end
  elseif name == "task_create" then
    raw = tostring(input.title or "")
  elseif name == "task_update" then
    local id = tostring(input.id or "")
    local st = (input.status ~= nil and not json.is_null(input.status)) and tostring(input.status) or "text"
    raw = id .. " " .. st
  elseif name == "task_list" or name == "task_get_active" then
    raw = ""
  end
  local flat = util.flatten_ws(raw)
  return util.utf8_truncate(flat, 80, true)
end

function M.result_summary(name, res)
  if res.cancelled then
    return "cancelled", false
  end
  if name == "bash" then
    if res.timed_out then
      return string.format("killed after %ds timeout", res.timed_out), false
    end
    if res.exit_code ~= nil then
      return string.format("exit=%d · %d lines", res.exit_code, res.line_count or 0), false
    end
    -- Reconstructed from JSONL during replay
    local content = tostring(res.content or "")
    local to = content:match("^killed after (%d+)s timeout")
    if to then return string.format("killed after %ss timeout", to), false end
    local ec = content:match("exit=(%-?%d+)%s*$")
    if ec then
      local body = content:gsub("\n?exit=%-?%d+%s*$", "")
      return string.format("exit=%s · %d lines", ec, util.count_lines(body)), false
    end
  end
  if res.is_error then
    local fl = util.utf8_truncate(util.first_line(tostring(res.content or "")), 80, true)
    return "error: " .. fl, true
  end
  if name == "read" then
    local lc = res.line_count ~= nil and res.line_count or util.count_lines(tostring(res.content or ""))
    return string.format("%d lines", lc), false
  elseif name == "write" then
    local bw = res.bytes_written
    if bw == nil then
      local obj = json.decode(tostring(res.content or ""))
      bw = type(obj) == "table" and tonumber(obj.bytes_written) or 0
    end
    return string.format("%d bytes", math.floor(bw or 0)), false
  elseif name == "grep" then
    local mc = res.match_count
    if mc == nil then
      local c = tostring(res.content or "")
      mc = (c == "" or c == "no matches") and 0 or util.count_lines(c)
    end
    if mc == 0 then return "no matches", false end
    return string.format("%d matches", mc), false
  elseif name == "read_history" then
    local ec = res.entry_count
    if ec == nil then
      local c = tostring(res.content or "")
      ec = #c == 0 and 0 or util.count_lines(c)
    end
    return string.format("%d entries", ec), false
  elseif name:sub(1, 5) == "task_" then
    return "ok", false
  end
  return "ok", false
end

function M.replay_session(session)
  local call_names = {}
  local delegate_calls = {}
  for _, e in ipairs(session.entries) do
    if e.type == "delegate_start" then
      if e.parent_call_id then delegate_calls[e.parent_call_id] = true end
      term.print_delegate_start(e.to or "", e.brief or "")
    elseif e.type == "delegate_end" then
      local summary = tostring(e.summary or "")
      local cps = util.utf8_codepoints(summary)
      term.print_delegate_end(#cps)
    elseif e.type == "message" then
      if e.role == "user" then
        -- Skip sub-agent brief user messages (they follow delegate_start)
        if e.agent == session.agent then
          local txt = ""
          if type(e.content) == "table" and e.content[1] and e.content[1].text then
            txt = e.content[1].text
          end
          term.write(term.sgr("1", ">") .. " " .. txt .. "\n")
        end
      elseif e.role == "assistant" and type(e.content) == "table" then
        local text_parts = {}
        for _, blk in ipairs(e.content) do
          if type(blk) == "table" and blk.type == "text" and type(blk.text) == "string" and #blk.text > 0 then
            text_parts[#text_parts + 1] = blk.text
          end
        end
        if #text_parts > 0 then
          local full = table.concat(text_parts)
          term.write(term.agent_prefix(e.agent or session.agent) .. " " .. full)
          if full:sub(-1) ~= "\n" then term.write("\n") end
        end
        if e.stop_reason == "cancelled" then
          term.print_cancelled()
        end
      end
    elseif e.type == "tool_use" then
      if e.call_id and e.name then
        call_names[e.call_id] = e.name
      end
      if e.name ~= "delegate" then
        term.print_tool_call(e.name or "", M.arg_summary(e.name or "", e.input))
      end
    elseif e.type == "tool_result" then
      local tn = call_names[e.call_id] or ""
      if tn ~= "delegate" and not delegate_calls[e.call_id] then
        local sum, is_err = M.result_summary(tn, e)
        term.print_tool_result(sum, is_err)
      end
    end
  end
end

return M
