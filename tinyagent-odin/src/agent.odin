package tinyagent

import "core:encoding/json"
import "core:fmt"
import "core:strings"

MAX_ROUND_TRIPS :: 50

Turn_Status :: enum {
	End_Turn,
	Cancelled,
	Error,
	Loop_Cap,
	Max_Tokens,
}

Turn_Result :: struct {
	status:         Turn_Status,
	final_text:     string,
	error_msg:      string,
	error_printed:  bool,
}

@(private="file")
Pending_Tool_Call :: struct {
	call_id:   string,
	name:      string,
	args_buf:  strings.Builder,
}

@(private="file")
Stream_State :: struct {
	agent:          Agent_Kind,
	text_buf:       strings.Builder,
	prefix_printed: bool,
	ended_with_nl:  bool,
	tool_calls:     [dynamic]Pending_Tool_Call,
	call_idx_by_id: map[string]int,
}

@(private="file")
on_stream_delta :: proc(user_data: rawptr, delta: Delta) {
	st := (^Stream_State)(user_data)
	switch d in delta {
	case Delta_Text:
		if len(d.text) == 0 {
			return
		}
		if !st.prefix_printed {
			print_agent_prefix(st.agent)
			st.prefix_printed = true
		}
		write_stdout(d.text)
		strings.write_string(&st.text_buf, d.text)
		st.ended_with_nl = d.text[len(d.text) - 1] == '\n'

	case Delta_Tool_Use_Start:
		if _, exists := st.call_idx_by_id[d.call_id]; !exists {
			idx := len(st.tool_calls)
			append(&st.tool_calls, Pending_Tool_Call{
				call_id  = strings.clone(d.call_id),
				name     = strings.clone(d.name),
				args_buf = strings.builder_make(),
			})
			st.call_idx_by_id[d.call_id] = idx
		}

	case Delta_Tool_Use_Input:
		if idx, found := st.call_idx_by_id[d.call_id]; found {
			strings.write_string(&st.tool_calls[idx].args_buf, d.input_chunk)
		}

	case Delta_Thinking:
		// Optional dimmed rendering — skipped for clean golden conformance

	case Delta_Stop:
	}
}

run_agent_loop :: proc(cfg: ^Config, sess: ^Session, agent: Agent_Kind, is_subagent: bool) -> Turn_Result {
	acfg := cfg.agents[agent]
	tools := tools_for_agent(agent, context.temp_allocator)
	aname := agent_name(agent)
	last_text := ""

	for round := 0; round < MAX_ROUND_TRIPS; round += 1 {
		if g_interrupted {
			return Turn_Result{status = .Cancelled}
		}

		msgs, manifest := session_build_request(sess, agent, cfg.context_window, context.temp_allocator)
		task_md := get_active_task_markdown(sess, context.temp_allocator)
		sys_prompt := render_system_prompt(
			agent,
			acfg.model,
			sess.cwd,
			sess.git_branch,
			sess.has_git_branch,
			task_md,
			manifest,
			context.temp_allocator,
		)

		st := Stream_State{
			agent          = agent,
			text_buf       = strings.builder_make(),
			tool_calls     = make([dynamic]Pending_Tool_Call),
			call_idx_by_id = make(map[string]int),
		}
		defer {
			strings.builder_destroy(&st.text_buf)
			for &tc in st.tool_calls {
				strings.builder_destroy(&tc.args_buf)
			}
			delete(st.tool_calls)
			delete(st.call_idx_by_id)
		}

		outcome := provider_stream(cfg, acfg.provider, acfg.model, sys_prompt, msgs[:], tools, &st, on_stream_delta)

		// Ensure cursor is on a fresh line if any assistant text was printed
		if st.prefix_printed && !st.ended_with_nl {
			write_stdout("\n")
		}

		partial_text := strings.to_string(st.text_buf)

		switch outcome.status {
		case .Cancelled:
			// Keep non-empty partial assistant text with stop_reason: "cancelled" and no usage.
			// Before first token: log no assistant message.
			if len(partial_text) > 0 {
				blks := make([dynamic]Content_Block)
				append(&blks, Content_Text{text = strings.clone(partial_text)})
				session_append_entry(sess, Log_Entry{
					kind        = .Message,
					role        = "assistant",
					agent       = aname,
					content     = blks,
					stop_reason = "cancelled",
				})
			}
			if !is_subagent {
				print_cancelled_line()
			}
			return Turn_Result{status = .Cancelled}

		case .Idle_Timeout, .Error:
			// Never log an assistant message on provider error
			if !is_subagent {
				print_error_line(outcome.error_msg)
			}
			return Turn_Result{status = .Error, error_msg = outcome.error_msg, error_printed = !is_subagent}

		case .OK:
		}

		// Build assistant content blocks
		asst_blocks := make([dynamic]Content_Block)
		if len(partial_text) > 0 {
			append(&asst_blocks, Content_Text{text = strings.clone(partial_text)})
			last_text = strings.clone(partial_text)
		}

		Call_Item :: struct {
			call_id:    string,
			name:       string,
			input_json: string,
		}
		calls := make([dynamic]Call_Item, context.temp_allocator)
		for &tc in st.tool_calls {
			raw_args := strings.trim_space(strings.to_string(tc.args_buf))
			if len(raw_args) == 0 {
				raw_args = "{}"
			}
			// Validate/normalize JSON object
			if _, perr := json.parse_string(raw_args, parse_integers = true, allocator = context.temp_allocator); perr != nil {
				raw_args = "{}"
			}
			args_copy := strings.clone(raw_args)
			append(&asst_blocks, Content_Tool_Use{
				id         = tc.call_id,
				name       = tc.name,
				input_json = args_copy,
			})
			append(&calls, Call_Item{call_id = tc.call_id, name = tc.name, input_json = args_copy})
		}

		stop_reason := outcome.stop.reason
		if len(calls) > 0 {
			stop_reason = "tool_use"
		}

		if len(asst_blocks) > 0 {
			session_append_entry(sess, Log_Entry{
				kind        = .Message,
				role        = "assistant",
				agent       = aname,
				content     = asst_blocks,
				usage       = outcome.stop.usage,
				stop_reason = stop_reason,
			})
		}

		// If there are NO tool calls, we're done with this loop
		if len(calls) == 0 {
			if stop_reason == "max_tokens" {
				return Turn_Result{status = .Max_Tokens, final_text = last_text}
			}
			return Turn_Result{status = .End_Turn, final_text = last_text}
		}

		// Execute tool calls sequentially, interleaving standalone tool_use + tool_result entries
		for call in calls {
			session_append_entry(sess, Log_Entry{
				kind       = .Tool_Use,
				agent      = aname,
				call_id    = call.call_id,
				tool_name  = call.name,
				input_json = call.input_json,
			})

			if call.name == "delegate" {
				dres, abort_turn := execute_delegate(cfg, sess, agent, call.call_id, call.input_json)
				if abort_turn.status == .Cancelled {
					session_append_entry(sess, Log_Entry{
						kind           = .Tool_Result,
						agent          = aname,
						call_id        = call.call_id,
						is_error       = true,
						result_content = "[cancelled by user]",
						original_bytes = len("[cancelled by user]"),
					})
					if !is_subagent {
						print_cancelled_line()
					}
					return Turn_Result{status = .Cancelled}
				}
				if abort_turn.status == .Error {
					return Turn_Result{status = .Error, error_msg = abort_turn.error_msg, error_printed = true}
				}
				session_append_entry(sess, Log_Entry{
					kind           = .Tool_Result,
					agent          = aname,
					call_id        = call.call_id,
					is_error       = dres.is_error,
					result_content = dres.content,
					truncated      = dres.truncated,
					original_bytes = dres.original_bytes,
				})
				continue
			}

			arg_sum := format_tool_arg_summary(call.name, call.input_json, context.temp_allocator)
			print_tool_call_line(call.name, arg_sum)

			res: Tool_Result
			if td, allowed := find_tool_def(agent, call.name); !allowed || td.run == nil {
				res = Tool_Result{
					content  = fmt.aprintf("unknown or disallowed tool: %s", call.name),
					is_error = true,
				}
			} else {
				val, perr := json.parse_string(call.input_json, parse_integers = true, allocator = context.temp_allocator)
				input_obj: json.Object
				if perr == nil {
					if o, is_o := val.(json.Object); is_o {
						input_obj = o
					}
				}
				tctx := Tool_Ctx{session = sess, agent = agent}
				res = td.run(&tctx, input_obj)
			}

			rsum, err_style := format_tool_result_summary(call.name, res, context.temp_allocator)
			print_tool_result_line(rsum, err_style)

			session_append_entry(sess, Log_Entry{
				kind           = .Tool_Result,
				agent          = aname,
				call_id        = call.call_id,
				is_error       = res.is_error,
				result_content = res.content,
				truncated      = res.truncated,
				original_bytes = res.original_bytes,
			})

			if res.cancelled || g_interrupted {
				if !is_subagent {
					print_cancelled_line()
				}
				return Turn_Result{status = .Cancelled}
			}
		}
	}

	// Hit 50 round-trip cap
	if !is_subagent {
		print_error_line("stopped after 50 model round-trips")
	}
	return Turn_Result{
		status        = .Loop_Cap,
		error_msg     = "stopped after 50 model round-trips",
		error_printed = !is_subagent,
	}
}

@(private="file")
execute_delegate :: proc(
	cfg: ^Config,
	sess: ^Session,
	caller: Agent_Kind,
	call_id: string,
	input_json: string,
) -> (res: Tool_Result, abort: Turn_Result) {
	target_str := ""
	brief := ""
	if val, perr := json.parse_string(input_json, parse_integers = true, allocator = context.temp_allocator); perr == nil {
		if obj, is_o := val.(json.Object); is_o {
			target_str, _ = json_get_string(obj, "agent")
			brief, _      = json_get_string(obj, "brief")
		}
	}

	print_delegate_start_line(target_str, brief)

	if !agent_allows_tool(caller, "delegate") {
		msg := fmt.aprintf("%s cannot delegate", agent_name(caller))
		print_tool_result_line(fmt.tprintf("error: %s", msg), true)
		return Tool_Result{content = msg, is_error = true, original_bytes = len(msg)}, Turn_Result{status = .End_Turn}
	}

	target, valid := parse_agent_kind(target_str)
	if !valid {
		msg := fmt.aprintf("unknown agent: %s", target_str)
		print_tool_result_line(fmt.tprintf("error: %s", msg), true)
		return Tool_Result{content = msg, is_error = true, original_bytes = len(msg)}, Turn_Result{status = .End_Turn}
	}
	if target == caller {
		msg := fmt.aprintf("cannot delegate to self (%s)", target_str)
		print_tool_result_line(fmt.tprintf("error: %s", msg), true)
		return Tool_Result{content = msg, is_error = true, original_bytes = len(msg)}, Turn_Result{status = .End_Turn}
	}
	if target == .Coder {
		msg := fmt.aprintf("cannot delegate to %s (only explorer or planner)", target_str)
		print_tool_result_line(fmt.tprintf("error: %s", msg), true)
		return Tool_Result{content = msg, is_error = true, original_bytes = len(msg)}, Turn_Result{status = .End_Turn}
	}

	// Log delegate_start + sub-agent user message
	session_append_entry(sess, Log_Entry{
		kind           = .Delegate_Start,
		from_agent     = agent_name(caller),
		to_agent       = target_str,
		parent_call_id = call_id,
		brief          = brief,
	})
	sub_blks := make([dynamic]Content_Block)
	append(&sub_blks, Content_Text{text = strings.clone(brief)})
	session_append_entry(sess, Log_Entry{
		kind    = .Message,
		role    = "user",
		agent   = target_str,
		content = sub_blks,
	})

	sub_res := run_agent_loop(cfg, sess, target, true)

	switch sub_res.status {
	case .Cancelled:
		print_delegate_cancelled_line()
		return {}, Turn_Result{status = .Cancelled}

	case .Error:
		print_delegate_error_line(sub_res.error_msg)
		return {}, Turn_Result{status = .Error, error_msg = sub_res.error_msg, error_printed = true}

	case .Loop_Cap:
		msg := "sub-agent stopped after 50 model round-trips"
		print_delegate_error_line(msg)
		return Tool_Result{content = msg, is_error = true, original_bytes = len(msg)}, Turn_Result{status = .End_Turn}

	case .End_Turn, .Max_Tokens:
		summary := sub_res.final_text
		session_append_entry(sess, Log_Entry{
			kind           = .Delegate_End,
			from_agent     = agent_name(caller),
			to_agent       = target_str,
			parent_call_id = call_id,
			summary        = summary,
		})
		print_delegate_end_line(len(summary))
		return Tool_Result{content = summary, is_error = false, original_bytes = len(summary)}, Turn_Result{status = .End_Turn}
	}

	return Tool_Result{content = "", is_error = false}, Turn_Result{status = .End_Turn}
}
