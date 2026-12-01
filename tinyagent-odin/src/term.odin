package tinyagent

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

when ODIN_OS == .Darwin {
	foreign import libc "system:System"
	TIOCGWINSZ   :: c.ulong(0x40087468)
	ECHOCTL_MASK :: posix.tcflag_t(0x40)
} else {
	foreign import libc "system:c"
	TIOCGWINSZ   :: c.ulong(0x5413)
	ECHOCTL_MASK :: posix.tcflag_t(0x200)
}

Winsize :: struct {
	ws_row:    c.ushort,
	ws_col:    c.ushort,
	ws_xpixel: c.ushort,
	ws_ypixel: c.ushort,
}

foreign libc {
	ioctl :: proc(fd: c.int, request: c.ulong, #c_vararg args: ..any) -> c.int ---
}

g_stdin_tty:       bool
g_stdout_tty:      bool
g_use_color:       bool
g_term_saved:      posix.termios
g_term_has_saved:  bool
g_term_in_raw:     bool
g_paste_enabled:   bool

// Global interrupt flag set by SIGINT handler during streaming/tools
g_interrupted:     bool
g_active_child_pg: posix.pid_t

init_terminal_caps :: proc() {
	g_stdin_tty  = bool(posix.isatty(posix.STDIN_FILENO))
	g_stdout_tty = bool(posix.isatty(posix.STDOUT_FILENO))
	no_color, has_nc := os.lookup_env("NO_COLOR", context.temp_allocator)
	g_use_color = g_stdout_tty && (!has_nc || len(no_color) == 0)

	if g_stdin_tty {
		if posix.tcgetattr(posix.STDIN_FILENO, &g_term_saved) == .OK {
			g_term_has_saved = true
		}
	}
}

is_interactive_tty :: proc() -> bool {
	return g_stdin_tty && g_stdout_tty
}

write_stdout :: proc(s: string) {
	if len(s) == 0 {
		return
	}
	data := transmute([]byte)s
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(posix.STDOUT_FILENO, raw_data(data[off:]), uint(rem))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return
		}
		if n == 0 {
			return
		}
		off += int(n)
	}
}

write_stderr :: proc(s: string) {
	if len(s) == 0 {
		return
	}
	data := transmute([]byte)s
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(posix.STDERR_FILENO, raw_data(data[off:]), uint(rem))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return
		}
		if n == 0 {
			return
		}
		off += int(n)
	}
}

term_enter_raw :: proc() {
	if !g_term_has_saved || g_term_in_raw {
		return
	}
	raw := g_term_saved
	raw.c_lflag -= {.ICANON, .ECHO, .ISIG, .IEXTEN}
	raw.c_iflag -= {.IXON, .ICRNL, .BRKINT}
	raw.c_oflag += {.OPOST}
	raw.c_cc[.VMIN]  = 1
	raw.c_cc[.VTIME] = 0
	if posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &raw) == .OK {
		g_term_in_raw = true
		write_stdout("\x1b[?2004h")
		g_paste_enabled = true
	}
}

term_enter_cooked_turn :: proc() {
	if !g_term_has_saved {
		return
	}
	if g_paste_enabled {
		write_stdout("\x1b[?2004l")
		g_paste_enabled = false
	}
	cooked := g_term_saved
	lflag_raw := transmute(posix.tcflag_t)cooked.c_lflag
	lflag_raw &= ~ECHOCTL_MASK
	cooked.c_lflag = transmute(posix.CLocal_Flags)lflag_raw
	posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &cooked)
	g_term_in_raw = false
}

term_restore_exact :: proc() {
	if !g_term_has_saved {
		return
	}
	if g_paste_enabled {
		write_stdout("\x1b[?2004l")
		g_paste_enabled = false
	}
	posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &g_term_saved)
	g_term_in_raw = false
}

term_get_cols :: proc() -> int {
	ws: Winsize
	if ioctl(c.int(posix.STDOUT_FILENO), TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 {
		return int(ws.ws_col)
	}
	return 80
}

// ── Styled transcript rendering ──────────────────────────────────────────────

format_status_line :: proc(cwd: string, agent: Agent_Kind, model: string, used_tokens, context_window: int, allocator := context.allocator) -> string {
	short_cwd := shorten_home(cwd, context.temp_allocator)
	used_str  := format_count(used_tokens, context.temp_allocator)
	budg_str  := format_count(context_window, context.temp_allocator)
	return fmt.aprintf("%s · %s · %s · %s/%s", short_cwd, agent_name(agent), model, used_str, budg_str, allocator = allocator)
}

print_status_line :: proc(status: string) {
	if g_use_color {
		write_stdout("\x1b[90m")
		write_stdout(status)
		write_stdout("\x1b[0m\n")
	} else {
		write_stdout(status)
		write_stdout("\n")
	}
}

print_agent_prefix :: proc(agent: Agent_Kind) {
	name := agent_name(agent)
	if g_use_color {
		code := "1;36"
		switch agent {
		case .Coder:    code = "1;36"
		case .Planner:  code = "1;33"
		case .Explorer: code = "1;35"
		}
		write_stdout(fmt.tprintf("\x1b[%sm[%s]\x1b[0m ", code, name))
	} else {
		write_stdout(fmt.tprintf("[%s] ", name))
	}
}

print_tool_call_line :: proc(tool_name, arg_summary: string) {
	if g_use_color {
		write_stdout(fmt.tprintf("  \x1b[33m⊙ %s(%s)\x1b[0m\n", tool_name, arg_summary))
	} else {
		write_stdout(fmt.tprintf("  ⊙ %s(%s)\n", tool_name, arg_summary))
	}
}

print_tool_result_line :: proc(summary: string, is_error_style: bool) {
	if g_use_color {
		code := is_error_style ? "31" : "90"
		write_stdout(fmt.tprintf("    \x1b[%sm→ %s\x1b[0m\n", code, summary))
	} else {
		write_stdout(fmt.tprintf("    → %s\n", summary))
	}
}

print_delegate_start_line :: proc(target_agent, brief: string) {
	short_brief := truncate_chars(brief, 60, false, context.temp_allocator)
	if g_use_color {
		write_stdout(fmt.tprintf("  \x1b[35m∘ delegate(%s, \"%s\")\x1b[0m\n", target_agent, short_brief))
	} else {
		write_stdout(fmt.tprintf("  ∘ delegate(%s, \"%s\")\n", target_agent, short_brief))
	}
}

print_delegate_end_line :: proc(summary_len: int) {
	if g_use_color {
		write_stdout(fmt.tprintf("  \x1b[35m∘ delegate → %d chars\x1b[0m\n", summary_len))
	} else {
		write_stdout(fmt.tprintf("  ∘ delegate → %d chars\n", summary_len))
	}
}

print_delegate_cancelled_line :: proc() {
	if g_use_color {
		write_stdout("  \x1b[35m∘ delegate → cancelled\x1b[0m\n")
	} else {
		write_stdout("  ∘ delegate → cancelled\n")
	}
}

print_delegate_error_line :: proc(msg: string) {
	if g_use_color {
		write_stdout(fmt.tprintf("  \x1b[35m∘ delegate → error: %s\x1b[0m\n", msg))
	} else {
		write_stdout(fmt.tprintf("  ∘ delegate → error: %s\n", msg))
	}
}

print_error_line :: proc(msg: string) {
	if g_use_color {
		write_stdout(fmt.tprintf("\x1b[31merror: %s\x1b[0m\n", msg))
	} else {
		write_stdout(fmt.tprintf("error: %s\n", msg))
	}
}

print_cancelled_line :: proc() {
	if g_use_color {
		write_stdout("\x1b[33m[cancelled]\x1b[0m\n")
	} else {
		write_stdout("[cancelled]\n")
	}
}

// ── One-line prompt editor ───────────────────────────────────────────────────

Line_Editor :: struct {
	history: [dynamic]string,
}

editor_add_history :: proc(ed: ^Line_Editor, line: string) {
	if len(line) == 0 {
		return
	}
	if len(ed.history) > 0 && ed.history[len(ed.history) - 1] == line {
		return
	}
	append(&ed.history, strings.clone(line))
}

@(private="file")
read_byte_timeout :: proc(timeout_ms: c.int) -> (b: byte, ok: bool, eof: bool) {
	for {
		pfd := posix.pollfd{fd = posix.STDIN_FILENO, events = {.IN}}
		rc := posix.poll(&pfd, 1, timeout_ms)
		if rc < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return 0, false, true
		}
		if rc == 0 {
			return 0, false, false
		}
		buf: [1]byte
		n := posix.read(posix.STDIN_FILENO, &buf[0], 1)
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return 0, false, true
		}
		if n == 0 {
			return 0, false, true
		}
		return buf[0], true, false
	}
}

@(private="file")
read_byte_blocking :: proc() -> (b: byte, ok: bool) {
	for {
		buf: [1]byte
		n := posix.read(posix.STDIN_FILENO, &buf[0], 1)
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return 0, false
		}
		if n == 0 {
			return 0, false
		}
		return buf[0], true
	}
}

@(private="file")
runes_width :: proc(runes: []rune) -> int {
	w := 0
	for r in runes {
		w += rune_display_width(r)
	}
	return w
}

@(private="file")
runes_to_string :: proc(runes: []rune, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for r in runes {
		strings.write_rune(&b, r)
	}
	return strings.to_string(b)
}

@(private="file")
set_runes_from_string :: proc(buf: ^[dynamic]rune, s: string) {
	clear(buf)
	for r in s {
		append(buf, r)
	}
}

@(private="file")
insert_rune_at :: proc(buf: ^[dynamic]rune, pos: ^int, r: rune) {
	inject_at(buf, pos^, r)
	pos^ += 1
}

@(private="file")
write_prompt_prefix :: proc(b: ^strings.Builder) {
	if g_use_color {
		strings.write_string(b, "\x1b[1m>\x1b[0m ")
	} else {
		strings.write_string(b, "> ")
	}
}

@(private="file")
redraw_line :: proc(buf: []rune, pos: int) {
	cols := term_get_cols()
	P :: 2
	start := 0
	for start < pos && P + runes_width(buf[start:pos]) >= cols {
		start += 1
	}
	end := len(buf)
	for end > start && P + runes_width(buf[start:end]) > cols {
		end -= 1
	}
	cursor_col := P + runes_width(buf[start:pos])

	out := strings.builder_make(context.temp_allocator)
	strings.write_byte(&out, '\r')
	write_prompt_prefix(&out)
	for r in buf[start:end] {
		strings.write_rune(&out, r)
	}
	strings.write_string(&out, "\x1b[0K\r")
	if cursor_col > 0 {
		fmt.sbprintf(&out, "\x1b[%dC", cursor_col)
	}
	write_stdout(strings.to_string(out))
}

@(private="file")
redraw_full_for_submit :: proc(buf: []rune, suffix: string) {
	out := strings.builder_make(context.temp_allocator)
	strings.write_byte(&out, '\r')
	write_prompt_prefix(&out)
	for r in buf {
		strings.write_rune(&out, r)
	}
	strings.write_string(&out, "\x1b[0K")
	strings.write_string(&out, suffix)
	strings.write_string(&out, "\r\n")
	write_stdout(strings.to_string(out))
}

@(private="file")
read_utf8_rune :: proc(first: byte) -> (r: rune, ok: bool) {
	if first < 0x80 {
		return rune(first), true
	}
	need := 0
	if first >= 0xC0 && first < 0xE0 {
		need = 2
	} else if first >= 0xE0 && first < 0xF0 {
		need = 3
	} else if first >= 0xF0 && first < 0xF8 {
		need = 4
	} else {
		return 0, false
	}
	seq: [4]byte
	seq[0] = first
	for i := 1; i < need; i += 1 {
		nb, bok := read_byte_blocking()
		if !bok {
			return 0, false
		}
		seq[i] = nb
	}
	dec, sz := utf8.decode_rune(seq[:need])
	if sz == 0 || dec == utf8.RUNE_ERROR {
		return 0, false
	}
	return dec, true
}

@(private="file")
read_bracketed_paste :: proc(buf: ^[dynamic]rune, pos: ^int) {
	// Read until ESC [ 2 0 1 ~
	end_seq := "\x1b[201~"
	matched := 0
	pending: [6]byte
	utf_buf: [4]byte
	utf_len := 0
	utf_need := 0

	flush_byte :: proc(b: byte, buf: ^[dynamic]rune, pos: ^int, utf_buf: ^[4]byte, utf_len, utf_need: ^int) {
		if utf_len^ > 0 {
			utf_buf[utf_len^] = b
			utf_len^ += 1
			if utf_len^ == utf_need^ {
				r, sz := utf8.decode_rune(utf_buf[:utf_len^])
				if sz > 0 && r != utf8.RUNE_ERROR && r >= 0x20 && r != 0x7F {
					insert_rune_at(buf, pos, r)
				}
				utf_len^ = 0
				utf_need^ = 0
			}
			return
		}
		if b == '\r' || b == '\n' || b == '\t' {
			insert_rune_at(buf, pos, ' ')
		} else if b >= 0x20 && b < 0x7F {
			insert_rune_at(buf, pos, rune(b))
		} else if b >= 0xC0 && b < 0xF8 {
			utf_buf[0] = b
			utf_len^ = 1
			if b < 0xE0 {
				utf_need^ = 2
			} else if b < 0xF0 {
				utf_need^ = 3
			} else {
				utf_need^ = 4
			}
		}
	}

	for {
		b, ok := read_byte_blocking()
		if !ok {
			return
		}
		if b == end_seq[matched] {
			pending[matched] = b
			matched += 1
			if matched == len(end_seq) {
				return
			}
		} else {
			if matched > 0 {
				for i := 0; i < matched; i += 1 {
					flush_byte(pending[i], buf, pos, &utf_buf, &utf_len, &utf_need)
				}
				matched = 0
			}
			if b == end_seq[0] {
				pending[0] = b
				matched = 1
			} else {
				flush_byte(b, buf, pos, &utf_buf, &utf_len, &utf_need)
			}
		}
	}
}

Editor_Result :: enum {
	Line,
	EOF,
}

// Read one prompt line in raw mode (when TTY) or plain blocking line read (when piped).
editor_read_line :: proc(ed: ^Line_Editor, status_line: string, allocator := context.allocator) -> (string, Editor_Result) {
	if !is_interactive_tty() {
		return read_plain_line(allocator)
	}

	term_enter_raw()

	buf := make([dynamic]rune, context.temp_allocator)
	pos := 0
	hist_idx := len(ed.history) // len == live buffer
	draft := ""

	redraw_line(buf[:], pos)

	for {
		b, ok := read_byte_blocking()
		if !ok {
			return "", .EOF
		}

		switch b {
		case 0x0D, 0x0A: // Enter
			redraw_full_for_submit(buf[:], "")
			line := runes_to_string(buf[:], allocator)
			return line, .Line

		case 0x03: // Ctrl-C
			redraw_full_for_submit(buf[:], "^C")
			clear(&buf)
			pos = 0
			hist_idx = len(ed.history)
			draft = ""
			redraw_line(buf[:], pos)

		case 0x04: // Ctrl-D
			if len(buf) == 0 {
				write_stdout("\r\n")
				return "", .EOF
			}
			if pos < len(buf) {
				ordered_remove(&buf, pos)
				redraw_line(buf[:], pos)
			}

		case 0x7F, 0x08: // Backspace / Ctrl-H
			if pos > 0 {
				pos -= 1
				ordered_remove(&buf, pos)
				redraw_line(buf[:], pos)
			}

		case 0x01: // Ctrl-A (Home)
			pos = 0
			redraw_line(buf[:], pos)

		case 0x05: // Ctrl-E (End)
			pos = len(buf)
			redraw_line(buf[:], pos)

		case 0x02: // Ctrl-B (Left)
			if pos > 0 {
				pos -= 1
				redraw_line(buf[:], pos)
			}

		case 0x06: // Ctrl-F (Right)
			if pos < len(buf) {
				pos += 1
				redraw_line(buf[:], pos)
			}

		case 0x15: // Ctrl-U (kill start to cursor)
			if pos > 0 {
				remove_range(&buf, 0, pos)
				pos = 0
				redraw_line(buf[:], pos)
			}

		case 0x0B: // Ctrl-K (kill cursor to end)
			if pos < len(buf) {
				resize(&buf, pos)
				redraw_line(buf[:], pos)
			}

		case 0x17: // Ctrl-W (kill word before cursor)
			if pos > 0 {
				new_pos := pos
				for new_pos > 0 && buf[new_pos - 1] == ' ' {
					new_pos -= 1
				}
				for new_pos > 0 && buf[new_pos - 1] != ' ' {
					new_pos -= 1
				}
				remove_range(&buf, new_pos, pos)
				pos = new_pos
				redraw_line(buf[:], pos)
			}

		case 0x10: // Ctrl-P (prev history)
			if hist_idx > 0 {
				if hist_idx == len(ed.history) {
					draft = runes_to_string(buf[:], context.temp_allocator)
				}
				hist_idx -= 1
				set_runes_from_string(&buf, ed.history[hist_idx])
				pos = len(buf)
				redraw_line(buf[:], pos)
			}

		case 0x0E: // Ctrl-N (next history)
			if hist_idx < len(ed.history) {
				hist_idx += 1
				if hist_idx == len(ed.history) {
					set_runes_from_string(&buf, draft)
				} else {
					set_runes_from_string(&buf, ed.history[hist_idx])
				}
				pos = len(buf)
				redraw_line(buf[:], pos)
			}

		case 0x0C: // Ctrl-L (clear screen, reprint status line + prompt)
			write_stdout("\x1b[H\x1b[2J")
			if g_use_color {
				write_stdout("\x1b[90m")
				write_stdout(status_line)
				write_stdout("\x1b[0m\r\n")
			} else {
				write_stdout(status_line)
				write_stdout("\r\n")
			}
			redraw_line(buf[:], pos)

		case 0x09: // Tab -> ignored

		case 0x1B: // ESC
			nb, has_next, _ := read_byte_timeout(50)
			if !has_next {
				// lone ESC -> ignored
				continue
			}
			if nb == '[' {
				// Read CSI sequence
				seq := make([dynamic]byte, context.temp_allocator)
				for {
					cb, cok, _ := read_byte_timeout(50)
					if !cok {
						break
					}
					append(&seq, cb)
					if cb >= 0x40 && cb <= 0x7E {
						break
					}
				}
				cs := string(seq[:])
				switch cs {
				case "D":
					if pos > 0 { pos -= 1; redraw_line(buf[:], pos) }
				case "C":
					if pos < len(buf) { pos += 1; redraw_line(buf[:], pos) }
				case "A":
					if hist_idx > 0 {
						if hist_idx == len(ed.history) {
							draft = runes_to_string(buf[:], context.temp_allocator)
						}
						hist_idx -= 1
						set_runes_from_string(&buf, ed.history[hist_idx])
						pos = len(buf)
						redraw_line(buf[:], pos)
					}
				case "B":
					if hist_idx < len(ed.history) {
						hist_idx += 1
						if hist_idx == len(ed.history) {
							set_runes_from_string(&buf, draft)
						} else {
							set_runes_from_string(&buf, ed.history[hist_idx])
						}
						pos = len(buf)
						redraw_line(buf[:], pos)
					}
				case "H", "1~", "7~":
					pos = 0
					redraw_line(buf[:], pos)
				case "F", "4~", "8~":
					pos = len(buf)
					redraw_line(buf[:], pos)
				case "3~":
					if pos < len(buf) {
						ordered_remove(&buf, pos)
						redraw_line(buf[:], pos)
					}
				case "1;5D":
					for pos > 0 && buf[pos - 1] == ' ' { pos -= 1 }
					for pos > 0 && buf[pos - 1] != ' ' { pos -= 1 }
					redraw_line(buf[:], pos)
				case "1;5C":
					for pos < len(buf) && buf[pos] == ' ' { pos += 1 }
					for pos < len(buf) && buf[pos] != ' ' { pos += 1 }
					redraw_line(buf[:], pos)
				case "200~":
					read_bracketed_paste(&buf, &pos)
					redraw_line(buf[:], pos)
				}
			} else if nb == 'O' {
				cb, cok, _ := read_byte_timeout(50)
				if cok {
					switch cb {
					case 'D':
						if pos > 0 { pos -= 1; redraw_line(buf[:], pos) }
					case 'C':
						if pos < len(buf) { pos += 1; redraw_line(buf[:], pos) }
					case 'A':
						if hist_idx > 0 {
							if hist_idx == len(ed.history) {
								draft = runes_to_string(buf[:], context.temp_allocator)
							}
							hist_idx -= 1
							set_runes_from_string(&buf, ed.history[hist_idx])
							pos = len(buf)
							redraw_line(buf[:], pos)
						}
					case 'B':
						if hist_idx < len(ed.history) {
							hist_idx += 1
							if hist_idx == len(ed.history) {
								set_runes_from_string(&buf, draft)
							} else {
								set_runes_from_string(&buf, ed.history[hist_idx])
							}
							pos = len(buf)
							redraw_line(buf[:], pos)
						}
					case 'H':
						pos = 0
						redraw_line(buf[:], pos)
					case 'F':
						pos = len(buf)
						redraw_line(buf[:], pos)
					}
				}
			} else if nb == 'b' {
				for pos > 0 && buf[pos - 1] == ' ' { pos -= 1 }
				for pos > 0 && buf[pos - 1] != ' ' { pos -= 1 }
				redraw_line(buf[:], pos)
			} else if nb == 'f' {
				for pos < len(buf) && buf[pos] == ' ' { pos += 1 }
				for pos < len(buf) && buf[pos] != ' ' { pos += 1 }
				redraw_line(buf[:], pos)
			}

		case:
			if b < 0x20 {
				// Unlisted control byte -> ignore
				continue
			}
			r, rok := read_utf8_rune(b)
			if rok && r >= 0x20 && r != 0x7F {
				insert_rune_at(&buf, &pos, r)
				redraw_line(buf[:], pos)
			}
		}
	}
}

@(private="file")
read_plain_line :: proc(allocator := context.allocator) -> (string, Editor_Result) {
	b := strings.builder_make(allocator)
	for {
		ch: [1]byte
		n := posix.read(posix.STDIN_FILENO, &ch[0], 1)
		if n < 0 {
			if posix.errno() == .EINTR {
				if g_interrupted {
					return "", .EOF
				}
				continue
			}
			if strings.builder_len(b) > 0 {
				return strings.to_string(b), .Line
			}
			return "", .EOF
		}
		if n == 0 {
			if strings.builder_len(b) > 0 {
				return strings.to_string(b), .Line
			}
			return "", .EOF
		}
		if ch[0] == '\n' {
			s := strings.to_string(b)
			if len(s) > 0 && s[len(s) - 1] == '\r' {
				s = s[:len(s) - 1]
			}
			return s, .Line
		}
		strings.write_byte(&b, ch[0])
	}
}
