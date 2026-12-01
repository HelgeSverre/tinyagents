module main

import os
import strings

struct TermState {
mut:
	stdin_tty       bool
	stdout_tty      bool
	interactive_tty bool
	use_color       bool
	history         []string
}

fn (mut t TermState) init() {
	t.stdin_tty = C.ta_isatty(0) != 0
	t.stdout_tty = C.ta_isatty(1) != 0
	t.interactive_tty = t.stdin_tty && t.stdout_tty
	has_no_color := 'NO_COLOR' in os.environ()
	t.use_color = t.stdout_tty && !has_no_color && os.getenv('TERM') != 'dumb'
	if t.stdin_tty {
		C.ta_term_save()
	}
}

fn format_status_line(cwd string, agent string, model string, used i64, ctx_win i64) string {
	return '${shorten_home(cwd)} · ${agent} · ${model} · ${format_count(used)}/${format_count(ctx_win)}'
}

fn (t &TermState) print_status_line(s string) {
	if t.use_color {
		out_str('\x1b[90m${s}\x1b[0m\n')
	} else {
		out_str('${s}\n')
	}
}

fn (t &TermState) print_agent_prefix(agent string) {
	if t.use_color {
		col := match agent {
			'explorer' { '\x1b[1;35m' }
			'planner' { '\x1b[1;34m' }
			else { '\x1b[1;36m' }
		}
		out_str('${col}[${agent}]\x1b[0m ')
	} else {
		out_str('[${agent}] ')
	}
}

fn (t &TermState) print_tool_call(name string, arg string) {
	if t.use_color {
		out_str('  \x1b[33m⊙ ${name}(${arg})\x1b[0m\n')
	} else {
		out_str('  ⊙ ${name}(${arg})\n')
	}
}

fn (t &TermState) print_tool_result(sum string, err_style bool) {
	if t.use_color {
		col := if err_style { '\x1b[31m' } else { '\x1b[90m' }
		out_str('${col}    → ${sum}\x1b[0m\n')
	} else {
		out_str('    → ${sum}\n')
	}
}

fn (t &TermState) print_delegate_start(target string, brief string) {
	qb := json_escape_str(brief)
	if t.use_color {
		out_str('  \x1b[35m∘ delegate(${target}, ${qb})\x1b[0m\n')
	} else {
		out_str('  ∘ delegate(${target}, ${qb})\n')
	}
}

fn (t &TermState) print_delegate_end(sum string, err_style bool) {
	if t.use_color {
		col := if err_style { '\x1b[31m' } else { '\x1b[35m' }
		out_str('  ${col}∘ delegate → ${sum}\x1b[0m\n')
	} else {
		out_str('  ∘ delegate → ${sum}\n')
	}
}

fn (t &TermState) print_error_line(msg string) {
	if t.use_color {
		out_str('\x1b[31merror: ${msg}\x1b[0m\n')
	} else {
		out_str('error: ${msg}\n')
	}
}

fn (t &TermState) print_cancelled_line() {
	if t.use_color {
		out_str('\x1b[33m[cancelled]\x1b[0m\n')
	} else {
		out_str('[cancelled]\n')
	}
}

fn (mut t TermState) hist_add(s string) {
	if s.len > 0 && (t.history.len == 0 || t.history[t.history.len - 1] != s) {
		t.history << s
	}
}

fn width_range(cps []rune, from int, to int) int {
	mut w := 0
	for i := from; i < to; i++ {
		w += rune_width(cps[i])
	}
	return w
}

fn read_utf8_rune(b0 int) rune {
	need := if (b0 & 0xe0) == 0xc0 {
		2
	} else if (b0 & 0xf0) == 0xe0 {
		3
	} else if (b0 & 0xf8) == 0xf0 {
		4
	} else {
		1
	}
	mut bytes := []u8{cap: 4}
	bytes << u8(b0)
	for _ in 1 .. need {
		b := C.ta_read_byte_timeout(50)
		if b < 0 {
			break
		}
		bytes << u8(b)
	}
	rs := bytes.bytestr().runes()
	return if rs.len > 0 { rs[0] } else { rune(0xfffd) }
}

fn is_space_rune(r rune) bool {
	return r == ` ` || r == `\t`
}

fn prev_word_pos(cps []rune, pos int) int {
	mut p := pos
	for p > 0 && is_space_rune(cps[p - 1]) {
		p--
	}
	for p > 0 && !is_space_rune(cps[p - 1]) {
		p--
	}
	return p
}

fn next_word_pos(cps []rune, pos int) int {
	mut p := pos
	for p < cps.len && !is_space_rune(cps[p]) {
		p++
	}
	for p < cps.len && is_space_rune(cps[p]) {
		p++
	}
	return p
}

fn (t &TermState) redraw_editor(cps []rune, pos int) {
	cols := C.ta_term_cols()
	pcol := 2
	mut st := 0
	for st < pos && pcol + width_range(cps, st, pos) >= cols {
		st++
	}
	mut en := cps.len
	for en > st && pcol + width_range(cps, st, en) > cols {
		en--
	}
	curcol := pcol + width_range(cps, st, pos)
	mut sb := strings.new_builder(256)
	sb.write_string('\r\x1b[K')
	sb.write_string(if t.use_color { '\x1b[1m>\x1b[0m ' } else { '> ' })
	if en > st {
		sb.write_string(cps[st..en].string())
	}
	sb.write_string('\r')
	if curcol > 0 {
		sb.write_string('\x1b[${curcol}C')
	}
	out_str(sb.str())
}

fn (mut t TermState) prompt_read_tty(status_line string) ?string {
	mut cps := []rune{}
	mut pos := 0
	mut hidx := t.history.len
	mut draft := ''

	C.ta_term_raw()
	out_str('\x1b[?2004h')
	t.redraw_editor(cps, pos)

	for {
		b := C.ta_read_byte_timeout(-1)
		if b == -1 {
			out_str('\x1b[?2004l')
			C.ta_term_restore()
			return none
		}
		if b == -3 {
			C.ta_sigint_clear()
			continue
		}
		if b == 13 || b == 10 {
			out_str('\x1b[?2004l')
			txt := cps.string()
			prompt := if t.use_color { '\x1b[1m>\x1b[0m ' } else { '> ' }
			out_str('\r\x1b[K${prompt}${txt}\r\n')
			C.ta_term_restore()
			return txt
		}
		if b == 3 {
			pos = cps.len
			t.redraw_editor(cps, pos)
			out_str('^C\r\n')
			cps = []
			pos = 0
			draft = ''
			hidx = t.history.len
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 4 {
			if cps.len == 0 {
				out_str('\x1b[?2004l\r\n')
				C.ta_term_restore()
				return none
			}
			if pos < cps.len {
				cps.delete(pos)
			}
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 12 {
			out_str('\x1b[2J\x1b[H')
			C.ta_term_restore()
			t.print_status_line(status_line)
			C.ta_term_raw()
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 127 || b == 8 {
			if pos > 0 {
				pos--
				cps.delete(pos)
			}
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 1 {
			pos = 0
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 5 {
			pos = cps.len
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 2 {
			if pos > 0 {
				pos--
			}
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 6 {
			if pos < cps.len {
				pos++
			}
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 11 {
			cps = cps[..pos].clone()
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 21 {
			cps = cps[pos..].clone()
			pos = 0
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 23 {
			target := prev_word_pos(cps, pos)
			if target < pos {
				cps.delete_many(target, pos - target)
				pos = target
			}
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 16 {
			if hidx > 0 {
				if hidx == t.history.len {
					draft = cps.string()
				}
				hidx--
				cps = t.history[hidx].runes()
				pos = cps.len
			}
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 14 {
			if hidx < t.history.len {
				hidx++
				s := if hidx == t.history.len { draft } else { t.history[hidx] }
				cps = s.runes()
				pos = cps.len
			}
			t.redraw_editor(cps, pos)
			continue
		}
		if b == 27 {
			b1 := C.ta_read_byte_timeout(50)
			if b1 < 0 {
				continue
			}
			if b1 == `[` {
				mut seq := []u8{}
				for {
					bc := C.ta_read_byte_timeout(50)
					if bc < 0 {
						break
					}
					seq << u8(bc)
					if bc >= 0x40 && bc <= 0x7e {
						break
					}
				}
				ss := seq.bytestr()
				match ss {
					'D' {
						if pos > 0 {
							pos--
						}
					}
					'C' {
						if pos < cps.len {
							pos++
						}
					}
					'A' {
						if hidx > 0 {
							if hidx == t.history.len {
								draft = cps.string()
							}
							hidx--
							cps = t.history[hidx].runes()
							pos = cps.len
						}
					}
					'B' {
						if hidx < t.history.len {
							hidx++
							s := if hidx == t.history.len { draft } else { t.history[hidx] }
							cps = s.runes()
							pos = cps.len
						}
					}
					'H', '1~', '7~' {
						pos = 0
					}
					'F', '4~', '8~' {
						pos = cps.len
					}
					'3~' {
						if pos < cps.len {
							cps.delete(pos)
						}
					}
					'1;5D' {
						pos = prev_word_pos(cps, pos)
					}
					'1;5C' {
						pos = next_word_pos(cps, pos)
					}
					'200~' {
						mut prev_cr := false
						for {
							pb := C.ta_read_byte_timeout(5000)
							if pb < 0 {
								break
							}
							if pb == 27 {
								prev_cr = false
								pb1 := C.ta_read_byte_timeout(50)
								if pb1 == `[` {
									mut pseq := []u8{}
									for {
										pbc := C.ta_read_byte_timeout(50)
										if pbc < 0 {
											break
										}
										pseq << u8(pbc)
										if pbc >= 0x40 && pbc <= 0x7e {
											break
										}
									}
									if pseq.bytestr() == '201~' {
										break
									}
								}
							} else if pb == 13 {
								cps.insert(pos, ` `)
								pos++
								prev_cr = true
							} else if pb == 10 {
								if !prev_cr {
									cps.insert(pos, ` `)
									pos++
								}
								prev_cr = false
							} else if pb == 9 {
								cps.insert(pos, ` `)
								pos++
								prev_cr = false
							} else if pb < 128 {
								prev_cr = false
								if pb >= 32 && pb != 127 {
									cps.insert(pos, rune(pb))
									pos++
								}
							} else {
								prev_cr = false
								cps.insert(pos, read_utf8_rune(pb))
								pos++
							}
						}
					}
					else {}
				}
			} else if b1 == `O` {
				b2 := C.ta_read_byte_timeout(50)
				match rune(b2) {
					`D` {
						if pos > 0 {
							pos--
						}
					}
					`C` {
						if pos < cps.len {
							pos++
						}
					}
					`A` {
						if hidx > 0 {
							if hidx == t.history.len {
								draft = cps.string()
							}
							hidx--
							cps = t.history[hidx].runes()
							pos = cps.len
						}
					}
					`B` {
						if hidx < t.history.len {
							hidx++
							s := if hidx == t.history.len { draft } else { t.history[hidx] }
							cps = s.runes()
							pos = cps.len
						}
					}
					`H` {
						pos = 0
					}
					`F` {
						pos = cps.len
					}
					else {}
				}
			} else if b1 == `b` || b1 == `B` {
				pos = prev_word_pos(cps, pos)
			} else if b1 == `f` || b1 == `F` {
				pos = next_word_pos(cps, pos)
			} else if b1 == 127 || b1 == 8 {
				target := prev_word_pos(cps, pos)
				if target < pos {
					cps.delete_many(target, pos - target)
					pos = target
				}
			}
			t.redraw_editor(cps, pos)
			continue
		}
		if b >= 32 && b < 127 {
			cps.insert(pos, rune(b))
			pos++
			t.redraw_editor(cps, pos)
		} else if b >= 128 {
			cps.insert(pos, read_utf8_rune(b))
			pos++
			t.redraw_editor(cps, pos)
		}
	}
	return none
}

fn prompt_read_plain() ?string {
	mut bytes := []u8{}
	for {
		b := C.ta_read_byte_timeout(-1)
		if b < 0 {
			return if bytes.len > 0 { bytes.bytestr() } else { none }
		}
		if b == 10 {
			return bytes.bytestr()
		}
		if b != 13 {
			bytes << u8(b)
		}
	}
	return none
}

fn (mut t TermState) prompt_read_line(status_line string) ?string {
	if t.interactive_tty {
		return t.prompt_read_tty(status_line)
	}
	return prompt_read_plain()
}
