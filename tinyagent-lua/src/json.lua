local M = {}

local NULL_MT = { __tostring = function() return "null" end }
M.null = setmetatable({}, NULL_MT)

local ARRAY_MT = { __json_type = "array" }
local OBJECT_MT = { __json_type = "object" }

function M.array(t)
  return setmetatable(t or {}, ARRAY_MT)
end

function M.object(t)
  return setmetatable(t or {}, OBJECT_MT)
end

function M.is_null(v)
  return v == nil or v == M.null
end

local ESC = {
  ['"'] = '\\"',
  ['\\'] = '\\\\',
  ['\b'] = '\\b',
  ['\f'] = '\\f',
  ['\n'] = '\\n',
  ['\r'] = '\\r',
  ['\t'] = '\\t',
}

local function encode_string(s)
  local escaped = s:gsub('[%z\1-\31\\"]', function(c)
    return ESC[c] or string.format("\\u%04x", c:byte())
  end)
  return '"' .. escaped .. '"'
end

local function is_array(t)
  local mt = getmetatable(t)
  if mt == ARRAY_MT then return true end
  if mt == OBJECT_MT then return false end
  local count = 0
  local max_i = 0
  for k, _ in pairs(t) do
    if type(k) ~= "number" or math.type(k) ~= "integer" or k < 1 then
      return false
    end
    count = count + 1
    if k > max_i then max_i = k end
  end
  return count > 0 and count == max_i
end

local function encode_val(v, buf)
  if v == nil or v == M.null then
    buf[#buf + 1] = "null"
    return
  end
  local tv = type(v)
  if tv == "boolean" then
    buf[#buf + 1] = v and "true" or "false"
  elseif tv == "number" then
    if v ~= v or v == math.huge or v == -math.huge then
      buf[#buf + 1] = "null"
    elseif math.type(v) == "integer" then
      buf[#buf + 1] = string.format("%d", v)
    else
      buf[#buf + 1] = string.format("%.17g", v)
    end
  elseif tv == "string" then
    buf[#buf + 1] = encode_string(v)
  elseif tv == "table" then
    if is_array(v) then
      buf[#buf + 1] = "["
      local n = #v
      for i = 1, n do
        if i > 1 then buf[#buf + 1] = "," end
        encode_val(v[i], buf)
      end
      buf[#buf + 1] = "]"
    else
      buf[#buf + 1] = "{"
      local keys = {}
      for k in pairs(v) do
        if type(k) == "string" then
          keys[#keys + 1] = k
        end
      end
      table.sort(keys)
      for i = 1, #keys do
        if i > 1 then buf[#buf + 1] = "," end
        local k = keys[i]
        buf[#buf + 1] = encode_string(k)
        buf[#buf + 1] = ":"
        encode_val(v[k], buf)
      end
      buf[#buf + 1] = "}"
    end
  else
    error("json: unsupported type " .. tv)
  end
end

function M.encode(v)
  local buf = {}
  encode_val(v, buf)
  return table.concat(buf)
end

-- Recursive-descent RFC 8259 JSON parser
local function skip_ws(s, i)
  local _, e = s:find("^[ \t\r\n]*", i)
  return (e or (i - 1)) + 1
end

local parse_value

local function parse_string(s, i)
  i = i + 1 -- skip opening "
  local out = {}
  local len = #s
  while i <= len do
    local b = s:byte(i)
    if b == 34 then -- '"'
      return table.concat(out), i + 1
    elseif b == 92 then -- '\\'
      i = i + 1
      if i > len then error("json: unterminated escape") end
      local c = s:sub(i, i)
      if c == '"' or c == '\\' or c == '/' then
        out[#out + 1] = c
        i = i + 1
      elseif c == 'b' then out[#out + 1] = '\b'; i = i + 1
      elseif c == 'f' then out[#out + 1] = '\f'; i = i + 1
      elseif c == 'n' then out[#out + 1] = '\n'; i = i + 1
      elseif c == 'r' then out[#out + 1] = '\r'; i = i + 1
      elseif c == 't' then out[#out + 1] = '\t'; i = i + 1
      elseif c == 'u' then
        local hex = s:sub(i + 1, i + 4)
        local cp = tonumber(hex, 16)
        if not cp or #hex ~= 4 then error("json: invalid \\u escape") end
        i = i + 5
        if cp >= 0xD800 and cp <= 0xDBFF then
          if s:sub(i, i + 1) == "\\u" then
            local hex2 = s:sub(i + 2, i + 5)
            local lo = tonumber(hex2, 16)
            if lo and lo >= 0xDC00 and lo <= 0xDFFF then
              cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
              i = i + 6
            end
          end
        end
        out[#out + 1] = utf8.char(cp)
      else
        error("json: invalid escape \\" .. c)
      end
    else
      local next_special = s:find('[\\"]', i)
      if not next_special then error("json: unterminated string") end
      out[#out + 1] = s:sub(i, next_special - 1)
      i = next_special
    end
  end
  error("json: unterminated string")
end

local function parse_number(s, i)
  local _, e = s:find("^-?%d+%.?%d*[eE]?[+-]?%d*", i)
  if not e then error("json: invalid number at " .. i) end
  local raw = s:sub(i, e)
  local n = tonumber(raw)
  if not n then error("json: invalid number " .. raw) end
  return n, e + 1
end

local function parse_array(s, i)
  i = skip_ws(s, i + 1)
  local arr = M.array({})
  if s:byte(i) == 93 then -- ']'
    return arr, i + 1
  end
  local idx = 1
  while true do
    local val
    val, i = parse_value(s, i)
    arr[idx] = val
    idx = idx + 1
    i = skip_ws(s, i)
    local b = s:byte(i)
    if b == 93 then
      return arr, i + 1
    elseif b == 44 then -- ','
      i = skip_ws(s, i + 1)
    else
      error("json: expected ',' or ']' at " .. i)
    end
  end
end

local function parse_object(s, i)
  i = skip_ws(s, i + 1)
  local obj = M.object({})
  if s:byte(i) == 125 then -- '}'
    return obj, i + 1
  end
  while true do
    if s:byte(i) ~= 34 then error("json: expected string key at " .. i) end
    local key
    key, i = parse_string(s, i)
    i = skip_ws(s, i)
    if s:byte(i) ~= 58 then error("json: expected ':' at " .. i) end
    i = skip_ws(s, i + 1)
    local val
    val, i = parse_value(s, i)
    obj[key] = val
    i = skip_ws(s, i)
    local b = s:byte(i)
    if b == 125 then
      return obj, i + 1
    elseif b == 44 then
      i = skip_ws(s, i + 1)
    else
      error("json: expected ',' or '}' at " .. i)
    end
  end
end

parse_value = function(s, i)
  i = skip_ws(s, i)
  local b = s:byte(i)
  if not b then error("json: unexpected EOF") end
  if b == 34 then return parse_string(s, i)
  elseif b == 123 then return parse_object(s, i)
  elseif b == 91 then return parse_array(s, i)
  elseif b == 116 then -- true
    if s:sub(i, i + 3) == "true" then return true, i + 4 end
    error("json: invalid token at " .. i)
  elseif b == 102 then -- false
    if s:sub(i, i + 4) == "false" then return false, i + 5 end
    error("json: invalid token at " .. i)
  elseif b == 110 then -- null
    if s:sub(i, i + 3) == "null" then return M.null, i + 4 end
    error("json: invalid token at " .. i)
  else
    return parse_number(s, i)
  end
end

function M.decode(s)
  if type(s) ~= "string" then return nil, "not a string" end
  local ok, val, pos = pcall(parse_value, s, 1)
  if not ok then return nil, val end
  pos = skip_ws(s, pos)
  if pos <= #s then return nil, "trailing characters at " .. pos end
  return val, nil
end

return M
