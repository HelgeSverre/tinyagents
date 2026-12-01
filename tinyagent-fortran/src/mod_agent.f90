module mod_agent
  use mod_posix
  use mod_util
  use mod_json
  use mod_types
  use mod_term
  use mod_session
  use mod_tools
  use mod_provider
  implicit none

  integer, parameter :: MAX_ROUND_TRIPS = 50

  type :: turn_result_t
    integer :: status = ST_OK
    character(len=:), allocatable :: final_text
    character(len=:), allocatable :: error_msg
  end type

contains

  recursive subroutine run_agent_loop(cfg, sess, agent, is_subagent, tres)
    type(config_t), intent(in) :: cfg
    type(session_t), intent(inout) :: sess
    integer, intent(in) :: agent
    logical, intent(in) :: is_subagent
    type(turn_result_t), intent(out) :: tres

    character(len=:), allocatable :: aname, last_text, manifest, task_md, sys_prompt, raw_args, stop_r
    character(len=:), allocatable :: rsum, arg_sum
    type(req_msg_t), allocatable :: msgs(:)
    integer :: n_msgs, round, i
    type(stream_result_t) :: sres
    type(log_entry_t) :: ent
    type(tool_result_t) :: tool_res, del_res
    type(turn_result_t) :: del_abort
    type(json_doc) :: vdoc
    logical :: err_style

    aname = agent_name(agent)
    last_text = ""
    tres = turn_result_t(status=ST_OK, final_text="", error_msg="")

    do round = 1, MAX_ROUND_TRIPS
      if (ta_is_interrupted() /= 0) then
        tres%status = ST_CANCELLED
        return
      end if

      call session_build_request(sess, agent, cfg%context_window, msgs, n_msgs, manifest)
      task_md = get_active_task_md(sess)
      sys_prompt = render_system_prompt(agent, cfg%agents(agent)%model, sess%cwd, &
                                        sess%git_branch, sess%has_git_branch, task_md, manifest)

      call provider_stream(cfg, agent, sys_prompt, msgs, n_msgs, sres)

      if (sres%status == ST_CANCELLED) then
        if (len(sres%text) > 0) then
          ent = log_entry_t(kind=ENT_MESSAGE, role="assistant", agent=aname, stop_reason="cancelled", n_blocks=0)
          call append_block(ent%blocks, ent%n_blocks, content_block_t(kind=BLK_TEXT, text=sres%text))
          call session_append_entry(sess, ent)
        end if
        if (.not. is_subagent) call print_cancelled_line()
        tres%status = ST_CANCELLED
        return
      end if

      if (sres%status == ST_IDLE_TIMEOUT .or. sres%status == ST_ERROR) then
        if (.not. is_subagent) call print_error_line(sres%error_msg)
        tres%status = ST_ERROR
        tres%error_msg = sres%error_msg
        return
      end if

      ! Assemble assistant message blocks
      ent = log_entry_t(kind=ENT_MESSAGE, role="assistant", agent=aname, usage=sres%usage, n_blocks=0)
      if (len(sres%text) > 0) then
        call append_block(ent%blocks, ent%n_blocks, content_block_t(kind=BLK_TEXT, text=sres%text))
        last_text = sres%text
      end if
      do i = 1, sres%n_calls
        raw_args = trim_ws(buf_str(sres%calls(i)%args_buf))
        if (len(raw_args) == 0) raw_args = "{}"
        call json_parse(raw_args, vdoc)
        if (.not. vdoc%ok) raw_args = "{}"
        call buf_clear(sres%calls(i)%args_buf)
        call buf_append(sres%calls(i)%args_buf, raw_args)
        call append_block(ent%blocks, ent%n_blocks, content_block_t( &
          kind=BLK_TOOL_USE, id=sres%calls(i)%call_id, name=sres%calls(i)%name, input_json=raw_args))
      end do

      stop_r = sres%stop_reason
      if (sres%n_calls > 0) stop_r = "tool_use"
      ent%stop_reason = stop_r
      if (ent%n_blocks > 0) call session_append_entry(sess, ent)

      if (sres%n_calls == 0) then
        if (stop_r == "max_tokens") then
          tres%status = ST_MAX_TOKENS
        else
          tres%status = ST_OK
        end if
        tres%final_text = last_text
        return
      end if

      ! Execute tool calls sequentially
      do i = 1, sres%n_calls
        raw_args = buf_str(sres%calls(i)%args_buf)
        call session_append_entry(sess, log_entry_t( &
          kind=ENT_TOOL_USE, agent=aname, call_id=sres%calls(i)%call_id, &
          tool_name=sres%calls(i)%name, input_json=raw_args))

        if (sres%calls(i)%name == "delegate") then
          call execute_delegate(cfg, sess, agent, sres%calls(i)%call_id, raw_args, del_res, del_abort)
          if (del_abort%status == ST_CANCELLED) then
            call session_append_entry(sess, log_entry_t( &
              kind=ENT_TOOL_RESULT, agent=aname, call_id=sres%calls(i)%call_id, &
              is_error=.true., result_content="[cancelled by user]", original_bytes=19))
            if (.not. is_subagent) call print_cancelled_line()
            tres%status = ST_CANCELLED
            return
          end if
          if (del_abort%status == ST_ERROR) then
            tres%status = ST_ERROR
            tres%error_msg = del_abort%error_msg
            return
          end if
          call session_append_entry(sess, log_entry_t( &
            kind=ENT_TOOL_RESULT, agent=aname, call_id=sres%calls(i)%call_id, &
            is_error=del_res%is_error, result_content=del_res%content, &
            truncated=del_res%truncated, original_bytes=del_res%original_bytes))
          cycle
        end if

        arg_sum = format_tool_arg_summary(sres%calls(i)%name, raw_args)
        call print_tool_call_line(sres%calls(i)%name, arg_sum)

        call dispatch_tool(sess, agent, sres%calls(i)%name, raw_args, tool_res)
        call format_tool_result_summary(sres%calls(i)%name, tool_res, rsum, err_style)
        call print_tool_result_line(rsum, err_style)

        call session_append_entry(sess, log_entry_t( &
          kind=ENT_TOOL_RESULT, agent=aname, call_id=sres%calls(i)%call_id, &
          is_error=tool_res%is_error, result_content=tool_res%content, &
          truncated=tool_res%truncated, original_bytes=tool_res%original_bytes))

        if (tool_res%cancelled .or. ta_is_interrupted() /= 0) then
          if (.not. is_subagent) call print_cancelled_line()
          tres%status = ST_CANCELLED
          return
        end if
      end do
    end do

    if (.not. is_subagent) call print_error_line("stopped after 50 model round-trips")
    tres%status = ST_LOOP_CAP
    tres%error_msg = "stopped after 50 model round-trips"
  end subroutine

  recursive subroutine execute_delegate(cfg, sess, caller, call_id, input_json, res, abort_res)
    type(config_t), intent(in) :: cfg
    type(session_t), intent(inout) :: sess
    integer, intent(in) :: caller
    character(len=*), intent(in) :: call_id, input_json
    type(tool_result_t), intent(out) :: res
    type(turn_result_t), intent(out) :: abort_res

    type(json_doc) :: doc
    character(len=:), allocatable :: target_str, brief, msg, summary
    integer :: target
    logical :: ok
    type(log_entry_t) :: uent
    type(turn_result_t) :: sub_res

    res = tool_result_t(content="", summary_hint="")
    abort_res = turn_result_t(status=ST_OK, final_text="", error_msg="")

    target_str = ""; brief = ""
    call json_parse(input_json, doc)
    if (doc%ok) then
      ok = j_get_str(doc, doc%root, "agent", target_str)
      ok = j_get_str(doc, doc%root, "brief", brief)
    end if

    call print_delegate_start_line(target_str, brief)

    if (.not. agent_allows_tool_name(caller, "delegate")) then
      msg = agent_name(caller) // " cannot delegate"
      call print_tool_result_line("error: " // msg, .true.)
      res%content = msg; res%is_error = .true.; res%original_bytes = len(msg); return
    end if

    if (.not. parse_agent_kind(target_str, target)) then
      msg = "unknown agent: " // target_str
      call print_tool_result_line("error: " // msg, .true.)
      res%content = msg; res%is_error = .true.; res%original_bytes = len(msg); return
    end if

    if (target == caller) then
      msg = "cannot delegate to self (" // target_str // ")"
      call print_tool_result_line("error: " // msg, .true.)
      res%content = msg; res%is_error = .true.; res%original_bytes = len(msg); return
    end if

    if (target == AGENT_CODER) then
      msg = "cannot delegate to coder (only explorer or planner)"
      call print_tool_result_line("error: " // msg, .true.)
      res%content = msg; res%is_error = .true.; res%original_bytes = len(msg); return
    end if

    call session_append_entry(sess, log_entry_t( &
      kind=ENT_DELEGATE_START, from_agent=agent_name(caller), &
      to_agent=target_str, parent_call_id=call_id, brief=brief))

    uent = log_entry_t(kind=ENT_MESSAGE, role="user", agent=target_str, n_blocks=0)
    call append_block(uent%blocks, uent%n_blocks, content_block_t(kind=BLK_TEXT, text=brief))
    call session_append_entry(sess, uent)

    call run_agent_loop(cfg, sess, target, .true., sub_res)

    select case (sub_res%status)
    case (ST_CANCELLED)
      call print_delegate_cancelled_line()
      abort_res%status = ST_CANCELLED
    case (ST_ERROR)
      call print_delegate_error_line(sub_res%error_msg)
      abort_res%status = ST_ERROR
      abort_res%error_msg = sub_res%error_msg
    case (ST_LOOP_CAP)
      msg = "sub-agent stopped after 50 model round-trips"
      call print_delegate_error_line(msg)
      res%content = msg; res%is_error = .true.; res%original_bytes = len(msg)
    case default
      summary = sub_res%final_text
      call session_append_entry(sess, log_entry_t( &
        kind=ENT_DELEGATE_END, from_agent=agent_name(caller), &
        to_agent=target_str, parent_call_id=call_id, summary=summary))
      call print_delegate_end_line(len(summary))
      res%content = summary; res%is_error = .false.; res%original_bytes = len(summary)
    end select
  end subroutine

end module mod_agent
