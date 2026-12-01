local M = {}

local B32 = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

function M.ulid()
  local ms = ta.now_ms()
  local chars = {}
  for i = 10, 1, -1 do
    local idx = (ms & 31) + 1
    chars[i] = B32:sub(idx, idx)
    ms = ms >> 5
  end
  local rnd = ta.random_bytes(10)
  -- Two 40-bit chunks -> 8 Base32 chars each = 16 chars
  for g = 0, 1 do
    local v = 0
    for j = 1, 5 do
      v = (v << 8) | rnd:byte(g * 5 + j)
    end
    for k = 8, 1, -1 do
      local idx = (v & 31) + 1
      chars[10 + g * 8 + k] = B32:sub(idx, idx)
      v = v >> 5
    end
  end
  return table.concat(chars)
end

function M.uuid4()
  local b = { ta.random_bytes(16):byte(1, 16) }
  b[7] = (b[7] & 0x0f) | 0x40
  b[9] = (b[9] & 0x3f) | 0x80
  return string.format(
    "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
    table.unpack(b)
  )
end

function M.format_count(n)
  n = math.floor(n or 0)
  if n < 0 then n = 0 end
  if n < 1000 then
    return tostring(n)
  elseif n < 1000000 then
    local tenths = (n * 10 + 500) // 1000
    local whole, frac = tenths // 10, tenths % 10
    if frac == 0 then
      return string.format("%dk", whole)
    else
      return string.format("%d.%dk", whole, frac)
    end
  else
    local tenths = (n * 10 + 500000) // 1000000
    local whole, frac = tenths // 10, tenths % 10
    if frac == 0 then
      return string.format("%dM", whole)
    else
      return string.format("%d.%dM", whole, frac)
    end
  end
end

function M.shorten_home(path)
  local home = os.getenv("HOME")
  if home and #home > 0 then
    if home:sub(-1) == "/" and #home > 1 then
      home = home:sub(1, -2)
    end
    if path == home then
      return "~"
    elseif path:sub(1, #home + 1) == home .. "/" then
      return "~" .. path:sub(#home + 1)
    end
  end
  return path
end

function M.display_width(cp)
  if (cp >= 0x0300 and cp <= 0x036F)
    or (cp >= 0x200B and cp <= 0x200F)
    or (cp >= 0xFE00 and cp <= 0xFE0F)
  then
    return 0
  end
  if (cp >= 0x1100 and cp <= 0x115F)
    or (cp >= 0x2E80 and cp <= 0x303E)
    or (cp >= 0x3041 and cp <= 0x33FF)
    or (cp >= 0x3400 and cp <= 0x4DBF)
    or (cp >= 0x4E00 and cp <= 0x9FFF)
    or (cp >= 0xA000 and cp <= 0xA4CF)
    or (cp >= 0xAC00 and cp <= 0xD7A3)
    or (cp >= 0xF900 and cp <= 0xFAFF)
    or (cp >= 0xFE30 and cp <= 0xFE4F)
    or (cp >= 0xFF00 and cp <= 0xFF60)
    or (cp >= 0xFFE0 and cp <= 0xFFE6)
    or (cp >= 0x1F300 and cp <= 0x1F64F)
    or (cp >= 0x1F900 and cp <= 0x1F9FF)
    or (cp >= 0x20000 and cp <= 0x3FFFD)
  then
    return 2
  end
  return 1
end

function M.utf8_codepoints(s)
  local cps = {}
  local i, len = 1, #s
  while i <= len do
    local b = s:byte(i)
    local cp, n
    if b < 0x80 then
      cp, n = b, 1
    elseif b >= 0xC2 and b <= 0xDF and i + 1 <= len then
      local b2 = s:byte(i + 1)
      if (b2 & 0xC0) == 0x80 then
        cp, n = ((b & 0x1F) << 6) | (b2 & 0x3F), 2
      else
        cp, n = 0xFFFD, 1
      end
    elseif b >= 0xE0 and b <= 0xEF and i + 2 <= len then
      local b2, b3 = s:byte(i + 1, i + 2)
      if (b2 & 0xC0) == 0x80 and (b3 & 0xC0) == 0x80 then
        cp, n = ((b & 0x0F) << 12) | ((b2 & 0x3F) << 6) | (b3 & 0x3F), 3
      else
        cp, n = 0xFFFD, 1
      end
    elseif b >= 0xF0 and b <= 0xF4 and i + 3 <= len then
      local b2, b3, b4 = s:byte(i + 1, i + 3)
      if (b2 & 0xC0) == 0x80 and (b3 & 0xC0) == 0x80 and (b4 & 0xC0) == 0x80 then
        cp, n = ((b & 0x07) << 18) | ((b2 & 0x3F) << 12) | ((b3 & 0x3F) << 6) | (b4 & 0x3F), 4
      else
        cp, n = 0xFFFD, 1
      end
    else
      cp, n = 0xFFFD, 1
    end
    cps[#cps + 1] = cp
    i = i + n
  end
  return cps
end

function M.codepoints_to_utf8(cps, a, b)
  a = a or 1
  b = b or #cps
  local out = {}
  for i = a, b do
    out[#out + 1] = utf8.char(cps[i])
  end
  return table.concat(out)
end

function M.utf8_truncate(s, max_chars, ellipsis)
  local cps = M.utf8_codepoints(s)
  if #cps <= max_chars then
    return s
  end
  if ellipsis then
    local keep = math.max(0, max_chars - 1)
    return M.codepoints_to_utf8(cps, 1, keep) .. "…"
  else
    return M.codepoints_to_utf8(cps, 1, max_chars)
  end
end

function M.trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.trim_spaces(s)
  return (s:gsub("^ +", ""):gsub(" +$", ""))
end

function M.count_lines(s)
  if not s or #s == 0 then return 0 end
  local _, nl = s:gsub("\n", "\n")
  if s:sub(-1) ~= "\n" then
    nl = nl + 1
  end
  return nl
end

function M.first_line(s)
  if not s then return "" end
  local pos = s:find("\n", 1, true)
  local line = pos and s:sub(1, pos - 1) or s
  return (line:gsub("\r$", ""))
end

function M.flatten_ws(s)
  return (s:gsub("[\r\n]+", " "))
end

function M.env(name)
  local v = os.getenv(name)
  if v == nil or v == "" then return nil end
  return v
end

function M.home_dir()
  return os.getenv("HOME") or "."
end

function M.tinyagent_dir()
  return M.home_dir() .. "/.tinyagent"
end

function M.sessions_dir()
  return M.tinyagent_dir() .. "/sessions"
end

function M.git_branch()
  local pid, fd = ta.spawn_argv({ "git", "rev-parse", "--abbrev-ref", "HEAD" })
  if not pid then return nil end
  local chunks = {}
  local deadline = ta.now_ms() + 1500
  while true do
    local rem = deadline - ta.now_ms()
    if rem <= 0 then
      ta.kill_pgrp(pid, 100)
      ta.close_fd(fd)
      return nil
    end
    local st, data = ta.poll_read(fd, math.min(rem, 100))
    if st == "data" then
      chunks[#chunks + 1] = data
    elseif st == "eof" then
      break
    end
  end
  ta.close_fd(fd)
  local code = ta.waitpid(pid)
  if code ~= 0 then return nil end
  local out = M.trim(table.concat(chunks))
  if #out == 0 then return nil end
  return out
end

function M.find_in_path(bin)
  local path = os.getenv("PATH") or ""
  for dir in path:gmatch("[^:]+") do
    local full = dir .. "/" .. bin
    if ta.file_exists(full) and not ta.is_dir(full) then
      return full
    end
  end
  return nil
end

function M.dirname(path)
  local d = path:match("^(.*)/[^/]+$")
  if not d then return "." end
  if d == "" then return "/" end
  return d
end

return M
