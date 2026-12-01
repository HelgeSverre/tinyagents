module mod_tools
  use, intrinsic :: iso_c_binding, only: c_int, c_null_char
  use, intrinsic :: iso_fortran_env, only: int64
  use mod_posix
  use mod_util
  use mod_json
  use mod_types
  use mod_prompts_data
  use mod_term
  use mod_session
  implicit none

  integer, parameter :: N_TOOLS = 10
  integer, parameter :: MAX_TOOL_BYTES = 102400
  integer, parameter :: MAX_TOOL_LINES = 2000

  type :: tool_def_t
    character(len=:), allocatable :: name
    character(len=:), allocatable :: description
    character(len=:), allocatable :: input_schema
  end type

  ! 2D Fortran logical matrix: tool_allowed(tool_idx, agent_kind)
  ! Columns: 1=coder, 2=planner, 3=explorer
  logical, parameter :: TOOL_ALLOWED(N_TOOLS, 3) = reshape([ &
    ! coder: all 10
    .true., .true., .true., .true., .true., .true., .true., .true., .true., .true., &
    ! planner: grep, read, read_history, task_*, delegate (no bash, no write)
    .false., .true., .true., .false., .true., .true., .true., .true., .true., .true., &
    ! explorer: bash, grep, read, read_history
    .true., .true., .true., .false., .true., .false., .false., .false., .false., .false. &
  ], [N_TOOLS, 3])

  type :: subproc_res_t
    character(len=:), allocatable :: output
    integer :: exit_code = 0
    logical :: timed_out = .false.
    logical :: cancelled = .false.
    logical :: spawn_error = .false.
    character(len=:), allocatable :: err_msg
  end type

contains

  subroutine get_tool_def(idx, td)
    integer, intent(in) :: idx
    type(tool_def_t), intent(out) :: td
    select case (idx)
    case (1)
      td%name = "bash"
      td%description = "Run a shell command with bash -c. Returns stdout+stderr and exit status."
      td%input_schema = '{"type":"object","properties":{"command":{"type":"string","description":"Shell command to execute"},"timeout_s":{"type":"integer","description":"Timeout in seconds (default 120)"}},"required":["command"]}'
    case (2)
      td%name = "grep"
      td%description = "Search files using ripgrep (rg), respecting .gitignore."
      td%input_schema = '{"type":"object","properties":{"pattern":{"type":"string","description":"Regex pattern to search for"},"path":{"type":"string","description":"Optional file or directory path"},"glob":{"type":"string","description":"Optional glob filter"},"case_insensitive":{"type":"boolean","description":"Case-insensitive search"}},"required":["pattern"]}'
    case (3)
      td%name = "read"
      td%description = "Read a text file with optional line offset and limit (default 2000 lines). Rejects binary files."
      td%input_schema = '{"type":"object","properties":{"path":{"type":"string","description":"File path to read"},"offset":{"type":"integer","description":"Line offset to start reading from (0-based)"},"limit":{"type":"integer","description":"Maximum number of lines to read (default 2000)"}},"required":["path"]}'
    case (4)
      td%name = "write"
      td%description = "Write content to a file, creating parent directories and overwriting if it exists."
      td%input_schema = '{"type":"object","properties":{"path":{"type":"string","description":"File path to write"},"content":{"type":"string","description":"Full file contents"}},"required":["path","content"]}'
    case (5)
      td%name = "read_history"
      td%description = "Read rendered summaries of earlier session log entries, or expand a single entry by index."
      td%input_schema = '{"type":"object","properties":{"offset":{"type":"integer","description":"0-based entry index to start scanning from (default 0)"},"limit":{"type":"integer","description":"Max entries to return (default 20)"},"types":{"type":"array","items":{"type":"string"},"description":"Filter by entry types"},"role":{"type":"string","description":"Filter message entries by role"},"query":{"type":"string","description":"Case-insensitive substring filter"},"expand_index":{"type":"integer","description":"Return full JSON of this single 0-based entry index"}}}'
    case (6)
      td%name = "task_create"
      td%description = "Create a new active task list for this session, archiving any existing active task list."
      td%input_schema = '{"type":"object","properties":{"title":{"type":"string","description":"Task list title"},"items":{"type":"array","items":{"type":"string"},"description":"Task item descriptions"}},"required":["title","items"]}'
    case (7)
      td%name = "task_update"
      td%description = "Update the status or text of an item in the active task list."
      td%input_schema = '{"type":"object","properties":{"id":{"type":"string","description":"Task item id (e.g. t1)"},"status":{"type":"string","enum":["pending","in_progress","done","skipped"],"description":"New status"},"text":{"type":"string","description":"New text"}},"required":["id"]}'
    case (8)
      td%name = "task_list"
      td%description = "Return the active task list formatted as markdown."
      td%input_schema = '{"type":"object","properties":{}}'
    case (9)
      td%name = "task_get_active"
      td%description = "Return the active task list JSON verbatim, or null if none exists."
      td%input_schema = '{"type":"object","properties":{}}'
    case (10)
      td%name = "delegate"
      td%description = "Delegate a task to a specialist sub-agent (explorer or planner) and return its final summary."
      td%input_schema = '{"type":"object","properties":{"agent":{"type":"string","enum":["explorer","planner"],"description":"Target specialist agent"},"brief":{"type":"string","description":"Clear brief describing what the sub-agent should do"}},"required":["agent","brief"]}'
    end select
  end subroutine

  logical function agent_allows_tool_name(agent, name)
    integer, intent(in) :: agent
    character(len=*), intent(in) :: name
    integer :: i
    type(tool_def_t) :: td
    agent_allows_tool_name = .false.
    do i = 1, N_TOOLS
      call get_tool_def(i, td)
      if (td%name == name) then
        agent_allows_tool_name = TOOL_ALLOWED(i, agent)
        return
      end if
    end do
  end function

  function format_tools_markdown(agent) result(res)
    integer, intent(in) :: agent
    character(len=:), allocatable :: res
    type(str_buf) :: b
    type(tool_def_t) :: td
    integer :: i
    logical :: first
    call buf_init(b, 512)
    first = .true.
    do i = 1, N_TOOLS
      if (.not. TOOL_ALLOWED(i, agent)) cycle
      call get_tool_def(i, td)
      if (.not. first) call buf_append_char(b, NL)
      first = .false.
      call buf_append(b, "- `" // td%name // "`: " // td%description)
    end do
    res = buf_str(b)
  end function

  function render_system_prompt(agent, model, cwd, git_branch, has_git, task_md, manifest) result(res)
    integer, intent(in) :: agent
    character(len=*), intent(in) :: model, cwd, git_branch, task_md, manifest
    logical, intent(in) :: has_git
    character(len=:), allocatable :: res, s, branch_str, task_str

    select case (agent)
    case (AGENT_EXPLORER); s = prompt_explorer_raw()
    case (AGENT_PLANNER);  s = prompt_planner_raw()
    case default;          s = prompt_coder_raw()
    end select

    if (has_git .and. len(git_branch) > 0) then
      branch_str = git_branch
    else
      branch_str = "no git branch"
    end if
    if (len(task_md) > 0) then
      task_str = task_md
    else
      task_str = "none"
    end if

    s = replace_all(s, "{{pwd}}", cwd)
    s = replace_all(s, "{{git_branch}}", branch_str)
    s = replace_all(s, "{{date}}", today_iso())
    s = replace_all(s, "{{model}}", model)
    s = replace_all(s, "{{tools}}", format_tools_markdown(agent))
    s = replace_all(s, "{{task}}", task_str)
    s = replace_all(s, "{{observations}}", "")

    if (len(manifest) > 0) then
      res = s // NL // NL // manifest
    else
      res = s
    end if
  end function

  ! ── Subprocess execution ───────────────────────────────────────────────────

  subroutine run_subproc_merged(argv_flat, argc, timeout_s, res)
    character(len=*), intent(in) :: argv_flat
    integer, intent(in) :: argc, timeout_s
    type(subproc_res_t), intent(out) :: res
    integer(c_int) :: pid, out_fd, n
    integer(int64) :: start_ms, limit_ms
    type(str_buf) :: out_buf
    character(len=8192) :: chunk

    res = subproc_res_t(output="", err_msg="")
    pid = ta_spawn_merged(argv_flat, int(argc, c_int), out_fd)
    if (pid < 0) then
      res%spawn_error = .true.
      res%err_msg = "failed to spawn subprocess"
      return
    end if
    call ta_set_active_pgid(pid)

    start_ms = ta_monotonic_ms()
    limit_ms = int(timeout_s, int64) * 1000_int64
    call buf_init(out_buf, 1024)

    do
      if (ta_is_interrupted() /= 0) then
        call ta_kill_group_and_reap(pid, 500_c_int)
        call ta_set_active_pgid(0_c_int)
        call ta_close_fd(out_fd)
        res%output = buf_str(out_buf)
        res%cancelled = .true.
        return
      end if
      if (timeout_s > 0 .and. (ta_monotonic_ms() - start_ms) >= limit_ms) then
        call ta_kill_group_and_reap(pid, 2000_c_int)
        call ta_set_active_pgid(0_c_int)
        call ta_close_fd(out_fd)
        res%output = buf_str(out_buf)
        res%timed_out = .true.
        return
      end if

      n = ta_poll_read(out_fd, 50_c_int, chunk, 8192_c_int)
      if (n == -2) then
        call ta_kill_group_and_reap(pid, 500_c_int)
        call ta_set_active_pgid(0_c_int)
        call ta_close_fd(out_fd)
        res%output = buf_str(out_buf)
        res%cancelled = .true.
        return
      else if (n == -1) then
        exit
      else if (n > 0) then
        if (out_buf%len < 16 * 1024 * 1024) call buf_append(out_buf, chunk(1:n))
      end if
    end do

    call ta_set_active_pgid(0_c_int)
    call ta_close_fd(out_fd)
    res%exit_code = int(ta_reap_child(pid))
    res%output = buf_str(out_buf)
  end subroutine

  subroutine truncate_output(raw, text, truncated, orig_bytes)
    character(len=*), intent(in) :: raw
    character(len=:), allocatable, intent(out) :: text
    logical, intent(out) :: truncated
    integer, intent(out) :: orig_bytes
    integer :: byte_lim, lines, cut, i
    orig_bytes = len(raw)
    truncated = .false.
    byte_lim = orig_bytes
    if (byte_lim > MAX_TOOL_BYTES) then
      byte_lim = MAX_TOOL_BYTES
      truncated = .true.
    end if
    lines = 0
    cut = byte_lim
    do i = 1, byte_lim
      if (raw(i:i) == NL) then
        lines = lines + 1
        if (lines >= MAX_TOOL_LINES) then
          cut = i
          if (cut < orig_bytes) truncated = .true.
          exit
        end if
      end if
    end do
    if (truncated) then
      text = raw(1:cut) // NL // "[output truncated: " // int_to_str(orig_bytes) // " bytes total]"
    else
      text = raw
    end if
  end subroutine

  ! ── Transcript summary formatters ──────────────────────────────────────────

  function format_tool_arg_summary(tool_name, input_json) result(res)
    character(len=*), intent(in) :: tool_name, input_json
    character(len=:), allocatable :: res, raw, pat, p, id, st
    type(json_doc) :: doc
    integer :: r, ei, off, lim
    logical :: ok

    call json_parse(input_json, doc)
    if (.not. doc%ok) then
      res = ""; return
    end if
    r = doc%root
    raw = ""
    select case (tool_name)
    case ("bash")
      ok = j_get_str(doc, r, "command", raw)
    case ("read", "write")
      ok = j_get_str(doc, r, "path", raw)
    case ("grep")
      ok = j_get_str(doc, r, "pattern", pat)
      if (j_get_str(doc, r, "path", p) .and. len(p) > 0) then
        raw = pat // " in " // p
      else
        raw = pat
      end if
    case ("read_history")
      if (j_get_int(doc, r, "expand_index", ei)) then
        raw = "expand " // int_to_str(ei)
      else
        if (.not. j_get_int(doc, r, "offset", off)) off = 0
        if (.not. j_get_int(doc, r, "limit", lim) .or. lim <= 0) lim = 20
        raw = int_to_str(off) // "+" // int_to_str(lim)
      end if
    case ("task_create")
      ok = j_get_str(doc, r, "title", raw)
    case ("task_update")
      ok = j_get_str(doc, r, "id", id)
      if (j_get_str(doc, r, "status", st) .and. len(st) > 0) then
        raw = id // " " // st
      else
        raw = id // " text"
      end if
    case default
      raw = ""
    end select
    res = truncate_chars(raw, 80, .true.)
  end function

  subroutine format_tool_result_summary(tool_name, res, summary, is_err_style)
    character(len=*), intent(in) :: tool_name
    type(tool_result_t), intent(in) :: res
    character(len=:), allocatable, intent(out) :: summary
    logical, intent(out) :: is_err_style
    character(len=:), allocatable :: content, exit_str, body, tr
    integer :: idx, n, lines
    type(json_doc) :: doc

    is_err_style = .false.
    content = ""
    if (allocated(res%content)) content = res%content

    if (res%cancelled .or. content == "[cancelled by user]") then
      summary = "cancelled"; return
    end if
    if (allocated(res%summary_hint)) then
      if (len(res%summary_hint) > 0) then
        summary = res%summary_hint; return
      end if
    end if
    if (tool_name == "bash") then
      if (starts_with(content, "killed after ")) then
        summary = first_line_truncated(content, 80); return
      end if
      exit_str = "exit=0"; body = content
      idx = index(content, NL // "exit=", back=.true.)
      if (idx > 0) then
        exit_str = content(idx+1:)
        body = content(1:idx)
      else if (starts_with(content, "exit=")) then
        exit_str = content; body = ""
      end if
      lines = count_lines_spec(body)
      summary = trim_ws(exit_str) // " " // SYM_DOT // " " // int_to_str(lines) // " lines"
      return
    end if
    if (res%is_error) then
      summary = "error: " // first_line_truncated(content, 80)
      is_err_style = .true.
      return
    end if

    select case (tool_name)
    case ("read")
      summary = int_to_str(count_lines_spec(content)) // " lines"
    case ("write")
      call json_parse(content, doc)
      if (doc%ok .and. j_get_int(doc, doc%root, "bytes_written", n)) then
        summary = int_to_str(n) // " bytes"
      else
        summary = int_to_str(res%original_bytes) // " bytes"
      end if
    case ("grep")
      n = count_lines_spec(content)
      if (n == 0 .or. len(trim_ws(content)) == 0) then
        summary = "no matches"
      else
        summary = int_to_str(n) // " matches"
      end if
    case ("read_history")
      tr = trim_ws(content)
      if (starts_with(tr, "{")) then
        summary = "1 entries"
      else
        summary = int_to_str(count_lines_spec(content)) // " entries"
      end if
    case default
      summary = "ok"
    end select
  end subroutine

  ! ── Transcript replay on --resume ──────────────────────────────────────────

  subroutine session_replay_transcript(s)
    type(session_t), intent(in) :: s
    integer :: i, j, k, n_map, ak
    type(str_item_t), allocatable :: map_ids(:), map_names(:)
    type(str_buf) :: txt
    character(len=:), allocatable :: ts, tname, rsum
    logical :: err_style, ok
    type(tool_result_t) :: tr

    allocate(map_ids(max(1, s%n_entries)), map_names(max(1, s%n_entries)))
    n_map = 0

    do i = 1, s%n_entries
      associate (e => s%entries(i))
        select case (e%kind)
        case (ENT_MESSAGE)
          if (e%role == "user") then
            if (e%agent /= agent_name(s%root_agent)) cycle
            call buf_init(txt, 128)
            do j = 1, e%n_blocks
              if (e%blocks(j)%kind == BLK_TEXT .and. allocated(e%blocks(j)%text)) then
                call buf_append(txt, e%blocks(j)%text)
              end if
            end do
            if (g_use_color) then
              call write_stdout(ESC // "[1m>" // ESC // "[0m " // buf_str(txt) // NL)
            else
              call write_stdout("> " // buf_str(txt) // NL)
            end if
          else if (e%role == "assistant") then
            ok = parse_agent_kind(e%agent, ak)
            call buf_init(txt, 256)
            do j = 1, e%n_blocks
              if (e%blocks(j)%kind == BLK_TEXT .and. allocated(e%blocks(j)%text)) then
                call buf_append(txt, e%blocks(j)%text)
              end if
            end do
            ts = buf_str(txt)
            if (len(ts) > 0) then
              call print_agent_prefix(ak)
              call write_stdout(ts)
              if (ts(len(ts):len(ts)) /= NL) call write_stdout(NL)
            end if
            if (allocated(e%stop_reason)) then
              if (e%stop_reason == "cancelled") call print_cancelled_line()
            end if
          end if
        case (ENT_TOOL_USE)
          n_map = n_map + 1
          map_ids(n_map)%val = e%call_id
          map_names(n_map)%val = e%tool_name
          if (e%tool_name == "delegate") cycle
          call print_tool_call_line(e%tool_name, format_tool_arg_summary(e%tool_name, e%input_json))
        case (ENT_TOOL_RESULT)
          tname = ""
          do k = 1, n_map
            if (map_ids(k)%val == e%call_id) then; tname = map_names(k)%val; exit; end if
          end do
          if (tname == "delegate") cycle
          tr = tool_result_t(content=e%result_content, is_error=e%is_error, &
                             truncated=e%truncated, original_bytes=e%original_bytes)
          call format_tool_result_summary(tname, tr, rsum, err_style)
          call print_tool_result_line(rsum, err_style)
        case (ENT_DELEGATE_START)
          call print_delegate_start_line(e%to_agent, e%brief)
        case (ENT_DELEGATE_END)
          call print_delegate_end_line(len(e%summary))
        end select
      end associate
    end do
  end subroutine

  ! ── Task list helpers ──────────────────────────────────────────────────────

  function session_task_dir(s) result(res)
    type(session_t), intent(in) :: s
    character(len=:), allocatable :: res
    res = sessions_dir() // "/" // s%id
  end function

  logical function find_active_task_file(s, out_path)
    type(session_t), intent(in) :: s
    character(len=:), allocatable, intent(out) :: out_path
    character(len=:), allocatable :: tdir, listing, fname, best
    character(len=65536) :: raw_list
    integer(c_int) :: n
    integer :: pos, nl_idx
    find_active_task_file = .false.
    out_path = ""
    tdir = session_task_dir(s)
    if (.not. fs_is_dir(tdir)) return
    n = ta_list_dir_files(tdir // c_null_char, raw_list, 65536_c_int)
    if (n <= 0) return
    listing = raw_list(1:n)
    best = ""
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
      if (starts_with(fname, "tasks-") .and. ends_with(fname, ".json")) then
        if (fs_is_file(tdir // "/" // fname)) best = fname
      end if
    end do
    if (len(best) > 0) then
      out_path = tdir // "/" // best
      find_active_task_file = .true.
    end if
  end function

  function serialize_task_list(tl) result(res)
    type(task_list_t), intent(in) :: tl
    character(len=:), allocatable :: res
    type(str_buf) :: b
    integer :: i
    call buf_init(b, 512)
    call buf_append(b, "{" // NL // '  "id": ')
    call buf_append_json_str(b, tl%id)
    call buf_append(b, "," // NL // '  "session_id": ')
    call buf_append_json_str(b, tl%session_id)
    call buf_append(b, "," // NL // '  "created_at": ')
    call buf_append_json_str(b, tl%created_at)
    call buf_append(b, "," // NL // '  "updated_at": ')
    call buf_append_json_str(b, tl%updated_at)
    call buf_append(b, "," // NL // '  "title": ')
    call buf_append_json_str(b, tl%title)
    call buf_append(b, "," // NL // '  "items": [' // NL)
    do i = 1, tl%n_items
      call buf_append(b, '    { "id": ')
      call buf_append_json_str(b, tl%items(i)%id)
      call buf_append(b, ', "status": ')
      call buf_append_json_str(b, tl%items(i)%status)
      call buf_append(b, ', "text": ')
      call buf_append_json_str(b, tl%items(i)%text)
      if (i < tl%n_items) then
        call buf_append(b, " }," // NL)
      else
        call buf_append(b, " }" // NL)
      end if
    end do
    call buf_append(b, "  ]" // NL // "}" // NL)
    res = buf_str(b)
  end function

  logical function parse_task_list(data, tl)
    character(len=*), intent(in) :: data
    type(task_list_t), intent(out) :: tl
    type(json_doc) :: doc
    integer :: r, arr_idx, cur, n
    logical :: ok
    parse_task_list = .false.
    call json_parse(data, doc)
    if (.not. doc%ok) return
    r = doc%root
    if (doc%nodes(r)%kind /= J_OBJECT) return
    ok = j_get_str(doc, r, "id", tl%id)
    ok = j_get_str(doc, r, "session_id", tl%session_id)
    ok = j_get_str(doc, r, "created_at", tl%created_at)
    ok = j_get_str(doc, r, "updated_at", tl%updated_at)
    ok = j_get_str(doc, r, "title", tl%title)
    arr_idx = j_get_child(doc, r, "items")
    n = j_array_len(doc, arr_idx)
    allocate(tl%items(max(1, n)))
    tl%n_items = 0
    if (arr_idx > 0) then
      cur = doc%nodes(arr_idx)%first_child
      do while (cur > 0)
        if (doc%nodes(cur)%kind == J_OBJECT) then
          tl%n_items = tl%n_items + 1
          ok = j_get_str(doc, cur, "id", tl%items(tl%n_items)%id)
          ok = j_get_str(doc, cur, "status", tl%items(tl%n_items)%status)
          ok = j_get_str(doc, cur, "text", tl%items(tl%n_items)%text)
        end if
        cur = doc%nodes(cur)%next_sibling
      end do
    end if
    parse_task_list = .true.
  end function

  function format_task_list_md(tl) result(res)
    type(task_list_t), intent(in) :: tl
    character(len=:), allocatable :: res
    type(str_buf) :: b
    character(len=1) :: mark
    integer :: i
    call buf_init(b, 256)
    do i = 1, tl%n_items
      if (i > 1) call buf_append_char(b, NL)
      select case (tl%items(i)%status)
      case ("done");        mark = 'x'
      case ("in_progress"); mark = '~'
      case ("skipped");     mark = '-'
      case default;         mark = ' '
      end select
      call buf_append(b, "- [" // mark // "] " // tl%items(i)%id // " " // tl%items(i)%text)
    end do
    res = buf_str(b)
  end function

  function get_active_task_md(s) result(res)
    type(session_t), intent(in) :: s
    character(len=:), allocatable :: res, path, content
    logical :: ok
    type(task_list_t) :: tl
    if (.not. find_active_task_file(s, path)) then
      res = "none"; return
    end if
    call fs_read_file(path, content, ok)
    if (.not. ok) then
      res = "none"; return
    end if
    if (.not. parse_task_list(content, tl)) then
      res = "none"; return
    end if
    res = format_task_list_md(tl)
  end function

  ! ── Individual tool implementations ────────────────────────────────────────

  subroutine tool_bash(doc, root, res)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: root
    type(tool_result_t), intent(out) :: res
    character(len=:), allocatable :: cmd, argv_flat, body, msg
    integer :: timeout_s, lines, orig
    logical :: trunc
    type(subproc_res_t) :: sr

    res = tool_result_t(content="", summary_hint="")
    if (.not. j_get_str(doc, root, "command", cmd) .or. len(cmd) == 0) then
      res%content = "missing required parameter: command"; res%is_error = .true.; return
    end if
    if (.not. j_get_int(doc, root, "timeout_s", timeout_s) .or. timeout_s <= 0) timeout_s = 120

    argv_flat = "bash" // c_null_char // "-c" // c_null_char // cmd // c_null_char // c_null_char
    call run_subproc_merged(argv_flat, 3, timeout_s, sr)

    if (sr%spawn_error) then
      res%content = sr%err_msg; res%is_error = .true.; return
    end if
    if (sr%cancelled) then
      res%content = "[cancelled by user]"; res%is_error = .true.; res%cancelled = .true.; return
    end if
    if (sr%timed_out) then
      msg = "killed after " // int_to_str(timeout_s) // "s timeout"
      res%content = msg; res%is_error = .true.; res%summary_hint = msg; return
    end if

    call truncate_output(sr%output, body, trunc, orig)
    lines = count_lines_spec(sr%output)
    if (len(body) == 0) then
      res%content = "exit=" // int_to_str(sr%exit_code)
    else if (body(len(body):len(body)) == NL) then
      res%content = body // "exit=" // int_to_str(sr%exit_code)
    else
      res%content = body // NL // "exit=" // int_to_str(sr%exit_code)
    end if
    res%is_error = .false.
    res%truncated = trunc
    res%original_bytes = orig
    res%summary_hint = "exit=" // int_to_str(sr%exit_code) // " " // SYM_DOT // " " // int_to_str(lines) // " lines"
  end subroutine

  subroutine tool_grep(doc, root, res)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: root
    type(tool_result_t), intent(out) :: res
    character(len=:), allocatable :: pat, path_arg, glob_arg, body, msg
    logical :: has_path, has_glob, ci, trunc
    type(str_buf) :: av
    integer :: argc, orig
    type(subproc_res_t) :: sr

    res = tool_result_t(content="", summary_hint="")
    if (.not. j_get_str(doc, root, "pattern", pat) .or. len(pat) == 0) then
      res%content = "missing required parameter: pattern"; res%is_error = .true.; return
    end if
    has_path = j_get_str(doc, root, "path", path_arg) .and. len(path_arg) > 0
    has_glob = j_get_str(doc, root, "glob", glob_arg) .and. len(glob_arg) > 0
    if (.not. j_get_bool(doc, root, "case_insensitive", ci)) ci = .false.

    call buf_init(av, 256)
    call buf_append(av, "rg" // c_null_char // "--line-number" // c_null_char // &
                        "--no-heading" // c_null_char // "--color=never" // c_null_char)
    argc = 4
    if (ci) then
      call buf_append(av, "-i" // c_null_char); argc = argc + 1
    end if
    if (has_glob) then
      call buf_append(av, "-g" // c_null_char // glob_arg // c_null_char); argc = argc + 2
    end if
    call buf_append(av, "--" // c_null_char // pat // c_null_char); argc = argc + 2
    if (has_path) then
      call buf_append(av, path_arg // c_null_char); argc = argc + 1
    end if
    call buf_append(av, c_null_char)

    call run_subproc_merged(buf_str(av), argc, 60, sr)
    if (sr%exit_code == 127) then
      call buf_clear(av)
      call buf_append(av, "grep" // c_null_char // "-R" // c_null_char // "-n" // c_null_char)
      argc = 3
      if (ci) then
        call buf_append(av, "-i" // c_null_char); argc = argc + 1
      end if
      if (has_glob) then
        call buf_append(av, "--include=" // glob_arg // c_null_char); argc = argc + 1
      end if
      call buf_append(av, "--" // c_null_char // pat // c_null_char); argc = argc + 2
      if (has_path) then
        call buf_append(av, path_arg // c_null_char); argc = argc + 1
      else
        call buf_append(av, "." // c_null_char); argc = argc + 1
      end if
      call buf_append(av, c_null_char)
      call run_subproc_merged(buf_str(av), argc, 60, sr)
    end if

    if (sr%cancelled) then
      res%content = "[cancelled by user]"; res%is_error = .true.; res%cancelled = .true.; return
    end if
    if (sr%timed_out) then
      res%content = "grep timed out"; res%is_error = .true.; return
    end if
    if (sr%exit_code >= 2) then
      msg = trim_ws(sr%output)
      if (len(msg) == 0) msg = "grep failed with exit " // int_to_str(sr%exit_code)
      res%content = msg; res%is_error = .true.; return
    end if

    call truncate_output(sr%output, body, trunc, orig)
    res%content = body; res%is_error = .false.; res%truncated = trunc; res%original_bytes = orig
  end subroutine

  subroutine tool_read(doc, root, res)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: root
    type(tool_result_t), intent(out) :: res
    character(len=:), allocatable :: path, content
    integer :: offset, limit, i, check_len, cur_line, pos, nl_idx, total_lines
    logical :: ok, had_nl
    type(str_buf) :: b

    res = tool_result_t(content="", summary_hint="")
    if (.not. j_get_str(doc, root, "path", path) .or. len(path) == 0) then
      res%content = "missing required parameter: path"; res%is_error = .true.; return
    end if
    if (.not. j_get_int(doc, root, "offset", offset) .or. offset < 0) offset = 0
    if (.not. j_get_int(doc, root, "limit", limit) .or. limit <= 0) limit = 2000

    if (fs_is_dir(path)) then
      res%content = "cannot read directory: " // path; res%is_error = .true.; return
    end if
    call fs_read_file(path, content, ok)
    if (.not. ok) then
      res%content = "failed to read " // path; res%is_error = .true.; return
    end if

    check_len = min(len(content), 8192)
    do i = 1, check_len
      if (iachar(content(i:i)) == 0) then
        res%content = "cannot read binary file: " // path; res%is_error = .true.; return
      end if
    end do

    res%original_bytes = len(content)
    if (len(content) == 0) then
      res%content = ""; res%is_error = .false.; return
    end if

    total_lines = count_lines_spec(content)
    had_nl = (content(len(content):len(content)) == NL)
    if (offset >= total_lines) then
      res%content = ""; res%is_error = .false.; return
    end if

    call buf_init(b, min(len(content) + 16, 65536))
    pos = 1
    cur_line = 0
    do while (pos <= len(content))
      nl_idx = index(content(pos:), NL)
      if (nl_idx == 0) then
        if (cur_line >= offset .and. cur_line < offset + limit) then
          call buf_append(b, content(pos:))
        end if
        cur_line = cur_line + 1
        exit
      else
        if (cur_line >= offset .and. cur_line < offset + limit) then
          if (cur_line == offset + limit - 1 .and. .not. had_nl .and. pos + nl_idx > len(content)) then
            call buf_append(b, content(pos:pos+nl_idx-2))
          else
            call buf_append(b, content(pos:pos+nl_idx-1))
          end if
        end if
        cur_line = cur_line + 1
        pos = pos + nl_idx
      end if
    end do

    res%content = buf_str(b)
    res%is_error = .false.
    res%truncated = (offset + limit < total_lines)
  end subroutine

  subroutine tool_write(doc, root, res)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: root
    type(tool_result_t), intent(out) :: res
    character(len=:), allocatable :: path, content, parent
    logical :: ok

    res = tool_result_t(content="", summary_hint="")
    if (.not. j_get_str(doc, root, "path", path) .or. len(path) == 0) then
      res%content = "missing required parameter: path"; res%is_error = .true.; return
    end if
    if (.not. j_get_str(doc, root, "content", content)) then
      res%content = "missing required parameter: content"; res%is_error = .true.; return
    end if

    parent = path_dirname(path)
    if (len(parent) > 0 .and. parent /= "." .and. parent /= "/" .and. .not. fs_is_dir(parent)) then
      call fs_mkdir_p(parent, int(o'755'))
    end if
    ok = fs_write_file(path, content, int(o'644'), .false.)
    if (.not. ok) then
      res%content = "failed to write " // path; res%is_error = .true.; return
    end if
    res%content = '{"bytes_written":' // int_to_str(len(content)) // '}'
    res%is_error = .false.
    res%original_bytes = len(content)
  end subroutine

  function render_history_line(idx0, e, map_ids, map_names, n_map) result(res)
    integer, intent(in) :: idx0, n_map
    type(log_entry_t), intent(in) :: e
    type(str_item_t), intent(in) :: map_ids(:), map_names(:)
    character(len=:), allocatable :: res, who, preview, tname
    type(str_buf) :: pb
    integer :: j

    who = "-"; preview = ""
    select case (e%kind)
    case (ENT_SESSION_START)
      who = "-"
      preview = "cwd=" // e%cwd // " agent=" // e%agent // " model=" // e%model
    case (ENT_MESSAGE)
      who = e%agent // "/" // e%role
      call buf_init(pb, 256)
      do j = 1, e%n_blocks
        select case (e%blocks(j)%kind)
        case (BLK_TEXT)
          if (pb%len > 0) call buf_append_char(pb, ' ')
          if (allocated(e%blocks(j)%text)) call buf_append(pb, e%blocks(j)%text)
        case (BLK_TOOL_USE)
          if (pb%len > 0) call buf_append_char(pb, ' ')
          call buf_append(pb, "[tool_use " // e%blocks(j)%name // "]")
        case (BLK_TOOL_RESULT)
          if (pb%len > 0) call buf_append_char(pb, ' ')
          if (allocated(e%blocks(j)%text)) call buf_append(pb, e%blocks(j)%text)
        end select
      end do
      preview = buf_str(pb)
    case (ENT_TOOL_USE)
      who = e%agent // "/" // e%tool_name
      preview = e%input_json
    case (ENT_TOOL_RESULT)
      tname = "tool"
      do j = 1, n_map
        if (map_ids(j)%val == e%call_id) then; tname = map_names(j)%val; exit; end if
      end do
      who = e%agent // "/" // tname
      preview = e%result_content
    case (ENT_DELEGATE_START)
      who = e%from_agent // SYM_ARROW // e%to_agent
      preview = e%brief
    case (ENT_DELEGATE_END)
      who = e%from_agent // SYM_ARROW // e%to_agent
      preview = e%summary
    end select

    res = "[" // int_to_str(idx0) // "] " // e%ts // " " // entry_type_name(e%kind) // &
          " " // who // ": " // truncate_chars(preview, 200, .true.)
  end function

  subroutine tool_read_history(s, doc, root, res)
    type(session_t), intent(in) :: s
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: root
    type(tool_result_t), intent(out) :: res
    integer :: ei, offset, limit, i, j, arr_idx, cur, n_types, n_map, matched
    character(len=:), allocatable :: role_f, query_f, q_low, tname, rendered
    type(str_item_t), allocatable :: types_f(:), map_ids(:), map_names(:)
    logical :: found
    type(str_buf) :: b

    res = tool_result_t(content="", summary_hint="")
    if (j_get_int(doc, root, "expand_index", ei)) then
      if (ei < 0 .or. ei >= s%n_entries) then
        res%content = "expand_index " // int_to_str(ei) // " out of range"
        res%is_error = .true.; return
      end if
      res%content = s%entries(ei + 1)%raw_line
      res%is_error = .false.
      res%original_bytes = len(res%content)
      return
    end if

    if (.not. j_get_int(doc, root, "offset", offset) .or. offset < 0) offset = 0
    if (.not. j_get_int(doc, root, "limit", limit) .or. limit <= 0) limit = 20
    if (.not. j_get_str(doc, root, "role", role_f)) role_f = ""
    if (.not. j_get_str(doc, root, "query", query_f)) query_f = ""
    q_low = to_lower_ascii(query_f)

    arr_idx = j_get_child(doc, root, "types")
    n_types = j_array_len(doc, arr_idx)
    allocate(types_f(max(1, n_types)))
    n_types = 0
    if (arr_idx > 0) then
      cur = doc%nodes(arr_idx)%first_child
      do while (cur > 0)
        if (doc%nodes(cur)%kind == J_STR .and. allocated(doc%nodes(cur)%sval)) then
          n_types = n_types + 1
          types_f(n_types)%val = doc%nodes(cur)%sval
        end if
        cur = doc%nodes(cur)%next_sibling
      end do
    end if

    allocate(map_ids(max(1, s%n_entries)), map_names(max(1, s%n_entries)))
    n_map = 0
    do i = 1, s%n_entries
      if (s%entries(i)%kind == ENT_TOOL_USE .and. allocated(s%entries(i)%call_id)) then
        n_map = n_map + 1
        map_ids(n_map)%val = s%entries(i)%call_id
        map_names(n_map)%val = s%entries(i)%tool_name
      end if
    end do

    call buf_init(b, 512)
    matched = 0
    do i = offset + 1, s%n_entries
      if (matched >= limit) exit
      if (n_types > 0) then
        tname = entry_type_name(s%entries(i)%kind)
        found = .false.
        do j = 1, n_types
          if (types_f(j)%val == tname) then; found = .true.; exit; end if
        end do
        if (.not. found) cycle
      end if
      if (len(role_f) > 0) then
        if (s%entries(i)%kind /= ENT_MESSAGE) cycle
        if (s%entries(i)%role /= role_f) cycle
      end if
      rendered = render_history_line(i - 1, s%entries(i), map_ids, map_names, n_map)
      if (len(q_low) > 0) then
        if (index(to_lower_ascii(rendered), q_low) == 0) cycle
      end if
      if (matched > 0) call buf_append_char(b, NL)
      call buf_append(b, rendered)
      matched = matched + 1
    end do

    res%content = buf_str(b)
    res%is_error = .false.
    res%original_bytes = len(res%content)
  end subroutine

  subroutine tool_task_create(s, doc, root, res)
    type(session_t), intent(in) :: s
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: root
    type(tool_result_t), intent(out) :: res
    character(len=:), allocatable :: title, tdir, old_path, arch_dir, dst, new_path, raw, md
    integer :: arr_idx, cur, n
    integer(c_int) :: rc
    logical :: ok
    type(task_list_t) :: tl

    res = tool_result_t(content="", summary_hint="")
    if (.not. j_get_str(doc, root, "title", title) .or. len(title) == 0) then
      res%content = "missing required parameter: title"; res%is_error = .true.; return
    end if
    arr_idx = j_get_child(doc, root, "items")
    if (arr_idx <= 0 .or. doc%nodes(arr_idx)%kind /= J_ARRAY) then
      res%content = "missing required parameter: items"; res%is_error = .true.; return
    end if

    tdir = session_task_dir(s)
    call ensure_private_dir(tdir)
    if (find_active_task_file(s, old_path)) then
      arch_dir = tdir // "/archive"
      call ensure_private_dir(arch_dir)
      dst = arch_dir // "/" // path_basename(old_path)
      rc = ta_rename_file(old_path // c_null_char, dst // c_null_char)
    end if

    tl%id = generate_uuid()
    tl%session_id = s%id
    tl%created_at = now_rfc3339_ms()
    tl%updated_at = tl%created_at
    tl%title = title
    n = j_array_len(doc, arr_idx)
    allocate(tl%items(max(1, n)))
    tl%n_items = 0
    cur = doc%nodes(arr_idx)%first_child
    do while (cur > 0)
      if (doc%nodes(cur)%kind == J_STR .and. allocated(doc%nodes(cur)%sval)) then
        tl%n_items = tl%n_items + 1
        tl%items(tl%n_items)%id = "t" // int_to_str(tl%n_items)
        tl%items(tl%n_items)%status = "pending"
        tl%items(tl%n_items)%text = doc%nodes(cur)%sval
      end if
      cur = doc%nodes(cur)%next_sibling
    end do

    new_path = tdir // "/tasks-" // tl%id // ".json"
    raw = serialize_task_list(tl)
    ok = fs_write_file(new_path, raw, int(o'600'), .false.)
    if (.not. ok) then
      res%content = "failed to write task file"; res%is_error = .true.; return
    end if
    md = format_task_list_md(tl)
    res%content = md; res%is_error = .false.; res%original_bytes = len(md)
  end subroutine

  subroutine tool_task_update(s, doc, root, res)
    type(session_t), intent(in) :: s
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: root
    type(tool_result_t), intent(out) :: res
    character(len=:), allocatable :: id, path, content, st_str, tx_str, md
    type(task_list_t) :: tl
    integer :: i, idx
    logical :: ok

    res = tool_result_t(content="", summary_hint="")
    if (.not. j_get_str(doc, root, "id", id) .or. len(id) == 0) then
      res%content = "missing required parameter: id"; res%is_error = .true.; return
    end if
    if (.not. find_active_task_file(s, path)) then
      res%content = "no active task list"; res%is_error = .true.; return
    end if
    call fs_read_file(path, content, ok)
    if (.not. ok .or. .not. parse_task_list(content, tl)) then
      res%content = "failed to read active task list"; res%is_error = .true.; return
    end if
    idx = 0
    do i = 1, tl%n_items
      if (tl%items(i)%id == id) then; idx = i; exit; end if
    end do
    if (idx == 0) then
      res%content = "task not found: " // id; res%is_error = .true.; return
    end if
    if (j_get_str(doc, root, "status", st_str) .and. len(st_str) > 0) then
      if (st_str /= "pending" .and. st_str /= "in_progress" .and. &
          st_str /= "done" .and. st_str /= "skipped") then
        res%content = "invalid status: " // st_str; res%is_error = .true.; return
      end if
      tl%items(idx)%status = st_str
    end if
    if (j_get_str(doc, root, "text", tx_str) .and. len(tx_str) > 0) then
      tl%items(idx)%text = tx_str
    end if
    tl%updated_at = now_rfc3339_ms()
    ok = fs_write_file(path, serialize_task_list(tl), int(o'600'), .false.)
    if (.not. ok) then
      res%content = "failed to save task list"; res%is_error = .true.; return
    end if
    md = format_task_list_md(tl)
    res%content = md; res%is_error = .false.; res%original_bytes = len(md)
  end subroutine

  subroutine tool_task_list(s, res)
    type(session_t), intent(in) :: s
    type(tool_result_t), intent(out) :: res
    character(len=:), allocatable :: path, content, md
    logical :: ok
    type(task_list_t) :: tl
    res = tool_result_t(content="", summary_hint="")
    if (.not. find_active_task_file(s, path)) then
      res%content = "no active task list"; res%is_error = .false.; return
    end if
    call fs_read_file(path, content, ok)
    if (.not. ok .or. .not. parse_task_list(content, tl)) then
      res%content = "failed to read active task list"; res%is_error = .true.; return
    end if
    md = format_task_list_md(tl)
    res%content = md; res%is_error = .false.; res%original_bytes = len(md)
  end subroutine

  subroutine tool_task_get_active(s, res)
    type(session_t), intent(in) :: s
    type(tool_result_t), intent(out) :: res
    character(len=:), allocatable :: path, content
    logical :: ok
    res = tool_result_t(content="", summary_hint="")
    if (.not. find_active_task_file(s, path)) then
      res%content = "null"; res%is_error = .false.; res%original_bytes = 4; return
    end if
    call fs_read_file(path, content, ok)
    if (.not. ok) then
      res%content = "failed to read active task list"; res%is_error = .true.; return
    end if
    res%content = content; res%is_error = .false.; res%original_bytes = len(content)
  end subroutine

  subroutine dispatch_tool(s, agent, tool_name, input_json, res)
    type(session_t), intent(in) :: s
    integer, intent(in) :: agent
    character(len=*), intent(in) :: tool_name, input_json
    type(tool_result_t), intent(out) :: res
    type(json_doc) :: doc

    if (.not. agent_allows_tool_name(agent, tool_name)) then
      res = tool_result_t(content="unknown or disallowed tool: " // tool_name, is_error=.true., summary_hint="")
      return
    end if
    call json_parse(input_json, doc)
    if (.not. doc%ok) call json_parse("{}", doc)

    select case (tool_name)
    case ("bash");            call tool_bash(doc, doc%root, res)
    case ("grep");            call tool_grep(doc, doc%root, res)
    case ("read");            call tool_read(doc, doc%root, res)
    case ("write");           call tool_write(doc, doc%root, res)
    case ("read_history");    call tool_read_history(s, doc, doc%root, res)
    case ("task_create");     call tool_task_create(s, doc, doc%root, res)
    case ("task_update");     call tool_task_update(s, doc, doc%root, res)
    case ("task_list");       call tool_task_list(s, res)
    case ("task_get_active"); call tool_task_get_active(s, res)
    case default
      res = tool_result_t(content="unknown tool: " // tool_name, is_error=.true., summary_hint="")
    end select
  end subroutine

end module mod_tools
