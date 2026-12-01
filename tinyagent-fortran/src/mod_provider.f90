module mod_provider
  use, intrinsic :: iso_c_binding, only: c_int, c_null_char
  use, intrinsic :: iso_fortran_env, only: int64
  use mod_posix
  use mod_util
  use mod_json
  use mod_types
  use mod_term
  use mod_session
  use mod_tools
  implicit none

  type :: pending_call_t
    character(len=:), allocatable :: call_id
    character(len=:), allocatable :: name
    type(str_buf) :: args_buf
  end type

  type :: stream_result_t
    integer :: status = ST_OK
    character(len=:), allocatable :: error_msg
    character(len=:), allocatable :: stop_reason
    type(usage_t) :: usage
    character(len=:), allocatable :: text
    type(pending_call_t), allocatable :: calls(:)
    integer :: n_calls = 0
  end type

contains

  subroutine write_curl_quoted(b, s)
    type(str_buf), intent(inout) :: b
    character(len=*), intent(in) :: s
    integer :: i
    character(len=1) :: ch
    call buf_append_char(b, '"')
    do i = 1, len(s)
      ch = s(i:i)
      if (ch == '\' .or. ch == '"') call buf_append_char(b, '\')
      call buf_append_char(b, ch)
    end do
    call buf_append_char(b, '"')
  end subroutine

  function build_openai_payload(cfg, agent, model, sys_prompt, msgs, n_msgs, stream, max_tok) result(res)
    type(config_t), intent(in) :: cfg
    integer, intent(in) :: agent, n_msgs, max_tok
    character(len=*), intent(in) :: model, sys_prompt
    type(req_msg_t), intent(in) :: msgs(:)
    logical, intent(in) :: stream
    character(len=:), allocatable :: res
    type(str_buf) :: b, tbuf
    type(tool_def_t) :: td
    integer :: i, j, n_tc, k
    integer :: tc_indices(64)
    logical :: first_tool
    character(len=:), allocatable :: txt, args_s

    call buf_init(b, 2048)
    call buf_append(b, '{"model":')
    call buf_append_json_str(b, model)
    call buf_append(b, ',"stream":')
    if (stream) then
      call buf_append(b, 'true,"stream_options":{"include_usage":true}')
    else
      call buf_append(b, 'false')
    end if
    call buf_append(b, ',"max_completion_tokens":' // int_to_str(max_tok))
    if (allocated(cfg%reasoning_effort)) then
      if (len(cfg%reasoning_effort) > 0) then
        call buf_append(b, ',"reasoning_effort":')
        call buf_append_json_str(b, cfg%reasoning_effort)
      end if
    end if

    call buf_append(b, ',"messages":[{"role":"system","content":')
    call buf_append_json_str(b, sys_prompt)
    call buf_append_char(b, '}')

    do i = 1, n_msgs
      if (msgs(i)%role == "user") then
        call buf_init(tbuf, 128)
        do j = 1, msgs(i)%n_blocks
          if (msgs(i)%blocks(j)%kind == BLK_TOOL_RESULT) then
            call buf_append(b, ',{"role":"tool","tool_call_id":')
            call buf_append_json_str(b, msgs(i)%blocks(j)%id)
            call buf_append(b, ',"content":')
            if (msgs(i)%blocks(j)%is_error) then
              call buf_append_json_str(b, "Error: " // msgs(i)%blocks(j)%text)
            else
              call buf_append_json_str(b, msgs(i)%blocks(j)%text)
            end if
            call buf_append_char(b, '}')
          else if (msgs(i)%blocks(j)%kind == BLK_TEXT) then
            if (allocated(msgs(i)%blocks(j)%text)) call buf_append(tbuf, msgs(i)%blocks(j)%text)
          end if
        end do
        txt = buf_str(tbuf)
        if (len(txt) > 0) then
          call buf_append(b, ',{"role":"user","content":')
          call buf_append_json_str(b, txt)
          call buf_append_char(b, '}')
        end if
      else if (msgs(i)%role == "assistant") then
        call buf_init(tbuf, 128)
        n_tc = 0
        do j = 1, msgs(i)%n_blocks
          if (msgs(i)%blocks(j)%kind == BLK_TEXT) then
            if (allocated(msgs(i)%blocks(j)%text)) call buf_append(tbuf, msgs(i)%blocks(j)%text)
          else if (msgs(i)%blocks(j)%kind == BLK_TOOL_USE) then
            if (n_tc < 64) then
              n_tc = n_tc + 1
              tc_indices(n_tc) = j
            end if
          end if
        end do
        txt = buf_str(tbuf)
        call buf_append(b, ',{"role":"assistant","content":')
        if (len(txt) > 0) then
          call buf_append_json_str(b, txt)
        else if (n_tc > 0) then
          call buf_append(b, 'null')
        else
          call buf_append(b, '""')
        end if
        if (n_tc > 0) then
          call buf_append(b, ',"tool_calls":[')
          do k = 1, n_tc
            j = tc_indices(k)
            if (k > 1) call buf_append_char(b, ',')
            call buf_append(b, '{"id":')
            call buf_append_json_str(b, msgs(i)%blocks(j)%id)
            call buf_append(b, ',"type":"function","function":{"name":')
            call buf_append_json_str(b, msgs(i)%blocks(j)%name)
            call buf_append(b, ',"arguments":')
            args_s = "{}"
            if (allocated(msgs(i)%blocks(j)%input_json)) then
              if (len(msgs(i)%blocks(j)%input_json) > 0) args_s = msgs(i)%blocks(j)%input_json
            end if
            call buf_append_json_str(b, args_s)
            call buf_append(b, '}}')
          end do
          call buf_append_char(b, ']')
        end if
        call buf_append_char(b, '}')
      end if
    end do
    call buf_append_char(b, ']')

    call buf_append(b, ',"tools":[')
    first_tool = .true.
    do i = 1, N_TOOLS
      if (.not. TOOL_ALLOWED(i, agent)) cycle
      call get_tool_def(i, td)
      if (.not. first_tool) call buf_append_char(b, ',')
      first_tool = .false.
      call buf_append(b, '{"type":"function","function":{"name":')
      call buf_append_json_str(b, td%name)
      call buf_append(b, ',"description":')
      call buf_append_json_str(b, td%description)
      call buf_append(b, ',"parameters":' // td%input_schema // '}}')
    end do
    call buf_append(b, ']}')
    res = buf_str(b)
  end function

  function build_anthropic_payload(agent, model, sys_prompt, msgs, n_msgs, stream, max_tok) result(res)
    integer, intent(in) :: agent, n_msgs, max_tok
    character(len=*), intent(in) :: model, sys_prompt
    type(req_msg_t), intent(in) :: msgs(:)
    logical, intent(in) :: stream
    character(len=:), allocatable :: res
    type(req_msg_t), allocatable :: merged(:)
    integer :: n_merged, i, j, pass
    type(str_buf) :: b
    type(tool_def_t) :: td
    logical :: first_blk, first_tool
    character(len=:), allocatable :: inp

    ! Rule 5: merge consecutive same-role messages
    allocate(merged(max(1, n_msgs)))
    n_merged = 0
    do i = 1, n_msgs
      if (msgs(i)%n_blocks == 0) cycle
      if (n_merged > 0 .and. merged(n_merged)%role == msgs(i)%role) then
        do j = 1, msgs(i)%n_blocks
          call append_block(merged(n_merged)%blocks, merged(n_merged)%n_blocks, msgs(i)%blocks(j))
        end do
      else
        n_merged = n_merged + 1
        merged(n_merged)%role = msgs(i)%role
        merged(n_merged)%n_blocks = 0
        do j = 1, msgs(i)%n_blocks
          call append_block(merged(n_merged)%blocks, merged(n_merged)%n_blocks, msgs(i)%blocks(j))
        end do
      end if
    end do

    call buf_init(b, 2048)
    call buf_append(b, '{"model":')
    call buf_append_json_str(b, model)
    call buf_append(b, ',"max_tokens":' // int_to_str(max_tok) // ',"stream":')
    if (stream) then; call buf_append(b, 'true'); else; call buf_append(b, 'false'); end if
    call buf_append(b, ',"system":')
    call buf_append_json_str(b, sys_prompt)
    call buf_append(b, ',"messages":[')

    do i = 1, n_merged
      if (i > 1) call buf_append_char(b, ',')
      call buf_append(b, '{"role":')
      call buf_append_json_str(b, merged(i)%role)
      call buf_append(b, ',"content":[')
      first_blk = .true.
      ! Two passes for user messages so tool_result always precedes text
      do pass = 1, 2
        if (merged(i)%role /= "user" .and. pass == 2) exit
        do j = 1, merged(i)%n_blocks
          associate (blk => merged(i)%blocks(j))
            if (merged(i)%role == "user") then
              if (pass == 1 .and. blk%kind /= BLK_TOOL_RESULT) cycle
              if (pass == 2 .and. blk%kind == BLK_TOOL_RESULT) cycle
            end if
            select case (blk%kind)
            case (BLK_TEXT)
              if (.not. allocated(blk%text)) cycle
              if (len(blk%text) == 0) cycle
              if (.not. first_blk) call buf_append_char(b, ',')
              first_blk = .false.
              call buf_append(b, '{"type":"text","text":')
              call buf_append_json_str(b, blk%text)
              call buf_append_char(b, '}')
            case (BLK_TOOL_USE)
              if (.not. first_blk) call buf_append_char(b, ',')
              first_blk = .false.
              call buf_append(b, '{"type":"tool_use","id":')
              call buf_append_json_str(b, blk%id)
              call buf_append(b, ',"name":')
              call buf_append_json_str(b, blk%name)
              call buf_append(b, ',"input":')
              inp = "{}"
              if (allocated(blk%input_json)) then
                if (len(blk%input_json) > 0) inp = blk%input_json
              end if
              call buf_append(b, inp)
              call buf_append_char(b, '}')
            case (BLK_TOOL_RESULT)
              if (.not. first_blk) call buf_append_char(b, ',')
              first_blk = .false.
              call buf_append(b, '{"type":"tool_result","tool_use_id":')
              call buf_append_json_str(b, blk%id)
              call buf_append(b, ',"content":')
              call buf_append_json_str(b, blk%text)
              call buf_append(b, ',"is_error":')
              if (blk%is_error) then; call buf_append(b, 'true'); else; call buf_append(b, 'false'); end if
              call buf_append_char(b, '}')
            end select
          end associate
        end do
      end do
      call buf_append(b, ']}')
    end do
    call buf_append(b, '],"tools":[')
    first_tool = .true.
    do i = 1, N_TOOLS
      if (.not. TOOL_ALLOWED(i, agent)) cycle
      call get_tool_def(i, td)
      if (.not. first_tool) call buf_append_char(b, ',')
      first_tool = .false.
      call buf_append(b, '{"name":')
      call buf_append_json_str(b, td%name)
      call buf_append(b, ',"description":')
      call buf_append_json_str(b, td%description)
      call buf_append(b, ',"input_schema":' // td%input_schema // '}')
    end do
    call buf_append(b, ']}')
    res = buf_str(b)
  end function

  function build_curl_config(cfg, prov, body_path) result(res)
    type(config_t), intent(in) :: cfg
    integer, intent(in) :: prov
    character(len=*), intent(in) :: body_path
    character(len=:), allocatable :: res, url
    type(str_buf) :: b
    call buf_init(b, 512)
    if (prov == PROV_ANTHROPIC) then
      url = cfg%anthropic_base_url // "/v1/messages"
    else
      url = cfg%openai_base_url // "/chat/completions"
    end if
    call buf_append(b, "url = "); call write_curl_quoted(b, url); call buf_append_char(b, NL)
    call buf_append(b, 'header = "Content-Type: application/json"' // NL)
    call buf_append(b, 'header = "Expect:"' // NL)
    if (prov == PROV_ANTHROPIC) then
      call buf_append(b, "header = "); call write_curl_quoted(b, "x-api-key: " // cfg%anthropic_api_key); call buf_append_char(b, NL)
      call buf_append(b, 'header = "anthropic-version: 2023-06-01"' // NL)
    else
      call buf_append(b, "header = "); call write_curl_quoted(b, "Authorization: Bearer " // cfg%openai_api_key); call buf_append_char(b, NL)
    end if
    call buf_append(b, "data-binary = "); call write_curl_quoted(b, "@" // body_path); call buf_append_char(b, NL)
    res = buf_str(b)
  end function

  logical function write_temp_body(payload, out_path)
    character(len=*), intent(in) :: payload
    character(len=:), allocatable, intent(out) :: out_path
    character(len=:), allocatable :: base
    base = get_home_dir() // "/.tinyagent"
    call ensure_private_dir(base)
    out_path = base // "/.req-" // generate_uuid() // ".json"
    write_temp_body = fs_write_file(out_path, payload, int(o'600'), .false.)
  end function

  subroutine read_all_pipe(fd, out_str)
    integer(c_int), intent(in) :: fd
    character(len=:), allocatable, intent(out) :: out_str
    type(str_buf) :: b
    character(len=4096) :: chunk
    integer(c_int) :: n
    call buf_init(b, 256)
    do
      n = ta_poll_read(fd, 5000_c_int, chunk, 4096_c_int)
      if (n <= 0) exit
      call buf_append(b, chunk(1:n))
    end do
    out_str = buf_str(b)
  end subroutine

  logical function find_header_end(s, hend, bstart)
    character(len=*), intent(in) :: s
    integer, intent(out) :: hend, bstart
    integer :: icrlf, ilf
    icrlf = index(s, CR // NL // CR // NL)
    ilf   = index(s, NL // NL)
    if (icrlf > 0 .and. (ilf == 0 .or. icrlf < ilf)) then
      hend = icrlf - 1; bstart = icrlf + 4; find_header_end = .true.; return
    end if
    if (ilf > 0) then
      hend = ilf - 1; bstart = ilf + 2; find_header_end = .true.; return
    end if
    hend = 0; bstart = 0; find_header_end = .false.
  end function

  integer function parse_http_status(hdr)
    character(len=*), intent(in) :: hdr
    integer :: nl_i, sp1, sp2, v
    character(len=:), allocatable :: line, rest, cstr
    nl_i = index(hdr, NL)
    if (nl_i > 0) then; line = hdr(1:nl_i-1); else; line = hdr; end if
    sp1 = index(line, ' ')
    if (sp1 == 0) then; parse_http_status = 0; return; end if
    rest = trim_ws(line(sp1+1:))
    sp2 = index(rest, ' ')
    if (sp2 > 0) then; cstr = rest(1:sp2-1); else; cstr = rest; end if
    if (parse_int_str(cstr, v)) then
      parse_http_status = v
    else
      parse_http_status = 0
    end if
  end function

  function extract_http_error(status_code, body) result(res)
    integer, intent(in) :: status_code
    character(len=*), intent(in) :: body
    character(len=:), allocatable :: res, trimmed, msg
    type(json_doc) :: doc
    integer :: err_idx
    trimmed = trim_ws(body)
    if (len(trimmed) > 0) then
      call json_parse(trimmed, doc)
      if (doc%ok .and. doc%nodes(doc%root)%kind == J_OBJECT) then
        err_idx = j_get_child(doc, doc%root, "error")
        if (err_idx > 0 .and. j_get_str(doc, err_idx, "message", msg) .and. len(msg) > 0) then
          res = msg; return
        end if
        if (j_get_str(doc, doc%root, "message", msg) .and. len(msg) > 0) then
          res = msg; return
        end if
      end if
      res = "HTTP " // int_to_str(status_code) // ": " // first_line_truncated(trimmed, 200)
    else
      res = "HTTP " // int_to_str(status_code)
    end if
  end function

  ! Non-streaming --debug-prompt
  logical function provider_debug_prompt(cfg, agent, sys_prompt, user_text, raw_json, err_msg)
    type(config_t), intent(in) :: cfg
    integer, intent(in) :: agent
    character(len=*), intent(in) :: sys_prompt, user_text
    character(len=:), allocatable, intent(out) :: raw_json, err_msg
    type(req_msg_t) :: msgs(1)
    character(len=:), allocatable :: payload, body_path, curl_cfg, raw_out, raw_err, rem
    integer(c_int) :: pid, out_fd, err_fd, code, rc
    integer :: prov, hend, bstart, http_st

    provider_debug_prompt = .false.
    raw_json = ""; err_msg = ""
    prov = cfg%agents(agent)%provider
    msgs(1)%role = "user"
    msgs(1)%n_blocks = 0
    call append_block(msgs(1)%blocks, msgs(1)%n_blocks, content_block_t(kind=BLK_TEXT, text=user_text))

    if (prov == PROV_ANTHROPIC) then
      payload = build_anthropic_payload(agent, cfg%agents(agent)%model, sys_prompt, msgs, 1, .false., 1024)
    else
      payload = build_openai_payload(cfg, agent, cfg%agents(agent)%model, sys_prompt, msgs, 1, .false., 1024)
    end if

    if (.not. write_temp_body(payload, body_path)) then
      err_msg = "failed to write temp request body"; return
    end if
    curl_cfg = build_curl_config(cfg, prov, body_path)
    pid = ta_spawn_curl(curl_cfg, int(len(curl_cfg), c_int), out_fd, err_fd)
    if (pid < 0) then
      rc = ta_remove_file(body_path // c_null_char)
      err_msg = "failed to spawn curl"; return
    end if

    call read_all_pipe(out_fd, raw_out)
    call read_all_pipe(err_fd, raw_err)
    call ta_close_fd(out_fd)
    call ta_close_fd(err_fd)
    code = ta_reap_child(pid)
    rc = ta_remove_file(body_path // c_null_char)

    if (code /= 0) then
      err_msg = trim_ws(raw_err)
      if (len(err_msg) == 0) err_msg = "curl exited with " // int_to_str(int(code))
      return
    end if

    rem = raw_out
    http_st = 0
    do
      if (.not. find_header_end(rem, hend, bstart)) exit
      http_st = parse_http_status(rem(1:hend))
      rem = rem(bstart:)
      if (http_st >= 100 .and. http_st < 200) cycle
      exit
    end do

    if (http_st < 200 .or. http_st >= 300) then
      err_msg = extract_http_error(http_st, rem)
      return
    end if
    raw_json = rem
    provider_debug_prompt = .true.
  end function

  ! Streaming SSE request for OpenAI and Anthropic
  subroutine provider_stream(cfg, agent, sys_prompt, msgs, n_msgs, sres)
    type(config_t), intent(in) :: cfg
    integer, intent(in) :: agent, n_msgs
    character(len=*), intent(in) :: sys_prompt
    type(req_msg_t), intent(in) :: msgs(:)
    type(stream_result_t), intent(out) :: sres

    integer :: prov, http_st, hend, bstart, nl_i
    character(len=:), allocatable :: payload, body_path, curl_cfg, cur_event, raw_err, line, val, rem
    integer(c_int) :: pid, out_fd, err_fd, n, code, rc
    integer(int64) :: last_data_ms, idle_limit_ms
    logical :: in_headers, done_seen, prefix_printed, ended_nl
    type(str_buf) :: raw_buf, err_body, text_buf, data_buf
    character(len=8192) :: chunk
    ! Tool call index map (up to 64 concurrent tool calls per turn)
    integer :: map_idx(64), n_idx_map
    character(len=128) :: map_cid(64)

    sres%status = ST_OK
    sres%error_msg = ""
    sres%stop_reason = "end_turn"
    sres%usage = usage_t()
    sres%text = ""
    sres%n_calls = 0
    allocate(sres%calls(16))

    prov = cfg%agents(agent)%provider
    if (prov == PROV_ANTHROPIC) then
      payload = build_anthropic_payload(agent, cfg%agents(agent)%model, sys_prompt, msgs, n_msgs, .true., 32000)
    else
      payload = build_openai_payload(cfg, agent, cfg%agents(agent)%model, sys_prompt, msgs, n_msgs, .true., 32000)
    end if

    if (.not. write_temp_body(payload, body_path)) then
      sres%status = ST_ERROR; sres%error_msg = "failed to write temp request body"; return
    end if

    curl_cfg = build_curl_config(cfg, prov, body_path)
    pid = ta_spawn_curl(curl_cfg, int(len(curl_cfg), c_int), out_fd, err_fd)
    if (pid < 0) then
      rc = ta_remove_file(body_path // c_null_char)
      sres%status = ST_ERROR; sres%error_msg = "failed to spawn curl"; return
    end if
    call ta_set_active_pgid(pid)

    in_headers = .true.
    http_st = 0
    done_seen = .false.
    prefix_printed = .false.
    ended_nl = .false.
    cur_event = ""
    n_idx_map = 0
    call buf_init(raw_buf, 4096)
    call buf_init(err_body, 512)
    call buf_init(text_buf, 1024)
    call buf_init(data_buf, 512)

    last_data_ms = ta_monotonic_ms()
    idle_limit_ms = int(cfg%idle_timeout_s, int64) * 1000_int64

    do
      if (ta_is_interrupted() /= 0) then
        call ta_kill_group_and_reap(pid, 200_c_int)
        sres%status = ST_CANCELLED
        exit
      end if

      n = ta_poll_read(out_fd, 100_c_int, chunk, 8192_c_int)
      if (n == -2 .or. ta_is_interrupted() /= 0) then
        call ta_kill_group_and_reap(pid, 200_c_int)
        sres%status = ST_CANCELLED
        exit
      else if (n == 0) then
        if ((ta_monotonic_ms() - last_data_ms) >= idle_limit_ms) then
          call ta_kill_group_and_reap(pid, 200_c_int)
          sres%status = ST_IDLE_TIMEOUT
          sres%error_msg = "no data from " // provider_name(prov) // " for " // int_to_str(cfg%idle_timeout_s) // "s"
          exit
        end if
        cycle
      else if (n < 0) then
        exit ! EOF
      end if

      last_data_ms = ta_monotonic_ms()
      call buf_append(raw_buf, chunk(1:n))

      if (in_headers) then
        do while (in_headers)
          rem = buf_str(raw_buf)
          if (.not. find_header_end(rem, hend, bstart)) exit
          http_st = parse_http_status(rem(1:hend))
          call buf_clear(raw_buf)
          if (bstart <= len(rem)) call buf_append(raw_buf, rem(bstart:))
          if (http_st >= 100 .and. http_st < 200) cycle
          in_headers = .false.
        end do
      end if

      if (.not. in_headers) then
        if (http_st < 200 .or. http_st >= 300) then
          call buf_append(err_body, buf_str(raw_buf))
          call buf_clear(raw_buf)
        else
          call drain_sse_lines()
          if (sres%status /= ST_OK .or. done_seen) then
            if (sres%status /= ST_OK) call ta_kill_group_and_reap(pid, 200_c_int)
            exit
          end if
        end if
      end if
    end do

    ! Flush any remaining buffered SSE lines on EOF
    if (sres%status == ST_OK .and. .not. in_headers .and. http_st >= 200 .and. http_st < 300 .and. .not. done_seen) then
      if (raw_buf%len > 0) then
        call buf_append_char(raw_buf, NL)
        call drain_sse_lines()
      end if
      if (data_buf%len > 0) then
        call handle_sse_frame(cur_event, buf_str(data_buf))
        call buf_clear(data_buf)
      end if
    end if

    if (prefix_printed .and. .not. ended_nl) call write_stdout(NL)
    sres%text = buf_str(text_buf)

    call ta_set_active_pgid(0_c_int)
    call read_all_pipe(err_fd, raw_err)
    call ta_close_fd(out_fd)
    call ta_close_fd(err_fd)
    if (sres%status == ST_OK) then
      code = ta_reap_child(pid)
    else
      code = 0
    end if
    rc = ta_remove_file(body_path // c_null_char)

    if (sres%status == ST_OK) then
      if (ta_is_interrupted() /= 0) then
        sres%status = ST_CANCELLED
      else if (.not. in_headers .and. (http_st < 200 .or. http_st >= 300)) then
        sres%status = ST_ERROR
        sres%error_msg = extract_http_error(http_st, buf_str(err_body))
      else if (in_headers .or. (code /= 0 .and. .not. done_seen)) then
        sres%status = ST_ERROR
        sres%error_msg = trim_ws(raw_err)
        if (len(sres%error_msg) == 0) sres%error_msg = "transport error (curl exit " // int_to_str(int(code)) // ")"
      end if
    end if

  contains

    subroutine drain_sse_lines()
      character(len=:), allocatable :: cur_s
      do
        cur_s = buf_str(raw_buf)
        nl_i = index(cur_s, NL)
        if (nl_i == 0) exit
        line = cur_s(1:nl_i-1)
        if (len(line) > 0) then
          if (line(len(line):len(line)) == CR) line = line(1:len(line)-1)
        end if
        call buf_clear(raw_buf)
        if (nl_i < len(cur_s)) call buf_append(raw_buf, cur_s(nl_i+1:))

        if (len(line) == 0) then
          if (data_buf%len > 0) then
            call handle_sse_frame(cur_event, buf_str(data_buf))
            call buf_clear(data_buf)
          end if
          cur_event = ""
          if (sres%status /= ST_OK .or. done_seen) return
        else if (starts_with(line, "event:")) then
          cur_event = trim_ws(line(7:))
        else if (starts_with(line, "data:")) then
          val = line(6:)
          if (len(val) > 0) then
            if (val(1:1) == ' ') val = val(2:)
          end if
          if (data_buf%len > 0) call buf_append_char(data_buf, NL)
          call buf_append(data_buf, val)
        end if
      end do
    end subroutine

    subroutine emit_text(txt)
      character(len=*), intent(in) :: txt
      if (len(txt) == 0) return
      if (.not. prefix_printed) then
        call print_agent_prefix(agent)
        prefix_printed = .true.
      end if
      call write_stdout(txt)
      call buf_append(text_buf, txt)
      ended_nl = (txt(len(txt):len(txt)) == NL)
    end subroutine

    subroutine register_tool_start(t_idx, cid, tname)
      integer, intent(in) :: t_idx
      character(len=*), intent(in) :: cid, tname
      integer :: k
      type(pending_call_t), allocatable :: tmp(:)
      ! Record index -> call_id
      do k = 1, n_idx_map
        if (map_idx(k) == t_idx) then
          map_cid(k) = cid
          exit
        end if
      end do
      if (k > n_idx_map .and. n_idx_map < 64) then
        n_idx_map = n_idx_map + 1
        map_idx(n_idx_map) = t_idx
        map_cid(n_idx_map) = cid
      end if
      ! Ensure call exists in sres%calls
      do k = 1, sres%n_calls
        if (sres%calls(k)%call_id == cid) return
      end do
      if (sres%n_calls >= size(sres%calls)) then
        allocate(tmp(size(sres%calls) * 2))
        tmp(1:sres%n_calls) = sres%calls(1:sres%n_calls)
        call move_alloc(tmp, sres%calls)
      end if
      sres%n_calls = sres%n_calls + 1
      sres%calls(sres%n_calls)%call_id = cid
      sres%calls(sres%n_calls)%name = tname
      call buf_init(sres%calls(sres%n_calls)%args_buf, 128)
    end subroutine

    subroutine append_tool_args_by_idx(t_idx, chunk_s)
      integer, intent(in) :: t_idx
      character(len=*), intent(in) :: chunk_s
      integer :: k, m
      character(len=:), allocatable :: cid
      if (len(chunk_s) == 0) return
      cid = ""
      do k = 1, n_idx_map
        if (map_idx(k) == t_idx) then
          cid = trim(map_cid(k)); exit
        end if
      end do
      if (len(cid) == 0) return
      do m = 1, sres%n_calls
        if (sres%calls(m)%call_id == cid) then
          call buf_append(sres%calls(m)%args_buf, chunk_s)
          return
        end if
      end do
    end subroutine

    subroutine handle_sse_frame(ev_name, data_str)
      character(len=*), intent(in) :: ev_name, data_str
      character(len=:), allocatable :: trimmed, emsg, fr, txt, cid, fn_name, achunk, ev, cbt, dt, sr_s
      type(json_doc) :: doc
      integer :: r, err_i, u_i, det_i, ch_i, c0, d_i, tcs_i, cur, idx_v, fn_i, msg_i, cb_i, iv
      logical :: ok

      trimmed = trim_ws(data_str)
      if (len(trimmed) == 0) return

      if (prov == PROV_OPENAI) then
        if (trimmed == "[DONE]") then
          done_seen = .true.; return
        end if
        call json_parse(trimmed, doc)
        if (.not. doc%ok) return
        r = doc%root
        if (doc%nodes(r)%kind /= J_OBJECT) return

        err_i = j_get_child(doc, r, "error")
        if (err_i > 0 .and. j_get_str(doc, err_i, "message", emsg)) then
          sres%status = ST_ERROR; sres%error_msg = emsg; return
        end if

        u_i = j_get_child(doc, r, "usage")
        if (u_i > 0 .and. doc%nodes(u_i)%kind == J_OBJECT) then
          if (j_get_int(doc, u_i, "prompt_tokens", iv)) then
            sres%usage%input = iv; sres%usage%present = .true.
          end if
          if (j_get_int(doc, u_i, "completion_tokens", iv)) then
            sres%usage%output = iv; sres%usage%present = .true.
          end if
          det_i = j_get_child(doc, u_i, "prompt_tokens_details")
          if (det_i > 0 .and. j_get_int(doc, det_i, "cached_tokens", iv)) then
            sres%usage%cache_read = iv
          end if
        end if

        ch_i = j_get_child(doc, r, "choices")
        c0 = j_array_item(doc, ch_i, 1)
        if (c0 > 0 .and. doc%nodes(c0)%kind == J_OBJECT) then
          if (j_get_str(doc, c0, "finish_reason", fr) .and. len(fr) > 0) then
            select case (fr)
            case ("stop");       sres%stop_reason = "end_turn"
            case ("tool_calls"); sres%stop_reason = "tool_use"
            case ("length");     sres%stop_reason = "max_tokens"
            case default;        sres%stop_reason = "end_turn"
            end select
          end if
          d_i = j_get_child(doc, c0, "delta")
          if (d_i > 0 .and. doc%nodes(d_i)%kind == J_OBJECT) then
            if (j_get_str(doc, d_i, "content", txt) .and. len(txt) > 0) call emit_text(txt)
            tcs_i = j_get_child(doc, d_i, "tool_calls")
            if (tcs_i > 0 .and. doc%nodes(tcs_i)%kind == J_ARRAY) then
              cur = doc%nodes(tcs_i)%first_child
              do while (cur > 0)
                if (doc%nodes(cur)%kind == J_OBJECT) then
                  if (.not. j_get_int(doc, cur, "index", idx_v)) idx_v = 0
                  fn_i = j_get_child(doc, cur, "function")
                  if (j_get_str(doc, cur, "id", cid) .and. len(cid) > 0) then
                    fn_name = ""
                    if (fn_i > 0) ok = j_get_str(doc, fn_i, "name", fn_name)
                    call register_tool_start(idx_v, cid, fn_name)
                  end if
                  if (fn_i > 0) then
                    if (j_get_str(doc, fn_i, "arguments", achunk) .and. len(achunk) > 0) then
                      call append_tool_args_by_idx(idx_v, achunk)
                    end if
                  end if
                end if
                cur = doc%nodes(cur)%next_sibling
              end do
            end if
          end if
        end if
      else
        ! Anthropic Messages SSE
        call json_parse(trimmed, doc)
        if (.not. doc%ok) return
        r = doc%root
        if (doc%nodes(r)%kind /= J_OBJECT) return
        ev = ev_name
        if (len(ev) == 0) ok = j_get_str(doc, r, "type", ev)

        select case (ev)
        case ("error")
          err_i = j_get_child(doc, r, "error")
          if (err_i > 0 .and. j_get_str(doc, err_i, "message", emsg)) then
            sres%status = ST_ERROR; sres%error_msg = emsg
          else
            sres%status = ST_ERROR; sres%error_msg = "anthropic stream error"
          end if
        case ("message_start")
          msg_i = j_get_child(doc, r, "message")
          if (msg_i > 0) then
            u_i = j_get_child(doc, msg_i, "usage")
            if (u_i > 0) then
              if (j_get_int(doc, u_i, "input_tokens", iv)) then
                sres%usage%input = iv; sres%usage%present = .true.
              end if
              if (j_get_int(doc, u_i, "output_tokens", iv)) then
                sres%usage%output = iv; sres%usage%present = .true.
              end if
              if (j_get_int(doc, u_i, "cache_read_input_tokens", iv)) then
                sres%usage%cache_read = iv
              end if
            end if
          end if
        case ("content_block_start")
          if (.not. j_get_int(doc, r, "index", idx_v)) idx_v = 0
          cb_i = j_get_child(doc, r, "content_block")
          if (cb_i > 0 .and. j_get_str(doc, cb_i, "type", cbt)) then
            if (cbt == "tool_use") then
              ok = j_get_str(doc, cb_i, "id", cid)
              ok = j_get_str(doc, cb_i, "name", fn_name)
              call register_tool_start(idx_v, cid, fn_name)
            else if (cbt == "text") then
              if (j_get_str(doc, cb_i, "text", txt) .and. len(txt) > 0) call emit_text(txt)
            end if
          end if
        case ("content_block_delta")
          if (.not. j_get_int(doc, r, "index", idx_v)) idx_v = 0
          d_i = j_get_child(doc, r, "delta")
          if (d_i > 0 .and. j_get_str(doc, d_i, "type", dt)) then
            if (dt == "text_delta") then
              if (j_get_str(doc, d_i, "text", txt) .and. len(txt) > 0) call emit_text(txt)
            else if (dt == "input_json_delta") then
              if (j_get_str(doc, d_i, "partial_json", achunk) .and. len(achunk) > 0) then
                call append_tool_args_by_idx(idx_v, achunk)
              end if
            end if
          end if
        case ("message_delta")
          d_i = j_get_child(doc, r, "delta")
          if (d_i > 0) then
            if (j_get_str(doc, d_i, "stop_reason", sr_s) .and. len(sr_s) > 0) sres%stop_reason = sr_s
          end if
          u_i = j_get_child(doc, r, "usage")
          if (u_i > 0) then
            if (j_get_int(doc, u_i, "output_tokens", iv)) then
              sres%usage%output = iv; sres%usage%present = .true.
            end if
            if (j_get_int(doc, u_i, "input_tokens", iv)) then
              sres%usage%input = iv; sres%usage%present = .true.
            end if
          end if
        case ("message_stop")
          done_seen = .true.
        end select
      end if
    end subroutine

  end subroutine

end module mod_provider
