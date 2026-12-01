local M = {}

function M.render(kind, vars)
  local tpl = ta.prompts[kind]
  if not tpl then
    error("unknown prompt kind: " .. tostring(kind))
  end
  return (tpl:gsub("{{([%w_]+)}}", function(k)
    local v = vars[k]
    if v == nil then return "" end
    return tostring(v)
  end))
end

return M
