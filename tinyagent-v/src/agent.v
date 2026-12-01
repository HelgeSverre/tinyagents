module main

import x.json2

struct TurnResult {
	status  string // "ok" | "error" | "cancelled" | "loop_cap"
	text    string
	err_msg string
}

fn prepare_system_prompt(cfg &AppConfig, agent string, sess &SessionState, tasks &TaskStore, hist_manifest string) string {
	acfg := cfg.agents[agent]
	task_md := tasks.render_md('')
	mut sys := render_system_prompt(agent, {
		'model':      acfg.model
		'pwd':        sess.cwd
		'cwd':        sess.cwd
		'date':       today_iso()
		'git_branch': if sess.has_branch { sess.branch } else { 'none' }
		'tools':      format_tools_markdown(agent)
		'task':       if task_md.len > 0 { task_md } else { '(none)' }
		'tasks':      if task_md.len > 0 { task_md } else { '(none)' }
		'history':    hist_manifest
	})
	if hist_manifest.len > 0 {
		sys += '\n\n# Session history\n\n${hist_manifest}\n'
	}
	return sys
}

fn log_user_msg(mut sess SessionState, agent string, text string) {
	mut tb := map[string]json2.Any{}
	tb['type'] = json2.Any('text')
	tb['text'] = json2.Any(text)
	mut entry := map[string]json2.Any{}
	entry['type'] = json2.Any('message')
	entry['role'] = json2.Any('user')
	entry['agent'] = json2.Any(agent)
	entry['content'] = json2.Any([json2.Any(tb)])
	sess.append(mut entry)
}

fn log_tool_use_entry(mut sess SessionState, agent string, cid string, name string, input map[string]json2.Any) {
	mut entry := map[string]json2.Any{}
	entry['type'] = json2.Any('tool_use')
	entry['agent'] = json2.Any(agent)
	entry['call_id'] = json2.Any(cid)
	entry['name'] = json2.Any(name)
	entry['input'] = json2.Any(input)
	sess.append(mut entry)
}

fn log_tool_result_entry(mut sess SessionState, agent string, cid string, content string, is_err bool, trunc bool, orig int) {
	mut entry := map[string]json2.Any{}
	entry['type'] = json2.Any('tool_result')
	entry['agent'] = json2.Any(agent)
	entry['call_id'] = json2.Any(cid)
	entry['content'] = json2.Any(content)
	entry['is_error'] = json2.Any(is_err)
	entry['truncated'] = json2.Any(trunc)
	entry['original_bytes'] = json2.Any(orig)
	sess.append(mut entry)
}

fn handle_delegate_call(cfg &AppConfig, agent string, cid string, input map[string]json2.Any, mut sess SessionState, mut tasks TaskStore, term &TermState) bool {
	log_tool_use_entry(mut sess, agent, cid, 'delegate', input)
	target := j_get_str(input, 'agent')
	brief := j_get_str(input, 'brief')
	if target !in ['coder', 'planner', 'explorer'] {
		log_tool_result_entry(mut sess, agent, cid, 'unknown delegate agent', true, false, 22)
		term.print_delegate_end('error: unknown delegate agent', true)
		return false
	}
	if target == agent {
		log_tool_result_entry(mut sess, agent, cid, 'cannot delegate to self', true, false, 23)
		term.print_delegate_end('error: cannot delegate to self', true)
		return false
	}
	if brief.len == 0 {
		log_tool_result_entry(mut sess, agent, cid, 'missing required parameter: brief', true,
			false, 32)
		term.print_delegate_end('error: missing required parameter: brief', true)
		return false
	}

	term.print_delegate_start(target, brief)
	mut ds := map[string]json2.Any{}
	ds['type'] = json2.Any('delegate_start')
	ds['agent'] = json2.Any(agent)
	ds['target'] = json2.Any(target)
	ds['parent_call_id'] = json2.Any(cid)
	ds['brief'] = json2.Any(brief)
	sess.append(mut ds)
	log_user_msg(mut sess, target, brief)

	sub := run_agent_loop(cfg, target, true, mut sess, mut tasks, term)
	if sub.status == 'cancelled' {
		mut de := map[string]json2.Any{}
		de['type'] = json2.Any('delegate_end')
		de['agent'] = json2.Any(agent)
		de['target'] = json2.Any(target)
		de['parent_call_id'] = json2.Any(cid)
		de['status'] = json2.Any('cancelled')
		sess.append(mut de)
		term.print_delegate_end('cancelled', false)
		log_tool_result_entry(mut sess, agent, cid, '[cancelled by user]', true, false, 19)
		return true
	}
	if sub.status == 'ok' {
		mut de := map[string]json2.Any{}
		de['type'] = json2.Any('delegate_end')
		de['agent'] = json2.Any(agent)
		de['target'] = json2.Any(target)
		de['parent_call_id'] = json2.Any(cid)
		de['status'] = json2.Any('ok')
		sess.append(mut de)
		term.print_delegate_end('${sub.text.runes().len} chars', false)
		log_tool_result_entry(mut sess, agent, cid, sub.text, false, false, sub.text.len)
		return false
	}
	err := if sub.err_msg.len > 0 { sub.err_msg } else { 'delegate failed' }
	mut de := map[string]json2.Any{}
	de['type'] = json2.Any('delegate_end')
	de['agent'] = json2.Any(agent)
	de['target'] = json2.Any(target)
	de['parent_call_id'] = json2.Any(cid)
	de['status'] = json2.Any('error')
	sess.append(mut de)
	term.print_delegate_end('error: ${first_line_trunc(err, 80)}', true)
	log_tool_result_entry(mut sess, agent, cid, err, true, false, err.len)
	return false
}

fn run_agent_loop(cfg &AppConfig, agent string, is_sub bool, mut sess SessionState, mut tasks TaskStore, term &TermState) TurnResult {
	mut last_text := ''
	for round := 1; round <= 50; round++ {
		msgs, hist_manifest := sess.build_request(agent, cfg.ctx_window)
		sys_prompt := prepare_system_prompt(cfg, agent, sess, tasks, hist_manifest)
		res := provider_stream(cfg, agent, sys_prompt, msgs, term)
		if res.status == 'cancelled' {
			if res.text.len > 0 {
				mut tb := map[string]json2.Any{}
				tb['type'] = json2.Any('text')
				tb['text'] = json2.Any(res.text)
				mut m := map[string]json2.Any{}
				m['type'] = json2.Any('message')
				m['role'] = json2.Any('assistant')
				m['agent'] = json2.Any(agent)
				m['content'] = json2.Any([json2.Any(tb)])
				m['stop_reason'] = json2.Any('cancelled')
				sess.append(mut m)
			}
			if !is_sub {
				term.print_cancelled_line()
			}
			return TurnResult{
				status: 'cancelled'
				text: res.text
			}
		}
		if res.status == 'error' {
			if !is_sub {
				term.print_error_line(res.err_msg)
			}
			return TurnResult{
				status: 'error'
				err_msg: res.err_msg
			}
		}
		if res.text.len > 0 {
			last_text = res.text
		}
		mut blocks := []json2.Any{}
		if res.text.len > 0 {
			mut tb := map[string]json2.Any{}
			tb['type'] = json2.Any('text')
			tb['text'] = json2.Any(res.text)
			blocks << json2.Any(tb)
		}
		for tc in res.tool_calls {
			mut tb := map[string]json2.Any{}
			tb['type'] = json2.Any('tool_use')
			tb['id'] = json2.Any(tc.id)
			tb['name'] = json2.Any(tc.name)
			tb['input'] = json2.Any(tc.input)
			blocks << json2.Any(tb)
		}
		mut msg := map[string]json2.Any{}
		msg['type'] = json2.Any('message')
		msg['role'] = json2.Any('assistant')
		msg['agent'] = json2.Any(agent)
		msg['content'] = json2.Any(blocks)
		msg['stop_reason'] = json2.Any(res.stop_reason)
		if res.usage.has_usage {
			mut u := map[string]json2.Any{}
			u['in'] = json2.Any(res.usage.in_tok)
			u['out'] = json2.Any(res.usage.out_tok)
			u['cache_read'] = json2.Any(res.usage.cache_read)
			msg['usage'] = json2.Any(u)
		}
		sess.append(mut msg)

		if res.tool_calls.len == 0 {
			return TurnResult{
				status: 'ok'
				text: last_text
			}
		}
		mut any_cancel := false
		for tc in res.tool_calls {
			if any_cancel {
				break
			}
			if tc.name == 'delegate' {
				any_cancel = handle_delegate_call(cfg, agent, tc.id, tc.input, mut sess, mut
					tasks, term)
			} else {
				log_tool_use_entry(mut sess, agent, tc.id, tc.name, tc.input)
				term.print_tool_call(tc.name, format_tool_arg_summary(tc.name, tc.input))
				tr := dispatch_tool(agent, tc.name, tc.input, sess, mut tasks)
				sum, errs := format_tool_result_summary(tc.name, tr.content, tr.is_error, tr.hint)
				term.print_tool_result(sum, errs)
				log_tool_result_entry(mut sess, agent, tc.id, tr.content, tr.is_error, tr.truncated,
					tr.original_bytes)
				if tr.cancelled {
					if !is_sub {
						term.print_cancelled_line()
					}
					any_cancel = true
				}
			}
		}
		if any_cancel {
			return TurnResult{
				status: 'cancelled'
				text: last_text
			}
		}
	}
	if !is_sub {
		term.print_error_line('stopped after 50 model round-trips')
	}
	return TurnResult{
		status: 'loop_cap'
		err_msg: 'stopped after 50 model round-trips'
	}
}
