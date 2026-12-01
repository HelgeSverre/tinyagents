package tinyagent

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"

Session :: struct {
	id:             string,
	path:           string,
	file_created:   bool,
	cwd:            string,
	git_branch:     string,
	has_git_branch: bool,
	root_agent:     Agent_Kind,
	root_model:     string,
	entries:        [dynamic]Log_Entry,
}

ensure_private_dir :: proc(dir: string) {
	if os.is_dir(dir) {
		return
	}
	os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User})
	// Enforce 0700 on the directory
	cpath := strings.clone_to_cstring(dir, context.temp_allocator)
	posix.chmod(cpath, {.IRUSR, .IWUSR, .IXUSR})
}

sessions_dir :: proc(allocator := context.allocator) -> string {
	home := get_home_dir(context.temp_allocator)
	return fmt.aprintf("%s/.tinyagent/sessions", home, allocator = allocator)
}

session_new :: proc(cwd: string, git_branch: string, has_git: bool, agent: Agent_Kind, model: string) -> Session {
	id := generate_ulid()
	sdir := sessions_dir(context.temp_allocator)
	path := fmt.aprintf("%s/%s.jsonl", sdir, id)
	return Session{
		id             = id,
		path           = path,
		file_created   = false,
		cwd            = strings.clone(cwd),
		git_branch     = strings.clone(git_branch),
		has_git_branch = has_git,
		root_agent     = agent,
		root_model     = strings.clone(model),
		entries        = make([dynamic]Log_Entry),
	}
}

@(private="file")
ensure_session_started :: proc(s: ^Session) -> bool {
	if s.file_created {
		return true
	}
	home := get_home_dir(context.temp_allocator)
	ensure_private_dir(fmt.tprintf("%s/.tinyagent", home))
	ensure_private_dir(sessions_dir(context.temp_allocator))

	start := Log_Entry{
		kind           = .Session_Start,
		id             = generate_ulid(),
		ts             = now_rfc3339_ms(),
		cwd            = s.cwd,
		git_branch     = s.git_branch,
		has_git_branch = s.has_git_branch,
		agent          = agent_name(s.root_agent),
		model          = s.root_model,
	}
	s.file_created = true
	return session_append_entry(s, start)
}

serialize_entry :: proc(e: Log_Entry, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"type":`)
	switch e.kind {
	case .Session_Start:
		strings.write_string(&b, `"session_start","id":`)
		write_json_string(&b, e.id)
		strings.write_string(&b, `,"ts":`)
		write_json_string(&b, e.ts)
		strings.write_string(&b, `,"cwd":`)
		write_json_string(&b, e.cwd)
		strings.write_string(&b, `,"git_branch":`)
		if e.has_git_branch && len(e.git_branch) > 0 {
			write_json_string(&b, e.git_branch)
		} else {
			strings.write_string(&b, "null")
		}
		strings.write_string(&b, `,"agent":`)
		write_json_string(&b, e.agent)
		strings.write_string(&b, `,"model":`)
		write_json_string(&b, e.model)

	case .Message:
		strings.write_string(&b, `"message","id":`)
		write_json_string(&b, e.id)
		strings.write_string(&b, `,"ts":`)
		write_json_string(&b, e.ts)
		strings.write_string(&b, `,"role":`)
		write_json_string(&b, e.role)
		strings.write_string(&b, `,"agent":`)
		write_json_string(&b, e.agent)
		strings.write_string(&b, `,"content":[`)
		for blk, i in e.content {
			if i > 0 { strings.write_byte(&b, ',') }
			switch v in blk {
			case Content_Text:
				strings.write_string(&b, `{"type":"text","text":`)
				write_json_string(&b, v.text)
				strings.write_byte(&b, '}')
			case Content_Tool_Use:
				strings.write_string(&b, `{"type":"tool_use","id":`)
				write_json_string(&b, v.id)
				strings.write_string(&b, `,"name":`)
				write_json_string(&b, v.name)
				strings.write_string(&b, `,"input":`)
				inp := len(v.input_json) > 0 ? v.input_json : "{}"
				strings.write_string(&b, inp)
				strings.write_byte(&b, '}')
			case Content_Tool_Result:
				strings.write_string(&b, `{"type":"tool_result","tool_use_id":`)
				write_json_string(&b, v.tool_use_id)
				strings.write_string(&b, `,"content":`)
				write_json_string(&b, v.content)
				strings.write_string(&b, `,"is_error":`)
				strings.write_string(&b, v.is_error ? "true" : "false")
				strings.write_byte(&b, '}')
			case Content_Thinking:
				strings.write_string(&b, `{"type":"thinking","thinking":`)
				write_json_string(&b, v.thinking)
				strings.write_byte(&b, '}')
			}
		}
		strings.write_byte(&b, ']')
		if e.usage.present {
			strings.write_string(&b, `,"usage":{"in":`)
			fmt.sbprintf(&b, "%d", e.usage.input)
			strings.write_string(&b, `,"out":`)
			fmt.sbprintf(&b, "%d", e.usage.output)
			strings.write_string(&b, `,"cache_read":`)
			fmt.sbprintf(&b, "%d", e.usage.cache_read)
			strings.write_byte(&b, '}')
		}
		if len(e.stop_reason) > 0 {
			strings.write_string(&b, `,"stop_reason":`)
			write_json_string(&b, e.stop_reason)
		}

	case .Tool_Use:
		strings.write_string(&b, `"tool_use","id":`)
		write_json_string(&b, e.id)
		strings.write_string(&b, `,"ts":`)
		write_json_string(&b, e.ts)
		strings.write_string(&b, `,"agent":`)
		write_json_string(&b, e.agent)
		strings.write_string(&b, `,"call_id":`)
		write_json_string(&b, e.call_id)
		strings.write_string(&b, `,"name":`)
		write_json_string(&b, e.tool_name)
		strings.write_string(&b, `,"input":`)
		inp := len(e.input_json) > 0 ? e.input_json : "{}"
		strings.write_string(&b, inp)

	case .Tool_Result:
		strings.write_string(&b, `"tool_result","id":`)
		write_json_string(&b, e.id)
		strings.write_string(&b, `,"ts":`)
		write_json_string(&b, e.ts)
		strings.write_string(&b, `,"agent":`)
		write_json_string(&b, e.agent)
		strings.write_string(&b, `,"call_id":`)
		write_json_string(&b, e.call_id)
		strings.write_string(&b, `,"is_error":`)
		strings.write_string(&b, e.is_error ? "true" : "false")
		strings.write_string(&b, `,"content":`)
		write_json_string(&b, e.result_content)
		strings.write_string(&b, `,"truncated":`)
		strings.write_string(&b, e.truncated ? "true" : "false")
		fmt.sbprintf(&b, `,"original_bytes":%d`, e.original_bytes)

	case .Delegate_Start:
		strings.write_string(&b, `"delegate_start","id":`)
		write_json_string(&b, e.id)
		strings.write_string(&b, `,"ts":`)
		write_json_string(&b, e.ts)
		strings.write_string(&b, `,"from":`)
		write_json_string(&b, e.from_agent)
		strings.write_string(&b, `,"to":`)
		write_json_string(&b, e.to_agent)
		strings.write_string(&b, `,"parent_call_id":`)
		write_json_string(&b, e.parent_call_id)
		strings.write_string(&b, `,"brief":`)
		write_json_string(&b, e.brief)

	case .Delegate_End:
		strings.write_string(&b, `"delegate_end","id":`)
		write_json_string(&b, e.id)
		strings.write_string(&b, `,"ts":`)
		write_json_string(&b, e.ts)
		strings.write_string(&b, `,"from":`)
		write_json_string(&b, e.from_agent)
		strings.write_string(&b, `,"to":`)
		write_json_string(&b, e.to_agent)
		strings.write_string(&b, `,"parent_call_id":`)
		write_json_string(&b, e.parent_call_id)
		strings.write_string(&b, `,"summary":`)
		write_json_string(&b, e.summary)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

session_append_entry :: proc(s: ^Session, entry: Log_Entry) -> bool {
	if !s.file_created {
		if !ensure_session_started(s) {
			return false
		}
	}
	e := entry
	if len(e.id) == 0 { e.id = generate_ulid() }
	if len(e.ts) == 0 { e.ts = now_rfc3339_ms() }

	line := serialize_entry(e)
	e.raw_line = line

	f, err := os.open(s.path, {.Create, .Write, .Append}, {.Read_User, .Write_User})
	if err != nil {
		return false
	}
	defer os.close(f)
	_, werr1 := os.write_string(f, line)
	_, werr2 := os.write_string(f, "\n")
	if werr1 != nil || werr2 != nil {
		return false
	}
	append(&s.entries, e)
	return true
}

parse_log_entry :: proc(line: string) -> (entry: Log_Entry, ok: bool) {
	trimmed := strings.trim_space(line)
	if len(trimmed) == 0 {
		return {}, false
	}
	val, err := json.parse_string(trimmed, parse_integers = true, allocator = context.temp_allocator)
	if err != nil {
		return {}, false
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		return {}, false
	}
	typ, has_typ := json_get_string(obj, "type")
	if !has_typ {
		return {}, false
	}

	e := Log_Entry{
		raw_line = strings.clone(trimmed),
	}
	if id, has := json_get_string(obj, "id"); has { e.id = strings.clone(id) }
	if ts, has := json_get_string(obj, "ts"); has { e.ts = strings.clone(ts) }

	switch typ {
	case "session_start":
		e.kind = .Session_Start
		if v, has := json_get_string(obj, "cwd"); has { e.cwd = strings.clone(v) }
		if v, has := json_get_string(obj, "git_branch"); has && len(v) > 0 {
			e.git_branch = strings.clone(v)
			e.has_git_branch = true
		}
		if v, has := json_get_string(obj, "agent"); has { e.agent = strings.clone(v) }
		if v, has := json_get_string(obj, "model"); has { e.model = strings.clone(v) }

	case "message":
		e.kind = .Message
		if v, has := json_get_string(obj, "role"); has { e.role = strings.clone(v) }
		if v, has := json_get_string(obj, "agent"); has { e.agent = strings.clone(v) }
		if v, has := json_get_string(obj, "stop_reason"); has { e.stop_reason = strings.clone(v) }
		e.content = make([dynamic]Content_Block)
		if arr, has_arr := json_get_array(obj, "content"); has_arr {
			for bv in arr {
				bo, is_bo := bv.(json.Object)
				if !is_bo { continue }
				bt, _ := json_get_string(bo, "type")
				switch bt {
				case "text":
					txt, _ := json_get_string(bo, "text")
					append(&e.content, Content_Text{text = strings.clone(txt)})
				case "tool_use":
					cid, _ := json_get_string(bo, "id")
					name, _ := json_get_string(bo, "name")
					inp_s := "{}"
					if iv, has_i := bo["input"]; has_i {
						inp_s = json_marshal_compact(iv)
					} else {
						inp_s = strings.clone("{}")
					}
					append(&e.content, Content_Tool_Use{
						id         = strings.clone(cid),
						name       = strings.clone(name),
						input_json = inp_s,
					})
				case "tool_result":
					tid, _ := json_get_string(bo, "tool_use_id")
					cnt, _ := json_get_string(bo, "content")
					ie, _  := json_get_bool(bo, "is_error")
					append(&e.content, Content_Tool_Result{
						tool_use_id = strings.clone(tid),
						content     = strings.clone(cnt),
						is_error    = ie,
					})
				case "thinking":
					th, _ := json_get_string(bo, "thinking")
					append(&e.content, Content_Thinking{thinking = strings.clone(th)})
				}
			}
		} else if str_c, has_str := json_get_string(obj, "content"); has_str {
			append(&e.content, Content_Text{text = strings.clone(str_c)})
		}
		if uobj, has_u := json_get_object(obj, "usage"); has_u {
			e.usage.input, _      = json_get_int(uobj, "in")
			e.usage.output, _     = json_get_int(uobj, "out")
			e.usage.cache_read, _ = json_get_int(uobj, "cache_read")
			e.usage.present       = true
		}

	case "tool_use":
		e.kind = .Tool_Use
		if v, has := json_get_string(obj, "agent"); has { e.agent = strings.clone(v) }
		if v, has := json_get_string(obj, "call_id"); has { e.call_id = strings.clone(v) }
		if v, has := json_get_string(obj, "name"); has { e.tool_name = strings.clone(v) }
		if iv, has_i := obj["input"]; has_i {
			e.input_json = json_marshal_compact(iv)
		} else {
			e.input_json = strings.clone("{}")
		}

	case "tool_result":
		e.kind = .Tool_Result
		if v, has := json_get_string(obj, "agent"); has { e.agent = strings.clone(v) }
		if v, has := json_get_string(obj, "call_id"); has { e.call_id = strings.clone(v) }
		e.is_error, _       = json_get_bool(obj, "is_error")
		if v, has := json_get_string(obj, "content"); has { e.result_content = strings.clone(v) }
		e.truncated, _      = json_get_bool(obj, "truncated")
		e.original_bytes, _ = json_get_int(obj, "original_bytes")

	case "delegate_start":
		e.kind = .Delegate_Start
		if v, has := json_get_string(obj, "from"); has { e.from_agent = strings.clone(v) }
		if v, has := json_get_string(obj, "to"); has { e.to_agent = strings.clone(v) }
		if v, has := json_get_string(obj, "parent_call_id"); has { e.parent_call_id = strings.clone(v) }
		if v, has := json_get_string(obj, "brief"); has { e.brief = strings.clone(v) }

	case "delegate_end":
		e.kind = .Delegate_End
		if v, has := json_get_string(obj, "from"); has { e.from_agent = strings.clone(v) }
		if v, has := json_get_string(obj, "to"); has { e.to_agent = strings.clone(v) }
		if v, has := json_get_string(obj, "parent_call_id"); has { e.parent_call_id = strings.clone(v) }
		if v, has := json_get_string(obj, "summary"); has { e.summary = strings.clone(v) }

	case:
		return {}, false
	}

	return e, true
}

resolve_resume_path :: proc(spec: string, allocator := context.allocator) -> (path: string, id: string, ok: bool) {
	sdir := sessions_dir(context.temp_allocator)
	if !os.is_dir(sdir) {
		return "", "", false
	}

	if spec == "last" {
		fis, err := os.read_all_directory_by_path(sdir, context.temp_allocator)
		if err != nil {
			return "", "", false
		}
		best_idx := -1
		for fi, i in fis {
			if fi.type != .Regular || !strings.has_suffix(fi.name, ".jsonl") {
				continue
			}
			if best_idx < 0 {
				best_idx = i
			} else {
				cur := fis[best_idx]
				if fi.modification_time._nsec > cur.modification_time._nsec ||
				   (fi.modification_time._nsec == cur.modification_time._nsec && fi.name > cur.name) {
					best_idx = i
				}
			}
		}
		if best_idx < 0 {
			return "", "", false
		}
		name := fis[best_idx].name
		sid := strings.trim_suffix(name, ".jsonl")
		return fmt.aprintf("%s/%s", sdir, name, allocator = allocator), strings.clone(sid, allocator), true
	}

	clean := strings.trim_suffix(spec, ".jsonl")
	exact := fmt.tprintf("%s/%s.jsonl", sdir, clean)
	if os.is_file(exact) {
		return strings.clone(exact, allocator), strings.clone(clean, allocator), true
	}

	// Prefix match on session ULID
	fis, err := os.read_all_directory_by_path(sdir, context.temp_allocator)
	if err != nil {
		return "", "", false
	}
	matches := make([dynamic]string, context.temp_allocator)
	for fi in fis {
		if fi.type == .Regular && strings.has_suffix(fi.name, ".jsonl") && strings.has_prefix(fi.name, clean) {
			append(&matches, fi.name)
		}
	}
	if len(matches) == 1 {
		sid := strings.trim_suffix(matches[0], ".jsonl")
		return fmt.aprintf("%s/%s", sdir, matches[0], allocator = allocator), strings.clone(sid, allocator), true
	}
	return "", "", false
}

session_load :: proc(spec: string) -> (s: Session, err_msg: string, ok: bool) {
	path, sid, found := resolve_resume_path(spec)
	if !found {
		return {}, fmt.aprintf("session not found: %s", spec), false
	}
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil {
		return {}, fmt.aprintf("failed to read session: %s", path), false
	}

	sess := Session{
		id           = sid,
		path         = path,
		file_created = true,
		root_agent   = .Coder,
		entries      = make([dynamic]Log_Entry),
	}

	lines := strings.split_lines(string(data), context.temp_allocator)
	for line in lines {
		if len(strings.trim_space(line)) == 0 {
			continue
		}
		if entry, eok := parse_log_entry(line); eok {
			if entry.kind == .Session_Start && len(sess.entries) == 0 {
				sess.cwd = entry.cwd
				sess.git_branch = entry.git_branch
				sess.has_git_branch = entry.has_git_branch
				if ak, ak_ok := parse_agent_kind(entry.agent); ak_ok {
					sess.root_agent = ak
				}
				sess.root_model = entry.model
			}
			append(&sess.entries, entry)
		}
	}
	return sess, "", true
}

session_last_used_tokens :: proc(s: ^Session, agent: Agent_Kind) -> int {
	aname := agent_name(agent)
	for i := len(s.entries) - 1; i >= 0; i -= 1 {
		e := s.entries[i]
		if e.kind == .Message && e.role == "assistant" && e.agent == aname && e.usage.present {
			return e.usage.input + e.usage.output
		}
	}
	return 0
}

// Build repaired request messages within the 30% safe buffer budget, plus history manifest line.
session_build_request :: proc(
	s: ^Session,
	agent: Agent_Kind,
	context_window: int,
	allocator := context.allocator,
) -> (messages: [dynamic]Req_Message, manifest: string) {
	aname := agent_name(agent)

	Indexed_Entry :: struct {
		orig_idx: int,
		entry:    Log_Entry,
		tokens:   int,
	}

	// Step 1: Collect entries belonging to active agent, dropping anything inside delegate_start..delegate_end for caller
	own := make([dynamic]Indexed_Entry, context.temp_allocator)
	in_delegate_depth := 0
	for e, idx in s.entries {
		if e.kind == .Delegate_Start && e.from_agent == aname {
			in_delegate_depth += 1
			continue
		}
		if e.kind == .Delegate_End && e.from_agent == aname {
			if in_delegate_depth > 0 {
				in_delegate_depth -= 1
			}
			continue
		}
		if in_delegate_depth > 0 {
			continue
		}
		if e.agent != aname {
			continue
		}
		if e.kind != .Message && e.kind != .Tool_Result {
			// Skip standalone tool_use (already in assistant message content), session_start, etc.
			continue
		}
		tok := (len(e.raw_line) + 3) / 4
		if tok < 1 { tok = 1 }
		append(&own, Indexed_Entry{orig_idx = idx, entry = e, tokens = tok})
	}

	total_entries := len(s.entries)
	last_idx := total_entries > 0 ? total_entries - 1 : 0

	if len(own) == 0 {
		return make([dynamic]Req_Message, allocator), fmt.aprintf("History: entries 0..%d are all in context.", last_idx, allocator = allocator)
	}

	// Step 2: Walk backwards from newest entry within 30% safe buffer budget
	budget := (context_window * 30) / 100
	if budget < 1 { budget = 1 }

	kept_start := len(own)
	running := 0
	for i := len(own) - 1; i >= 0; i -= 1 {
		if running + own[i].tokens <= budget {
			running += own[i].tokens
			kept_start = i
		} else {
			break
		}
	}

	// Always keep at least the newest user turn (even if it alone exceeds the budget)
	if kept_start == len(own) {
		kept_start = len(own) - 1
	}
	// Ensure kept_start lands at or before the last user message so Rule 0 doesn't drop everything
	has_user := false
	for i := kept_start; i < len(own); i += 1 {
		if own[i].entry.kind == .Message && own[i].entry.role == "user" {
			has_user = true
			break
		}
	}
	if !has_user {
		for i := kept_start - 1; i >= 0; i -= 1 {
			kept_start = i
			if own[i].entry.kind == .Message && own[i].entry.role == "user" {
				break
			}
		}
	}

	// Rule 0: drop leading entries until the first user message
	for kept_start < len(own) {
		e := own[kept_start].entry
		if e.kind == .Message && e.role == "user" {
			break
		}
		kept_start += 1
	}

	// Build manifest string
	dropped := kept_start > 0
	if !dropped {
		manifest = fmt.aprintf("History: entries 0..%d are all in context.", last_idx, allocator = allocator)
	} else {
		first_kept_orig := kept_start < len(own) ? own[kept_start].orig_idx : last_idx
		k := first_kept_orig - 1
		if k < 0 { k = 0 }
		manifest = fmt.aprintf(
			"History: entries 0..%d are not in context; call read_history to fetch them. Entries %d..%d follow.",
			k, k + 1, last_idx,
			allocator = allocator,
		)
	}

	slice_kept := own[kept_start:]

	// Step 3: Repair tool_use / tool_result invariants (rules 2, 3, 4)
	// First pass: collect valid tool_use call_ids (dedup keeping first) and recorded tool_results (dedup keeping first)
	seen_use := make(map[string]bool, context.temp_allocator)
	result_by_id := make(map[string]Content_Tool_Result, context.temp_allocator)
	for ie in slice_kept {
		if ie.entry.kind == .Tool_Result {
			if len(ie.entry.call_id) > 0 {
				if _, exists := result_by_id[ie.entry.call_id]; !exists {
					result_by_id[ie.entry.call_id] = Content_Tool_Result{
						tool_use_id = ie.entry.call_id,
						content     = ie.entry.result_content,
						is_error    = ie.entry.is_error,
					}
				}
			}
		} else if ie.entry.kind == .Message && ie.entry.role == "user" {
			for blk in ie.entry.content {
				if tr, is_tr := blk.(Content_Tool_Result); is_tr {
					if _, exists := result_by_id[tr.tool_use_id]; !exists {
						result_by_id[tr.tool_use_id] = tr
					}
				}
			}
		}
	}

	// Build normalized Req_Message list, pairing every assistant tool_use with its result (or synthetic interrupted result)
	messages = make([dynamic]Req_Message, allocator)
	emitted_results := make(map[string]bool, context.temp_allocator)

	for ie in slice_kept {
		e := ie.entry
		if e.kind == .Tool_Result {
			// Emitted right after its owning assistant message below (also handles Rule 3: orphans are dropped)
			continue
		}
		if e.kind != .Message {
			continue
		}

		if e.role == "user" {
			blks := make([dynamic]Content_Block, allocator)
			for blk in e.content {
				if _, is_tr := blk.(Content_Tool_Result); is_tr {
					continue
				}
				append(&blks, blk)
			}
			if len(blks) > 0 {
				append(&messages, Req_Message{role = "user", blocks = blks})
			}
		} else if e.role == "assistant" {
			blks := make([dynamic]Content_Block, allocator)
			call_ids := make([dynamic]string, context.temp_allocator)
			for blk in e.content {
				switch v in blk {
				case Content_Text:
					if len(v.text) > 0 {
						append(&blks, v)
					}
				case Content_Tool_Use:
					if _, dup := seen_use[v.id]; dup {
						continue // Rule 4: duplicate call_id keep first
					}
					seen_use[v.id] = true
					append(&blks, v)
					append(&call_ids, v.id)
				case Content_Thinking, Content_Tool_Result:
				}
			}
			if len(blks) == 0 {
				continue
			}
			append(&messages, Req_Message{role = "assistant", blocks = blks})

			if len(call_ids) > 0 {
				res_blks := make([dynamic]Content_Block, allocator)
				for cid in call_ids {
					if _, done := emitted_results[cid]; done {
						continue
					}
					emitted_results[cid] = true
					if tr, found := result_by_id[cid]; found {
						append(&res_blks, tr)
					} else {
						// Rule 2: synthetic interrupted tool_result
						append(&res_blks, Content_Tool_Result{
							tool_use_id = cid,
							content     = "[tool call interrupted: no result recorded]",
							is_error    = true,
						})
					}
				}
				if len(res_blks) > 0 {
					append(&messages, Req_Message{role = "user", blocks = res_blks})
				}
			}
		}
	}

	return messages, manifest
}

// Replay a resumed session into the scrollback transcript
session_replay_transcript :: proc(s: ^Session) {
	// Map call_id -> tool_name for result summaries
	tool_names := make(map[string]string, context.temp_allocator)
	for e in s.entries {
		switch e.kind {
		case .Session_Start:
			continue
		case .Message:
			if e.role == "user" {
				// Skip sub-agent brief user messages (logged right after delegate_start)
				if e.agent != agent_name(s.root_agent) {
					continue
				}
				txt := strings.builder_make(context.temp_allocator)
				for blk in e.content {
					if tb, ok := blk.(Content_Text); ok {
						strings.write_string(&txt, tb.text)
					}
				}
				if g_use_color {
					write_stdout(fmt.tprintf("\x1b[1m>\x1b[0m %s\n", strings.to_string(txt)))
				} else {
					write_stdout(fmt.tprintf("> %s\n", strings.to_string(txt)))
				}
			} else if e.role == "assistant" {
				ak, _ := parse_agent_kind(e.agent)
				txt := strings.builder_make(context.temp_allocator)
				for blk in e.content {
					if tb, ok := blk.(Content_Text); ok {
						strings.write_string(&txt, tb.text)
					}
				}
				ts := strings.to_string(txt)
				if len(ts) > 0 {
					print_agent_prefix(ak)
					write_stdout(ts)
					if ts[len(ts) - 1] != '\n' {
						write_stdout("\n")
					}
				}
				if e.stop_reason == "cancelled" {
					print_cancelled_line()
				}
			}
		case .Tool_Use:
			tool_names[e.call_id] = e.tool_name
			if e.tool_name == "delegate" {
				continue // printed by Delegate_Start
			}
			arg_sum := format_tool_arg_summary(e.tool_name, e.input_json, context.temp_allocator)
			print_tool_call_line(e.tool_name, arg_sum)
		case .Tool_Result:
			tname := tool_names[e.call_id]
			if tname == "delegate" {
				continue // printed by Delegate_End
			}
			rsum, err_style := format_tool_result_summary(tname, Tool_Result{
				content        = e.result_content,
				is_error       = e.is_error,
				truncated      = e.truncated,
				original_bytes = e.original_bytes,
			}, context.temp_allocator)
			print_tool_result_line(rsum, err_style)
		case .Delegate_Start:
			print_delegate_start_line(e.to_agent, e.brief)
		case .Delegate_End:
			print_delegate_end_line(len(e.summary))
		}
	}
}
