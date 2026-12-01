use "collections"
use json = "json"

primitive TermFormat
  fun use_color(): Bool =>
    if not Posix.isatty(1) then return false end
    match Posix.getenv_nonempty("NO_COLOR")
    | let _: String => false
    else true
    end

  fun sgr(code: String, text: String): String =>
    if use_color() then
      "\x1b[" + code + "m" + text + "\x1b[0m"
    else
      text
    end

  fun format_tokens(n: U64): String =>
    if n < 1000 then
      return n.string()
    end
    if n < 1_000_000 then
      let tenths = (n + 50) / 100
      if tenths < 10_000 then
        let whole = tenths / 10
        let frac = tenths % 10
        if frac == 0 then
          return whole.string() + "k"
        else
          return whole.string() + "." + frac.string() + "k"
        end
      end
    end
    let mtenths = (n + 50_000) / 100_000
    let mwhole = mtenths / 10
    let mfrac = mtenths % 10
    if mfrac == 0 then
      mwhole.string() + "M"
    else
      mwhole.string() + "." + mfrac.string() + "M"
    end

  fun short_cwd(cwd: String, home: String): String =>
    if home.size() > 0 then
      if cwd == home then
        return "~"
      elseif (cwd.size() > home.size()) and cwd.at(home, 0) and (try cwd(home.size())? == '/' else false end) then
        return "~" + cwd.substring(home.size().isize())
      end
    end
    cwd

  fun status_line(cwd: String, home: String, agent: String, model: String, used: U64, budget: U64): String =>
    let raw: String = short_cwd(cwd, home) + " · " + agent + " · " + model + " · " +
      format_tokens(used) + "/" + format_tokens(budget)
    sgr("90", raw)

  fun prompt_str(): String =>
    sgr("1", "> ")

  fun agent_prefix(agent: String): String =>
    let code = match agent
      | "coder" => "1;36"
      | "planner" => "1;33"
      | "explorer" => "1;35"
      else "1;36"
      end
    sgr(code, "[" + agent + "]") + " "

  fun tool_call_line(name: String, summary: String): String =>
    "  " + sgr("33", "⊙ " + name + "(" + summary + ")") + "\n"

  fun tool_result_line(summary: String, is_err_style: Bool): String =>
    let code = if is_err_style then "31" else "90" end
    "    " + sgr(code, "→ " + summary) + "\n"

  fun delegate_start_line(agent: String, brief: String): String =>
    let short_b = trunc_chars(flatten_newlines(brief), 60)
    "  " + sgr("35", "∘ delegate(" + agent + ", \"" + short_b + "\")") + "\n"

  fun delegate_end_line(chars: USize): String =>
    "  " + sgr("35", "∘ delegate → " + chars.string() + " chars") + "\n"

  fun delegate_cancelled_line(): String =>
    "  " + sgr("35", "∘ delegate → cancelled") + "\n"

  fun delegate_error_line(msg: String): String =>
    "  " + sgr("35", "∘ delegate → error: " + msg) + "\n"

  fun error_line(msg: String): String =>
    sgr("31", "error: " + msg) + "\n"

  fun cancelled_line(): String =>
    sgr("33", "[cancelled]") + "\n"

  fun flatten_newlines(s: String): String =>
    let out = recover iso String(s.size()) end
    for cp in s.runes() do
      if (cp == '\n') or (cp == '\r') then
        out.push(' ')
      else
        out.push_utf32(cp)
      end
    end
    consume out

  fun trunc_chars(s: String, max_chars: USize): String =>
    var total: USize = 0
    for _ in s.runes() do total = total + 1 end
    if total <= max_chars then return s end
    let out = recover iso String end
    var i: USize = 0
    let keep = if max_chars > 0 then max_chars - 1 else 0 end
    for cp in s.runes() do
      if i >= keep then break end
      out.push_utf32(cp)
      i = i + 1
    end
    out.append("…")
    consume out

  fun arg_summary(name: String, input: json.JSONObject): String =>
    let raw: String = match name
      | "bash" => JHelp.str(input, "command")
      | "read" => JHelp.str(input, "path")
      | "write" => JHelp.str(input, "path")
      | "grep" =>
        let pat = JHelp.str(input, "pattern")
        let p = JHelp.str(input, "path")
        if p.size() > 0 then pat + " in " + p else pat end
      | "read_history" =>
        match input.get_or_else("expand_index", None)
        | let n: I64 => "expand " + n.string()
        | let f: F64 => "expand " + f.i64().string()
        else
          let off = JHelp.i64(input, "offset", 0)
          let lim = JHelp.i64(input, "limit", 20)
          off.string() + "+" + lim.string()
        end
      | "task_create" => JHelp.str(input, "title")
      | "task_update" =>
        let tid = JHelp.str(input, "id")
        let st = JHelp.str(input, "status")
        if st.size() > 0 then tid + " " + st else tid + " text" end
      | "task_list" => ""
      | "task_get_active" => ""
      else ""
      end
    trunc_chars(flatten_newlines(raw), 80)

  fun count_lines(s: String): USize =>
    if s.size() == 0 then return 0 end
    var n: USize = 0
    for b in s.values() do
      if b == '\n' then n = n + 1 end
    end
    if try s(s.size() - 1)? != '\n' else false end then
      n = n + 1
    end
    n

  fun first_line_80(s: String): String =>
    let out = recover iso String end
    for cp in s.runes() do
      if (cp == '\n') or (cp == '\r') then break end
      out.push_utf32(cp)
    end
    trunc_chars(consume out, 80)

  fun display_width(cp: U32): USize =>
    if ((cp >= 0x0300) and (cp <= 0x036F))
      or ((cp >= 0x200B) and (cp <= 0x200F))
      or ((cp >= 0xFE00) and (cp <= 0xFE0F))
    then
      return 0
    end
    if ((cp >= 0x1100) and (cp <= 0x115F))
      or ((cp >= 0x2E80) and (cp <= 0x303E))
      or ((cp >= 0x3041) and (cp <= 0x33FF))
      or ((cp >= 0x3400) and (cp <= 0x4DBF))
      or ((cp >= 0x4E00) and (cp <= 0x9FFF))
      or ((cp >= 0xA000) and (cp <= 0xA4CF))
      or ((cp >= 0xAC00) and (cp <= 0xD7A3))
      or ((cp >= 0xF900) and (cp <= 0xFAFF))
      or ((cp >= 0xFE30) and (cp <= 0xFE4F))
      or ((cp >= 0xFF00) and (cp <= 0xFF60))
      or ((cp >= 0xFFE0) and (cp <= 0xFFE6))
      or ((cp >= 0x1F300) and (cp <= 0x1F64F))
      or ((cp >= 0x1F900) and (cp <= 0x1F9FF))
      or ((cp >= 0x20000) and (cp <= 0x3FFFD))
    then
      return 2
    end
    1

class val EditorSubmit
  let text: String
  new val create(text': String) => text = text'

primitive EditorExit

type EditorResult is (EditorSubmit | EditorExit)

class LineEditor
  let _history: Array[String]
  var _buf: Array[U32]
  var _pos: USize
  var _hist_idx: USize
  var _draft: Array[U32]

  new create() =>
    _history = Array[String]
    _buf = Array[U32]
    _pos = 0
    _hist_idx = 0
    _draft = Array[U32]

  fun ref read_line(status_text: String): EditorResult =>
    _buf = Array[U32]
    _pos = 0
    _hist_idx = _history.size()
    _draft = Array[U32]
    _redraw()

    while true do
      let b = Posix.read_byte(-1)
      if b == -1 then
        // EOF
        Posix.write_out("\r\n")
        return EditorExit
      elseif b == -3 then
        // EINTR
        continue
      elseif (b == 0x0D) or (b == 0x0A) then
        // Enter: redraw full buffer without scrolling, then \r\n
        _redraw_full()
        Posix.write_out("\r\n")
        let full = _buf_to_string(_buf)
        let trimmed = _trim_spaces(full)
        if trimmed.size() == 0 then
          _buf = Array[U32]
          _pos = 0
          _hist_idx = _history.size()
          _draft = Array[U32]
          _redraw()
          continue
        end
        _push_history(trimmed)
        return EditorSubmit(trimmed)
      elseif b == 0x03 then
        // Ctrl-C: redraw full buffer, append ^C\r\n, fresh empty prompt
        _redraw_full()
        Posix.write_out("^C\r\n")
        _buf = Array[U32]
        _pos = 0
        _hist_idx = _history.size()
        _draft = Array[U32]
        _redraw()
      elseif b == 0x04 then
        // Ctrl-D: empty buffer -> exit 0; else delete at cursor
        if _buf.size() == 0 then
          Posix.write_out("\r\n")
          return EditorExit
        elseif _pos < _buf.size() then
          try _buf.delete(_pos)? end
          _redraw()
        end
      elseif (b == 0x7F) or (b == 0x08) then
        // Backspace / Ctrl-H
        if _pos > 0 then
          _pos = _pos - 1
          try _buf.delete(_pos)? end
          _redraw()
        end
      elseif b == 0x01 then
        // Ctrl-A
        _pos = 0
        _redraw()
      elseif b == 0x05 then
        // Ctrl-E
        _pos = _buf.size()
        _redraw()
      elseif b == 0x02 then
        // Ctrl-B
        if _pos > 0 then _pos = _pos - 1; _redraw() end
      elseif b == 0x06 then
        // Ctrl-F
        if _pos < _buf.size() then _pos = _pos + 1; _redraw() end
      elseif b == 0x15 then
        // Ctrl-U
        if _pos > 0 then
          let nb = Array[U32]
          var i = _pos
          while i < _buf.size() do
            try nb.push(_buf(i)?) end
            i = i + 1
          end
          _buf = nb
          _pos = 0
          _redraw()
        end
      elseif b == 0x0B then
        // Ctrl-K
        if _pos < _buf.size() then
          _buf.truncate(_pos)
          _redraw()
        end
      elseif b == 0x17 then
        // Ctrl-W: delete word before cursor (spaces then non-spaces)
        if _pos > 0 then
          var p = _pos
          while (p > 0) and (try _buf(p - 1)? == ' ' else false end) do
            p = p - 1
          end
          while (p > 0) and (try _buf(p - 1)? != ' ' else false end) do
            p = p - 1
          end
          let nb = Array[U32]
          var i: USize = 0
          while i < p do
            try nb.push(_buf(i)?) end
            i = i + 1
          end
          i = _pos
          while i < _buf.size() do
            try nb.push(_buf(i)?) end
            i = i + 1
          end
          _buf = nb
          _pos = p
          _redraw()
        end
      elseif b == 0x10 then
        // Ctrl-P
        _hist_prev()
        _redraw()
      elseif b == 0x0E then
        // Ctrl-N
        _hist_next()
        _redraw()
      elseif b == 0x0C then
        // Ctrl-L
        Posix.write_out("\x1b[H\x1b[2J" + status_text + "\r\n")
        _redraw()
      elseif b == 0x09 then
        // Tab: ignored
        None
      elseif b == 0x1B then
        // Escape sequence
        _handle_escape()
        _redraw()
      elseif b >= 0x20 then
        let cp = _decode_utf8(b.u8())
        if (cp >= 0x20) and (cp != 0x7F) then
          _insert_cp(cp)
          _redraw()
        end
      end
    end
    EditorExit

  fun ref _insert_cp(cp: U32) =>
    try
      _buf.insert(_pos, cp)?
      _pos = _pos + 1
    end

  fun ref _decode_utf8(first: U8): U32 =>
    if first < 0x80 then
      return first.u32()
    elseif (first and 0xE0) == 0xC0 then
      let b2 = Posix.read_byte(-1)
      if b2 < 0 then return 0 end
      return ((first.u32() and 0x1F) << 6) or (b2.u32() and 0x3F)
    elseif (first and 0xF0) == 0xE0 then
      let b2 = Posix.read_byte(-1)
      let b3 = Posix.read_byte(-1)
      if (b2 < 0) or (b3 < 0) then return 0 end
      return ((first.u32() and 0x0F) << 12)
        or ((b2.u32() and 0x3F) << 6)
        or (b3.u32() and 0x3F)
    elseif (first and 0xF8) == 0xF0 then
      let b2 = Posix.read_byte(-1)
      let b3 = Posix.read_byte(-1)
      let b4 = Posix.read_byte(-1)
      if (b2 < 0) or (b3 < 0) or (b4 < 0) then return 0 end
      return ((first.u32() and 0x07) << 18)
        or ((b2.u32() and 0x3F) << 12)
        or ((b3.u32() and 0x3F) << 6)
        or (b4.u32() and 0x3F)
    end
    0

  fun ref _handle_escape() =>
    let b1 = Posix.read_byte(50)
    if b1 < 0 then return end // lone ESC
    if b1 == '[' then
      let seq = recover iso String end
      while true do
        let c = Posix.read_byte(50)
        if c < 0 then return end
        seq.push(c.u8())
        if (c >= 0x40) and (c <= 0x7E) then break end
        if seq.size() > 32 then return end
      end
      let s: String = consume seq
      match s
      | "D" => if _pos > 0 then _pos = _pos - 1 end
      | "C" => if _pos < _buf.size() then _pos = _pos + 1 end
      | "A" => _hist_prev()
      | "B" => _hist_next()
      | "H" | "1~" | "7~" => _pos = 0
      | "F" | "4~" | "8~" => _pos = _buf.size()
      | "3~" => if _pos < _buf.size() then try _buf.delete(_pos)? end end
      | "1;5D" => _move_prev_word()
      | "1;5C" => _move_next_word()
      | "200~" => _handle_paste()
      end
    elseif b1 == 'O' then
      let c = Posix.read_byte(50)
      match c
      | 'D' => if _pos > 0 then _pos = _pos - 1 end
      | 'C' => if _pos < _buf.size() then _pos = _pos + 1 end
      | 'A' => _hist_prev()
      | 'B' => _hist_next()
      | 'H' => _pos = 0
      | 'F' => _pos = _buf.size()
      end
    elseif b1 == 'b' then
      _move_prev_word()
    elseif b1 == 'f' then
      _move_next_word()
    end

  fun ref _handle_paste() =>
    // Read until ESC[201~
    let raw = Array[U8]
    while true do
      let b = Posix.read_byte(-1)
      if b < 0 then break end
      raw.push(b.u8())
      let n = raw.size()
      if n >= 6 then
        try
          if (raw(n - 6)? == 0x1B)
            and (raw(n - 5)? == '[')
            and (raw(n - 4)? == '2')
            and (raw(n - 3)? == '0')
            and (raw(n - 2)? == '1')
            and (raw(n - 1)? == '~')
          then
            raw.truncate(n - 6)
            break
          end
        end
      end
    end
    let s_iso = recover iso String(raw.size()) end
    for byte in raw.values() do s_iso.push(byte) end
    let pasted: String = consume s_iso
    for cp in pasted.runes() do
      if (cp == '\r') or (cp == '\n') or (cp == '\t') then
        _insert_cp(' ')
      elseif (cp >= 0x20) and (cp != 0x7F) then
        _insert_cp(cp)
      end
    end

  fun ref _move_prev_word() =>
    while (_pos > 0) and (try _buf(_pos - 1)? == ' ' else false end) do
      _pos = _pos - 1
    end
    while (_pos > 0) and (try _buf(_pos - 1)? != ' ' else false end) do
      _pos = _pos - 1
    end

  fun ref _move_next_word() =>
    while (_pos < _buf.size()) and (try _buf(_pos)? == ' ' else false end) do
      _pos = _pos + 1
    end
    while (_pos < _buf.size()) and (try _buf(_pos)? != ' ' else false end) do
      _pos = _pos + 1
    end

  fun ref _hist_prev() =>
    if _history.size() == 0 then return end
    if _hist_idx == _history.size() then
      _draft = _copy_u32(_buf)
    end
    if _hist_idx > 0 then
      _hist_idx = _hist_idx - 1
      try
        _buf = _string_to_u32(_history(_hist_idx)?)
        _pos = _buf.size()
      end
    end

  fun ref _hist_next() =>
    if _hist_idx < _history.size() then
      _hist_idx = _hist_idx + 1
      if _hist_idx == _history.size() then
        _buf = _copy_u32(_draft)
      else
        try _buf = _string_to_u32(_history(_hist_idx)?) end
      end
      _pos = _buf.size()
    end

  fun ref _push_history(line: String) =>
    if _history.size() > 0 then
      try
        if _history(_history.size() - 1)? == line then return end
      end
    end
    _history.push(line)

  fun _width_range(a: USize, b: USize): USize =>
    var w: USize = 0
    var i = a
    while i < b do
      try w = w + TermFormat.display_width(_buf(i)?) end
      i = i + 1
    end
    w

  fun _redraw() =>
    let cols = Posix.term_cols()
    let p_width: USize = 2
    var start_i: USize = 0
    while (start_i < _pos) and ((p_width + _width_range(start_i, _pos)) >= cols) do
      start_i = start_i + 1
    end
    var end_i: USize = _buf.size()
    while (end_i > start_i) and ((p_width + _width_range(start_i, end_i)) > cols) do
      end_i = end_i - 1
    end
    let out = recover iso String end
    out.push('\r')
    out.append(TermFormat.prompt_str())
    var i = start_i
    while i < end_i do
      try out.push_utf32(_buf(i)?) end
      i = i + 1
    end
    out.append("\x1b[0K")
    let cursor_col = p_width + _width_range(start_i, _pos)
    out.push('\r')
    if cursor_col > 0 then
      out.append("\x1b[" + cursor_col.string() + "C")
    end
    Posix.write_out(consume out)

  fun _redraw_full() =>
    let out = recover iso String end
    out.push('\r')
    out.append(TermFormat.prompt_str())
    for cp in _buf.values() do
      out.push_utf32(cp)
    end
    out.append("\x1b[0K")
    Posix.write_out(consume out)

  fun _buf_to_string(arr: Array[U32] box): String =>
    let out = recover iso String end
    for cp in arr.values() do
      out.push_utf32(cp)
    end
    consume out

  fun _string_to_u32(s: String): Array[U32] =>
    let arr = Array[U32]
    for cp in s.runes() do arr.push(cp) end
    arr

  fun _copy_u32(arr: Array[U32] box): Array[U32] =>
    let out = Array[U32](arr.size())
    for cp in arr.values() do out.push(cp) end
    out

  fun _trim_spaces(s: String): String =>
    var a: USize = 0
    var b: USize = s.size()
    while (a < b) and (try s(a)? == ' ' else false end) do a = a + 1 end
    while (b > a) and (try s(b - 1)? == ' ' else false end) do b = b - 1 end
    s.substring(a.isize(), b.isize())
