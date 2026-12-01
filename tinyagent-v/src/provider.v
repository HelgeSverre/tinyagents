module main

import os
import strings
import x.json2

struct AgentCfg {
	provider string
	model    string
}

struct AppConfig {
	agents           map[string]AgentCfg
	openai_key       string
	anthropic_key    string
	openai_base      string
	anthropic_base   string
	reasoning_effort string
	ctx_window       i64
	idle_timeout_s   int
}

struct ToolCall {
	id    string
	name  string
	input map[string]json2.Any
}

struct UsageInfo {
	has_usage  bool
	in_tok     i64
	out_tok    i64
	cache_read i64
}

struct StreamResult {
	status      string // "ok" | "error" | "cancelled"
	err_msg     string
	text        string
	tool_calls  []ToolCall
	usage       UsageInfo
	stop_reason string
}

fn curl_quote(s string) string {
	return '"' + s.replace('\\', '\\\\').replace('"', '\\"') + '"'
}

fn build_curl_config(cfg &AppConfig, prov string, body_path string) string {
	is_anth := prov == 'anthropic'
	url := if is_anth {
		'${strip_trailing_slash(cfg.anthropic_base)}/v1/messages'
	} else {
		'${strip_trailing_slash(cfg.openai_base)}/chat/completions'
	}
	auth := if is_anth {
		'x-api-key: ${cfg.anthropic_key}'
	} else {
		'Authorization: Bearer ${cfg.openai_key}'
	}
	mut sb := strings.new_builder(256)
	sb.write_string('url = ${curl_quote(url)}\n')
	sb.write_string('header = "Content-Type: application/json"\n')
	sb.write_string('header = "Expect:"\n')
	sb.write_string('header = ${curl_quote(auth)}\n')
	if is_anth {
		sb.write_string('header = "anthropic-version: 2023-06-01"\n')
	}
	sb.write_string('data-binary = ${curl_quote('@' + body_path)}\n')
	return sb.str()
}

fn build_openai_payload(cfg &AppConfig, agent string, sys_prompt string, msgs []CanonMsg, stream bool, max_tok int) string {
	acfg := cfg.agents[agent]
	mut out_msgs := []json2.Any{}
	mut sysm := map[string]json2.Any{}
	sysm['role'] = json2.Any('system')
	sysm['content'] = json2.Any(sys_prompt)
	out_msgs << json2.Any(sysm)

	for m in msgs {
		if m.role == 'assistant' {
			mut txt := ''
			mut tcs := []json2.Any{}
			for b in m.blocks {
				bm := j_as_map(b)
				bt := j_get_str(bm, 'type')
				if bt == 'text' {
					txt += j_get_str(bm, 'text')
				} else if bt == 'tool_use' {
					inp_str := if iv := j_get(bm, 'input') { json2.encode(iv) } else { '{}' }
					mut fobj := map[string]json2.Any{}
					fobj['name'] = json2.Any(j_get_str(bm, 'name'))
					fobj['arguments'] = json2.Any(inp_str)
					mut tc := map[string]json2.Any{}
					tc['id'] = json2.Any(j_get_str(bm, 'id'))
					tc['type'] = json2.Any('function')
					tc['function'] = json2.Any(fobj)
					tcs << json2.Any(tc)
				}
			}
			mut am := map[string]json2.Any{}
			am['role'] = json2.Any('assistant')
			am['content'] = if txt.len > 0 { json2.Any(txt) } else { json2.Any(json2.null) }
			if tcs.len > 0 {
				am['tool_calls'] = json2.Any(tcs)
			}
			out_msgs << json2.Any(am)
		} else {
			mut utxt := ''
			for b in m.blocks {
				bm := j_as_map(b)
				bt := j_get_str(bm, 'type')
				if bt == 'tool_result' {
					mut tm := map[string]json2.Any{}
					tm['role'] = json2.Any('tool')
					tm['tool_call_id'] = json2.Any(j_get_str(bm, 'tool_use_id'))
					tm['content'] = json2.Any(j_get_str(bm, 'content'))
					out_msgs << json2.Any(tm)
				} else if bt == 'text' {
					utxt += j_get_str(bm, 'text')
				}
			}
			if utxt.len > 0 {
				mut um := map[string]json2.Any{}
				um['role'] = json2.Any('user')
				um['content'] = json2.Any(utxt)
				out_msgs << json2.Any(um)
			}
		}
	}

	mut pay := map[string]json2.Any{}
	pay['model'] = json2.Any(acfg.model)
	pay['stream'] = json2.Any(stream)
	pay['max_completion_tokens'] = json2.Any(max_tok)
	pay['tools'] = json2.Any(openai_tools_json(agent))
	pay['messages'] = json2.Any(out_msgs)
	if stream {
		mut so := map[string]json2.Any{}
		so['include_usage'] = json2.Any(true)
		pay['stream_options'] = json2.Any(so)
	}
	if cfg.reasoning_effort.len > 0 {
		pay['reasoning_effort'] = json2.Any(cfg.reasoning_effort)
	}
	return json2.encode(json2.Any(pay))
}

fn build_anthropic_payload(cfg &AppConfig, agent string, sys_prompt string, msgs []CanonMsg, stream bool, max_tok int) string {
	acfg := cfg.agents[agent]
	// Rule 5: merge consecutive same-role messages
	mut merged := []CanonMsg{}
	for m in msgs {
		if m.blocks.len == 0 {
			continue
		}
		if merged.len > 0 && merged[merged.len - 1].role == m.role {
			merged[merged.len - 1].blocks << m.blocks
		} else {
			merged << CanonMsg{
				role: m.role
				blocks: m.blocks.clone()
			}
		}
	}
	mut jmsgs := []json2.Any{}
	for m in merged {
		mut obj := map[string]json2.Any{}
		obj['role'] = json2.Any(m.role)
		obj['content'] = json2.Any(m.blocks)
		jmsgs << json2.Any(obj)
	}
	mut pay := map[string]json2.Any{}
	pay['model'] = json2.Any(acfg.model)
	pay['stream'] = json2.Any(stream)
	pay['max_tokens'] = json2.Any(max_tok)
	pay['system'] = json2.Any(sys_prompt)
	pay['tools'] = json2.Any(anthropic_tools_json(agent))
	pay['messages'] = json2.Any(jmsgs)
	return json2.encode(json2.Any(pay))
}

fn find_header_end(s string) (bool, int, int) {
	p1 := s.index('\r\n\r\n') or { -1 }
	p2 := s.index('\n\n') or { -1 }
	if p1 >= 0 && p2 >= 0 {
		if p1 < p2 {
			return true, p1, p1 + 4
		}
		return true, p2, p2 + 2
	}
	if p1 >= 0 {
		return true, p1, p1 + 4
	}
	if p2 >= 0 {
		return true, p2, p2 + 2
	}
	return false, 0, 0
}

fn parse_http_status(hdr string) int {
	nl := hdr.index_u8(`\n`)
	fl := if nl >= 0 { hdr[..nl].trim_space() } else { hdr.trim_space() }
	parts := fl.split_any(' \t').filter(it.len > 0)
	if parts.len >= 2 {
		return parts[1].int()
	}
	return 0
}

fn extract_http_error(status int, body string) string {
	tr := body.trim_space()
	if tr.len == 0 {
		return 'HTTP ${status}'
	}
	if v := j_parse(tr) {
		d := j_as_map(v)
		if ev := j_get(d, 'error') {
			em := j_get_str(j_as_map(ev), 'message')
			if em.len > 0 {
				return em
			}
		}
		m := j_get_str(d, 'message')
		if m.len > 0 {
			return m
		}
	}
	return 'HTTP ${status}: ${first_line_trunc(tr, 200)}'
}

struct PartialCall {
mut:
	id   string
	name string
	args strings.Builder
}

fn provider_stream(cfg &AppConfig, agent string, sys_prompt string, msgs []CanonMsg, term &TermState) StreamResult {
	acfg := cfg.agents[agent]
	prov := acfg.provider
	payload := if prov == 'anthropic' {
		build_anthropic_payload(cfg, agent, sys_prompt, msgs, true, 32000)
	} else {
		build_openai_payload(cfg, agent, sys_prompt, msgs, true, 32000)
	}
	tmp := mktemp_0600()
	if tmp.len == 0 {
		return StreamResult{
			status: 'error'
			err_msg: 'failed to create temp file'
		}
	}
	write_file_mode(tmp, payload, 0o600)
	curl_cfg := build_curl_config(cfg, prov, tmp)

	mut infd := -1
	mut outfd := -1
	mut errfd := -1
	pid := C.ta_spawn_curl(&infd, &outfd, &errfd)
	if pid <= 0 {
		os.rm(tmp) or {}
		return StreamResult{
			status: 'error'
			err_msg: 'failed to spawn curl'
		}
	}
	C.ta_write_fd(infd, curl_cfg.str, curl_cfg.len)
	C.ta_close_fd(infd)
	C.ta_set_active_child(pid)

	mut raw := ''
	mut err_body := ''
	mut in_hdr := true
	mut http_st := 0
	mut cur_ev := ''
	mut data_lines := []string{}
	mut text_buf := strings.new_builder(512)
	mut prefix_printed := false
	mut ended_nl := false
	mut done_seen := false
	mut stream_err := ''
	mut stop_reason := 'end_turn'
	mut has_usage := false
	mut in_tok := i64(0)
	mut out_tok := i64(0)
	mut cache_tok := i64(0)
	mut calls_by_idx := map[int]int{}
	mut partial_calls := []PartialCall{}
	mut timed_out := false
	mut cancelled := false
	mut last_data := C.ta_now_ms()
	idle_ms := i64(cfg.idle_timeout_s) * 1000
	mut chunk := [4096]u8{}

	for stream_err.len == 0 && !done_seen {
		if C.ta_sigint_flag() != 0 {
			cancelled = true
			C.ta_kill_pgrp(pid, 500)
			break
		}
		n := C.ta_poll_read(outfd, &chunk[0], 4096, 100)
		if n == -2 {
			continue
		}
		if n == -1 {
			if C.ta_now_ms() - last_data >= idle_ms {
				timed_out = true
				C.ta_kill_pgrp(pid, 500)
				break
			}
			continue
		}
		if n == 0 {
			break
		}
		last_data = C.ta_now_ms()
		raw += unsafe { tos(&chunk[0], n).clone() }

		for in_hdr {
			found, hlen, boff := find_header_end(raw)
			if !found {
				break
			}
			http_st = parse_http_status(raw[..hlen])
			raw = raw[boff..]
			if !(http_st >= 100 && http_st < 200) {
				in_hdr = false
			}
		}

		if !in_hdr {
			if http_st < 200 || http_st >= 300 {
				err_body += raw
				raw = ''
			} else {
				for {
					nl := raw.index_u8(`\n`)
					if nl < 0 {
						break
					}
					mut line := raw[..nl]
					raw = raw[nl + 1..]
					if line.ends_with('\r') {
						line = line[..line.len - 1]
					}
					if line.len == 0 {
						if data_lines.len > 0 {
							dstr := data_lines.join('\n').trim_space()
							data_lines.clear()
							if dstr.len > 0 {
								if prov == 'anthropic' {
									if jv := j_parse(dstr) {
										jd := j_as_map(jv)
										mut typ := j_get_str(jd, 'type')
										if typ.len == 0 {
											typ = cur_ev
										}
										match typ {
											'error' {
												ed := if ev := j_get(jd, 'error') {
													j_as_map(ev)
												} else {
													map[string]json2.Any{}
												}
												em := j_get_str(ed, 'message')
												stream_err = if em.len > 0 { em } else { 'provider error' }
											}
											'message_stop' {
												done_seen = true
											}
											'message_start' {
												if mv := j_get(jd, 'message') {
													if uv := j_get(j_as_map(mv), 'usage') {
														u := j_as_map(uv)
														in_tok = j_get_int(u, 'input_tokens', 0)
														cache_tok = j_get_int(u, 'cache_read_input_tokens', 0)
														has_usage = true
													}
												}
											}
											'message_delta' {
												if dv := j_get(jd, 'delta') {
													sr := j_get_str(j_as_map(dv), 'stop_reason')
													if sr.len > 0 {
														stop_reason = sr
													}
												}
												if uv := j_get(jd, 'usage') {
													out_tok = j_get_int(j_as_map(uv), 'output_tokens', 0)
													has_usage = true
												}
											}
											'content_block_start' {
												idx := int(j_get_int(jd, 'index', 0))
												if cbv := j_get(jd, 'content_block') {
													cb := j_as_map(cbv)
													if j_get_str(cb, 'type') == 'tool_use' {
														if idx !in calls_by_idx {
															calls_by_idx[idx] = partial_calls.len
															partial_calls << PartialCall{
																args: strings.new_builder(64)
															}
														}
														pos := calls_by_idx[idx]
														partial_calls[pos].id = j_get_str(cb, 'id')
														partial_calls[pos].name = j_get_str(cb, 'name')
													}
												}
											}
											'content_block_delta' {
												idx := int(j_get_int(jd, 'index', 0))
												if dv := j_get(jd, 'delta') {
													dl := j_as_map(dv)
													dt := j_get_str(dl, 'type')
													if dt == 'text_delta' {
														t := j_get_str(dl, 'text')
														if t.len > 0 {
															if !prefix_printed {
																term.print_agent_prefix(agent)
																prefix_printed = true
															}
															out_str(t)
															text_buf.write_string(t)
															ended_nl = t.ends_with('\n')
														}
													} else if dt == 'input_json_delta' {
														if idx in calls_by_idx {
															pos := calls_by_idx[idx]
															partial_calls[pos].args.write_string(j_get_str(dl,
																'partial_json'))
														}
													}
												}
											}
											else {}
										}
									}
								} else {
									if dstr == '[DONE]' {
										done_seen = true
									} else if jv := j_parse(dstr) {
										jd := j_as_map(jv)
										if ev := j_get(jd, 'error') {
											ed := j_as_map(ev)
											if ed.len > 0 {
												em := j_get_str(ed, 'message')
												stream_err = if em.len > 0 { em } else { 'provider error' }
											}
										}
										if uv := j_get(jd, 'usage') {
											u := j_as_map(uv)
											if u.len > 0 {
												in_tok = j_get_int(u, 'prompt_tokens', 0)
												out_tok = j_get_int(u, 'completion_tokens', 0)
												cache_tok = if pv := j_get(u, 'prompt_tokens_details') {
													j_get_int(j_as_map(pv), 'cached_tokens', 0)
												} else {
													i64(0)
												}
												has_usage = true
											}
										}
										if chsv := j_get(jd, 'choices') {
											chs := j_as_arr(chsv)
											if chs.len > 0 {
												ch := j_as_map(chs[0])
												fr := j_get_str(ch, 'finish_reason')
												if fr.len > 0 {
													stop_reason = match fr {
														'stop' { 'end_turn' }
														'tool_calls' { 'tool_use' }
														'length' { 'max_tokens' }
														else { fr }
													}
												}
												if dv := j_get(ch, 'delta') {
													dl := j_as_map(dv)
													t := j_get_str(dl, 'content')
													if t.len > 0 {
														if !prefix_printed {
															term.print_agent_prefix(agent)
															prefix_printed = true
														}
														out_str(t)
														text_buf.write_string(t)
														ended_nl = t.ends_with('\n')
													}
													if tcsv := j_get(dl, 'tool_calls') {
														for tcv in j_as_arr(tcsv) {
															tc := j_as_map(tcv)
															idx := int(j_get_int(tc, 'index', 0))
															if idx !in calls_by_idx {
																calls_by_idx[idx] = partial_calls.len
																partial_calls << PartialCall{
																	args: strings.new_builder(64)
																}
															}
															pos := calls_by_idx[idx]
															id := j_get_str(tc, 'id')
															if id.len > 0 {
																partial_calls[pos].id = id
															}
															if fnv := j_get(tc, 'function') {
																fnm := j_as_map(fnv)
																nm := j_get_str(fnm, 'name')
																if nm.len > 0 {
																	partial_calls[pos].name = nm
																}
																args := j_get_str(fnm, 'arguments')
																if args.len > 0 {
																	partial_calls[pos].args.write_string(args)
																}
															}
														}
													}
												}
											}
										}
									}
								}
							}
						}
						cur_ev = ''
					} else if line.starts_with(':') {
						// comment
					} else if line.starts_with('event:') {
						cur_ev = line[6..].trim_space()
					} else if line.starts_with('data:') {
						mut dv := line[5..]
						if dv.starts_with(' ') {
							dv = dv[1..]
						}
						data_lines << dv
					}
					if stream_err.len > 0 || done_seen {
						break
					}
				}
			}
		}
	}

	C.ta_set_active_child(0)
	if prefix_printed && !ended_nl {
		out_str('\n')
	}

	mut cerr := ''
	for {
		n := C.ta_poll_read(errfd, &chunk[0], 4096, 50)
		if n > 0 {
			cerr += unsafe { tos(&chunk[0], n).clone() }
		} else {
			break
		}
	}
	C.ta_close_fd(outfd)
	C.ta_close_fd(errfd)
	os.rm(tmp) or {}

	if cancelled {
		return StreamResult{
			status: 'cancelled'
			text: text_buf.str()
			stop_reason: 'cancelled'
		}
	}
	if timed_out {
		return StreamResult{
			status: 'error'
			err_msg: 'no data from ${prov} for ${cfg.idle_timeout_s}s'
		}
	}
	if stream_err.len > 0 {
		C.ta_kill_pgrp(pid, 200)
		return StreamResult{
			status: 'error'
			err_msg: stream_err
		}
	}
	if in_hdr {
		ec := C.ta_waitpid(pid)
		tr := cerr.trim_space()
		return StreamResult{
			status: 'error'
			err_msg: if tr.len > 0 { tr } else { 'transport error (curl exit ${ec})' }
		}
	}
	if http_st < 200 || http_st >= 300 {
		C.ta_waitpid(pid)
		return StreamResult{
			status: 'error'
			err_msg: extract_http_error(http_st, err_body)
		}
	}
	ec := C.ta_waitpid(pid)
	if ec != 0 && !done_seen {
		tr := cerr.trim_space()
		return StreamResult{
			status: 'error'
			err_msg: if tr.len > 0 { tr } else { 'transport error (curl exit ${ec})' }
		}
	}

	mut calls := []ToolCall{}
	for i := 0; i < partial_calls.len; i++ {
		cid := if partial_calls[i].id.len > 0 { partial_calls[i].id } else { generate_uuid() }
		astr := partial_calls[i].args.str().trim_space()
		inp := if av := j_parse(astr) { j_as_map(av) } else { map[string]json2.Any{} }
		calls << ToolCall{
			id: cid
			name: partial_calls[i].name
			input: inp
		}
	}
	if calls.len > 0 {
		stop_reason = 'tool_use'
	}
	return StreamResult{
		status: 'ok'
		text: text_buf.str()
		tool_calls: calls
		usage: UsageInfo{
			has_usage: has_usage
			in_tok: in_tok
			out_tok: out_tok
			cache_read: cache_tok
		}
		stop_reason: stop_reason
	}
}

fn provider_debug_prompt(cfg &AppConfig, agent string, sys_prompt string, user_text string) (bool, string) {
	acfg := cfg.agents[agent]
	prov := acfg.provider
	mut tb := map[string]json2.Any{}
	tb['type'] = json2.Any('text')
	tb['text'] = json2.Any(user_text)
	msgs := [CanonMsg{
		role: 'user'
		blocks: [json2.Any(tb)]
	}]
	payload := if prov == 'anthropic' {
		build_anthropic_payload(cfg, agent, sys_prompt, msgs, false, 1024)
	} else {
		build_openai_payload(cfg, agent, sys_prompt, msgs, false, 1024)
	}
	tmp := mktemp_0600()
	if tmp.len == 0 {
		return false, 'failed to create temp file'
	}
	write_file_mode(tmp, payload, 0o600)
	curl_cfg := build_curl_config(cfg, prov, tmp)

	mut infd := -1
	mut outfd := -1
	mut errfd := -1
	pid := C.ta_spawn_curl(&infd, &outfd, &errfd)
	if pid <= 0 {
		os.rm(tmp) or {}
		return false, 'failed to spawn curl'
	}
	C.ta_write_fd(infd, curl_cfg.str, curl_cfg.len)
	C.ta_close_fd(infd)

	mut raw := ''
	mut cerr := ''
	mut chunk := [4096]u8{}
	for {
		n := C.ta_poll_read(outfd, &chunk[0], 4096, 60000)
		if n > 0 {
			raw += unsafe { tos(&chunk[0], n).clone() }
		} else {
			break
		}
	}
	for {
		n := C.ta_poll_read(errfd, &chunk[0], 4096, 50)
		if n > 0 {
			cerr += unsafe { tos(&chunk[0], n).clone() }
		} else {
			break
		}
	}
	C.ta_close_fd(outfd)
	C.ta_close_fd(errfd)
	ec := C.ta_waitpid(pid)
	os.rm(tmp) or {}

	if ec != 0 {
		tr := cerr.trim_space()
		return false, if tr.len > 0 { tr } else { 'curl failed (exit ${ec})' }
	}
	mut http_st := 0
	for {
		found, hlen, boff := find_header_end(raw)
		if !found {
			break
		}
		http_st = parse_http_status(raw[..hlen])
		raw = raw[boff..]
		if !(http_st >= 100 && http_st < 200) {
			break
		}
	}
	if http_st >= 200 && http_st < 300 {
		return true, raw
	}
	return false, extract_http_error(http_st, raw)
}
