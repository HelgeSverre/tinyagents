local util = require("util")
local json = require("json")

local M = {}

local function strip_trailing_slash(url)
  if url:sub(-1) == "/" then
    return url:sub(1, -2)
  end
  return url
end

local function curl_escape(s)
  return (s:gsub("\\", "\\\\"):gsub('"', '\\"'))
end

local function extract_error_msg(body, status_code)
  local obj = json.decode(body or "")
  if type(obj) == "table" then
    if type(obj.error) == "table" and type(obj.error.message) == "string" then
      return obj.error.message
    elseif type(obj.error) == "string" then
      return obj.error
    elseif type(obj.message) == "string" then
      return obj.message
    end
  end
  local trimmed = util.trim(body or "")
  if #trimmed > 0 then
    return util.utf8_truncate(util.first_line(trimmed), 200, true)
  end
  return "HTTP " .. tostring(status_code or "error")
end

local function build_openai_body(model, system_prompt, history_items, tools, stream, max_tokens, reasoning_effort)
  local messages = json.array({})
  messages[#messages + 1] = { role = "system", content = system_prompt }

  for _, e in ipairs(history_items) do
    if e.type == "message" and e.role == "user" then
      local parts = {}
      if type(e.content) == "table" then
        for _, blk in ipairs(e.content) do
          if type(blk) == "table" and blk.type == "text" and type(blk.text) == "string" then
            parts[#parts + 1] = blk.text
          end
        end
      elseif type(e.content) == "string" then
        parts[#parts + 1] = e.content
      end
      messages[#messages + 1] = { role = "user", content = table.concat(parts) }
    elseif e.type == "message" and e.role == "assistant" then
      local text_parts = {}
      local tool_calls = {}
      if type(e.content) == "table" then
        for _, blk in ipairs(e.content) do
          if type(blk) == "table" then
            if blk.type == "text" and type(blk.text) == "string" and #blk.text > 0 then
              text_parts[#text_parts + 1] = blk.text
            elseif blk.type == "tool_use" then
              tool_calls[#tool_calls + 1] = {
                id = blk.id or blk.call_id,
                type = "function",
                ["function"] = {
                  name = blk.name,
                  arguments = json.encode(blk.input or json.object({})),
                },
              }
            end
          end
        end
      end
      local msg = { role = "assistant" }
      local txt = table.concat(text_parts)
      if #txt > 0 then
        msg.content = txt
      elseif #tool_calls > 0 then
        msg.content = json.null
      else
        msg.content = ""
      end
      if #tool_calls > 0 then
        msg.tool_calls = json.array(tool_calls)
      end
      messages[#messages + 1] = msg
    elseif e.type == "tool_result" then
      local content = tostring(e.content or "")
      if e.is_error then
        content = "Error: " .. content
      end
      messages[#messages + 1] = {
        role = "tool",
        tool_call_id = e.call_id,
        content = content,
      }
    end
  end

  local body = {
    model = model,
    stream = stream,
    max_completion_tokens = max_tokens,
    messages = messages,
  }
  if stream then
    body.stream_options = { include_usage = true }
  end
  if reasoning_effort ~= nil then
    body.reasoning_effort = reasoning_effort
  end
  if tools and #tools > 0 then
    local tlist = json.array({})
    for _, t in ipairs(tools) do
      tlist[#tlist + 1] = {
        type = "function",
        ["function"] = {
          name = t.name,
          description = t.description,
          parameters = t.input_schema,
        },
      }
    end
    body.tools = tlist
  end
  return body
end

local function build_anthropic_body(model, system_prompt, history_items, tools, stream, max_tokens)
  local raw_msgs = {}
  for _, e in ipairs(history_items) do
    if e.type == "message" and (e.role == "user" or e.role == "assistant") then
      local blocks = {}
      if type(e.content) == "table" then
        for _, blk in ipairs(e.content) do
          if type(blk) == "table" then
            if blk.type == "text" and type(blk.text) == "string" and #blk.text > 0 then
              blocks[#blocks + 1] = { type = "text", text = blk.text }
            elseif blk.type == "tool_use" then
              blocks[#blocks + 1] = {
                type = "tool_use",
                id = blk.id or blk.call_id,
                name = blk.name,
                input = blk.input or json.object({}),
              }
            end
          end
        end
      elseif type(e.content) == "string" and #e.content > 0 then
        blocks[#blocks + 1] = { type = "text", text = e.content }
      end
      if #blocks > 0 then
        raw_msgs[#raw_msgs + 1] = { role = e.role, content = blocks }
      end
    elseif e.type == "tool_result" then
      local blk = {
        type = "tool_result",
        tool_use_id = e.call_id,
        content = tostring(e.content or ""),
      }
      if e.is_error then blk.is_error = true end
      raw_msgs[#raw_msgs + 1] = { role = "user", content = { blk } }
    end
  end

  -- Rule 5: merge consecutive same-role messages; in user messages, tool_result blocks precede text
  local merged = json.array({})
  for _, m in ipairs(raw_msgs) do
    if #merged > 0 and merged[#merged].role == m.role then
      local prev = merged[#merged].content
      for _, b in ipairs(m.content) do
        prev[#prev + 1] = b
      end
    else
      merged[#merged + 1] = { role = m.role, content = m.content }
    end
  end
  for _, m in ipairs(merged) do
    if m.role == "user" then
      local tr, rest = {}, {}
      for _, b in ipairs(m.content) do
        if b.type == "tool_result" then
          tr[#tr + 1] = b
        else
          rest[#rest + 1] = b
        end
      end
      local ordered = json.array({})
      for _, b in ipairs(tr) do ordered[#ordered + 1] = b end
      for _, b in ipairs(rest) do ordered[#ordered + 1] = b end
      m.content = ordered
    else
      m.content = json.array(m.content)
    end
  end

  local body = {
    model = model,
    max_tokens = max_tokens,
    system = system_prompt,
    messages = merged,
    stream = stream,
  }
  if tools and #tools > 0 then
    local tlist = json.array({})
    for _, t in ipairs(tools) do
      tlist[#tlist + 1] = {
        name = t.name,
        description = t.description,
        input_schema = t.input_schema,
      }
    end
    body.tools = tlist
  end
  return body
end

local function start_curl(url, headers, body_json)
  local tmp = ta.mktemp_0600()
  if not tmp then
    return nil, "failed to create temp file"
  end
  local ok, werr = ta.write_file_mode(tmp, body_json, 0x180)
  if not ok then
    ta.remove(tmp)
    return nil, "failed to write temp body: " .. tostring(werr)
  end

  local pid, pin, pout, perr = ta.spawn_curl()
  if not pid then
    ta.remove(tmp)
    return nil, "failed to spawn curl"
  end

  local cfg_lines = {
    'url = "' .. curl_escape(url) .. '"',
    'request = "POST"',
    'header = "Content-Type: application/json"',
  }
  for _, h in ipairs(headers) do
    cfg_lines[#cfg_lines + 1] = 'header = "' .. curl_escape(h) .. '"'
  end
  cfg_lines[#cfg_lines + 1] = 'data-binary = "@' .. curl_escape(tmp) .. '"'
  local cfg_str = table.concat(cfg_lines, "\n") .. "\n"
  ta.write_fd(pin, cfg_str)
  ta.close_fd(pin)

  return {
    pid = pid,
    pout = pout,
    perr = perr,
    tmp = tmp,
  }, nil
end

local function drain_stderr(fd)
  local chunks = {}
  while true do
    local st, data = ta.poll_read(fd, 10)
    if st == "data" then
      chunks[#chunks + 1] = data
    else
      break
    end
  end
  return util.trim(table.concat(chunks))
end

local function cleanup_curl(h, kill_it)
  ta.set_active_child(0)
  if kill_it then
    ta.kill_pgrp(h.pid, 500)
  end
  ta.close_fd(h.pout)
  ta.close_fd(h.perr)
  if not kill_it then
    ta.waitpid(h.pid)
  end
  ta.remove(h.tmp)
end

-- Parse HTTP status + headers from buffer; skips 100 Continue headers.
-- Returns: done (bool), status_code (int or nil), remaining_body (str)
local function parse_http_headers(buf)
  local cur = buf
  while true do
    local sep_s, sep_e = cur:find("\r\n\r\n", 1, true)
    local sep_len = 4
    if not sep_s then
      sep_s, sep_e = cur:find("\n\n", 1, true)
      sep_len = 2
    end
    if not sep_s then
      return false, nil, cur
    end
    local hdr = cur:sub(1, sep_s - 1)
    local rest = cur:sub(sep_e + 1)
    local code = tonumber(hdr:match("^HTTP/%S+%s+(%d+)"))
    if code == 100 then
      cur = rest
    else
      return true, code, rest
    end
  end
end

function M.stream(opts)
  local provider = opts.provider
  local model = opts.model
  local cfg = opts.cfg
  local system_prompt = opts.system_prompt
  local history_items = opts.history_items
  local tools = opts.tools
  local on_text = opts.on_text or function() end

  local url, headers, body_tbl
  if provider == "openai" then
    url = strip_trailing_slash(cfg.openai_base_url) .. "/chat/completions"
    headers = { "Authorization: Bearer " .. cfg.openai_api_key }
    body_tbl = build_openai_body(model, system_prompt, history_items, tools, true, 32000, cfg.openai_reasoning_effort)
  elseif provider == "anthropic" then
    url = strip_trailing_slash(cfg.anthropic_base_url) .. "/v1/messages"
    headers = {
      "x-api-key: " .. cfg.anthropic_api_key,
      "anthropic-version: 2023-06-01",
    }
    body_tbl = build_anthropic_body(model, system_prompt, history_items, tools, true, 32000)
  else
    return { ok = false, error = "unknown provider: " .. tostring(provider) }
  end

  local body_json = json.encode(body_tbl)
  local h, serr = start_curl(url, headers, body_json)
  if not h then
    return { ok = false, error = serr }
  end

  ta.set_active_child(h.pid)
  local idle_s = cfg.idle_timeout or 120
  local idle_ms = idle_s * 1000
  local last_data_ms = ta.now_ms()

  local headers_done = false
  local http_status = nil
  local raw_buf = ""
  local err_body_chunks = {}

  -- Stream state
  local text_parts = {}
  local tc_by_index = {}
  local tc_indices = {}
  local stop_reason = "end_turn"
  local usage = nil
  local sse_event = nil
  local stream_error = nil
  local stream_done = false

  local function record_tc(idx)
    if not tc_by_index[idx] then
      tc_by_index[idx] = { id = "", name = "", args = {} }
      tc_indices[#tc_indices + 1] = idx
    end
    return tc_by_index[idx]
  end

  local function handle_sse_line(line)
    line = line:gsub("\r$", "")
    if #line == 0 then
      sse_event = nil
      return
    end
    if line:sub(1, 1) == ":" then
      return
    end
    if line:sub(1, 6) == "event:" then
      sse_event = util.trim(line:sub(7))
      return
    end
    if line:sub(1, 5) ~= "data:" then
      return
    end
    local payload = line:sub(6)
    if payload:sub(1, 1) == " " then payload = payload:sub(2) end
    if #payload == 0 then return end

    if provider == "openai" then
      if payload == "[DONE]" then
        stream_done = true
        return
      end
      local obj = json.decode(payload)
      if type(obj) ~= "table" then return end
      if type(obj.error) == "table" then
        stream_error = obj.error.message or json.encode(obj.error)
        stream_done = true
        return
      end
      if type(obj.usage) == "table" then
        local cr = 0
        if type(obj.usage.prompt_tokens_details) == "table" then
          cr = obj.usage.prompt_tokens_details.cached_tokens or 0
        end
        usage = {
          ["in"] = obj.usage.prompt_tokens or 0,
          ["out"] = obj.usage.completion_tokens or 0,
          cache_read = cr,
        }
      end
      if type(obj.choices) == "table" and type(obj.choices[1]) == "table" then
        local c0 = obj.choices[1]
        if type(c0.delta) == "table" then
          local d = c0.delta
          if type(d.content) == "string" and #d.content > 0 then
            text_parts[#text_parts + 1] = d.content
            on_text(d.content)
          end
          if type(d.tool_calls) == "table" then
            for _, tc in ipairs(d.tool_calls) do
              if type(tc) == "table" then
                local entry = record_tc(tc.index or 0)
                if type(tc.id) == "string" and #tc.id > 0 then
                  entry.id = tc.id
                end
                if type(tc["function"]) == "table" then
                  local fn = tc["function"]
                  if type(fn.name) == "string" and #fn.name > 0 then
                    entry.name = fn.name
                  end
                  if type(fn.arguments) == "string" and #fn.arguments > 0 then
                    entry.args[#entry.args + 1] = fn.arguments
                  end
                end
              end
            end
          end
        end
        if type(c0.finish_reason) == "string" then
          if c0.finish_reason == "stop" then
            stop_reason = "end_turn"
          elseif c0.finish_reason == "tool_calls" then
            stop_reason = "tool_use"
          elseif c0.finish_reason == "length" then
            stop_reason = "max_tokens"
          else
            stop_reason = "end_turn"
          end
        end
      end
    else
      -- Anthropic SSE
      local obj = json.decode(payload)
      if type(obj) ~= "table" then return end
      local ev = sse_event or obj.type
      if ev == "error" or obj.type == "error" then
        if type(obj.error) == "table" and type(obj.error.message) == "string" then
          stream_error = obj.error.message
        else
          stream_error = json.encode(obj)
        end
        stream_done = true
        return
      elseif ev == "message_start" then
        if type(obj.message) == "table" and type(obj.message.usage) == "table" then
          local u = obj.message.usage
          usage = {
            ["in"] = u.input_tokens or 0,
            ["out"] = u.output_tokens or 0,
            cache_read = u.cache_read_input_tokens or 0,
          }
        end
      elseif ev == "content_block_start" then
        if type(obj.content_block) == "table" and obj.content_block.type == "tool_use" then
          local entry = record_tc(obj.index or 0)
          entry.id = obj.content_block.id or ""
          entry.name = obj.content_block.name or ""
        end
      elseif ev == "content_block_delta" then
        if type(obj.delta) == "table" then
          local d = obj.delta
          if d.type == "text_delta" and type(d.text) == "string" and #d.text > 0 then
            text_parts[#text_parts + 1] = d.text
            on_text(d.text)
          elseif d.type == "input_json_delta" and type(d.partial_json) == "string" then
            local entry = record_tc(obj.index or 0)
            entry.args[#entry.args + 1] = d.partial_json
          end
        end
      elseif ev == "message_delta" then
        if type(obj.delta) == "table" and type(obj.delta.stop_reason) == "string" then
          stop_reason = obj.delta.stop_reason
        end
        if type(obj.usage) == "table" and obj.usage.output_tokens ~= nil then
          usage = usage or { ["in"] = 0, ["out"] = 0, cache_read = 0 }
          usage["out"] = obj.usage.output_tokens
        end
      elseif ev == "message_stop" then
        stream_done = true
      end
    end
  end

  local cancelled = false
  local timed_out = false

  while not stream_done do
    if ta.sigint_flag() then
      cancelled = true
      break
    end
    local now = ta.now_ms()
    if now - last_data_ms >= idle_ms then
      timed_out = true
      break
    end
    local st, data = ta.poll_read(h.pout, 50)
    if st == "data" and #data > 0 then
      last_data_ms = ta.now_ms()
      raw_buf = raw_buf .. data
      if not headers_done then
        local done, code, rest = parse_http_headers(raw_buf)
        if done then
          headers_done = true
          http_status = code
          raw_buf = rest
        end
      end
      if headers_done then
        if http_status and (http_status < 200 or http_status >= 300) then
          err_body_chunks[#err_body_chunks + 1] = raw_buf
          raw_buf = ""
        else
          while true do
            local nl = raw_buf:find("\n", 1, true)
            if not nl then break end
            local line = raw_buf:sub(1, nl - 1)
            raw_buf = raw_buf:sub(nl + 1)
            handle_sse_line(line)
            if stream_done then break end
          end
        end
      end
    elseif st == "eof" then
      if headers_done then
        if http_status and (http_status < 200 or http_status >= 300) then
          if #raw_buf > 0 then err_body_chunks[#err_body_chunks + 1] = raw_buf end
        elseif #raw_buf > 0 then
          handle_sse_line(raw_buf)
        end
      end
      break
    end
  end

  if cancelled then
    cleanup_curl(h, true)
    return {
      ok = true,
      cancelled = true,
      text = table.concat(text_parts),
      tool_calls = {},
      stop_reason = "cancelled",
      usage = nil,
    }
  end

  if timed_out then
    cleanup_curl(h, true)
    return {
      ok = false,
      error = string.format("no data from %s for %ds", provider, idle_s),
    }
  end

  local stderr_text = drain_stderr(h.perr)
  cleanup_curl(h, false)

  if not headers_done then
    local msg = #stderr_text > 0 and stderr_text or ("connection failed to " .. provider)
    return { ok = false, error = msg }
  end

  if http_status and (http_status < 200 or http_status >= 300) then
    local err_body = table.concat(err_body_chunks)
    return { ok = false, error = extract_error_msg(err_body, http_status) }
  end

  if stream_error then
    return { ok = false, error = stream_error }
  end

  table.sort(tc_indices)
  local tool_calls = {}
  for _, idx in ipairs(tc_indices) do
    local entry = tc_by_index[idx]
    local raw_args = table.concat(entry.args)
    local parsed = json.object({})
    if #util.trim(raw_args) > 0 then
      local dec = json.decode(raw_args)
      if type(dec) == "table" then parsed = dec end
    end
    tool_calls[#tool_calls + 1] = {
      id = entry.id,
      name = entry.name,
      input = parsed,
    }
  end

  return {
    ok = true,
    cancelled = false,
    text = table.concat(text_parts),
    tool_calls = tool_calls,
    stop_reason = stop_reason,
    usage = usage,
  }
end

function M.debug_prompt(opts)
  local provider = opts.provider
  local model = opts.model
  local cfg = opts.cfg
  local system_prompt = opts.system_prompt
  local tools = opts.tools
  local prompt_text = opts.prompt_text

  local history_items = {
    {
      type = "message",
      role = "user",
      content = json.array({ { type = "text", text = prompt_text } }),
    },
  }

  local url, headers, body_tbl
  if provider == "openai" then
    url = strip_trailing_slash(cfg.openai_base_url) .. "/chat/completions"
    headers = { "Authorization: Bearer " .. cfg.openai_api_key }
    body_tbl = build_openai_body(model, system_prompt, history_items, tools, false, 1024, cfg.openai_reasoning_effort)
  elseif provider == "anthropic" then
    url = strip_trailing_slash(cfg.anthropic_base_url) .. "/v1/messages"
    headers = {
      "x-api-key: " .. cfg.anthropic_api_key,
      "anthropic-version: 2023-06-01",
    }
    body_tbl = build_anthropic_body(model, system_prompt, history_items, tools, false, 1024)
  else
    return false, "unknown provider: " .. tostring(provider)
  end

  local h, serr = start_curl(url, headers, json.encode(body_tbl))
  if not h then return false, serr end

  local chunks = {}
  while true do
    local st, data = ta.poll_read(h.pout, 100)
    if st == "data" then
      chunks[#chunks + 1] = data
    elseif st == "eof" then
      break
    end
  end
  local stderr_text = drain_stderr(h.perr)
  cleanup_curl(h, false)

  local raw = table.concat(chunks)
  local done, code, body = parse_http_headers(raw)
  if not done then
    return false, #stderr_text > 0 and stderr_text or "no HTTP response"
  end
  if not code or code < 200 or code >= 300 then
    return false, body ~= "" and body or ("HTTP " .. tostring(code))
  end
  return true, body
end

return M
