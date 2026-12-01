package pkg_util;
  import pkg_dpi::*;

  localparam string CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
  localparam string SYM_DOT   = "\xc2\xb7";     // ·
  localparam string SYM_TOOL  = "\xe2\x8a\x99"; // ⊙
  localparam string SYM_ARROW = "\xe2\x86\x92"; // →
  localparam string SYM_DELEG = "\xe2\x88\x98"; // ∘
  localparam string SYM_ELLIP = "\xe2\x80\xa6"; // …

  function automatic int unsigned ubyte_at(input string s, input int idx);
    byte unsigned b;
    b = s[idx];
    return int'(b);
  endfunction

  function automatic string slice_str(input string s, input int lo, input int hi);
    if (lo < 0 || hi < lo || lo >= s.len()) return "";
    if (hi >= s.len()) return s.substr(lo, s.len() - 1);
    return s.substr(lo, hi);
  endfunction

  function automatic int str_find(input string s, input string needle, input int start_pos = 0);
    int sl, nl, i, j;
    bit matched;
    sl = s.len();
    nl = needle.len();
    if (nl == 0) return start_pos;
    if (start_pos < 0 || start_pos + nl > sl) return -1;
    for (i = start_pos; i <= sl - nl; i++) begin
      matched = 1'b1;
      for (j = 0; j < nl; j++) begin
        if (s[i + j] != needle[j]) begin
          matched = 1'b0;
          break;
        end
      end
      if (matched) return i;
    end
    return -1;
  endfunction

  function automatic int str_rfind(input string s, input string needle);
    int sl, nl, i, j;
    bit matched;
    sl = s.len();
    nl = needle.len();
    if (nl == 0 || nl > sl) return -1;
    for (i = sl - nl; i >= 0; i--) begin
      matched = 1'b1;
      for (j = 0; j < nl; j++) begin
        if (s[i + j] != needle[j]) begin
          matched = 1'b0;
          break;
        end
      end
      if (matched) return i;
    end
    return -1;
  endfunction

  function automatic bit starts_with(input string s, input string prefix);
    if (s.len() < prefix.len()) return 1'b0;
    if (prefix.len() == 0) return 1'b1;
    return (s.substr(0, prefix.len() - 1) == prefix);
  endfunction

  function automatic bit ends_with(input string s, input string suffix);
    if (s.len() < suffix.len()) return 1'b0;
    if (suffix.len() == 0) return 1'b1;
    return (s.substr(s.len() - suffix.len(), s.len() - 1) == suffix);
  endfunction

  function automatic string trim_ws(input string s);
    int i, j;
    int unsigned c;
    i = 0;
    j = s.len() - 1;
    while (i <= j) begin
      c = ubyte_at(s, i);
      if (c != 32 && c != 9 && c != 10 && c != 13) break;
      i++;
    end
    while (j >= i) begin
      c = ubyte_at(s, j);
      if (c != 32 && c != 9 && c != 10 && c != 13) break;
      j--;
    end
    return slice_str(s, i, j);
  endfunction

  function automatic string trim_spaces_only(input string s);
    int i, j;
    i = 0;
    j = s.len() - 1;
    while (i <= j && ubyte_at(s, i) == 32) i++;
    while (j >= i && ubyte_at(s, j) == 32) j--;
    return slice_str(s, i, j);
  endfunction

  function automatic string to_lower_ascii(input string s);
    string res;
    int i;
    int unsigned c;
    res = s;
    for (i = 0; i < s.len(); i++) begin
      c = ubyte_at(s, i);
      if (c >= 65 && c <= 90) res.putc(i, byte'(c + 32));
    end
    return res;
  endfunction

  function automatic string strip_trailing_slash(input string s);
    if (s.len() > 0 && s[s.len() - 1] == "/") return slice_str(s, 0, s.len() - 2);
    return s;
  endfunction

  function automatic string replace_all(input string s, input string needle, input string repl);
    string out;
    int pos, idx;
    if (needle.len() == 0 || s.len() == 0) return s;
    out = "";
    pos = 0;
    while (pos < s.len()) begin
      idx = str_find(s, needle, pos);
      if (idx < 0) begin
        out = {out, slice_str(s, pos, s.len() - 1)};
        break;
      end
      if (idx > pos) out = {out, slice_str(s, pos, idx - 1)};
      out = {out, repl};
      pos = idx + needle.len();
    end
    return out;
  endfunction

  function automatic bit parse_int_strict(input string s, output int val);
    string t;
    int i, sign;
    longint acc;
    int unsigned c;
    t = trim_ws(s);
    val = 0;
    if (t.len() == 0) return 1'b0;
    i = 0;
    sign = 1;
    if (t[0] == "-") begin
      sign = -1;
      i = 1;
    end else if (t[0] == "+") begin
      i = 1;
    end
    if (i >= t.len()) return 1'b0;
    acc = 0;
    for (; i < t.len(); i++) begin
      c = ubyte_at(t, i);
      if (c < 48 || c > 57) return 1'b0;
      acc = acc * 10 + (c - 48);
    end
    val = int'(acc * sign);
    return 1'b1;
  endfunction

  function automatic int parse_env_int(input string name, input int def_val);
    bit found;
    string s;
    int v;
    s = env_non_empty(name, found);
    if (!found) return def_val;
    if (parse_int_strict(s, v) && v > 0) return v;
    return def_val;
  endfunction

  // Combinational UTF-8 display width LUT per SPECIFICATION.md
  function automatic int rune_width(input int cp);
    if ((cp >= 32'h0300 && cp <= 32'h036F) ||
        (cp >= 32'h200B && cp <= 32'h200F) ||
        (cp >= 32'hFE00 && cp <= 32'hFE0F))
      return 0;
    if ((cp >= 32'h1100 && cp <= 32'h115F) ||
        (cp >= 32'h2E80 && cp <= 32'h303E) ||
        (cp >= 32'h3041 && cp <= 32'h33FF) ||
        (cp >= 32'h3400 && cp <= 32'h4DBF) ||
        (cp >= 32'h4E00 && cp <= 32'h9FFF) ||
        (cp >= 32'hA000 && cp <= 32'hA4CF) ||
        (cp >= 32'hAC00 && cp <= 32'hD7A3) ||
        (cp >= 32'hF900 && cp <= 32'hFAFF) ||
        (cp >= 32'hFE30 && cp <= 32'hFE4F) ||
        (cp >= 32'hFF00 && cp <= 32'hFF60) ||
        (cp >= 32'hFFE0 && cp <= 32'hFFE6) ||
        (cp >= 32'h1F300 && cp <= 32'h1F64F) ||
        (cp >= 32'h1F900 && cp <= 32'h1F9FF) ||
        (cp >= 32'h20000 && cp <= 32'h3FFFD))
      return 2;
    return 1;
  endfunction

  function automatic string encode_utf8_cp(input int cp);
    string res;
    if (cp < 32'h80) begin
      res = " ";
      res.putc(0, byte'(cp));
      return res;
    end else if (cp < 32'h800) begin
      res = "  ";
      res.putc(0, byte'(8'hC0 | ((cp >> 6) & 8'h1F)));
      res.putc(1, byte'(8'h80 | (cp & 8'h3F)));
      return res;
    end else if (cp < 32'h10000) begin
      res = "   ";
      res.putc(0, byte'(8'hE0 | ((cp >> 12) & 8'h0F)));
      res.putc(1, byte'(8'h80 | ((cp >> 6) & 8'h3F)));
      res.putc(2, byte'(8'h80 | (cp & 8'h3F)));
      return res;
    end else begin
      res = "    ";
      res.putc(0, byte'(8'hF0 | ((cp >> 18) & 8'h07)));
      res.putc(1, byte'(8'h80 | ((cp >> 12) & 8'h3F)));
      res.putc(2, byte'(8'h80 | ((cp >> 6) & 8'h3F)));
      res.putc(3, byte'(8'h80 | (cp & 8'h3F)));
      return res;
    end
  endfunction

  function automatic void decode_utf8_next(input string s, input int pos, output int cp, output int next_pos);
    int unsigned b0, b1, b2, b3;
    int n;
    n = s.len();
    if (pos >= n) begin
      cp = 0; next_pos = pos; return;
    end
    b0 = ubyte_at(s, pos);
    if (b0 < 128) begin
      cp = int'(b0); next_pos = pos + 1;
    end else if (b0 >= 192 && b0 < 224 && pos + 1 < n) begin
      b1 = ubyte_at(s, pos + 1);
      cp = int'(((b0 & 31) << 6) | (b1 & 63));
      next_pos = pos + 2;
    end else if (b0 >= 224 && b0 < 240 && pos + 2 < n) begin
      b1 = ubyte_at(s, pos + 1); b2 = ubyte_at(s, pos + 2);
      cp = int'(((b0 & 15) << 12) | ((b1 & 63) << 6) | (b2 & 63));
      next_pos = pos + 3;
    end else if (b0 >= 240 && b0 < 248 && pos + 3 < n) begin
      b1 = ubyte_at(s, pos + 1); b2 = ubyte_at(s, pos + 2); b3 = ubyte_at(s, pos + 3);
      cp = int'(((b0 & 7) << 18) | ((b1 & 63) << 12) | ((b2 & 63) << 6) | (b3 & 63));
      next_pos = pos + 4;
    end else begin
      cp = 32'hFFFD; next_pos = pos + 1;
    end
  endfunction

  function automatic int utf8_char_count(input string s);
    int pos, next_pos, cp, cnt;
    pos = 0; cnt = 0;
    while (pos < s.len()) begin
      decode_utf8_next(s, pos, cp, next_pos);
      cnt++;
      pos = next_pos;
    end
    return cnt;
  endfunction

  function automatic string truncate_chars(input string s, input int max_chars, input bit ellipsis);
    int total, limit, cnt, pos, next_pos, cp;
    string out;
    total = utf8_char_count(s);
    limit = max_chars;
    if (ellipsis && total > max_chars && max_chars > 0) limit = max_chars - 1;
    out = "";
    pos = 0; cnt = 0;
    while (pos < s.len() && cnt < limit) begin
      decode_utf8_next(s, pos, cp, next_pos);
      if (cp == 10 || cp == 13) out = {out, " "};
      else out = {out, slice_str(s, pos, next_pos - 1)};
      cnt++;
      pos = next_pos;
    end
    if (ellipsis && total > max_chars) out = {out, SYM_ELLIP};
    return out;
  endfunction

  function automatic string first_line_truncated(input string s, input int max_chars);
    int i, cut;
    cut = s.len();
    for (i = 0; i < s.len(); i++) begin
      if (ubyte_at(s, i) == 10 || ubyte_at(s, i) == 13) begin
        cut = i;
        break;
      end
    end
    return truncate_chars(slice_str(s, 0, cut - 1), max_chars, 1'b1);
  endfunction

  function automatic int count_lines_spec(input string s);
    int i, n, cnt;
    n = s.len();
    if (n == 0) return 0;
    cnt = 0;
    for (i = 0; i < n; i++) begin
      if (ubyte_at(s, i) == 10) cnt++;
    end
    if (ubyte_at(s, n - 1) != 10) cnt++;
    return cnt;
  endfunction

  // Native Verilog 128-bit ULID: {48-bit ms timestamp, 80-bit CSPRNG} sliced in 5-bit Crockford chunks!
  function automatic string generate_ulid();
    logic [47:0]  ts_ms;
    logic [79:0]  rand80;
    logic [129:0] packed_bits;
    string res;
    int i;
    logic [4:0] idx;

    ts_ms  = 48'(dpi_unix_ms());
    rand80 = {dpi_rand_u32(), dpi_rand_u32(), 16'(dpi_rand_u32())};
    packed_bits = {2'b00, ts_ms, rand80};

    res = "00000000000000000000000000";
    for (i = 0; i < 26; i++) begin
      idx = packed_bits[(25 - i) * 5 +: 5];
      res.putc(i, CROCKFORD[idx]);
    end
    return res;
  endfunction

  // Native Verilog 128-bit UUIDv4 via bit-slice field assignment!
  function automatic string generate_uuid();
    logic [127:0] u;
    u = {dpi_rand_u32(), dpi_rand_u32(), dpi_rand_u32(), dpi_rand_u32()};
    u[79:76] = 4'h4;  // version 4
    u[63:62] = 2'b10; // RFC 4122 variant
    return $sformatf("%08x-%04x-%04x-%04x-%012x",
      u[127:96], u[95:80], u[79:64], u[63:48], u[47:0]);
  endfunction

  function automatic string now_rfc3339_ms();
    int yr, mo, dy, hr, mn, sc, ms;
    dpi_utc_parts(yr, mo, dy, hr, mn, sc, ms);
    return $sformatf("%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", yr, mo, dy, hr, mn, sc, ms);
  endfunction

  function automatic string today_iso();
    int yr, mo, dy, hr, mn, sc, ms;
    dpi_utc_parts(yr, mo, dy, hr, mn, sc, ms);
    return $sformatf("%04d-%02d-%02d", yr, mo, dy);
  endfunction

  function automatic string format_count(input int n);
    int tenths, whole, frac, mt;
    if (n < 1000) return $sformatf("%0d", n);
    if (n < 1000000) begin
      tenths = (n + 50) / 100;
      if (tenths >= 10000) begin
        mt = (n + 50000) / 100000;
        whole = mt / 10; frac = mt % 10;
        return (frac == 0) ? $sformatf("%0dM", whole) : $sformatf("%0d.%0dM", whole, frac);
      end
      whole = tenths / 10; frac = tenths % 10;
      return (frac == 0) ? $sformatf("%0dk", whole) : $sformatf("%0d.%0dk", whole, frac);
    end
    tenths = (n + 50000) / 100000;
    whole = tenths / 10; frac = tenths % 10;
    return (frac == 0) ? $sformatf("%0dM", whole) : $sformatf("%0d.%0dM", whole, frac);
  endfunction

  function automatic string get_home_dir();
    bit found;
    string h;
    h = env_non_empty("HOME", found);
    return found ? h : "/";
  endfunction

  function automatic string shorten_home(input string path);
    string h;
    h = strip_trailing_slash(get_home_dir());
    if (h.len() > 0) begin
      if (path == h) return "~";
      if (path.len() > h.len() && starts_with(path, h) && path[h.len()] == "/")
        return {"~", slice_str(path, h.len(), path.len() - 1)};
    end
    return path;
  endfunction

  function automatic string path_dirname(input string path);
    int i;
    for (i = path.len() - 1; i >= 0; i--) begin
      if (path[i] == "/") return (i == 0) ? "/" : slice_str(path, 0, i - 1);
    end
    return ".";
  endfunction

  function automatic string path_basename(input string path);
    int i;
    for (i = path.len() - 1; i >= 0; i--) begin
      if (path[i] == "/") return slice_str(path, i + 1, path.len() - 1);
    end
    return path;
  endfunction

  function automatic string json_quote(input string s);
    string out;
    int i, seg_start;
    int unsigned c;
    out = "\"";
    seg_start = 0;
    for (i = 0; i < s.len(); i++) begin
      c = ubyte_at(s, i);
      if (c == 34 || c == 92 || c < 32) begin
        if (i > seg_start) out = {out, slice_str(s, seg_start, i - 1)};
        case (c)
          34: out = {out, "\\\""};
          92: out = {out, "\\\\"};
          8:  out = {out, "\\b"};
          12: out = {out, "\\f"};
          10: out = {out, "\\n"};
          13: out = {out, "\\r"};
          9:  out = {out, "\\t"};
          default: out = {out, $sformatf("\\u%04x", c)};
        endcase
        seg_start = i + 1;
      end
    end
    if (s.len() > seg_start) out = {out, slice_str(s, seg_start, s.len() - 1)};
    out = {out, "\""};
    return out;
  endfunction

endpackage
