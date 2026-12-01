package tinyagent

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

CROCKFORD :: "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

generate_ulid :: proc(allocator := context.allocator) -> string {
	now_ns := time.time_to_unix_nano(time.now())
	ms := u64(now_ns / 1_000_000)

	rand_buf: [10]byte
	crypto.rand_bytes(rand_buf[:])

	out: [26]byte
	alphabet := CROCKFORD
	// 48-bit timestamp -> 10 base32 chars (big-endian)
	t := ms
	for i := 9; i >= 0; i -= 1 {
		out[i] = alphabet[t & 31]
		t >>= 5
	}
	// 80-bit random -> 16 base32 chars
	// Pack 10 bytes as two 40-bit chunks (5 bytes each -> 8 chars each)
	hi: u64 = (u64(rand_buf[0]) << 32) | (u64(rand_buf[1]) << 24) | (u64(rand_buf[2]) << 16) | (u64(rand_buf[3]) << 8) | u64(rand_buf[4])
	lo: u64 = (u64(rand_buf[5]) << 32) | (u64(rand_buf[6]) << 24) | (u64(rand_buf[7]) << 16) | (u64(rand_buf[8]) << 8) | u64(rand_buf[9])
	for i := 17; i >= 10; i -= 1 {
		out[i] = alphabet[hi & 31]
		hi >>= 5
	}
	for i := 25; i >= 18; i -= 1 {
		out[i] = alphabet[lo & 31]
		lo >>= 5
	}
	return strings.clone(string(out[:]), allocator)
}

generate_uuid :: proc(allocator := context.allocator) -> string {
	b: [16]byte
	crypto.rand_bytes(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.aprintf(
		"%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
		b[0], b[1], b[2], b[3],
		b[4], b[5], b[6], b[7],
		b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15],
		allocator = allocator,
	)
}

now_rfc3339_ms :: proc(allocator := context.allocator) -> string {
	t := time.now()
	y, m, d := time.date(t)
	h, min, sec, ns := time.precise_clock_from_time(t)
	ms := ns / 1_000_000
	return fmt.aprintf("%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", y, int(m), d, h, min, sec, ms, allocator = allocator)
}

today_iso :: proc(allocator := context.allocator) -> string {
	t := time.now()
	y, m, d := time.date(t)
	return fmt.aprintf("%04d-%02d-%02d", y, int(m), d, allocator = allocator)
}

// Format token count per SPECIFICATION.md:
// < 1000: integer; < 1,000,000: thousands with 1 decimal + k; else millions with 1 decimal + M.
// Drop trailing .0. Round half up.
format_count :: proc(n: int, allocator := context.allocator) -> string {
	if n < 1000 {
		return fmt.aprintf("%d", n, allocator = allocator)
	}
	if n < 1_000_000 {
		// round half up to 0.1k -> units of 100
		tenths := (n + 50) / 100
		if tenths >= 10_000 {
			// rolled over to 1M
			m_tenths := (n + 50_000) / 100_000
			whole := m_tenths / 10
			frac := m_tenths % 10
			if frac == 0 {
				return fmt.aprintf("%dM", whole, allocator = allocator)
			}
			return fmt.aprintf("%d.%dM", whole, frac, allocator = allocator)
		}
		whole := tenths / 10
		frac := tenths % 10
		if frac == 0 {
			return fmt.aprintf("%dk", whole, allocator = allocator)
		}
		return fmt.aprintf("%d.%dk", whole, frac, allocator = allocator)
	}
	tenths := (n + 50_000) / 100_000
	whole := tenths / 10
	frac := tenths % 10
	if frac == 0 {
		return fmt.aprintf("%dM", whole, allocator = allocator)
	}
	return fmt.aprintf("%d.%dM", whole, frac, allocator = allocator)
}

get_home_dir :: proc(allocator := context.allocator) -> string {
	if h, ok := os.lookup_env("HOME", allocator); ok && len(h) > 0 {
		return h
	}
	return strings.clone("/", allocator)
}

shorten_home :: proc(path: string, allocator := context.allocator) -> string {
	home := get_home_dir(context.temp_allocator)
	home = strings.trim_right(home, "/")
	if len(home) > 0 {
		if path == home {
			return strings.clone("~", allocator)
		}
		if strings.has_prefix(path, home) && len(path) > len(home) && path[len(home)] == '/' {
			return fmt.aprintf("~%s", path[len(home):], allocator = allocator)
		}
	}
	return strings.clone(path, allocator)
}

rune_display_width :: proc(r: rune) -> int {
	u := u32(r)
	if (u >= 0x0300 && u <= 0x036F) ||
	   (u >= 0x200B && u <= 0x200F) ||
	   (u >= 0xFE00 && u <= 0xFE0F) {
		return 0
	}
	if (u >= 0x1100 && u <= 0x115F) ||
	   (u >= 0x2E80 && u <= 0x303E) ||
	   (u >= 0x3041 && u <= 0x33FF) ||
	   (u >= 0x3400 && u <= 0x4DBF) ||
	   (u >= 0x4E00 && u <= 0x9FFF) ||
	   (u >= 0xA000 && u <= 0xA4CF) ||
	   (u >= 0xAC00 && u <= 0xD7A3) ||
	   (u >= 0xF900 && u <= 0xFAFF) ||
	   (u >= 0xFE30 && u <= 0xFE4F) ||
	   (u >= 0xFF00 && u <= 0xFF60) ||
	   (u >= 0xFFE0 && u <= 0xFFE6) ||
	   (u >= 0x1F300 && u <= 0x1F64F) ||
	   (u >= 0x1F900 && u <= 0x1F9FF) ||
	   (u >= 0x20000 && u <= 0x3FFFD) {
		return 2
	}
	return 1
}

count_lines_spec :: proc(s: string) -> int {
	if len(s) == 0 {
		return 0
	}
	n := 0
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\n' {
			n += 1
		}
	}
	if s[len(s) - 1] != '\n' {
		n += 1
	}
	return n
}

truncate_chars :: proc(s: string, max_chars: int, ellipsis: bool, allocator := context.allocator) -> string {
	// Replace newlines/CR with spaces first when used for summaries
	b := strings.builder_make(allocator)
	count := 0
	total := utf8.rune_count_in_string(s)
	limit := max_chars
	if ellipsis && total > max_chars && max_chars > 0 {
		limit = max_chars - 1
	}
	for r in s {
		if count >= limit {
			break
		}
		if r == '\n' || r == '\r' {
			strings.write_byte(&b, ' ')
		} else {
			strings.write_rune(&b, r)
		}
		count += 1
	}
	if ellipsis && total > max_chars {
		strings.write_string(&b, "…")
	}
	return strings.to_string(b)
}

first_line_truncated :: proc(s: string, max_chars: int, allocator := context.allocator) -> string {
	line := s
	if idx := strings.index_any(s, "\r\n"); idx >= 0 {
		line = s[:idx]
	}
	return truncate_chars(line, max_chars, true, allocator)
}

write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\b': strings.write_string(b, `\b`)
		case '\f': strings.write_string(b, `\f`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				fmt.sbprintf(b, `\u%04x`, c)
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

json_escape_string :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	write_json_string(&b, s)
	return strings.to_string(b)
}

json_get_string :: proc(obj: json.Object, key: string) -> (string, bool) {
	v, ok := obj[key]
	if !ok {
		return "", false
	}
	s, is_s := v.(json.String)
	return s, is_s
}

json_get_int :: proc(obj: json.Object, key: string) -> (int, bool) {
	v, ok := obj[key]
	if !ok {
		return 0, false
	}
	#partial switch n in v {
	case json.Integer: return int(n), true
	case json.Float:   return int(math.round(n)), true
	}
	return 0, false
}

json_get_bool :: proc(obj: json.Object, key: string) -> (bool, bool) {
	v, ok := obj[key]
	if !ok {
		return false, false
	}
	b, is_b := v.(json.Boolean)
	return b, is_b
}

json_get_object :: proc(obj: json.Object, key: string) -> (json.Object, bool) {
	v, ok := obj[key]
	if !ok {
		return nil, false
	}
	o, is_o := v.(json.Object)
	return o, is_o
}

json_get_array :: proc(obj: json.Object, key: string) -> (json.Array, bool) {
	v, ok := obj[key]
	if !ok {
		return nil, false
	}
	a, is_a := v.(json.Array)
	return a, is_a
}

json_marshal_compact :: proc(v: json.Value, allocator := context.allocator) -> string {
	data, err := json.marshal(v, {}, allocator)
	if err != nil {
		return strings.clone("{}", allocator)
	}
	return string(data)
}

env_non_empty :: proc(name: string, allocator := context.allocator) -> (string, bool) {
	val, ok := os.lookup_env(name, allocator)
	if !ok || len(val) == 0 {
		return "", false
	}
	return val, true
}

parse_env_int :: proc(name: string, def: int) -> int {
	val, ok := env_non_empty(name, context.temp_allocator)
	if !ok {
		return def
	}
	if n, ok2 := strconv.parse_int(val); ok2 && n > 0 {
		return n
	}
	return def
}
