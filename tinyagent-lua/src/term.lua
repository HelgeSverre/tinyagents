local util = require("util")

local M = {}

function M.is_tty()
  return ta.isatty(0) and ta.isatty(1)
end

function M.use_color()
  if not ta.isatty(1) then return false end
  local nc = os.getenv("NO_COLOR")
  return nc == nil or nc == ""
end

function M.write(s)
  if s and #s > 0 then
    ta.write_fd(1, s)
  end
end

function M.write_err(s)
  if s and #s > 0 then
    ta.write_fd(2, s)
  end
end

function M.sgr(code, text)
  if M.use_color() then
    return "\x1b[" .. code .. "m" .. text .. "\x1b[0m"
  end
  return text
end

local AGENT_SGR = {
  coder = "1;36",
  planner = "1;33",
  explorer = "1;35",
}

function M.agent_prefix(agent)
  local code = AGENT_SGR[agent] or "1;36"
  return M.sgr(code, "[" .. agent .. "]")
end

function M.status_line_text(cwd, agent, model, used, budget)
  return string.format(
    "%s · %s · %s · %s/%s",
    util.shorten_home(cwd),
    agent,
    model,
    util.format_count(used),
    util.format_count(budget)
  )
end

function M.print_status(cwd, agent, model, used, budget)
  local line = M.status_line_text(cwd, agent, model, used, budget)
  M.write(M.sgr("90", line) .. "\n")
end

function M.print_error(msg)
  M.write(M.sgr("31", "error: " .. msg) .. "\n")
end

function M.print_cancelled()
  M.write(M.sgr("33", "[cancelled]") .. "\n")
end

function M.print_tool_call(name, arg_summary)
  local text = "⊙ " .. name .. "(" .. arg_summary .. ")"
  M.write("  " .. M.sgr("33", text) .. "\n")
end

function M.print_tool_result(summary, is_err_style)
  local code = is_err_style and "31" or "90"
  M.write("    " .. M.sgr(code, "→ " .. summary) .. "\n")
end

function M.print_delegate_start(target, brief)
  local flat = util.flatten_ws(brief or "")
  local short = util.utf8_truncate(flat, 60, false)
  local text = string.format('∘ delegate(%s, "%s")', target, short)
  M.write("  " .. M.sgr("35", text) .. "\n")
end

function M.print_delegate_end(n_chars)
  local text = string.format("∘ delegate → %d chars", n_chars)
  M.write("  " .. M.sgr("35", text) .. "\n")
end

function M.print_delegate_cancelled()
  M.write("  " .. M.sgr("35", "∘ delegate → cancelled") .. "\n")
end

function M.print_delegate_error(msg)
  M.write("  " .. M.sgr("35", "∘ delegate → error: " .. msg) .. "\n")
end

-- Prompt line editor
local function width_range(buf, a0, b0)
  local w = 0
  for i = a0 + 1, b0 do
    w = w + util.display_width(buf[i])
  end
  return w
end

local function copy_list(t)
  local c = {}
  for i = 1, #t do c[i] = t[i] end
  return c
end

local function is_space(cp)
  return cp == 32 or cp == 9
end

local function draw_prompt(buf, pos)
  local cols = ta.term_cols()
  local P = 2
  local start = 0
  while start < pos and P + width_range(buf, start, pos) >= cols do
    start = start + 1
  end
  local end_idx = #buf
  while end_idx > start and P + width_range(buf, start, end_idx) > cols do
    end_idx = end_idx - 1
  end
  local slice = util.codepoints_to_utf8(buf, start + 1, end_idx)
  local cursor_col = P + width_range(buf, start, pos)
  local out = "\r" .. M.sgr("1", ">") .. " " .. slice .. "\x1b[0K\r"
  if cursor_col > 0 then
    out = out .. string.format("\x1b[%dC", cursor_col)
  end
  M.write(out)
end

local function draw_full_line(buf, suffix)
  local full = util.codepoints_to_utf8(buf, 1, #buf)
  M.write("\r" .. M.sgr("1", ">") .. " " .. full .. "\x1b[0K" .. (suffix or ""))
end

local function read_utf8_char(first_byte)
  if first_byte < 0x80 then
    return first_byte
  end
  local need, cp
  if first_byte >= 0xC2 and first_byte <= 0xDF then
    need, cp = 1, first_byte & 0x1F
  elseif first_byte >= 0xE0 and first_byte <= 0xEF then
    need, cp = 2, first_byte & 0x0F
  elseif first_byte >= 0xF0 and first_byte <= 0xF4 then
    need, cp = 3, first_byte & 0x07
  else
    return nil
  end
  for _ = 1, need do
    local b = ta.read_byte_timeout(-1)
    if b < 0 or (b & 0xC0) ~= 0x80 then
      return nil
    end
    cp = (cp << 6) | (b & 0x3F)
  end
  return cp
end

local function read_bracketed_paste()
  local bytes = {}
  local tail = ""
  while true do
    local b = ta.read_byte_timeout(-1)
    if b < 0 then break end
    local ch = string.char(b)
    bytes[#bytes + 1] = ch
    tail = (tail .. ch):sub(-6)
    if tail == "\x1b[201~" then
      for _ = 1, 6 do bytes[#bytes] = nil end
      break
    end
  end
  local raw = table.concat(bytes)
  local cps = util.utf8_codepoints(raw)
  local out = {}
  for _, cp in ipairs(cps) do
    if cp == 13 or cp == 10 or cp == 9 then
      out[#out + 1] = 32
    elseif cp >= 0x20 and cp ~= 0x7F then
      out[#out + 1] = cp
    end
  end
  return out
end

function M.new_editor()
  return {
    history = {},
    in_raw = false,
  }
end

function M.enter_raw(ed)
  if not ed.in_raw then
    ta.term_raw()
    M.write("\x1b[?2004h")
    ed.in_raw = true
  end
end

function M.leave_raw_for_turn(ed)
  if ed.in_raw then
    M.write("\x1b[?2004l")
    ed.in_raw = false
  end
  ta.term_cooked_turn()
end

function M.leave_raw_restore(ed)
  if ed.in_raw then
    M.write("\x1b[?2004l")
    ed.in_raw = false
  end
  ta.term_restore()
end

function M.read_line_tty(ed, status_fn)
  M.enter_raw(ed)
  local buf = {}
  local pos = 0
  local hist_idx = #ed.history + 1
  local draft = {}

  draw_prompt(buf, pos)

  while true do
    local b = ta.read_byte_timeout(-1)
    if b == -3 then
      -- EINTR
    elseif b == -1 then
      M.leave_raw_restore(ed)
      M.write("\n")
      return "eof", nil
    elseif b == 13 or b == 10 then
      -- Enter
      draw_full_line(buf, "\r\n")
      local raw = util.codepoints_to_utf8(buf, 1, #buf)
      local trimmed = util.trim_spaces(raw)
      if #trimmed == 0 then
        buf = {}
        pos = 0
        hist_idx = #ed.history + 1
        draft = {}
        draw_prompt(buf, pos)
      else
        if #ed.history == 0 or ed.history[#ed.history] ~= trimmed then
          ed.history[#ed.history + 1] = trimmed
        end
        return "line", trimmed
      end
    elseif b == 3 then
      -- Ctrl-C
      draw_full_line(buf, "^C\r\n")
      buf = {}
      pos = 0
      hist_idx = #ed.history + 1
      draft = {}
      draw_prompt(buf, pos)
    elseif b == 4 then
      -- Ctrl-D
      if #buf == 0 then
        M.leave_raw_restore(ed)
        M.write("\n")
        return "eof", nil
      elseif pos < #buf then
        table.remove(buf, pos + 1)
        draw_prompt(buf, pos)
      end
    elseif b == 127 or b == 8 then
      -- Backspace / Ctrl-H
      if pos > 0 then
        table.remove(buf, pos)
        pos = pos - 1
        draw_prompt(buf, pos)
      end
    elseif b == 1 then
      -- Ctrl-A
      pos = 0
      draw_prompt(buf, pos)
    elseif b == 5 then
      -- Ctrl-E
      pos = #buf
      draw_prompt(buf, pos)
    elseif b == 2 then
      -- Ctrl-B
      if pos > 0 then pos = pos - 1; draw_prompt(buf, pos) end
    elseif b == 6 then
      -- Ctrl-F
      if pos < #buf then pos = pos + 1; draw_prompt(buf, pos) end
    elseif b == 21 then
      -- Ctrl-U
      if pos > 0 then
        local nb = {}
        for i = pos + 1, #buf do nb[#nb + 1] = buf[i] end
        buf = nb
        pos = 0
        draw_prompt(buf, pos)
      end
    elseif b == 11 then
      -- Ctrl-K
      if pos < #buf then
        for i = #buf, pos + 1, -1 do buf[i] = nil end
        draw_prompt(buf, pos)
      end
    elseif b == 23 then
      -- Ctrl-W: delete spaces then non-spaces before cursor
      if pos > 0 then
        local p = pos
        while p > 0 and is_space(buf[p]) do p = p - 1 end
        while p > 0 and not is_space(buf[p]) do p = p - 1 end
        local nb = {}
        for i = 1, p do nb[#nb + 1] = buf[i] end
        for i = pos + 1, #buf do nb[#nb + 1] = buf[i] end
        buf = nb
        pos = p
        draw_prompt(buf, pos)
      end
    elseif b == 16 then
      -- Ctrl-P (prev history)
      if hist_idx > 1 then
        if hist_idx == #ed.history + 1 then draft = copy_list(buf) end
        hist_idx = hist_idx - 1
        buf = util.utf8_codepoints(ed.history[hist_idx])
        pos = #buf
        draw_prompt(buf, pos)
      end
    elseif b == 14 then
      -- Ctrl-N (next history)
      if hist_idx <= #ed.history then
        hist_idx = hist_idx + 1
        if hist_idx == #ed.history + 1 then
          buf = copy_list(draft)
        else
          buf = util.utf8_codepoints(ed.history[hist_idx])
        end
        pos = #buf
        draw_prompt(buf, pos)
      end
    elseif b == 12 then
      -- Ctrl-L
      M.write("\x1b[H\x1b[2J")
      if status_fn then status_fn() end
      draw_prompt(buf, pos)
    elseif b == 9 then
      -- Tab: ignored
    elseif b == 27 then
      -- ESC sequence (50ms lone-ESC timeout)
      local b2 = ta.read_byte_timeout(50)
      if b2 >= 0 then
        if b2 == 91 then
          -- CSI: ESC [
          local params = {}
          local final_b = nil
          while true do
            local nb = ta.read_byte_timeout(50)
            if nb < 0 then break end
            if nb >= 0x40 and nb <= 0x7E then
              final_b = nb
              break
            end
            params[#params + 1] = string.char(nb)
          end
          local seq = table.concat(params) .. (final_b and string.char(final_b) or "")
          if seq == "D" then
            if pos > 0 then pos = pos - 1; draw_prompt(buf, pos) end
          elseif seq == "C" then
            if pos < #buf then pos = pos + 1; draw_prompt(buf, pos) end
          elseif seq == "A" then
            if hist_idx > 1 then
              if hist_idx == #ed.history + 1 then draft = copy_list(buf) end
              hist_idx = hist_idx - 1
              buf = util.utf8_codepoints(ed.history[hist_idx])
              pos = #buf
              draw_prompt(buf, pos)
            end
          elseif seq == "B" then
            if hist_idx <= #ed.history then
              hist_idx = hist_idx + 1
              if hist_idx == #ed.history + 1 then
                buf = copy_list(draft)
              else
                buf = util.utf8_codepoints(ed.history[hist_idx])
              end
              pos = #buf
              draw_prompt(buf, pos)
            end
          elseif seq == "H" or seq == "1~" or seq == "7~" then
            pos = 0; draw_prompt(buf, pos)
          elseif seq == "F" or seq == "4~" or seq == "8~" then
            pos = #buf; draw_prompt(buf, pos)
          elseif seq == "3~" then
            if pos < #buf then table.remove(buf, pos + 1); draw_prompt(buf, pos) end
          elseif seq == "1;5D" then
            local p = pos
            while p > 0 and is_space(buf[p]) do p = p - 1 end
            while p > 0 and not is_space(buf[p]) do p = p - 1 end
            pos = p; draw_prompt(buf, pos)
          elseif seq == "1;5C" then
            local p = pos
            while p < #buf and is_space(buf[p + 1]) do p = p + 1 end
            while p < #buf and not is_space(buf[p + 1]) do p = p + 1 end
            pos = p; draw_prompt(buf, pos)
          elseif seq == "200~" then
            local pasted = read_bracketed_paste()
            if #pasted > 0 then
              for _, cp in ipairs(pasted) do
                pos = pos + 1
                table.insert(buf, pos, cp)
              end
              draw_prompt(buf, pos)
            end
          end
        elseif b2 == 79 then
          -- SS3: ESC O <x>
          local b3 = ta.read_byte_timeout(50)
          if b3 == 68 then -- D
            if pos > 0 then pos = pos - 1; draw_prompt(buf, pos) end
          elseif b3 == 67 then -- C
            if pos < #buf then pos = pos + 1; draw_prompt(buf, pos) end
          elseif b3 == 65 then -- A
            if hist_idx > 1 then
              if hist_idx == #ed.history + 1 then draft = copy_list(buf) end
              hist_idx = hist_idx - 1
              buf = util.utf8_codepoints(ed.history[hist_idx])
              pos = #buf
              draw_prompt(buf, pos)
            end
          elseif b3 == 66 then -- B
            if hist_idx <= #ed.history then
              hist_idx = hist_idx + 1
              if hist_idx == #ed.history + 1 then
                buf = copy_list(draft)
              else
                buf = util.utf8_codepoints(ed.history[hist_idx])
              end
              pos = #buf
              draw_prompt(buf, pos)
            end
          elseif b3 == 72 then -- H
            pos = 0; draw_prompt(buf, pos)
          elseif b3 == 70 then -- F
            pos = #buf; draw_prompt(buf, pos)
          end
        elseif b2 == 98 then
          -- Alt-b (ESCb)
          local p = pos
          while p > 0 and is_space(buf[p]) do p = p - 1 end
          while p > 0 and not is_space(buf[p]) do p = p - 1 end
          pos = p; draw_prompt(buf, pos)
        elseif b2 == 102 then
          -- Alt-f (ESCf)
          local p = pos
          while p < #buf and is_space(buf[p + 1]) do p = p + 1 end
          while p < #buf and not is_space(buf[p + 1]) do p = p + 1 end
          pos = p; draw_prompt(buf, pos)
        end
      end
    elseif b >= 0x20 then
      local cp = read_utf8_char(b)
      if cp and cp >= 0x20 and cp ~= 0x7F then
        pos = pos + 1
        table.insert(buf, pos, cp)
        draw_prompt(buf, pos)
      end
    end
  end
end

-- Non-TTY plain line reader (works on pipes and FIFOs; SIGINT exits 0 cleanly)
function M.read_line_plain()
  local bytes = {}
  while true do
    local b = ta.read_byte_timeout(-1)
    if b == -3 then
      if ta.sigint_flag() then
        return "eof", nil
      end
    elseif b == -1 then
      if #bytes == 0 then
        return "eof", nil
      end
      break
    elseif b == 10 then
      break
    elseif b ~= 13 then
      bytes[#bytes + 1] = string.char(b)
    end
  end
  return "line", util.trim_spaces(table.concat(bytes))
end

return M
