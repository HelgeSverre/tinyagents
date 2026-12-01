local util = require("util")
local json = require("json")

local M = {}
M.__index = M

function M.new(agent, model, cwd, git_branch)
  local id = util.ulid()
  local sdir = util.sessions_dir()
  local self = setmetatable({
    id = id,
    path = sdir .. "/" .. id .. ".jsonl",
    dir = sdir .. "/" .. id,
    agent = agent,
    model = model,
    cwd = cwd,
    git_branch = git_branch,
    started = false,
    entries = {},
    raw_lens = {},
  }, M)
  return self
end

function M:ensure_started()
  if self.started then return end
  ta.mkdir_p(util.tinyagent_dir(), 0x1c0) -- 0700
  ta.mkdir_p(util.sessions_dir(), 0x1c0)  -- 0700
  self.started = true
  self:append({
    type = "session_start",
    cwd = self.cwd,
    git_branch = self.git_branch or json.null,
    agent = self.agent,
    model = self.model,
  })
end

function M:append(entry)
  if not self.started then
    self:ensure_started()
  end
  entry.id = entry.id or util.ulid()
  entry.ts = entry.ts or ta.now_rfc3339()
  local line = json.encode(entry)
  local ok, err = ta.append_file_0600(self.path, line .. "\n")
  if not ok then
    error("failed to write session log: " .. tostring(err))
  end
  self.entries[#self.entries + 1] = entry
  self.raw_lens[#self.raw_lens + 1] = #line
  return entry
end

function M.load(id_or_last)
  local sdir = util.sessions_dir()
  local path, id
  if id_or_last == "last" then
    local files = ta.list_jsonl_desc(sdir)
    if #files == 0 then
      return nil, "no session to resume"
    end
    id = files[1]:gsub("%.jsonl$", "")
    path = sdir .. "/" .. files[1]
  else
    local clean = id_or_last:gsub("%.jsonl$", "")
    local exact = sdir .. "/" .. clean .. ".jsonl"
    if ta.file_exists(exact) then
      id = clean
      path = exact
    else
      local files = ta.list_jsonl_desc(sdir)
      for _, f in ipairs(files) do
        if f:sub(1, #clean) == clean then
          id = f:gsub("%.jsonl$", "")
          path = sdir .. "/" .. f
          break
        end
      end
    end
    if not path then
      return nil, "session not found: " .. id_or_last
    end
  end

  local raw, err = ta.read_file_bytes(path)
  if not raw then
    return nil, "cannot read session: " .. tostring(err)
  end

  local entries = {}
  local raw_lens = {}
  for line in raw:gmatch("[^\n]+") do
    local trimmed = line:gsub("\r$", "")
    if #trimmed > 0 then
      local obj = json.decode(trimmed)
      if type(obj) == "table" then
        entries[#entries + 1] = obj
        raw_lens[#raw_lens + 1] = #trimmed
      end
    end
  end
  if #entries == 0 or entries[1].type ~= "session_start" then
    return nil, "invalid session file: " .. path
  end

  local s0 = entries[1]
  local gb = s0.git_branch
  if json.is_null(gb) then gb = nil end
  local self = setmetatable({
    id = id,
    path = path,
    dir = sdir .. "/" .. id,
    agent = s0.agent or "coder",
    model = s0.model or "",
    cwd = s0.cwd or ta.getcwd(),
    git_branch = gb,
    started = true,
    entries = entries,
    raw_lens = raw_lens,
  }, M)
  return self, nil
end

function M:last_usage(agent)
  for i = #self.entries, 1, -1 do
    local e = self.entries[i]
    if e.type == "message" and e.role == "assistant" and e.agent == agent and type(e.usage) == "table" then
      return (e.usage["in"] or 0) + (e.usage["out"] or 0)
    end
  end
  return 0
end

local function clone_entry(e)
  local c = {}
  for k, v in pairs(e) do c[k] = v end
  return c
end

function M:build_history(agent, context_window)
  local total_entries = #self.entries
  local max_idx = math.max(0, total_entries - 1)

  -- Step 1: Collect active agent's own entries, skipping delegated spans (Rule 1)
  local own = {}
  local del_depth = 0
  for i = 1, total_entries do
    local e = self.entries[i]
    local idx0 = i - 1
    if e.type == "delegate_start" and e.from == agent then
      del_depth = del_depth + 1
    elseif e.type == "delegate_end" and e.from == agent then
      if del_depth > 0 then del_depth = del_depth - 1 end
    elseif del_depth == 0 then
      if e.agent == agent and (e.type == "message" or e.type == "tool_result") then
        own[#own + 1] = {
          entry = e,
          idx = idx0,
          tokens = (self.raw_lens[i] + 3) // 4,
        }
      end
    end
  end

  -- Step 2: Safe buffer (30% of context_window), newest-first
  local budget = math.floor((context_window or 1000000) * 0.30)
  local running = 0
  local keep_from = #own + 1
  for i = #own, 1, -1 do
    local t = own[i].tokens
    if running + t <= budget then
      running = running + t
      keep_from = i
    else
      break
    end
  end

  -- Always keep at least the newest user turn even if it exceeds budget
  if keep_from > #own and #own > 0 then
    keep_from = #own
  end
  -- Ensure we don't drop the newest user message if the tail only has non-user entries
  local has_user = false
  for i = keep_from, #own do
    local e = own[i].entry
    if e.type == "message" and e.role == "user" then
      has_user = true
      break
    end
  end
  if not has_user then
    for i = keep_from - 1, 1, -1 do
      local e = own[i].entry
      if e.type == "message" and e.role == "user" then
        keep_from = i
        break
      end
    end
  end

  -- Rule 0: Start at a user turn
  while keep_from <= #own do
    local e = own[keep_from].entry
    if e.type == "message" and e.role == "user" then
      break
    end
    keep_from = keep_from + 1
  end

  local dropped_any = keep_from > 1
  local manifest
  if not dropped_any then
    manifest = string.format("History: entries 0..%d are all in context.", max_idx)
  else
    local k = own[keep_from - 1].idx
    manifest = string.format(
      "History: entries 0..%d are not in context; call read_history to fetch them. Entries %d..%d follow.",
      k, k + 1, max_idx
    )
  end

  -- Step 3: Repair Rules 2, 3, 4 on the kept slice
  local slice = {}
  local seen_use = {}
  local seen_res = {}
  for i = keep_from, #own do
    local e = own[i].entry
    if e.type == "message" and e.role == "assistant" and type(e.content) == "table" then
      -- Deduplicate tool_use call_ids (Rule 4)
      local new_content = json.array({})
      for _, blk in ipairs(e.content) do
        if type(blk) == "table" and blk.type == "tool_use" then
          local cid = blk.id or blk.call_id
          if cid and not seen_use[cid] then
            seen_use[cid] = true
            new_content[#new_content + 1] = blk
          end
        else
          new_content[#new_content + 1] = blk
        end
      end
      local ce = clone_entry(e)
      ce.content = new_content
      slice[#slice + 1] = ce
    elseif e.type == "tool_result" then
      local cid = e.call_id
      if cid and seen_use[cid] and not seen_res[cid] then
        seen_res[cid] = true
        slice[#slice + 1] = e
      end
    else
      slice[#slice + 1] = e
    end
  end

  -- Rule 2: Any tool_use without a matching tool_result gets a synthetic one
  local repaired = {}
  local i = 1
  while i <= #slice do
    local e = slice[i]
    repaired[#repaired + 1] = e
    if e.type == "message" and e.role == "assistant" and type(e.content) == "table" then
      local needed = {}
      for _, blk in ipairs(e.content) do
        if type(blk) == "table" and blk.type == "tool_use" then
          local cid = blk.id or blk.call_id
          if cid and not seen_res[cid] then
            needed[#needed + 1] = cid
          end
        end
      end
      -- Advance past any immediate tool_results belonging to this assistant turn
      while i + 1 <= #slice and slice[i + 1].type == "tool_result" do
        i = i + 1
        repaired[#repaired + 1] = slice[i]
      end
      for _, cid in ipairs(needed) do
        seen_res[cid] = true
        repaired[#repaired + 1] = {
          type = "tool_result",
          agent = agent,
          call_id = cid,
          is_error = true,
          content = "[tool call interrupted: no result recorded]",
        }
      end
    end
    i = i + 1
  end

  return {
    items = repaired,
    manifest = manifest,
  }
end

return M
