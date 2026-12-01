module main

#flag @VMODROOT/src/posix_shim.c

fn C.ta_isatty(fd int) int
fn C.ta_term_save() int
fn C.ta_term_restore()
fn C.ta_term_raw()
fn C.ta_term_cooked_turn()
fn C.ta_term_cols() int
fn C.ta_install_signals()
fn C.ta_sigint_flag() int
fn C.ta_sigint_clear()
fn C.ta_set_active_child(pid int)
fn C.ta_kill_pgrp(pid int, grace_ms int)
fn C.ta_read_byte_timeout(timeout_ms int) int
fn C.ta_write_fd(fd int, buf &u8, len int) int
fn C.ta_now_ms() i64
fn C.ta_now_rfc3339(buf &char, cap int) int
fn C.ta_today_iso(buf &char, cap int) int
fn C.ta_random_bytes(buf &u8, len int)
fn C.ta_mkdir_p_0700(path &char) int
fn C.ta_write_file_mode(path &char, data &u8, len int, mode int) int
fn C.ta_append_file_0600(path &char, data &u8, len int) int
fn C.ta_list_jsonl_desc(dir &char) &char
fn C.ta_mktemp_0600(buf &char, cap int) int
fn C.ta_spawn_bash(cmd &char, out_fd &int) int
fn C.ta_spawn_curl(out_in &int, out_out &int, out_err &int) int
fn C.ta_poll_read(fd int, buf &u8, cap int, timeout_ms int) int
fn C.ta_close_fd(fd int)
fn C.ta_waitpid(pid int) int

fn out_str(s string) {
	if s.len > 0 {
		C.ta_write_fd(1, s.str, s.len)
	}
}

fn err_str(s string) {
	if s.len > 0 {
		C.ta_write_fd(2, s.str, s.len)
	}
}

fn now_rfc3339() string {
	mut buf := [64]char{}
	n := C.ta_now_rfc3339(&buf[0], 64)
	return unsafe { tos(&u8(&buf[0]), n).clone() }
}

fn today_iso() string {
	mut buf := [32]char{}
	n := C.ta_today_iso(&buf[0], 32)
	return unsafe { tos(&u8(&buf[0]), n).clone() }
}

fn mktemp_0600() string {
	mut buf := [512]char{}
	n := C.ta_mktemp_0600(&buf[0], 512)
	if n <= 0 {
		return ''
	}
	return unsafe { tos(&u8(&buf[0]), n).clone() }
}

fn list_jsonl_desc(dir string) []string {
	raw := C.ta_list_jsonl_desc(dir.str)
	if raw == unsafe { nil } {
		return []
	}
	s := unsafe { cstring_to_vstring(raw) }
	unsafe { C.free(raw) }
	mut res := []string{}
	for line in s.split('\n') {
		if line.len > 0 {
			res << line
		}
	}
	return res
}

fn write_file_mode(path string, data string, mode int) bool {
	return C.ta_write_file_mode(path.str, data.str, data.len, mode) == 0
}

fn append_file_0600(path string, data string) bool {
	return C.ta_append_file_0600(path.str, data.str, data.len) == 0
}
