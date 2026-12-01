package pkg_json;
  import pkg_util::*;

  typedef enum logic [2:0] {
    J_NULL   = 3'd0,
    J_BOOL   = 3'd1,
    J_INT    = 3'd2,
    J_FLOAT  = 3'd3,
    J_STR    = 3'd4,
    J_ARRAY  = 3'd5,
    J_OBJECT = 3'd6
  } json_kind_e;

  typedef struct {
    json_kind_e kind;
    string      key;
    string      sval;
    longint     ival;
    bit         bval;
    int         first_child;
    int         next_sibling;
  } json_node_t;

  class json_doc;
    json_node_t nodes[$];
    int         root;
    bit         ok;

    function new();
      root = -1;
      ok   = 1'b0;
    endfunction

    function int alloc_node(input json_kind_e k);
      json_node_t nd;
      nd.kind         = k;
      nd.key          = "";
      nd.sval         = "";
      nd.ival         = 0;
      nd.bval         = 1'b0;
      nd.first_child  = -1;
      nd.next_sibling = -1;
      nodes.push_back(nd);
      return nodes.size() - 1;
    endfunction

    function int get_child(input int obj_idx, input string key);
      int cur;
      if (obj_idx < 0 || obj_idx >= nodes.size()) return -1;
      if (nodes[obj_idx].kind != J_OBJECT) return -1;
      cur = nodes[obj_idx].first_child;
      while (cur >= 0) begin
        if (nodes[cur].key == key) return cur;
        cur = nodes[cur].next_sibling;
      end
      return -1;
    endfunction

    function bit get_str(input int obj_idx, input string key, output string val);
      int idx;
      idx = get_child(obj_idx, key);
      if (idx >= 0 && nodes[idx].kind == J_STR) begin
        val = nodes[idx].sval;
        return 1'b1;
      end
      val = "";
      return 1'b0;
    endfunction

    function bit get_int(input int obj_idx, input string key, output int val);
      int idx;
      idx = get_child(obj_idx, key);
      if (idx >= 0 && (nodes[idx].kind == J_INT || nodes[idx].kind == J_FLOAT)) begin
        val = int'(nodes[idx].ival);
        return 1'b1;
      end
      val = 0;
      return 1'b0;
    endfunction

    function bit get_bool(input int obj_idx, input string key, output bit val);
      int idx;
      idx = get_child(obj_idx, key);
      if (idx >= 0 && nodes[idx].kind == J_BOOL) begin
        val = nodes[idx].bval;
        return 1'b1;
      end
      val = 1'b0;
      return 1'b0;
    endfunction

    function int array_len(input int arr_idx);
      int cur, cnt;
      if (arr_idx < 0 || arr_idx >= nodes.size()) return 0;
      if (nodes[arr_idx].kind != J_ARRAY) return 0;
      cur = nodes[arr_idx].first_child;
      cnt = 0;
      while (cur >= 0) begin
        cnt++;
        cur = nodes[cur].next_sibling;
      end
      return cnt;
    endfunction

    function int array_item(input int arr_idx, input int nth);
      int cur, i;
      if (arr_idx < 0 || arr_idx >= nodes.size()) return -1;
      if (nodes[arr_idx].kind != J_ARRAY) return -1;
      cur = nodes[arr_idx].first_child;
      i = 0;
      while (cur >= 0) begin
        if (i == nth) return cur;
        i++;
        cur = nodes[cur].next_sibling;
      end
      return -1;
    endfunction

    function string serialize(input int idx);
      string out;
      int cur;
      bit first;
      if (idx < 0 || idx >= nodes.size()) return "null";
      case (nodes[idx].kind)
        J_NULL:  return "null";
        J_BOOL:  return nodes[idx].bval ? "true" : "false";
        J_INT, J_FLOAT: return nodes[idx].sval;
        J_STR:   return json_quote(nodes[idx].sval);
        J_ARRAY: begin
          out = "[";
          cur = nodes[idx].first_child;
          first = 1'b1;
          while (cur >= 0) begin
            if (!first) out = {out, ","};
            first = 1'b0;
            out = {out, serialize(cur)};
            cur = nodes[cur].next_sibling;
          end
          return {out, "]"};
        end
        J_OBJECT: begin
          out = "{";
          cur = nodes[idx].first_child;
          first = 1'b1;
          while (cur >= 0) begin
            if (!first) out = {out, ","};
            first = 1'b0;
            out = {out, json_quote(nodes[cur].key), ":", serialize(cur)};
            cur = nodes[cur].next_sibling;
          end
          return {out, "}"};
        end
        default: return "null";
      endcase
      return "null";
    endfunction
  endclass

  function automatic void skip_ws(input string s, inout int pos);
    int unsigned c;
    while (pos < s.len()) begin
      c = ubyte_at(s, pos);
      if (c != 32 && c != 9 && c != 10 && c != 13) break;
      pos++;
    end
  endfunction

  function automatic int hex_val(input int unsigned c);
    if (c >= 48 && c <= 57)  return int'(c - 48);
    if (c >= 65 && c <= 70)  return int'(c - 55);
    if (c >= 97 && c <= 102) return int'(c - 87);
    return -1;
  endfunction

  function automatic bit parse_hex4(input string s, input int pos, output int val);
    int i, d;
    val = 0;
    if (pos + 4 > s.len()) return 1'b0;
    for (i = 0; i < 4; i++) begin
      d = hex_val(ubyte_at(s, pos + i));
      if (d < 0) return 1'b0;
      val = (val << 4) | d;
    end
    return 1'b1;
  endfunction

  function automatic bit parse_jstr(input string s, inout int pos, output string out_str);
    int n, seg_start, u1, u2, cp;
    int unsigned c;
    string out;
    n = s.len();
    out_str = "";
    if (pos >= n || ubyte_at(s, pos) != 34) return 1'b0;
    pos++;
    out = "";
    seg_start = pos;
    while (pos < n) begin
      c = ubyte_at(s, pos);
      if (c == 34) begin
        if (pos > seg_start) out = {out, slice_str(s, seg_start, pos - 1)};
        pos++;
        out_str = out;
        return 1'b1;
      end else if (c == 92) begin
        if (pos > seg_start) out = {out, slice_str(s, seg_start, pos - 1)};
        pos++;
        if (pos >= n) return 1'b0;
        c = ubyte_at(s, pos);
        pos++;
        case (c)
          34:  out = {out, "\""};
          92:  out = {out, "\\"};
          47:  out = {out, "/"};
          98:  out = {out, "\x08"};
          102: out = {out, "\x0c"};
          110: out = {out, "\n"};
          114: out = {out, "\r"};
          116: out = {out, "\t"};
          117: begin // 'u'
            if (!parse_hex4(s, pos, u1)) return 1'b0;
            pos += 4;
            if (u1 >= 32'hD800 && u1 <= 32'hDBFF &&
                pos + 6 <= n && ubyte_at(s, pos) == 92 && ubyte_at(s, pos + 1) == 117 &&
                parse_hex4(s, pos + 2, u2) && u2 >= 32'hDC00 && u2 <= 32'hDFFF) begin
              pos += 6;
              cp = 32'h10000 + ((u1 - 32'hD800) << 10) + (u2 - 32'hDC00);
              out = {out, encode_utf8_cp(cp)};
            end else begin
              out = {out, encode_utf8_cp(u1)};
            end
          end
          default: begin
            string ch = " ";
            ch.putc(0, byte'(c));
            out = {out, ch};
          end
        endcase
        seg_start = pos;
      end else begin
        pos++;
      end
    end
    return 1'b0;
  endfunction

  function automatic bit parse_jval(json_doc doc, input string s, inout int pos, output int node_idx);
    int n, start_p, child_idx, prev_child;
    int unsigned c;
    string sv, kv;
    bit is_float;
    longint acc;
    int sign, i;

    n = s.len();
    node_idx = -1;
    skip_ws(s, pos);
    if (pos >= n) return 1'b0;
    c = ubyte_at(s, pos);

    if (c == 34) begin // '"'
      if (!parse_jstr(s, pos, sv)) return 1'b0;
      node_idx = doc.alloc_node(J_STR);
      doc.nodes[node_idx].sval = sv;
      return 1'b1;
    end else if (c == 123) begin // '{'
      pos++;
      node_idx = doc.alloc_node(J_OBJECT);
      prev_child = -1;
      skip_ws(s, pos);
      if (pos < n && ubyte_at(s, pos) == 125) begin
        pos++; return 1'b1;
      end
      while (1) begin
        skip_ws(s, pos);
        if (!parse_jstr(s, pos, kv)) return 1'b0;
        skip_ws(s, pos);
        if (pos >= n || ubyte_at(s, pos) != 58) return 1'b0; // ':'
        pos++;
        if (!parse_jval(doc, s, pos, child_idx)) return 1'b0;
        doc.nodes[child_idx].key = kv;
        if (prev_child < 0) doc.nodes[node_idx].first_child = child_idx;
        else                doc.nodes[prev_child].next_sibling = child_idx;
        prev_child = child_idx;
        skip_ws(s, pos);
        if (pos >= n) return 1'b0;
        if (ubyte_at(s, pos) == 125) begin pos++; return 1'b1; end
        if (ubyte_at(s, pos) == 44)  begin pos++; end
        else return 1'b0;
      end
    end else if (c == 91) begin // '['
      pos++;
      node_idx = doc.alloc_node(J_ARRAY);
      prev_child = -1;
      skip_ws(s, pos);
      if (pos < n && ubyte_at(s, pos) == 93) begin
        pos++; return 1'b1;
      end
      while (1) begin
        if (!parse_jval(doc, s, pos, child_idx)) return 1'b0;
        if (prev_child < 0) doc.nodes[node_idx].first_child = child_idx;
        else                doc.nodes[prev_child].next_sibling = child_idx;
        prev_child = child_idx;
        skip_ws(s, pos);
        if (pos >= n) return 1'b0;
        if (ubyte_at(s, pos) == 93) begin pos++; return 1'b1; end
        if (ubyte_at(s, pos) == 44) begin pos++; end
        else return 1'b0;
      end
    end else if (c == 116 && pos + 4 <= n && slice_str(s, pos, pos + 3) == "true") begin
      pos += 4;
      node_idx = doc.alloc_node(J_BOOL);
      doc.nodes[node_idx].bval = 1'b1;
      return 1'b1;
    end else if (c == 102 && pos + 5 <= n && slice_str(s, pos, pos + 4) == "false") begin
      pos += 5;
      node_idx = doc.alloc_node(J_BOOL);
      doc.nodes[node_idx].bval = 1'b0;
      return 1'b1;
    end else if (c == 110 && pos + 4 <= n && slice_str(s, pos, pos + 3) == "null") begin
      pos += 4;
      node_idx = doc.alloc_node(J_NULL);
      return 1'b1;
    end else if (c == 45 || (c >= 48 && c <= 57)) begin
      start_p = pos;
      is_float = 1'b0;
      if (c == 45) pos++;
      while (pos < n) begin
        c = ubyte_at(s, pos);
        if (c >= 48 && c <= 57) pos++;
        else if (c == 46 || c == 101 || c == 69 || c == 43 || c == 45) begin
          is_float = 1'b1; pos++;
        end else break;
      end
      sv = slice_str(s, start_p, pos - 1);
      node_idx = doc.alloc_node(is_float ? J_FLOAT : J_INT);
      doc.nodes[node_idx].sval = sv;
      // Parse integer part
      sign = 1; i = 0; acc = 0;
      if (sv.len() > 0 && ubyte_at(sv, 0) == 45) begin sign = -1; i = 1; end
      for (; i < sv.len(); i++) begin
        c = ubyte_at(sv, i);
        if (c < 48 || c > 57) break;
        acc = acc * 10 + (c - 48);
      end
      doc.nodes[node_idx].ival = acc * sign;
      return 1'b1;
    end
    return 1'b0;
  endfunction

  function automatic json_doc json_parse(input string s);
    json_doc doc;
    int pos, root;
    doc = new();
    pos = 0;
    if (parse_jval(doc, s, pos, root)) begin
      doc.root = root;
      doc.ok   = 1'b1;
    end
    return doc;
  endfunction

endpackage
