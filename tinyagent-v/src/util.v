module main

import os
import strings
import x.json2

const crockford = '0123456789ABCDEFGHJKMNPQRSTVWXYZ'

fn env_non_empty(k string) string {
	v := os.getenv(k)
	return v
}

fn env_int(k string, defval i64) i64 {
	v := os.getenv(k).trim_space()
	if v.len == 0 {
		return defval
	}
	return v.i64()
}

fn strip_trailing_slash(s string) string {
	mut n := s.len
	for n > 1 && s[n - 1] == `/` {
		n--
	}
	return s[..n]
}

fn get_home_dir() string {
	return strip_trailing_slash(os.getenv('HOME'))
}

fn ensure_parent_dir(path string) {
	dir := os.dir(path)
	if dir.len > 0 && dir != '.' && dir != '/' {
		C.ta_mkdir_p_0700(dir.str)
	}
}

fn generate_ulid() string {
	mut ms := u64(C.ta_now_ms())
	mut rbytes := [10]u8{}
	C.ta_random_bytes(&rbytes[0], 10)
	mut out := []u8{len: 26}
	for i := 9; i >= 0; i-- {
		out[i] = crockford[int(ms & 31)]
		ms >>= 5
	}
	for i := 0; i < 16; i++ {
		bitpos := i * 5
		bidx := bitpos / 8
		boff := bitpos % 8
		b0 := u32(rbytes[bidx])
		b1 := if bidx < 9 { u32(rbytes[bidx + 1]) } else { u32(0) }
		val := (((b0 << 8) | b1) >> u32(11 - boff)) & 31
		out[10 + i] = crockford[int(val)]
	}
	return out.bytestr()
}

fn generate_uuid() string {
	mut r := [16]u8{}
	C.ta_random_bytes(&r[0], 16)
	r[6] = (r[6] & 0x0f) | 0x40
	r[8] = (r[8] & 0x3f) | 0x80
	hex := '0123456789abcdef'
	mut sb := strings.new_builder(36)
	for i := 0; i < 16; i++ {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			sb.write_u8(`-`)
		}
		sb.write_u8(hex[int(r[i] >> 4)])
		sb.write_u8(hex[int(r[i] & 0x0f)])
	}
	return sb.str()
}

fn format_count(n i64) string {
	if n < 1000 {
		return '${n}'
	}
	if n < 1_000_000 {
		tenths := (n + 50) / 100
		whole := tenths / 10
		frac := tenths % 10
		if whole >= 1000 {
			return '1M'
		}
		if frac == 0 {
			return '${whole}k'
		}
		return '${whole}.${frac}k'
	}
	tenths := (n + 50_000) / 100_000
	whole := tenths / 10
	frac := tenths % 10
	if frac == 0 {
		return '${whole}M'
	}
	return '${whole}.${frac}M'
}

fn shorten_home(p string) string {
	h := get_home_dir()
	if h.len == 0 {
		return p
	}
	if p == h {
		return '~'
	}
	if p.starts_with(h) && p.len > h.len && p[h.len] == `/` {
		return '~' + p[h.len..]
	}
	return p
}

fn rune_width(cp rune) int {
	c := u32(cp)
	if (c >= 0x0300 && c <= 0x036f) || (c >= 0x200b && c <= 0x200f)
		|| (c >= 0xfe00 && c <= 0xfe0f) {
		return 0
	}
	if (c >= 0x1100 && c <= 0x115f) || (c >= 0x2e80 && c <= 0x303e)
		|| (c >= 0x3041 && c <= 0x33ff) || (c >= 0x3400 && c <= 0x4dbf)
		|| (c >= 0x4e00 && c <= 0x9fff) || (c >= 0xa000 && c <= 0xa4cf)
		|| (c >= 0xac00 && c <= 0xd7a3) || (c >= 0xf900 && c <= 0xfaff)
		|| (c >= 0xfe30 && c <= 0xfe4f) || (c >= 0xff00 && c <= 0xff60)
		|| (c >= 0xffe0 && c <= 0xffe6) || (c >= 0x1f300 && c <= 0x1f64f)
		|| (c >= 0x1f900 && c <= 0x1f9ff) || (c >= 0x20000 && c <= 0x3fffd) {
		return 2
	}
	return 1
}

fn count_lines_spec(s string) int {
	if s.len == 0 {
		return 0
	}
	mut cnt := 0
	for b in s {
		if b == `\n` {
			cnt++
		}
	}
	if s[s.len - 1] != `\n` {
		cnt++
	}
	return cnt
}

fn truncate_chars(s string, maxc int, ell bool) string {
	rs := s.runes()
	if rs.len <= maxc {
		return s
	}
	sub := rs[..maxc].string()
	return if ell { sub + '…' } else { sub }
}

fn first_line_trunc(s string, maxc int) string {
	idx := s.index_u8(`\n`)
	fl := if idx >= 0 { s[..idx].trim_space() } else { s.trim_space() }
	return truncate_chars(fl, maxc, true)
}

fn trim_spaces(s string) string {
	return s.trim(' \t')
}

fn json_escape_str(s string) string {
	mut sb := strings.new_builder(s.len + 2)
	sb.write_u8(`"`)
	for b in s {
		match b {
			`"` { sb.write_string('\\"') }
			`\\` { sb.write_string('\\\\') }
			8 { sb.write_string('\\b') }
			12 { sb.write_string('\\f') }
			10 { sb.write_string('\\n') }
			13 { sb.write_string('\\r') }
			9 { sb.write_string('\\t') }
			else {
				if b < 32 {
					sb.write_string('\\u00${b:02x}')
				} else {
					sb.write_u8(b)
				}
			}
		}
	}
	sb.write_u8(`"`)
	return sb.str()
}

// Safe x.json2 helpers
fn j_parse(s string) ?json2.Any {
	return json2.decode[json2.Any](s) or { return none }
}

fn j_get(m map[string]json2.Any, k string) ?json2.Any {
	if k in m {
		return m[k] or { return none }
	}
	return none
}

fn j_get_str(m map[string]json2.Any, k string) string {
	v := j_get(m, k) or { return '' }
	return match v {
		string { v }
		else { '' }
	}
}

fn j_get_int(m map[string]json2.Any, k string, defval i64) i64 {
	v := j_get(m, k) or { return defval }
	return match v {
		int { i64(v) }
		i64 { v }
		f64 { i64(v) }
		else { defval }
	}
}

fn j_get_bool(m map[string]json2.Any, k string, defval bool) bool {
	v := j_get(m, k) or { return defval }
	return match v {
		bool { v }
		else { defval }
	}
}

fn j_as_map(v json2.Any) map[string]json2.Any {
	return match v {
		map[string]json2.Any { v }
		else { map[string]json2.Any{} }
	}
}

fn j_as_arr(v json2.Any) []json2.Any {
	return match v {
		[]json2.Any { v }
		else { []json2.Any{} }
	}
}
