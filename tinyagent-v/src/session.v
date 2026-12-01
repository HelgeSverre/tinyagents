module main

import os
import x.json2

struct SessionState {
mut:
	id         string
	path       string
	cwd        string
	branch     string
	has_branch bool
	agent      string
	model      string
	created    bool
	entries    []map[string]json2.Any
}

struct CanonMsg {
mut:
	role   string
	blocks []json2.Any
	eidx   int
}

fn sessions_dir() string {
	return '${get_home_dir()}/.tinyagent/sessions'
}

fn (mut s SessionState) init_new(cwd string, branch string, has_branch bool, agent string, model string) {
	s.id = generate_ulid()
	s.path = '${sessions_dir()}/${s.id}.jsonl'
	s.cwd = cwd
	s.branch = branch
	s.has_branch = has_branch
	s.agent = agent
	s.model = model
	s.created = false
	s.entries = []
}

fn (mut s SessionState) write_start() {
	mut entry := map[string]json2.Any{}
	entry['type'] = json2.Any('session_start')
	entry['id'] = json2.Any(generate_ulid())
	entry['ts'] = json2.Any(now_rfc3339())
	entry['cwd'] = json2.Any(s.cwd)
	entry['git_branch'] = if s.has_branch { json2.Any(s.branch) } else { json2.Any(json2.null) }
	entry['agent'] = json2.Any(s.agent)
	entry['model'] = json2.Any(s.model)
	line := json2.encode(json2.Any(entry)) + '\n'
	ensure_parent_dir(s.path)
	append_file_0600(s.path, line)
	s.entries << entry
	s.created = true
}

fn (mut s SessionState) append(mut entry map[string]json2.Any) {
	if !s.created {
		s.write_start()
	}
	entry['id'] = json2.Any(generate_ulid())
	entry['ts'] = json2.Any(now_rfc3339())
	line := json2.encode(json2.Any(entry)) + '\n'
	append_file_0600(s.path, line)
	mut copy := map[string]json2.Any{}
	for k, v in entry {
		copy[k] = v
	}
	s.entries << copy
}

fn (mut s SessionState) load(spec string) bool {
	dir := sessions_dir()
	files := list_jsonl_desc(dir)
	mut found := ''
	for f in files {
		stem := f[..f.len - 6]
		if spec == 'last' || stem == spec || stem.starts_with(spec) {
			found = '${dir}/${f}'
			s.id = stem
			break
		}
	}
	if found.len == 0 {
		return false
	}
	raw := os.read_file(found) or { return false }
	s.path = found
	s.cwd = ''
	s.branch = ''
	s.has_branch = false
	s.agent = 'coder'
	s.model = 'gpt-6-luna'
	s.entries = []
	for line in raw.split('\n') {
		tr := line.trim_space()
		if tr.len == 0 {
			continue
		}
		v := j_parse(tr) or { continue }
		m := j_as_map(v)
		if m.len == 0 {
			continue
		}
		s.entries << m
		if j_get_str(m, 'type') == 'session_start' {
			s.cwd = j_get_str(m, 'cwd')
			br := j_get_str(m, 'git_branch')
			if br.len > 0 {
				s.branch = br
				s.has_branch = true
			}
			ag := j_get_str(m, 'agent')
			if ag.len > 0 {
				s.agent = ag
			}
			md := j_get_str(m, 'model')
			if md.len > 0 {
				s.model = md
			}
		}
	}
	s.created = true
	return true
}

fn (s &SessionState) last_used_tokens(agent string) i64 {
	for i := s.entries.len - 1; i >= 0; i-- {
		e := &s.entries[i]
		if j_get_str(*e, 'type') == 'message' && j_get_str(*e, 'role') == 'assistant'
			&& j_get_str(*e, 'agent') == agent {
			if uv := j_get(*e, 'usage') {
				u := j_as_map(uv)
				if u.len > 0 {
					return j_get_int(u, 'in', 0) + j_get_int(u, 'out', 0)
						+ j_get_int(u, 'cache_read', 0)
				}
			}
		}
	}
	return 0
}

fn blocks_has_type(blocks []json2.Any, typ string) bool {
	for b in blocks {
		if j_get_str(j_as_map(b), 'type') == typ {
			return true
		}
	}
	return false
}

fn (s &SessionState) build_request(agent string, ctx_window i64) ([]CanonMsg, string) {
	mut raw_msgs := []CanonMsg{}
	for idx, e in s.entries {
		if j_get_str(e, 'agent') != agent {
			continue
		}
		typ := j_get_str(e, 'type')
		if typ == 'message' {
			cv := j_get(e, 'content') or { continue }
			mut kept := []json2.Any{}
			for b in j_as_arr(cv) {
				bm := j_as_map(b)
				if j_get_str(bm, 'type') != 'text' || j_get_str(bm, 'text').len > 0 {
					kept << b
				}
			}
			if kept.len > 0 {
				raw_msgs << CanonMsg{
					role: j_get_str(e, 'role')
					blocks: kept
					eidx: idx
				}
			}
		} else if typ == 'tool_result' {
			mut blk := map[string]json2.Any{}
			blk['type'] = json2.Any('tool_result')
			blk['tool_use_id'] = json2.Any(j_get_str(e, 'call_id'))
			blk['content'] = json2.Any(j_get_str(e, 'content'))
			blk['is_error'] = json2.Any(j_get_bool(e, 'is_error', false))
			raw_msgs << CanonMsg{
				role: 'user'
				blocks: [json2.Any(blk)]
				eidx: idx
			}
		}
	}

	budget := (ctx_window * 30) / 100
	mut used := i64(0)
	mut keep_from := raw_msgs.len
	for i := raw_msgs.len - 1; i >= 0; i-- {
		est := i64(json2.encode(json2.Any(raw_msgs[i].blocks)).len / 4 + 16)
		if i == raw_msgs.len - 1 || used + est <= budget {
			used += est
			keep_from = i
		} else {
			break
		}
	}

	for keep_from < raw_msgs.len && raw_msgs[keep_from].role != 'user' {
		keep_from++
	}

	hist_manifest := if keep_from > 0 {
		'Earlier turns in this session were omitted from the active window. Use `read_history` to inspect them (indices 0..${raw_msgs[keep_from - 1].eidx}).'
	} else {
		''
	}

	// Merge consecutive user tool_result messages
	mut merged := []CanonMsg{}
	for j := keep_from; j < raw_msgs.len; j++ {
		m := raw_msgs[j]
		if merged.len > 0 && m.role == 'user' && merged[merged.len - 1].role == 'user'
			&& blocks_has_type(m.blocks, 'tool_result')
			&& blocks_has_type(merged[merged.len - 1].blocks, 'tool_result') {
			merged[merged.len - 1].blocks << m.blocks
		} else {
			merged << CanonMsg{
				role: m.role
				blocks: m.blocks.clone()
				eidx: m.eidx
			}
		}
	}

	// Rule 2: drop orphan tool_result blocks
	mut after_r2 := []CanonMsg{}
	for m in merged {
		if m.role == 'user' && blocks_has_type(m.blocks, 'tool_result') {
			mut valid := map[string]bool{}
			if after_r2.len > 0 && after_r2[after_r2.len - 1].role == 'assistant' {
				for pb in after_r2[after_r2.len - 1].blocks {
					pm := j_as_map(pb)
					if j_get_str(pm, 'type') == 'tool_use' {
						valid[j_get_str(pm, 'id')] = true
					}
				}
			}
			mut kept := []json2.Any{}
			for b in m.blocks {
				bm := j_as_map(b)
				if j_get_str(bm, 'type') != 'tool_result'
					|| valid[j_get_str(bm, 'tool_use_id')] {
					kept << b
				}
			}
			if kept.len > 0 {
				after_r2 << CanonMsg{
					role: m.role
					blocks: kept
					eidx: m.eidx
				}
			}
		} else {
			after_r2 << m
		}
	}

	// Rule 3: drop unanswered tool_use blocks
	mut after_r3 := []CanonMsg{}
	for j := 0; j < after_r2.len; j++ {
		m := after_r2[j]
		if m.role == 'assistant' && blocks_has_type(m.blocks, 'tool_use') {
			mut answered := map[string]bool{}
			if j + 1 < after_r2.len && after_r2[j + 1].role == 'user' {
				for nb in after_r2[j + 1].blocks {
					nm := j_as_map(nb)
					if j_get_str(nm, 'type') == 'tool_result' {
						answered[j_get_str(nm, 'tool_use_id')] = true
					}
				}
			}
			mut kept := []json2.Any{}
			for b in m.blocks {
				bm := j_as_map(b)
				if j_get_str(bm, 'type') != 'tool_use' || answered[j_get_str(bm, 'id')] {
					kept << b
				}
			}
			if kept.len > 0 {
				after_r3 << CanonMsg{
					role: m.role
					blocks: kept
					eidx: m.eidx
				}
			}
		} else {
			after_r3 << m
		}
	}

	mut st := 0
	for st < after_r3.len && after_r3[st].role != 'user' {
		st++
	}
	return after_r3[st..], hist_manifest
}
