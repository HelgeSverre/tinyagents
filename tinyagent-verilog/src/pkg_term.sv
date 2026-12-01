package pkg_term;
  import pkg_dpi::*;
  import pkg_util::*;
  import pkg_types::*;

  bit g_stdin_tty  = 1'b0;
  bit g_stdout_tty = 1'b0;
  bit g_use_color  = 1'b0;

  function automatic void init_terminal_caps();
    bit has_nc;
    string nc;
    int r;
    g_stdin_tty  = (dpi_isatty(0) != 0);
    g_stdout_tty = (dpi_isatty(1) != 0);
    nc = env_non_empty("NO_COLOR", has_nc);
    g_use_color = g_stdout_tty && !has_nc;
    if (g_stdin_tty) r = dpi_term_init();
  endfunction

  function automatic bit is_interactive_tty();
    return g_stdin_tty && g_stdout_tty;
  endfunction

  // ── Styled transcript rendering ────────────────────────────────────────────

  function automatic string format_status_line(
    input string cwd, input agent_e agent, input string model,
    input int used_tokens, input int context_window
  );
    return {shorten_home(cwd), " ", SYM_DOT, " ", agent_name(agent), " ",
            SYM_DOT, " ", model, " ", SYM_DOT, " ",
            format_count(used_tokens), "/", format_count(context_window)};
  endfunction

  function automatic void print_status_line(input string status);
    if (g_use_color) dpi_write_stdout({"\x1b[90m", status, "\x1b[0m\n"});
    else             dpi_write_stdout({status, "\n"});
  endfunction

  function automatic void print_agent_prefix(input agent_e agent);
    string code, nm;
    nm = agent_name(agent);
    if (g_use_color) begin
      case (agent)
        AGENT_CODER:    code = "1;36";
        AGENT_PLANNER:  code = "1;33";
        AGENT_EXPLORER: code = "1;35";
        default:        code = "1;36";
      endcase
      dpi_write_stdout({"\x1b[", code, "m[", nm, "]\x1b[0m "});
    end else begin
      dpi_write_stdout({"[", nm, "] "});
    end
  endfunction

  function automatic void print_tool_call_line(input string tool_name, input string arg_summary);
    if (g_use_color) dpi_write_stdout({"  \x1b[33m", SYM_TOOL, " ", tool_name, "(", arg_summary, ")\x1b[0m\n"});
    else             dpi_write_stdout({"  ", SYM_TOOL, " ", tool_name, "(", arg_summary, ")\n"});
  endfunction

  function automatic void print_tool_result_line(input string summary, input bit is_err_style);
    if (g_use_color) begin
      string code = is_err_style ? "31" : "90";
      dpi_write_stdout({"    \x1b[", code, "m", SYM_ARROW, " ", summary, "\x1b[0m\n"});
    end else begin
      dpi_write_stdout({"    ", SYM_ARROW, " ", summary, "\n"});
    end
  endfunction

  function automatic void print_delegate_start_line(input string target_agent, input string brief);
    string sb = truncate_chars(brief, 60, 1'b0);
    if (g_use_color) dpi_write_stdout({"  \x1b[35m", SYM_DELEG, " delegate(", target_agent, ", \"", sb, "\")\x1b[0m\n"});
    else             dpi_write_stdout({"  ", SYM_DELEG, " delegate(", target_agent, ", \"", sb, "\")\n"});
  endfunction

  function automatic void print_delegate_end_line(input int summary_len);
    string ns = $sformatf("%0d", summary_len);
    if (g_use_color) dpi_write_stdout({"  \x1b[35m", SYM_DELEG, " delegate ", SYM_ARROW, " ", ns, " chars\x1b[0m\n"});
    else             dpi_write_stdout({"  ", SYM_DELEG, " delegate ", SYM_ARROW, " ", ns, " chars\n"});
  endfunction

  function automatic void print_delegate_cancelled_line();
    if (g_use_color) dpi_write_stdout({"  \x1b[35m", SYM_DELEG, " delegate ", SYM_ARROW, " cancelled\x1b[0m\n"});
    else             dpi_write_stdout({"  ", SYM_DELEG, " delegate ", SYM_ARROW, " cancelled\n"});
  endfunction

  function automatic void print_delegate_error_line(input string msg);
    if (g_use_color) dpi_write_stdout({"  \x1b[35m", SYM_DELEG, " delegate ", SYM_ARROW, " error: ", msg, "\x1b[0m\n"});
    else             dpi_write_stdout({"  ", SYM_DELEG, " delegate ", SYM_ARROW, " error: ", msg, "\n"});
  endfunction

  function automatic void print_error_line(input string msg);
    if (g_use_color) dpi_write_stdout({"\x1b[31merror: ", msg, "\x1b[0m\n"});
    else             dpi_write_stdout({"error: ", msg, "\n"});
  endfunction

  function automatic void print_cancelled_line();
    if (g_use_color) dpi_write_stdout("\x1b[33m[cancelled]\x1b[0m\n");
    else             dpi_write_stdout("[cancelled]\n");
  endfunction

  // ── One-line UTF-8 prompt editor (SV queue buffer) ─────────────────────────

  class line_editor_c;
    string history[$];

    function void add_history(input string line);
      if (line.len() == 0) return;
      if (history.size() > 0 && history[history.size() - 1] == line) return;
      history.push_back(line);
    endfunction

    function int slice_width(const ref int cbuf[$], input int lo, input int hi);
      int w, i;
      w = 0;
      for (i = lo; i < hi; i++) w += rune_width(cbuf[i]);
      return w;
    endfunction

    function string cps_to_utf8(const ref int cbuf[$], input int lo, input int hi);
      string out;
      int i;
      out = "";
      for (i = lo; i < hi; i++) out = {out, encode_utf8_cp(cbuf[i])};
      return out;
    endfunction

    function void utf8_to_cps(input string s, ref int cbuf[$]);
      int pos, next_pos, cp;
      cbuf.delete();
      pos = 0;
      while (pos < s.len()) begin
        decode_utf8_next(s, pos, cp, next_pos);
        cbuf.push_back(cp);
        pos = next_pos;
      end
    endfunction

    function string prompt_prefix();
      return g_use_color ? "\x1b[1m>\x1b[0m " : "> ";
    endfunction

    function void redraw_line(const ref int cbuf[$], input int pos);
      int cols, p_w, start_i, end_i, cursor_col;
      string out;
      cols = dpi_term_get_cols();
      p_w = 2;
      start_i = 0;
      while (start_i < pos && p_w + slice_width(cbuf, start_i, pos) >= cols) start_i++;
      end_i = cbuf.size();
      while (end_i > start_i && p_w + slice_width(cbuf, start_i, end_i) > cols) end_i--;
      cursor_col = p_w + slice_width(cbuf, start_i, pos);

      out = {"\r", prompt_prefix(), cps_to_utf8(cbuf, start_i, end_i), "\x1b[0K\r"};
      if (cursor_col > 0) out = {out, $sformatf("\x1b[%0dC", cursor_col)};
      dpi_write_stdout(out);
    endfunction

    function void redraw_full_submit(const ref int cbuf[$], input string suffix);
      string out;
      out = {"\r", prompt_prefix(), cps_to_utf8(cbuf, 0, cbuf.size()), "\x1b[0K", suffix, "\r\n"};
      dpi_write_stdout(out);
    endfunction

    function bit read_utf8_cp(input int first_b, output int cp);
      int need, i, nb, next_pos;
      string seq;
      if (first_b < 128) begin cp = first_b; return 1'b1; end
      if (first_b >= 192 && first_b < 224)      need = 2;
      else if (first_b >= 224 && first_b < 240) need = 3;
      else if (first_b >= 240 && first_b < 248) need = 4;
      else begin cp = 0; return 1'b0; end
      seq = " ";
      seq.putc(0, byte'(first_b));
      for (i = 1; i < need; i++) begin
        nb = dpi_read_byte(-1);
        if (nb < 0) begin cp = 0; return 1'b0; end
        begin
          string ch = " ";
          ch.putc(0, byte'(nb));
          seq = {seq, ch};
        end
      end
      decode_utf8_next(seq, 0, cp, next_pos);
      return (cp != 32'hFFFD);
    endfunction

    function void paste_flush(input int b, ref int cbuf[$], inout int pos,
                              inout string utf_seq, inout int utf_len, inout int utf_need);
      int cp, next_pos;
      string ch;
      if (utf_len > 0) begin
        ch = " "; ch.putc(0, byte'(b));
        utf_seq = {utf_seq, ch};
        utf_len++;
        if (utf_len == utf_need) begin
          decode_utf8_next(utf_seq, 0, cp, next_pos);
          if (cp != 32'hFFFD && cp >= 32 && cp != 127) begin
            cbuf.insert(pos, cp);
            pos++;
          end
          utf_seq = ""; utf_len = 0; utf_need = 0;
        end
        return;
      end
      if (b == 13 || b == 10 || b == 9) begin
        cbuf.insert(pos, 32); pos++;
      end else if (b >= 32 && b < 127) begin
        cbuf.insert(pos, b); pos++;
      end else if (b >= 192 && b < 248) begin
        ch = " "; ch.putc(0, byte'(b));
        utf_seq = ch; utf_len = 1;
        if (b < 224)      utf_need = 2;
        else if (b < 240) utf_need = 3;
        else              utf_need = 4;
      end
    endfunction

    function void read_bracketed_paste(ref int cbuf[$], inout int pos);
      string end_seq = "\x1b[201~";
      int matched, pending[6], b, i, utf_len, utf_need;
      string utf_seq;
      matched = 0; utf_len = 0; utf_need = 0; utf_seq = "";
      while (1) begin
        b = dpi_read_byte(-1);
        if (b < 0) return;
        if (b == int'(ubyte_at(end_seq, matched))) begin
          pending[matched] = b;
          matched++;
          if (matched == 6) return;
        end else begin
          if (matched > 0) begin
            for (i = 0; i < matched; i++)
              paste_flush(pending[i], cbuf, pos, utf_seq, utf_len, utf_need);
            matched = 0;
          end
          if (b == int'(ubyte_at(end_seq, 0))) begin
            pending[0] = b; matched = 1;
          end else begin
            paste_flush(b, cbuf, pos, utf_seq, utf_len, utf_need);
          end
        end
      end
    endfunction

    function bit read_plain_line(output string line);
      int ch;
      string out, s1;
      out = "";
      while (1) begin
        ch = dpi_read_byte(-1);
        if (ch < 0) begin
          if (out.len() > 0) begin line = out; return 1'b1; end
          line = ""; return 1'b0;
        end
        if (ch == 10) begin
          if (out.len() > 0 && ubyte_at(out, out.len() - 1) == 13)
            out = slice_str(out, 0, out.len() - 2);
          line = out;
          return 1'b1;
        end
        s1 = " "; s1.putc(0, byte'(ch));
        out = {out, s1};
      end
    endfunction

    // Returns 1'b1 for line, 1'b0 for EOF
    function bit read_line(input string status_line, output string line);
      int cbuf[$];
      int pos, hist_idx, b, nb, cb, new_pos, cp;
      string draft, cs, s1;

      if (!is_interactive_tty()) return read_plain_line(line);

      dpi_term_enter_raw();
      pos = 0;
      hist_idx = history.size();
      draft = "";
      redraw_line(cbuf, pos);

      while (1) begin
        b = dpi_read_byte(-1);
        if (b < 0) begin line = ""; return 1'b0; end

        case (b)
          13, 10: begin // Enter
            redraw_full_submit(cbuf, "");
            line = cps_to_utf8(cbuf, 0, cbuf.size());
            return 1'b1;
          end
          3: begin // Ctrl-C
            redraw_full_submit(cbuf, "^C");
            cbuf.delete();
            pos = 0;
            hist_idx = history.size();
            draft = "";
            redraw_line(cbuf, pos);
          end
          4: begin // Ctrl-D
            if (cbuf.size() == 0) begin
              dpi_write_stdout("\r\n");
              line = "";
              return 1'b0;
            end
            if (pos < cbuf.size()) begin
              cbuf.delete(pos);
              redraw_line(cbuf, pos);
            end
          end
          127, 8: begin // Backspace / Ctrl-H
            if (pos > 0) begin
              pos--;
              cbuf.delete(pos);
              redraw_line(cbuf, pos);
            end
          end
          1: begin pos = 0; redraw_line(cbuf, pos); end
          5: begin pos = cbuf.size(); redraw_line(cbuf, pos); end
          2: begin if (pos > 0) begin pos--; redraw_line(cbuf, pos); end end
          6: begin if (pos < cbuf.size()) begin pos++; redraw_line(cbuf, pos); end end
          21: begin // Ctrl-U
            if (pos > 0) begin
              repeat (pos) cbuf.pop_front();
              pos = 0;
              redraw_line(cbuf, pos);
            end
          end
          11: begin // Ctrl-K
            if (pos < cbuf.size()) begin
              while (cbuf.size() > pos) cbuf.pop_back();
              redraw_line(cbuf, pos);
            end
          end
          23: begin // Ctrl-W
            if (pos > 0) begin
              new_pos = pos;
              while (new_pos > 0 && cbuf[new_pos - 1] == 32) new_pos--;
              while (new_pos > 0 && cbuf[new_pos - 1] != 32) new_pos--;
              repeat (pos - new_pos) cbuf.delete(new_pos);
              pos = new_pos;
              redraw_line(cbuf, pos);
            end
          end
          16: begin // Ctrl-P
            if (hist_idx > 0) begin
              if (hist_idx == history.size()) draft = cps_to_utf8(cbuf, 0, cbuf.size());
              hist_idx--;
              utf8_to_cps(history[hist_idx], cbuf);
              pos = cbuf.size();
              redraw_line(cbuf, pos);
            end
          end
          14: begin // Ctrl-N
            if (hist_idx < history.size()) begin
              hist_idx++;
              if (hist_idx == history.size()) utf8_to_cps(draft, cbuf);
              else                            utf8_to_cps(history[hist_idx], cbuf);
              pos = cbuf.size();
              redraw_line(cbuf, pos);
            end
          end
          12: begin // Ctrl-L
            dpi_write_stdout("\x1b[H\x1b[2J");
            if (g_use_color) dpi_write_stdout({"\x1b[90m", status_line, "\x1b[0m\r\n"});
            else             dpi_write_stdout({status_line, "\r\n"});
            redraw_line(cbuf, pos);
          end
          9: ; // Tab ignored
          27: begin // ESC
            nb = dpi_read_byte(50);
            if (nb < 0) continue;
            if (nb == 91) begin // '['
              cs = "";
              while (1) begin
                cb = dpi_read_byte(50);
                if (cb < 0) break;
                s1 = " "; s1.putc(0, byte'(cb));
                cs = {cs, s1};
                if (cb >= 64 && cb <= 126) break;
              end
              if (cs == "D") begin if (pos > 0) begin pos--; redraw_line(cbuf, pos); end end
              else if (cs == "C") begin if (pos < cbuf.size()) begin pos++; redraw_line(cbuf, pos); end end
              else if (cs == "A") begin
                if (hist_idx > 0) begin
                  if (hist_idx == history.size()) draft = cps_to_utf8(cbuf, 0, cbuf.size());
                  hist_idx--;
                  utf8_to_cps(history[hist_idx], cbuf);
                  pos = cbuf.size(); redraw_line(cbuf, pos);
                end
              end else if (cs == "B") begin
                if (hist_idx < history.size()) begin
                  hist_idx++;
                  if (hist_idx == history.size()) utf8_to_cps(draft, cbuf);
                  else                            utf8_to_cps(history[hist_idx], cbuf);
                  pos = cbuf.size(); redraw_line(cbuf, pos);
                end
              end else if (cs == "H" || cs == "1~" || cs == "7~") begin
                pos = 0; redraw_line(cbuf, pos);
              end else if (cs == "F" || cs == "4~" || cs == "8~") begin
                pos = cbuf.size(); redraw_line(cbuf, pos);
              end else if (cs == "3~") begin
                if (pos < cbuf.size()) begin cbuf.delete(pos); redraw_line(cbuf, pos); end
              end else if (cs == "1;5D") begin
                while (pos > 0 && cbuf[pos - 1] == 32) pos--;
                while (pos > 0 && cbuf[pos - 1] != 32) pos--;
                redraw_line(cbuf, pos);
              end else if (cs == "1;5C") begin
                while (pos < cbuf.size() && cbuf[pos] == 32) pos++;
                while (pos < cbuf.size() && cbuf[pos] != 32) pos++;
                redraw_line(cbuf, pos);
              end else if (cs == "200~") begin
                read_bracketed_paste(cbuf, pos);
                redraw_line(cbuf, pos);
              end
            end else if (nb == 79) begin // 'O'
              cb = dpi_read_byte(50);
              if (cb == 68) begin if (pos > 0) begin pos--; redraw_line(cbuf, pos); end end
              else if (cb == 67) begin if (pos < cbuf.size()) begin pos++; redraw_line(cbuf, pos); end end
              else if (cb == 65) begin
                if (hist_idx > 0) begin
                  if (hist_idx == history.size()) draft = cps_to_utf8(cbuf, 0, cbuf.size());
                  hist_idx--; utf8_to_cps(history[hist_idx], cbuf);
                  pos = cbuf.size(); redraw_line(cbuf, pos);
                end
              end else if (cb == 66) begin
                if (hist_idx < history.size()) begin
                  hist_idx++;
                  if (hist_idx == history.size()) utf8_to_cps(draft, cbuf);
                  else                            utf8_to_cps(history[hist_idx], cbuf);
                  pos = cbuf.size(); redraw_line(cbuf, pos);
                end
              end else if (cb == 72) begin pos = 0; redraw_line(cbuf, pos); end
              else if (cb == 70) begin pos = cbuf.size(); redraw_line(cbuf, pos); end
            end else if (nb == 98) begin // Alt-b
              while (pos > 0 && cbuf[pos - 1] == 32) pos--;
              while (pos > 0 && cbuf[pos - 1] != 32) pos--;
              redraw_line(cbuf, pos);
            end else if (nb == 102) begin // Alt-f
              while (pos < cbuf.size() && cbuf[pos] == 32) pos++;
              while (pos < cbuf.size() && cbuf[pos] != 32) pos++;
              redraw_line(cbuf, pos);
            end
          end
          default: begin
            if (b >= 32 && read_utf8_cp(b, cp) && cp >= 32 && cp != 127) begin
              cbuf.insert(pos, cp);
              pos++;
              redraw_line(cbuf, pos);
            end
          end
        endcase
      end
    endfunction
  endclass

endpackage
