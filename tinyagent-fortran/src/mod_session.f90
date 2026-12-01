module mod_session
  use, intrinsic :: iso_c_binding, only: c_int, c_null_char
  use, intrinsic :: iso_fortran_env, only: int64
  use mod_posix
  use mod_util
  use mod_json
  use mod_types
  use mod_term, only: str_item_t
  implicit none

  type :: session_t
    character(len=:), allocatable :: id
    character(len=:), allocatable :: path
    logical :: file_created = .false.
    character(len=:), allocatable :: cwd
    character(len=:), allocatable :: git_branch
    logical :: has_git_branch = .false.
    integer :: root_agent = AGENT_CODER
    character(len=:), allocatable :: root_model
    type(log_entry_t), allocatable :: entries(:)
    integer :: n_entries = 0
  end type

contains

  function sessions_dir() result(res)
    character(len=:), allocatable :: res
    res = get_home_dir() // "/.tinyagent/sessions"
  end function

  subroutine ensure_private_dir(dir)
    character(len=*), intent(in) :: dir
    if (.not. fs_is_dir(dir)) call fs_mkdir_p(dir, int(o'700'))
  end subroutine

  subroutine session_init_new(s, cwd, git_branch, has_git, agent, model)
    type(session_t), intent(out) :: s
    character(len=*), intent(in) :: cwd, git_branch, model
    logical, intent(in) :: has_git
    integer, intent(in) :: agent
    s%id = generate_ulid()
    s%path = sessions_dir() // "/" // s%id // ".jsonl"
    s%file_created = .false.
    s%cwd = cwd
    s%git_branch = git_branch
    s%has_git_branch = has_git
    s%root_agent = agent
    s%root_model = model
    s%n_entries = 0
    allocate(s%entries(16))
  end subroutine

  subroutine session_push_mem(s, e)
    type(session_t), intent(inout) :: s
    type(log_entry_t), intent(in) :: e
    type(log_entry_t), allocatable :: tmp(:)
    integer :: cap
    if (.not. allocated(s%entries)) then
      allocate(s%entries(16))
    else if (s%n_entries >= size(s%entries)) then
      cap = size(s%entries) * 2
      allocate(tmp(cap))
      tmp(1:s%n_entries) = s%entries(1:s%n_entries)
      call move_alloc(tmp, s%entries)
    end if
    s%n_entries = s%n_entries + 1
    s%entries(s%n_entries) = e
  end subroutine

  function serialize_entry(e) result(res)
    type(log_entry_t), intent(in) :: e
    character(len=:), allocatable :: res
    type(str_buf) :: b
    integer :: i
    character(len=:), allocatable :: inp

    call buf_init(b, 256)
    call buf_append(b, '{"type":')

    select case (e%kind)
    case (ENT_SESSION_START)
      call buf_append(b, '"session_start","id":')
      call buf_append_json_str(b, e%id)
      call buf_append(b, ',"ts":')
      call buf_append_json_str(b, e%ts)
      call buf_append(b, ',"cwd":')
      call buf_append_json_str(b, e%cwd)
      call buf_append(b, ',"git_branch":')
      if (e%has_git_branch .and. allocated(e%git_branch)) then
        if (len(e%git_branch) > 0) then
          call buf_append_json_str(b, e%git_branch)
        else
          call buf_append(b, 'null')
        end if
      else
        call buf_append(b, 'null')
      end if
      call buf_append(b, ',"agent":')
      call buf_append_json_str(b, e%agent)
      call buf_append(b, ',"model":')
      call buf_append_json_str(b, e%model)

    case (ENT_MESSAGE)
      call buf_append(b, '"message","id":')
      call buf_append_json_str(b, e%id)
      call buf_append(b, ',"ts":')
      call buf_append_json_str(b, e%ts)
      call buf_append(b, ',"role":')
      call buf_append_json_str(b, e%role)
      call buf_append(b, ',"agent":')
      call buf_append_json_str(b, e%agent)
      call buf_append(b, ',"content":[')
      do i = 1, e%n_blocks
        if (i > 1) call buf_append_char(b, ',')
        select case (e%blocks(i)%kind)
        case (BLK_TEXT)
          call buf_append(b, '{"type":"text","text":')
          if (allocated(e%blocks(i)%text)) then
            call buf_append_json_str(b, e%blocks(i)%text)
          else
            call buf_append(b, '""')
          end if
          call buf_append_char(b, '}')
        case (BLK_TOOL_USE)
          call buf_append(b, '{"type":"tool_use","id":')
          call buf_append_json_str(b, e%blocks(i)%id)
          call buf_append(b, ',"name":')
          call buf_append_json_str(b, e%blocks(i)%name)
          call buf_append(b, ',"input":')
          if (allocated(e%blocks(i)%input_json)) then
            inp = e%blocks(i)%input_json
          else
            inp = "{}"
          end if
          if (len(inp) == 0) inp = "{}"
          call buf_append(b, inp)
          call buf_append_char(b, '}')
        case (BLK_TOOL_RESULT)
          call buf_append(b, '{"type":"tool_result","tool_use_id":')
          call buf_append_json_str(b, e%blocks(i)%id)
          call buf_append(b, ',"content":')
          call buf_append_json_str(b, e%blocks(i)%text)
          call buf_append(b, ',"is_error":')
          if (e%blocks(i)%is_error) then
            call buf_append(b, 'true')
          else
            call buf_append(b, 'false')
          end if
          call buf_append_char(b, '}')
        case (BLK_THINKING)
          call buf_append(b, '{"type":"thinking","thinking":')
          call buf_append_json_str(b, e%blocks(i)%text)
          call buf_append_char(b, '}')
        end select
      end do
      call buf_append_char(b, ']')
      if (e%usage%present) then
        call buf_append(b, ',"usage":{"in":' // int_to_str(e%usage%input) // &
                           ',"out":' // int_to_str(e%usage%output) // &
                           ',"cache_read":' // int_to_str(e%usage%cache_read) // '}')
      end if
      if (allocated(e%stop_reason)) then
        if (len(e%stop_reason) > 0) then
          call buf_append(b, ',"stop_reason":')
          call buf_append_json_str(b, e%stop_reason)
        end if
      end if

    case (ENT_TOOL_USE)
      call buf_append(b, '"tool_use","id":')
      call buf_append_json_str(b, e%id)
      call buf_append(b, ',"ts":')
      call buf_append_json_str(b, e%ts)
      call buf_append(b, ',"agent":')
      call buf_append_json_str(b, e%agent)
      call buf_append(b, ',"call_id":')
      call buf_append_json_str(b, e%call_id)
      call buf_append(b, ',"name":')
      call buf_append_json_str(b, e%tool_name)
      call buf_append(b, ',"input":')
      if (allocated(e%input_json)) then
        inp = e%input_json
      else
        inp = "{}"
      end if
      if (len(inp) == 0) inp = "{}"
      call buf_append(b, inp)

    case (ENT_TOOL_RESULT)
      call buf_append(b, '"tool_result","id":')
      call buf_append_json_str(b, e%id)
      call buf_append(b, ',"ts":')
      call buf_append_json_str(b, e%ts)
      call buf_append(b, ',"agent":')
      call buf_append_json_str(b, e%agent)
      call buf_append(b, ',"call_id":')
      call buf_append_json_str(b, e%call_id)
      call buf_append(b, ',"is_error":')
      if (e%is_error) then; call buf_append(b, 'true'); else; call buf_append(b, 'false'); end if
      call buf_append(b, ',"content":')
      if (allocated(e%result_content)) then
        call buf_append_json_str(b, e%result_content)
      else
        call buf_append(b, '""')
      end if
      call buf_append(b, ',"truncated":')
      if (e%truncated) then; call buf_append(b, 'true'); else; call buf_append(b, 'false'); end if
      call buf_append(b, ',"original_bytes":' // int_to_str(e%original_bytes))

    case (ENT_DELEGATE_START)
      call buf_append(b, '"delegate_start","id":')
      call buf_append_json_str(b, e%id)
      call buf_append(b, ',"ts":')
      call buf_append_json_str(b, e%ts)
      call buf_append(b, ',"from":')
      call buf_append_json_str(b, e%from_agent)
      call buf_append(b, ',"to":')
      call buf_append_json_str(b, e%to_agent)
      call buf_append(b, ',"parent_call_id":')
      call buf_append_json_str(b, e%parent_call_id)
      call buf_append(b, ',"brief":')
      call buf_append_json_str(b, e%brief)

    case (ENT_DELEGATE_END)
      call buf_append(b, '"delegate_end","id":')
      call buf_append_json_str(b, e%id)
      call buf_append(b, ',"ts":')
      call buf_append_json_str(b, e%ts)
      call buf_append(b, ',"from":')
      call buf_append_json_str(b, e%from_agent)
      call buf_append(b, ',"to":')
      call buf_append_json_str(b, e%to_agent)
      call buf_append(b, ',"parent_call_id":')
      call buf_append_json_str(b, e%parent_call_id)
      call buf_append(b, ',"summary":')
      call buf_append_json_str(b, e%summary)
    end select

    call buf_append_char(b, '}')
    res = buf_str(b)
  end function

  recursive subroutine session_append_entry(s, entry_in)
    type(session_t), intent(inout) :: s
    type(log_entry_t), intent(in) :: entry_in
    type(log_entry_t) :: e, start_e
    character(len=:), allocatable :: line
    logical :: ok

    if (.not. s%file_created) then
      call ensure_private_dir(get_home_dir() // "/.tinyagent")
      call ensure_private_dir(sessions_dir())
      s%file_created = .true.
      start_e%kind = ENT_SESSION_START
      start_e%id = generate_ulid()
      start_e%ts = now_rfc3339_ms()
      start_e%cwd = s%cwd
      start_e%git_branch = s%git_branch
      start_e%has_git_branch = s%has_git_branch
      start_e%agent = agent_name(s%root_agent)
      start_e%model = s%root_model
      call session_append_entry(s, start_e)
    end if

    e = entry_in
    if (.not. allocated(e%id)) then
      e%id = generate_ulid()
    else if (len(e%id) == 0) then
      e%id = generate_ulid()
    end if
    if (.not. allocated(e%ts)) then
      e%ts = now_rfc3339_ms()
    else if (len(e%ts) == 0) then
      e%ts = now_rfc3339_ms()
    end if

    line = serialize_entry(e)
    e%raw_line = line
    ok = fs_write_file(s%path, line // NL, int(o'600'), .true.)
    call session_push_mem(s, e)
  end subroutine

  logical function parse_log_entry(line, e)
    character(len=*), intent(in) :: line
    type(log_entry_t), intent(out) :: e
    character(len=:), allocatable :: trimmed, typ, sv, btype
    type(json_doc) :: doc
    integer :: r, arr_idx, cur, u_idx, inp_idx, iv
    logical :: ok, bv
    type(content_block_t) :: blk

    parse_log_entry = .false.
    trimmed = trim_ws(line)
    if (len(trimmed) == 0) return
    call json_parse(trimmed, doc)
    if (.not. doc%ok) return
    r = doc%root
    if (doc%nodes(r)%kind /= J_OBJECT) return
    if (.not. j_get_str(doc, r, "type", typ)) return

    e%raw_line = trimmed
    if (j_get_str(doc, r, "id", sv)) then; e%id = sv; else; e%id = ""; end if
    if (j_get_str(doc, r, "ts", sv)) then; e%ts = sv; else; e%ts = ""; end if

    select case (typ)
    case ("session_start")
      e%kind = ENT_SESSION_START
      if (j_get_str(doc, r, "cwd", sv)) then; e%cwd = sv; else; e%cwd = ""; end if
      if (j_get_str(doc, r, "git_branch", sv)) then
        e%git_branch = sv
        e%has_git_branch = (len(sv) > 0)
      else
        e%git_branch = ""
        e%has_git_branch = .false.
      end if
      if (j_get_str(doc, r, "agent", sv)) then; e%agent = sv; else; e%agent = "coder"; end if
      if (j_get_str(doc, r, "model", sv)) then; e%model = sv; else; e%model = ""; end if

    case ("message")
      e%kind = ENT_MESSAGE
      if (j_get_str(doc, r, "role", sv)) then; e%role = sv; else; e%role = ""; end if
      if (j_get_str(doc, r, "agent", sv)) then; e%agent = sv; else; e%agent = ""; end if
      if (j_get_str(doc, r, "stop_reason", sv)) then; e%stop_reason = sv; else; e%stop_reason = ""; end if
      e%n_blocks = 0
      arr_idx = j_get_child(doc, r, "content")
      if (arr_idx > 0 .and. doc%nodes(arr_idx)%kind == J_ARRAY) then
        cur = doc%nodes(arr_idx)%first_child
        do while (cur > 0)
          if (doc%nodes(cur)%kind == J_OBJECT) then
            if (j_get_str(doc, cur, "type", btype)) then
              blk = content_block_t()
              select case (btype)
              case ("text")
                blk%kind = BLK_TEXT
                ok = j_get_str(doc, cur, "text", blk%text)
                call append_block(e%blocks, e%n_blocks, blk)
              case ("tool_use")
                blk%kind = BLK_TOOL_USE
                ok = j_get_str(doc, cur, "id", blk%id)
                ok = j_get_str(doc, cur, "name", blk%name)
                inp_idx = j_get_child(doc, cur, "input")
                if (inp_idx > 0) then
                  blk%input_json = j_serialize(doc, inp_idx)
                else
                  blk%input_json = "{}"
                end if
                call append_block(e%blocks, e%n_blocks, blk)
              case ("tool_result")
                blk%kind = BLK_TOOL_RESULT
                ok = j_get_str(doc, cur, "tool_use_id", blk%id)
                ok = j_get_str(doc, cur, "content", blk%text)
                ok = j_get_bool(doc, cur, "is_error", blk%is_error)
                call append_block(e%blocks, e%n_blocks, blk)
              case ("thinking")
                blk%kind = BLK_THINKING
                ok = j_get_str(doc, cur, "thinking", blk%text)
                call append_block(e%blocks, e%n_blocks, blk)
              end select
            end if
          end if
          cur = doc%nodes(cur)%next_sibling
        end do
      else if (j_get_str(doc, r, "content", sv)) then
        blk = content_block_t(kind=BLK_TEXT, text=sv)
        call append_block(e%blocks, e%n_blocks, blk)
      end if
      u_idx = j_get_child(doc, r, "usage")
      if (u_idx > 0 .and. doc%nodes(u_idx)%kind == J_OBJECT) then
        ok = j_get_int(doc, u_idx, "in", e%usage%input)
        ok = j_get_int(doc, u_idx, "out", e%usage%output)
        ok = j_get_int(doc, u_idx, "cache_read", e%usage%cache_read)
        e%usage%present = .true.
      end if

    case ("tool_use")
      e%kind = ENT_TOOL_USE
      if (j_get_str(doc, r, "agent", sv)) then; e%agent = sv; else; e%agent = ""; end if
      if (j_get_str(doc, r, "call_id", sv)) then; e%call_id = sv; else; e%call_id = ""; end if
      if (j_get_str(doc, r, "name", sv)) then; e%tool_name = sv; else; e%tool_name = ""; end if
      inp_idx = j_get_child(doc, r, "input")
      if (inp_idx > 0) then
        e%input_json = j_serialize(doc, inp_idx)
      else
        e%input_json = "{}"
      end if

    case ("tool_result")
      e%kind = ENT_TOOL_RESULT
      if (j_get_str(doc, r, "agent", sv)) then; e%agent = sv; else; e%agent = ""; end if
      if (j_get_str(doc, r, "call_id", sv)) then; e%call_id = sv; else; e%call_id = ""; end if
      if (j_get_bool(doc, r, "is_error", bv)) e%is_error = bv
      if (j_get_str(doc, r, "content", sv)) then; e%result_content = sv; else; e%result_content = ""; end if
      if (j_get_bool(doc, r, "truncated", bv)) e%truncated = bv
      if (j_get_int(doc, r, "original_bytes", iv)) e%original_bytes = iv

    case ("delegate_start")
      e%kind = ENT_DELEGATE_START
      if (j_get_str(doc, r, "from", sv)) then; e%from_agent = sv; else; e%from_agent = ""; end if
      if (j_get_str(doc, r, "to", sv)) then; e%to_agent = sv; else; e%to_agent = ""; end if
      if (j_get_str(doc, r, "parent_call_id", sv)) then; e%parent_call_id = sv; else; e%parent_call_id = ""; end if
      if (j_get_str(doc, r, "brief", sv)) then; e%brief = sv; else; e%brief = ""; end if

    case ("delegate_end")
      e%kind = ENT_DELEGATE_END
      if (j_get_str(doc, r, "from", sv)) then; e%from_agent = sv; else; e%from_agent = ""; end if
      if (j_get_str(doc, r, "to", sv)) then; e%to_agent = sv; else; e%to_agent = ""; end if
      if (j_get_str(doc, r, "parent_call_id", sv)) then; e%parent_call_id = sv; else; e%parent_call_id = ""; end if
      if (j_get_str(doc, r, "summary", sv)) then; e%summary = sv; else; e%summary = ""; end if

    case default
      return
    end select

    parse_log_entry = .true.
  end function

  logical function resolve_resume_path(spec, out_path, out_id)
    character(len=*), intent(in) :: spec
    character(len=:), allocatable, intent(out) :: out_path, out_id
    character(len=:), allocatable :: sdir, clean, exact, listing, fname, best_name, match_name, fpath
    character(len=131072) :: raw_list
    integer(c_int) :: n
    integer :: pos, nl_idx, match_cnt
    integer(int64) :: best_mt, mt

    resolve_resume_path = .false.
    out_path = ""; out_id = ""
    sdir = sessions_dir()
    if (.not. fs_is_dir(sdir)) return

    if (spec /= "last") then
      clean = spec
      if (ends_with(clean, ".jsonl")) clean = clean(1:len(clean)-6)
      exact = sdir // "/" // clean // ".jsonl"
      if (fs_is_file(exact)) then
        out_path = exact
        out_id = clean
        resolve_resume_path = .true.
        return
      end if
    end if

    n = ta_list_dir_files(sdir // c_null_char, raw_list, 131072_c_int)
    if (n <= 0) return
    listing = raw_list(1:n)

    if (spec == "last") then
      best_name = ""
      best_mt = -1_int64
      pos = 1
      do while (pos <= len(listing))
        nl_idx = index(listing(pos:), NL)
        if (nl_idx == 0) then
          fname = listing(pos:)
          pos = len(listing) + 1
        else
          fname = listing(pos:pos+nl_idx-2)
          pos = pos + nl_idx
        end if
        if (.not. ends_with(fname, ".jsonl")) cycle
        fpath = sdir // "/" // fname
        if (.not. fs_is_file(fpath)) cycle
        mt = ta_file_mtime_ns(fpath // c_null_char)
        if (len(best_name) == 0 .or. mt > best_mt .or. (mt == best_mt .and. fname > best_name)) then
          best_mt = mt
          best_name = fname
        end if
      end do
      if (len(best_name) > 0) then
        out_path = sdir // "/" // best_name
        out_id = best_name(1:len(best_name)-6)
        resolve_resume_path = .true.
      end if
    else
      clean = spec
      if (ends_with(clean, ".jsonl")) clean = clean(1:len(clean)-6)
      match_cnt = 0; match_name = ""
      pos = 1
      do while (pos <= len(listing))
        nl_idx = index(listing(pos:), NL)
        if (nl_idx == 0) then
          fname = listing(pos:)
          pos = len(listing) + 1
        else
          fname = listing(pos:pos+nl_idx-2)
          pos = pos + nl_idx
        end if
        if (ends_with(fname, ".jsonl") .and. starts_with(fname, clean)) then
          match_cnt = match_cnt + 1
          match_name = fname
        end if
      end do
      if (match_cnt == 1) then
        out_path = sdir // "/" // match_name
        out_id = match_name(1:len(match_name)-6)
        resolve_resume_path = .true.
      end if
    end if
  end function

  logical function session_load(spec, sess, err_msg)
    character(len=*), intent(in) :: spec
    type(session_t), intent(out) :: sess
    character(len=:), allocatable, intent(out) :: err_msg
    character(len=:), allocatable :: path, sid, content, line
    logical :: ok, ak_ok
    integer :: pos, nl_idx, ak
    type(log_entry_t) :: e

    session_load = .false.
    err_msg = ""
    if (.not. resolve_resume_path(spec, path, sid)) then
      err_msg = "session not found: " // spec
      return
    end if
    call fs_read_file(path, content, ok)
    if (.not. ok) then
      err_msg = "failed to read session: " // path
      return
    end if

    sess%id = sid
    sess%path = path
    sess%file_created = .true.
    sess%cwd = ""
    sess%git_branch = ""
    sess%has_git_branch = .false.
    sess%root_agent = AGENT_CODER
    sess%root_model = ""
    sess%n_entries = 0
    allocate(sess%entries(32))

    pos = 1
    do while (pos <= len(content))
      nl_idx = index(content(pos:), NL)
      if (nl_idx == 0) then
        line = content(pos:)
        pos = len(content) + 1
      else
        line = content(pos:pos+nl_idx-2)
        pos = pos + nl_idx
      end if
      if (len(trim_ws(line)) == 0) cycle
      if (parse_log_entry(line, e)) then
        if (e%kind == ENT_SESSION_START .and. sess%n_entries == 0) then
          sess%cwd = e%cwd
          sess%git_branch = e%git_branch
          sess%has_git_branch = e%has_git_branch
          ak_ok = parse_agent_kind(e%agent, ak)
          if (ak_ok) sess%root_agent = ak
          sess%root_model = e%model
        end if
        call session_push_mem(sess, e)
      end if
    end do
    session_load = .true.
  end function

  integer function session_last_used_tokens(s, agent)
    type(session_t), intent(in) :: s
    integer, intent(in) :: agent
    character(len=:), allocatable :: aname
    integer :: i
    aname = agent_name(agent)
    session_last_used_tokens = 0
    do i = s%n_entries, 1, -1
      if (s%entries(i)%kind == ENT_MESSAGE .and. s%entries(i)%role == "assistant" .and. &
          s%entries(i)%agent == aname .and. s%entries(i)%usage%present) then
        session_last_used_tokens = s%entries(i)%usage%input + s%entries(i)%usage%output
        return
      end if
    end do
  end function

  subroutine append_req_msg(msgs, n_msgs, m)
    type(req_msg_t), allocatable, intent(inout) :: msgs(:)
    integer, intent(inout) :: n_msgs
    type(req_msg_t), intent(in) :: m
    type(req_msg_t), allocatable :: tmp(:)
    integer :: cap
    if (.not. allocated(msgs)) then
      allocate(msgs(16))
    else if (n_msgs >= size(msgs)) then
      cap = size(msgs) * 2
      allocate(tmp(cap))
      tmp(1:n_msgs) = msgs(1:n_msgs)
      call move_alloc(tmp, msgs)
    end if
    n_msgs = n_msgs + 1
    msgs(n_msgs) = m
  end subroutine

  ! Safe buffer (30% of context_window) + request repair (rules 0-4) + history manifest
  subroutine session_build_request(s, agent, context_window, msgs, n_msgs, manifest)
    type(session_t), intent(in) :: s
    integer, intent(in) :: agent, context_window
    type(req_msg_t), allocatable, intent(out) :: msgs(:)
    integer, intent(out) :: n_msgs
    character(len=:), allocatable, intent(out) :: manifest

    character(len=:), allocatable :: aname
    integer, allocatable :: own_idx(:), own_tok(:)
    integer :: n_own, i, j, k, depth, last_idx, budget, running, kept_start
    integer :: first_kept_orig, n_res, n_seen, n_emit, n_cids
    logical :: has_user, dup, found
    type(content_block_t), allocatable :: res_map(:), blks(:)
    type(str_item_t), allocatable :: seen_use(:), emitted(:), cids(:)
    type(req_msg_t) :: rm
    type(content_block_t) :: tr

    aname = agent_name(agent)
    n_msgs = 0
    allocate(msgs(16))
    last_idx = max(0, s%n_entries - 1) ! 0-based index of newest entry

    allocate(own_idx(max(1, s%n_entries)), own_tok(max(1, s%n_entries)))
    n_own = 0
    depth = 0
    do i = 1, s%n_entries
      if (s%entries(i)%kind == ENT_DELEGATE_START .and. s%entries(i)%from_agent == aname) then
        depth = depth + 1; cycle
      end if
      if (s%entries(i)%kind == ENT_DELEGATE_END .and. s%entries(i)%from_agent == aname) then
        if (depth > 0) depth = depth - 1
        cycle
      end if
      if (depth > 0) cycle
      if (.not. allocated(s%entries(i)%agent)) cycle
      if (s%entries(i)%agent /= aname) cycle
      if (s%entries(i)%kind /= ENT_MESSAGE .and. s%entries(i)%kind /= ENT_TOOL_RESULT) cycle
      n_own = n_own + 1
      own_idx(n_own) = i ! 1-based into s%entries
      own_tok(n_own) = max(1, (len(s%entries(i)%raw_line) + 3) / 4)
    end do

    if (n_own == 0) then
      manifest = "History: entries 0.." // int_to_str(last_idx) // " are all in context."
      return
    end if

    budget = max(1, (context_window * 30) / 100)
    kept_start = n_own + 1
    running = 0
    do i = n_own, 1, -1
      if (running + own_tok(i) <= budget) then
        running = running + own_tok(i)
        kept_start = i
      else
        exit
      end if
    end do
    if (kept_start > n_own) kept_start = n_own

    has_user = .false.
    do i = kept_start, n_own
      if (s%entries(own_idx(i))%kind == ENT_MESSAGE .and. s%entries(own_idx(i))%role == "user") then
        has_user = .true.; exit
      end if
    end do
    if (.not. has_user) then
      do i = kept_start - 1, 1, -1
        kept_start = i
        if (s%entries(own_idx(i))%kind == ENT_MESSAGE .and. s%entries(own_idx(i))%role == "user") exit
      end do
    end if

    ! Rule 0: start at a user turn
    do while (kept_start <= n_own)
      if (s%entries(own_idx(kept_start))%kind == ENT_MESSAGE .and. &
          s%entries(own_idx(kept_start))%role == "user") exit
      kept_start = kept_start + 1
    end do

    if (kept_start <= 1) then
      manifest = "History: entries 0.." // int_to_str(last_idx) // " are all in context."
    else
      if (kept_start <= n_own) then
        first_kept_orig = own_idx(kept_start) - 1 ! 0-based
      else
        first_kept_orig = last_idx
      end if
      k = max(0, first_kept_orig - 1)
      manifest = "History: entries 0.." // int_to_str(k) // &
                 " are not in context; call read_history to fetch them. Entries " // &
                 int_to_str(k + 1) // ".." // int_to_str(last_idx) // " follow."
    end if

    ! Pass 1: collect recorded tool_results in kept slice (dedup keeping first)
    allocate(res_map(max(1, n_own * 4)))
    n_res = 0
    do i = kept_start, n_own
      associate (e => s%entries(own_idx(i)))
        if (e%kind == ENT_TOOL_RESULT .and. allocated(e%call_id)) then
          if (len(e%call_id) > 0) then
            dup = .false.
            do j = 1, n_res
              if (res_map(j)%id == e%call_id) then; dup = .true.; exit; end if
            end do
            if (.not. dup) then
              n_res = n_res + 1
              res_map(n_res) = content_block_t(kind=BLK_TOOL_RESULT, id=e%call_id, &
                                               text=e%result_content, is_error=e%is_error)
            end if
          end if
        else if (e%kind == ENT_MESSAGE .and. e%role == "user") then
          do j = 1, e%n_blocks
            if (e%blocks(j)%kind == BLK_TOOL_RESULT) then
              dup = .false.
              do k = 1, n_res
                if (res_map(k)%id == e%blocks(j)%id) then; dup = .true.; exit; end if
              end do
              if (.not. dup) then
                n_res = n_res + 1
                res_map(n_res) = e%blocks(j)
              end if
            end if
          end do
        end if
      end associate
    end do

    ! Pass 2: build repaired req_msg_t array (rules 2, 3, 4)
    allocate(seen_use(max(1, n_own * 4)), emitted(max(1, n_own * 4)), cids(max(1, n_own * 4)))
    n_seen = 0; n_emit = 0

    do i = kept_start, n_own
      associate (e => s%entries(own_idx(i)))
        if (e%kind /= ENT_MESSAGE) cycle
        if (e%role == "user") then
          rm = req_msg_t(role="user", n_blocks=0)
          do j = 1, e%n_blocks
            if (e%blocks(j)%kind == BLK_TOOL_RESULT) cycle
            call append_block(rm%blocks, rm%n_blocks, e%blocks(j))
          end do
          if (rm%n_blocks > 0) call append_req_msg(msgs, n_msgs, rm)
        else if (e%role == "assistant") then
          rm = req_msg_t(role="assistant", n_blocks=0)
          n_cids = 0
          do j = 1, e%n_blocks
            if (e%blocks(j)%kind == BLK_TEXT) then
              if (allocated(e%blocks(j)%text)) then
                if (len(e%blocks(j)%text) > 0) call append_block(rm%blocks, rm%n_blocks, e%blocks(j))
              end if
            else if (e%blocks(j)%kind == BLK_TOOL_USE) then
              dup = .false.
              do k = 1, n_seen
                if (seen_use(k)%val == e%blocks(j)%id) then; dup = .true.; exit; end if
              end do
              if (dup) cycle
              n_seen = n_seen + 1
              seen_use(n_seen)%val = e%blocks(j)%id
              call append_block(rm%blocks, rm%n_blocks, e%blocks(j))
              n_cids = n_cids + 1
              cids(n_cids)%val = e%blocks(j)%id
            end if
          end do
          if (rm%n_blocks == 0) cycle
          call append_req_msg(msgs, n_msgs, rm)

          if (n_cids > 0) then
            rm = req_msg_t(role="user", n_blocks=0)
            do j = 1, n_cids
              dup = .false.
              do k = 1, n_emit
                if (emitted(k)%val == cids(j)%val) then; dup = .true.; exit; end if
              end do
              if (dup) cycle
              n_emit = n_emit + 1
              emitted(n_emit)%val = cids(j)%val
              found = .false.
              do k = 1, n_res
                if (res_map(k)%id == cids(j)%val) then
                  tr = res_map(k); found = .true.; exit
                end if
              end do
              if (.not. found) then
                tr = content_block_t(kind=BLK_TOOL_RESULT, id=cids(j)%val, &
                                     text="[tool call interrupted: no result recorded]", is_error=.true.)
              end if
              call append_block(rm%blocks, rm%n_blocks, tr)
            end do
            if (rm%n_blocks > 0) call append_req_msg(msgs, n_msgs, rm)
          end if
        end if
      end associate
    end do
  end subroutine

end module mod_session
