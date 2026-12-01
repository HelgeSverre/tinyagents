module main

import os
import strings
import x.json2

struct ToolDef {
	name   string
	desc   string
	params string
}

const tool_catalog = [
	ToolDef{'bash', 'Run a bash command and return merged stdout/stderr and exit code.', '{"type":"object","properties":{"command":{"type":"string"},"timeout_s":{"type":"integer"}},"required":["command"]}'},
	ToolDef{'grep', 'Search files for a regex pattern using ripgrep (or grep -R fallback).', '{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string"},"case_insensitive":{"type":"boolean"}},"required":["pattern"]}'},
	ToolDef{'read', 'Read a UTF-8 text file, optionally slicing by 1-based offset and limit.', '{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer"},"limit":{"type":"integer"}},"required":["path"]}'},
	ToolDef{'write', 'Create or overwrite a file with UTF-8 content, creating parent directories.', '{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}'},
	ToolDef{'read_history', 'Inspect earlier session history entries omitted from the active context window.', '{"type":"object","properties":{"offset":{"type":"integer"},"limit":{"type":"integer"},"role":{"type":"string"},"tool":{"type":"string"},"expand_index":{"type":"integer"}}}'},
	ToolDef{'task_create', 'Create a new task list with a title and items.', '{"type":"object","properties":{"title":{"type":"string"},"items":{"type":"array","items":{"type":"string"}}},"required":["title","items"]}'},
	ToolDef{'task_list', 'List tasks in the active task list.', '{"type":"object","properties":{"status":{"type":"string","enum":["pending","in_progress","done"]}}}'},
	ToolDef{'task_update', 'Update a task item\'s status or text.', '{"type":"object","properties":{"id":{"type":"string"},"status":{"type":"string","enum":["pending","in_progress","done"]},"text":{"type":"string"}},"required":["id"]}'},
	ToolDef{'delegate', 'Delegate a focused subtask to another agent (explorer or planner).', '{"type":"object","properties":{"agent":{"type":"string","enum":["explorer","planner","coder"]},"brief":{"type":"string"}},"required":["agent","brief"]}'},
]

fn tool_allowed(agent string, name string) bool {
	return match agent {
		'coder' {
			name in ['bash', 'grep', 'read', 'write', 'read_history', 'task_create', 'task_list',
				'task_update', 'delegate']
		}
		'planner' {
			name in ['grep', 'read', 'read_history', 'task_create', 'task_list', 'task_update',
				'delegate']
		}
		'explorer' {
			name in ['grep', 'read', 'read_history']
		}
		else {
			false
		}
	}
}

fn format_tools_markdown(agent string) string {
	mut sb := strings.new_builder(512)
	for t in tool_catalog {
		if tool_allowed(agent, t.name) {
			sb.write_string('- `${t.name}`: ${t.desc}\n')
		}
	}
	return sb.str()
}

fn openai_tools_json(agent string) []json2.Any {
	mut arr := []json2.Any{}
	for t in tool_catalog {
		if !tool_allowed(agent, t.name) {
			continue
		}
		pnode := j_parse(t.params) or { json2.Any(map[string]json2.Any{}) }
		mut fnobj := map[string]json2.Any{}
		fnobj['name'] = json2.Any(t.name)
		fnobj['description'] = json2.Any(t.desc)
		fnobj['parameters'] = pnode
		mut wrap := map[string]json2.Any{}
		wrap['type'] = json2.Any('function')
		wrap['function'] = json2.Any(fnobj)
		arr << json2.Any(wrap)
	}
	return arr
}

fn anthropic_tools_json(agent string) []json2.Any {
	mut arr := []json2.Any{}
	for t in tool_catalog {
		if !tool_allowed(agent, t.name) {
			continue
		}
		pnode := j_parse(t.params) or { json2.Any(map[string]json2.Any{}) }
		mut obj := map[string]json2.Any{}
		obj['name'] = json2.Any(t.name)
		obj['description'] = json2.Any(t.desc)
		obj['input_schema'] = pnode
		arr << json2.Any(obj)
	}
	return arr
}

struct SubprocResult {
	out       string
	exit_code int
	timed_out bool
	cancelled bool
}

fn run_bash_cmd(cmd string, timeout_s int) SubprocResult {
	mut fd := -1
	pid := C.ta_spawn_bash(cmd.str, &fd)
	if pid <= 0 {
		return SubprocResult{
			out: 'failed to spawn bash'
			exit_code: 127
		}
	}
	C.ta_set_active_child(pid)
	deadline := C.ta_now_ms() + i64(timeout_s) * 1000
	mut out := []u8{}
	mut chunk := [4096]u8{}
	mut timed_out := false
	mut cancelled := false
	for {
		if C.ta_sigint_flag() != 0 {
			cancelled = true
			C.ta_kill_pgrp(pid, 500)
			break
		}
		if timeout_s > 0 && C.ta_now_ms() >= deadline {
			timed_out = true
			C.ta_kill_pgrp(pid, 2000)
			break
		}
		n := C.ta_poll_read(fd, &chunk[0], 4096, 50)
		if n == -2 || n == -1 {
			continue
		}
		if n == 0 {
			break
		}
		for i := 0; i < n; i++ {
			out << chunk[i]
		}
	}
	C.ta_set_active_child(0)
	C.ta_close_fd(fd)
	code := if timed_out || cancelled { 0 } else { C.ta_waitpid(pid) }
	return SubprocResult{
		out: out.bytestr()
		exit_code: code
		timed_out: timed_out
		cancelled: cancelled
	}
}

fn detect_git_branch() (string, bool) {
	r := run_bash_cmd('git rev-parse --abbrev-ref HEAD 2>/dev/null', 5)
	if !r.timed_out && !r.cancelled && r.exit_code == 0 {
		tr := r.out.trim_space()
		if tr.len > 0 {
			return tr, true
		}
	}
	return '', false
}

fn truncate_output(s string) (string, bool, int) {
	orig := s.len
	mut trunc := false
	mut s1 := s
	if orig > 102400 {
		s1 = s[..102400]
		trunc = true
	}
	mut lines := 0
	mut cut := s1.len
	for i, b in s1 {
		if b == `\n` {
			lines++
			if lines == 2000 {
				cut = i + 1
				if cut < s1.len {
					trunc = true
				}
				break
			}
		}
	}
	body := s1[..cut]
	if trunc {
		return '${body}\n[output truncated: ${orig} bytes total]', true, orig
	}
	return body, false, orig
}

fn sh_quote(s string) string {
	return "'" + s.replace("'", "'\\''") + "'"
}

// Task store
struct TaskItem {
mut:
	id     string
	status string
	text   string
}

struct TaskStore {
mut:
	exists bool
	title  string
	items  []TaskItem
}

fn (ts &TaskStore) render_md(filter_st string) string {
	if !ts.exists {
		return ''
	}
	mut sb := strings.new_builder(256)
	sb.write_string('# ${ts.title}\n')
	for it in ts.items {
		if filter_st.len == 0 || it.status == filter_st {
			box := match it.status {
				'in_progress' { '[~]' }
				'done' { '[x]' }
				else { '[ ]' }
			}
			sb.write_string('- ${box} ${it.id} ${it.text}\n')
		}
	}
	return sb.str()
}

fn (ts &TaskStore) archive(sess_path string) {
	if !ts.exists || sess_path.len <= 6 {
		return
	}
	sdir := sess_path[..sess_path.len - 6]
	apath := '${sdir}/archive/tasks-${generate_ulid()}.json'
	ensure_parent_dir(apath)
	mut jitems := []json2.Any{}
	for it in ts.items {
		mut m := map[string]json2.Any{}
		m['id'] = json2.Any(it.id)
		m['status'] = json2.Any(it.status)
		m['text'] = json2.Any(it.text)
		jitems << json2.Any(m)
	}
	mut root := map[string]json2.Any{}
	root['title'] = json2.Any(ts.title)
	root['items'] = json2.Any(jitems)
	write_file_mode(apath, json2.encode(json2.Any(root)), 0o600)
}

struct ToolResult {
	content        string
	is_error       bool
	truncated      bool
	original_bytes int
	hint           string
	cancelled      bool
}

fn format_tool_arg_summary(name string, input map[string]json2.Any) string {
	raw := match name {
		'bash' {
			j_get_str(input, 'command')
		}
		'read', 'write' {
			j_get_str(input, 'path')
		}
		'grep' {
			pat := j_get_str(input, 'pattern')
			p := j_get_str(input, 'path')
			if p.len > 0 { '${pat} in ${p}' } else { pat }
		}
		'read_history' {
			if _ := j_get(input, 'expand_index') {
				'expand ${j_get_int(input, 'expand_index', 0)}'
			} else {
				off := j_get_int(input, 'offset', 0)
				mut lim := j_get_int(input, 'limit', 20)
				if lim <= 0 {
					lim = 20
				}
				'${off}+${lim}'
			}
		}
		'task_create' {
			j_get_str(input, 'title')
		}
		'task_update' {
			id := j_get_str(input, 'id')
			st := j_get_str(input, 'status')
			if st.len > 0 { '${id} ${st}' } else { '${id} text' }
		}
		else {
			''
		}
	}
	return truncate_chars(raw, 80, true)
}

fn format_tool_result_summary(name string, content string, is_err bool, hint string) (string, bool) {
	if content == '[cancelled by user]' {
		return 'cancelled', false
	}
	if hint.len > 0 {
		return hint, false
	}
	if is_err {
		return 'error: ${first_line_trunc(content, 80)}', true
	}
	return match name {
		'bash' {
			if content.starts_with('killed after ') {
				first_line_trunc(content, 80), false
			} else if content.starts_with('exit=') {
				'${content.trim_space()} · 0 lines', false
			} else {
				idx := content.last_index('\nexit=') or { -1 }
				if idx >= 0 {
					ex := content[idx + 1..].trim_space()
					body := content[..idx] + '\n'
					'${ex} · ${count_lines_spec(body)} lines', false
				} else {
					'exit=0 · ${count_lines_spec(content)} lines', false
				}
			}
		}
		'read' {
			'${count_lines_spec(content)} lines', false
		}
		'write' {
			mut nb := content.len
			if v := j_parse(content) {
				nb = int(j_get_int(j_as_map(v), 'bytes_written', i64(content.len)))
			}
			'${nb} bytes', false
		}
		'grep' {
			if content.trim_space().len == 0 {
				'no matches', false
			} else {
				'${count_lines_spec(content)} matches', false
			}
		}
		'read_history' {
			if content.trim_space().starts_with('{') {
				'1 entries', false
			} else {
				'${count_lines_spec(content)} entries', false
			}
		}
		else {
			'ok', false
		}
	}
}

fn dispatch_tool(agent string, name string, input map[string]json2.Any, sess &SessionState, mut tasks TaskStore) ToolResult {
	if !tool_allowed(agent, name) {
		return ToolResult{
			content: 'unknown or disallowed tool: ${name}'
			is_error: true
		}
	}
	match name {
		'bash' {
			cmd := j_get_str(input, 'command')
			if cmd.len == 0 {
				return ToolResult{
					content: 'missing required parameter: command'
					is_error: true
				}
			}
			mut tos := int(j_get_int(input, 'timeout_s', 120))
			if tos <= 0 {
				tos = 120
			}
			r := run_bash_cmd(cmd, tos)
			if r.cancelled {
				return ToolResult{
					content: '[cancelled by user]'
					is_error: true
					original_bytes: 19
					hint: 'cancelled'
					cancelled: true
				}
			}
			if r.timed_out {
				m := 'killed after ${tos}s timeout'
				return ToolResult{
					content: m
					is_error: true
					hint: m
				}
			}
			lines := count_lines_spec(r.out)
			body, trunc, orig := truncate_output(r.out)
			content := if body.len == 0 {
				'exit=${r.exit_code}'
			} else if body.ends_with('\n') {
				'${body}exit=${r.exit_code}'
			} else {
				'${body}\nexit=${r.exit_code}'
			}
			return ToolResult{
				content: content
				is_error: false
				truncated: trunc
				original_bytes: orig
				hint: 'exit=${r.exit_code} · ${lines} lines'
			}
		}
		'grep' {
			pat := j_get_str(input, 'pattern')
			if pat.len == 0 {
				return ToolResult{
					content: 'missing required parameter: pattern'
					is_error: true
				}
			}
			p := j_get_str(input, 'path')
			g := j_get_str(input, 'glob')
			ci := j_get_bool(input, 'case_insensitive', false)
			mut cmd := 'if command -v rg >/dev/null 2>&1; then rg --line-number --no-heading --color=never'
			if ci {
				cmd += ' -i'
			}
			if g.len > 0 {
				cmd += ' -g ${sh_quote(g)}'
			}
			cmd += ' -- ${sh_quote(pat)}'
			if p.len > 0 {
				cmd += ' ${sh_quote(p)}'
			}
			cmd += '; else grep -Rn --color=never'
			if ci {
				cmd += ' -i'
			}
			if g.len > 0 {
				cmd += ' --include=${sh_quote(g)}'
			}
			cmd += ' -e ${sh_quote(pat)} ' + if p.len > 0 { sh_quote(p) } else { '.' } + '; fi'
			r := run_bash_cmd(cmd, 60)
			if r.cancelled {
				return ToolResult{
					content: '[cancelled by user]'
					is_error: true
					original_bytes: 19
					hint: 'cancelled'
					cancelled: true
				}
			}
			if r.timed_out {
				return ToolResult{
					content: 'grep timed out'
					is_error: true
				}
			}
			if r.exit_code >= 2 {
				tr := r.out.trim_space()
				return ToolResult{
					content: if tr.len > 0 { tr } else { 'grep failed' }
					is_error: true
				}
			}
			body, trunc, orig := truncate_output(r.out)
			return ToolResult{
				content: body
				truncated: trunc
				original_bytes: orig
			}
		}
		'read' {
			p := j_get_str(input, 'path')
			if p.len == 0 {
				return ToolResult{
					content: 'missing required parameter: path'
					is_error: true
				}
			}
			raw := os.read_bytes(p) or {
				return ToolResult{
					content: 'cannot read file: ${p}'
					is_error: true
				}
			}
			checklen := if raw.len < 8192 { raw.len } else { 8192 }
			for i := 0; i < checklen; i++ {
				if raw[i] == 0 {
					return ToolResult{
						content: 'binary file'
						is_error: true
					}
				}
			}
			text := raw.bytestr()
			mut off1 := int(j_get_int(input, 'offset', 1))
			if off1 < 1 {
				off1 = 1
			}
			lim := int(j_get_int(input, 'limit', 0))
			mut sb := strings.new_builder(4096)
			mut curline := 1
			mut emitted := 0
			mut pos := 0
			for pos < text.len {
				nl := text.index_after('\n', pos) or { -1 }
				endpos := if nl >= 0 { nl + 1 } else { text.len }
				if curline >= off1 {
					if lim > 0 && emitted >= lim {
						break
					}
					sb.write_string(text[pos..endpos])
					emitted++
				}
				pos = endpos
				curline++
			}
			body, trunc, orig := truncate_output(sb.str())
			return ToolResult{
				content: body
				truncated: trunc
				original_bytes: orig
			}
		}
		'write' {
			p := j_get_str(input, 'path')
			if p.len == 0 {
				return ToolResult{
					content: 'missing required parameter: path'
					is_error: true
				}
			}
			cv := j_get(input, 'content') or {
				return ToolResult{
					content: 'missing required parameter: content'
					is_error: true
				}
			}
			content := match cv {
				string { cv }
				else {
					return ToolResult{
						content: 'missing required parameter: content'
						is_error: true
					}
				}
			}
			ensure_parent_dir(p)
			if !write_file_mode(p, content, 0o644) {
				return ToolResult{
					content: 'failed to write file: ${p}'
					is_error: true
				}
			}
			mut resp := map[string]json2.Any{}
			resp['path'] = json2.Any(p)
			resp['bytes_written'] = json2.Any(content.len)
			return ToolResult{
				content: json2.encode(json2.Any(resp))
				original_bytes: content.len
			}
		}
		'read_history' {
			if _ := j_get(input, 'expand_index') {
				ei := int(j_get_int(input, 'expand_index', -1))
				if ei < 0 || ei >= sess.entries.len {
					return ToolResult{
						content: 'index out of range'
						is_error: true
					}
				}
				s := json2.encode(json2.Any(sess.entries[ei]))
				return ToolResult{
					content: s
					original_bytes: s.len
				}
			}
			mut off := int(j_get_int(input, 'offset', 0))
			if off < 0 {
				off = 0
			}
			mut lim := int(j_get_int(input, 'limit', 20))
			if lim <= 0 {
				lim = 20
			}
			frole := j_get_str(input, 'role')
			ftool := j_get_str(input, 'tool')
			mut lines := []string{}
			mut matched := 0
			for i, e in sess.entries {
				if (frole.len == 0 || j_get_str(e, 'role') == frole)
					&& (ftool.len == 0 || j_get_str(e, 'name') == ftool) {
					if matched >= off && lines.len < lim {
						mut hdr := '[${i}] ${j_get_str(e, 'type')}'
						if j_get_str(e, 'role').len > 0 {
							hdr += '/${j_get_str(e, 'role')}'
						}
						if j_get_str(e, 'name').len > 0 {
							hdr += '(${j_get_str(e, 'name')})'
						}
						lines << '${hdr}: ${truncate_chars(json2.encode(json2.Any(e)), 120, true)}'
					}
					matched++
				}
			}
			res := lines.join('\n')
			return ToolResult{
				content: res
				original_bytes: res.len
			}
		}
		'task_create' {
			title := j_get_str(input, 'title')
			iv := j_get(input, 'items') or {
				return ToolResult{
					content: 'missing required parameters: title, items'
					is_error: true
				}
			}
			items_arr := j_as_arr(iv)
			if title.len == 0 {
				return ToolResult{
					content: 'missing required parameters: title, items'
					is_error: true
				}
			}
			tasks.archive(sess.path)
			tasks.exists = true
			tasks.title = title
			tasks.items = []
			for i, it in items_arr {
				txt := match it {
					string { it }
					else { it.str() }
				}
				tasks.items << TaskItem{
					id: 't${i + 1}'
					status: 'pending'
					text: txt
				}
			}
			md := tasks.render_md('')
			return ToolResult{
				content: md
				original_bytes: md.len
			}
		}
		'task_list' {
			if !tasks.exists {
				return ToolResult{
					content: 'no active task list'
				}
			}
			md := tasks.render_md(j_get_str(input, 'status'))
			return ToolResult{
				content: md
				original_bytes: md.len
			}
		}
		'task_update' {
			if !tasks.exists {
				return ToolResult{
					content: 'no active task list'
					is_error: true
				}
			}
			id := j_get_str(input, 'id')
			if id.len == 0 {
				return ToolResult{
					content: 'missing required parameter: id'
					is_error: true
				}
			}
			st := j_get_str(input, 'status')
			txt := j_get_str(input, 'text')
			mut idx := -1
			for i, it in tasks.items {
				if it.id == id {
					idx = i
					break
				}
			}
			if idx < 0 {
				return ToolResult{
					content: 'unknown task id: ${id}'
					is_error: true
				}
			}
			if st.len > 0 {
				tasks.items[idx].status = st
			}
			if txt.len > 0 {
				tasks.items[idx].text = txt
			}
			md := tasks.render_md('')
			return ToolResult{
				content: md
				original_bytes: md.len
			}
		}
		else {
			return ToolResult{
				content: 'unknown tool: ${name}'
				is_error: true
			}
		}
	}
}

fn replay_transcript(sess &SessionState, term &TermState) {
	mut tnames := map[string]string{}
	for e in sess.entries {
		typ := j_get_str(e, 'type')
		if typ == 'message' {
			role := j_get_str(e, 'role')
			ag := j_get_str(e, 'agent')
			cv := j_get(e, 'content') or { continue }
			blocks := j_as_arr(cv)
			if role == 'user' && ag == sess.agent {
				mut txt := ''
				for b in blocks {
					bm := j_as_map(b)
					if j_get_str(bm, 'type') == 'text' {
						txt += j_get_str(bm, 'text')
					}
				}
				p := if term.use_color { '\x1b[1m>\x1b[0m ' } else { '> ' }
				out_str('${p}${txt}\n')
			} else if role == 'assistant' {
				mut txt := ''
				for b in blocks {
					bm := j_as_map(b)
					if j_get_str(bm, 'type') == 'text' {
						txt += j_get_str(bm, 'text')
					}
				}
				if txt.len > 0 {
					term.print_agent_prefix(if ag.len > 0 { ag } else { sess.agent })
					out_str('${txt}\n')
				}
			}
		} else if typ == 'tool_use' {
			nm := j_get_str(e, 'name')
			tnames[j_get_str(e, 'call_id')] = nm
			if nm != 'delegate' {
				inp := if iv := j_get(e, 'input') { j_as_map(iv) } else { map[string]json2.Any{} }
				term.print_tool_call(nm, format_tool_arg_summary(nm, inp))
			}
		} else if typ == 'tool_result' {
			cid := j_get_str(e, 'call_id')
			nm := tnames[cid] or { '' }
			if nm != 'delegate' {
				sum, errs := format_tool_result_summary(nm, j_get_str(e, 'content'), j_get_bool(e,
					'is_error', false), '')
				term.print_tool_result(sum, errs)
			}
		}
	}
}
