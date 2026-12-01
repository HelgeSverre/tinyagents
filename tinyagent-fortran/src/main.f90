program tinyagent_fortran
  use, intrinsic :: iso_c_binding, only: c_int, c_null_char
  use mod_posix
  use mod_util
  use mod_types
  use mod_term
  use mod_session
  use mod_tools
  use mod_provider
  use mod_agent
  implicit none

  type :: cli_opts_t
    integer :: agent = AGENT_CODER
    logical :: agent_explicit = .false.
    character(len=:), allocatable :: resume_spec
    logical :: has_resume = .false.
    character(len=:), allocatable :: prompt_text
    logical :: has_prompt = .false.
    character(len=:), allocatable :: debug_prompt_text
    logical :: has_debug_prompt = .false.
    logical :: show_help = .false.
  end type

  type(cli_opts_t) :: opts
  type(config_t) :: cfg
  type(session_t) :: sess
  type(line_editor_t) :: ed
  type(log_entry_t) :: uent
  type(turn_result_t) :: tres
  character(len=:), allocatable :: err_msg, cwd, branch, sys_prompt, raw_json, status_line, line, trimmed
  logical :: ok, has_branch, keys_checked, is_eof
  integer :: active_agent, used_tokens
  integer(c_int) :: was_ign, rc

  call init_terminal_caps()

  if (.not. parse_cli(opts, err_msg)) then
    call write_stderr("error: " // err_msg // NL)
    call ta_exit(2_c_int)
  end if

  if (opts%show_help) then
    call write_stdout( &
      "tinyagent-fortran — minimal AI coding agent (Fortran track)" // NL // NL // &
      "Usage:" // NL // &
      "  tinyagent-fortran [options]" // NL // NL // &
      "Options:" // NL // &
      "  --agent <coder|planner|explorer>  Select session agent (default: coder)" // NL // &
      "  --resume <id|last>                Resume an existing session" // NL // &
      "  --prompt <text>                   Run one headless turn and exit" // NL // &
      "  --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr" // NL // &
      "  -h, --help                        Show this help message" // NL)
    call ta_exit(0_c_int)
  end if

  if (.not. load_config(cfg, err_msg)) then
    call write_stderr("error: " // err_msg // NL)
    call ta_exit(2_c_int)
  end if

  was_ign = ta_install_signals(merge(1_c_int, 0_c_int, g_stdin_tty))
  if (was_ign /= 0) then
    call write_stderr("warning: SIGINT is ignored in this process; Ctrl-C will not interrupt turns" // NL)
  end if

  cwd = fs_getcwd()

  ! ── --debug-prompt mode ────────────────────────────────────────────────────
  if (opts%has_debug_prompt) then
    if (.not. validate_keys(cfg, err_msg)) then
      call write_stderr("error: " // err_msg // NL)
      call ta_exit(2_c_int)
    end if
    call detect_git_branch(branch, has_branch)
    sys_prompt = render_system_prompt(AGENT_CODER, cfg%agents(AGENT_CODER)%model, cwd, &
                                      branch, has_branch, "none", "")
    if (.not. provider_debug_prompt(cfg, AGENT_CODER, sys_prompt, opts%debug_prompt_text, raw_json, err_msg)) then
      call write_stderr("error: " // err_msg // NL)
      call ta_exit(1_c_int)
    end if
    call write_stderr(raw_json)
    if (len(raw_json) == 0 .or. raw_json(len(raw_json):len(raw_json)) /= NL) call write_stderr(NL)
    call ta_exit(0_c_int)
  end if

  ! ── Load or initialize session ─────────────────────────────────────────────
  active_agent = opts%agent
  if (opts%has_resume) then
    if (.not. session_load(opts%resume_spec, sess, err_msg)) then
      call write_stderr("error: " // err_msg // NL)
      call ta_exit(2_c_int)
    end if
    if (opts%agent_explicit .and. opts%agent /= sess%root_agent) then
      call write_stderr("error: --agent " // agent_name(opts%agent) // &
                        " conflicts with resumed session agent " // agent_name(sess%root_agent) // NL)
      call ta_exit(2_c_int)
    end if
    active_agent = sess%root_agent
    if (len(sess%cwd) > 0) then
      if (fs_is_dir(sess%cwd)) then
        rc = ta_chdir(sess%cwd // c_null_char)
        cwd = sess%cwd
      else
        call write_stderr("warning: session directory no longer exists: " // sess%cwd // NL)
        sess%cwd = cwd
      end if
    else
      sess%cwd = cwd
    end if
  else
    call detect_git_branch(branch, has_branch)
    call session_init_new(sess, cwd, branch, has_branch, active_agent, cfg%agents(active_agent)%model)
  end if

  ! ── --prompt headless mode ─────────────────────────────────────────────────
  if (opts%has_prompt) then
    if (.not. validate_keys(cfg, err_msg)) then
      call write_stderr("error: " // err_msg // NL)
      call ta_exit(2_c_int)
    end if
    uent = log_entry_t(kind=ENT_MESSAGE, role="user", agent=agent_name(active_agent), n_blocks=0)
    call append_block(uent%blocks, uent%n_blocks, content_block_t(kind=BLK_TEXT, text=opts%prompt_text))
    call session_append_entry(sess, uent)

    call ta_clear_interrupted()
    call run_agent_loop(cfg, sess, active_agent, .false., tres)
    call write_stderr("session: " // sess%path // NL)

    if (tres%status == ST_OK) then
      call ta_exit(0_c_int)
    else
      call ta_exit(1_c_int)
    end if
  end if

  ! ── Interactive REPL mode ──────────────────────────────────────────────────
  used_tokens = session_last_used_tokens(sess, active_agent)
  status_line = format_status_line(cwd, active_agent, cfg%agents(active_agent)%model, used_tokens, cfg%context_window)
  call print_status_line(status_line)

  if (opts%has_resume) call session_replay_transcript(sess)

  keys_checked = .false.
  do
    call ta_clear_interrupted()
    call editor_read_line(ed, status_line, line, is_eof)
    if (is_eof) call ta_exit(0_c_int)

    trimmed = trim_spaces_only(line)
    if (len(trimmed) == 0) cycle

    call editor_add_history(ed, trimmed)

    if (starts_with(trimmed, "/")) then
      select case (trimmed)
      case ("/help")
        call write_stdout("/help" // NL // "/exit" // NL // "/quit" // NL)
      case ("/exit", "/quit")
        call ta_exit(0_c_int)
      case default
        call write_stdout("unknown command: " // trimmed // "  (try /help)" // NL)
      end select
      cycle
    end if

    if (.not. keys_checked) then
      if (.not. validate_keys(cfg, err_msg)) then
        call ta_term_restore_exact()
        call write_stderr("error: " // err_msg // NL)
        call ta_exit(2_c_int)
      end if
      keys_checked = .true.
    end if

    call ta_term_enter_cooked_turn()

    uent = log_entry_t(kind=ENT_MESSAGE, role="user", agent=agent_name(active_agent), n_blocks=0)
    call append_block(uent%blocks, uent%n_blocks, content_block_t(kind=BLK_TEXT, text=trimmed))
    call session_append_entry(sess, uent)

    call ta_clear_interrupted()
    call run_agent_loop(cfg, sess, active_agent, .false., tres)
    if (tres%status /= ST_CANCELLED) then
      used_tokens = session_last_used_tokens(sess, active_agent)
    end if
    status_line = format_status_line(cwd, active_agent, cfg%agents(active_agent)%model, used_tokens, cfg%context_window)
    call print_status_line(status_line)
  end do

contains

  function get_arg(i) result(res)
    integer, intent(in) :: i
    character(len=:), allocatable :: res
    integer :: l
    call get_command_argument(i, length=l)
    allocate(character(len=max(0, l)) :: res)
    if (l > 0) call get_command_argument(i, value=res)
  end function

  logical function parse_cli(o, emsg)
    type(cli_opts_t), intent(out) :: o
    character(len=:), allocatable, intent(out) :: emsg
    integer :: argc, i, ak
    character(len=:), allocatable :: a, v
    parse_cli = .false.
    emsg = ""
    o%resume_spec = ""; o%prompt_text = ""; o%debug_prompt_text = ""
    argc = command_argument_count()
    i = 1
    do while (i <= argc)
      a = get_arg(i)
      select case (a)
      case ("-h", "--help")
        o%show_help = .true.
      case ("--agent")
        if (i + 1 > argc) then; emsg = "missing value for --agent"; return; end if
        i = i + 1; v = get_arg(i)
        if (.not. parse_agent_kind(v, ak)) then
          emsg = "unknown agent: " // v; return
        end if
        o%agent = ak; o%agent_explicit = .true.
      case ("--resume")
        if (i + 1 > argc) then; emsg = "missing value for --resume"; return; end if
        i = i + 1; o%resume_spec = get_arg(i); o%has_resume = .true.
      case ("--prompt")
        if (i + 1 > argc) then; emsg = "missing value for --prompt"; return; end if
        i = i + 1; o%prompt_text = get_arg(i); o%has_prompt = .true.
      case ("--debug-prompt")
        if (i + 1 > argc) then; emsg = "missing value for --debug-prompt"; return; end if
        i = i + 1; o%debug_prompt_text = get_arg(i); o%has_debug_prompt = .true.
      case default
        emsg = "unknown flag: " // a; return
      end select
      i = i + 1
    end do
    parse_cli = .true.
  end function

  logical function load_config(c, emsg)
    type(config_t), intent(out) :: c
    character(len=:), allocatable, intent(out) :: emsg
    character(len=:), allocatable :: gp, gm, ap, am, bu, re, pvar, mvar
    logical :: has_gp, has_gm, has_ap, has_am, has_bu, has_re, has_k
    integer :: gprov, prov, k

    load_config = .false.; emsg = ""
    gprov = PROV_OPENAI
    gp = env_non_empty("TINYAGENT_PROVIDER", has_gp)
    if (has_gp) then
      if (.not. parse_provider_kind(gp, gprov)) then
        emsg = "unknown provider in TINYAGENT_PROVIDER: " // gp; return
      end if
    end if
    gm = env_non_empty("TINYAGENT_MODEL", has_gm)

    do k = 1, 3
      prov = gprov
      pvar = "TINYAGENT_" // agent_env_upper(k) // "_PROVIDER"
      ap = env_non_empty(pvar, has_ap)
      if (has_ap) then
        if (.not. parse_provider_kind(ap, prov)) then
          emsg = "unknown provider in " // pvar // ": " // ap; return
        end if
      end if
      mvar = "TINYAGENT_" // agent_env_upper(k) // "_MODEL"
      am = env_non_empty(mvar, has_am)
      c%agents(k)%provider = prov
      if (has_am) then
        c%agents(k)%model = am
      else if (has_gm) then
        c%agents(k)%model = gm
      else
        c%agents(k)%model = default_model(prov, k)
      end if
    end do

    c%openai_api_key    = env_non_empty("OPENAI_API_KEY", has_k)
    c%anthropic_api_key = env_non_empty("ANTHROPIC_API_KEY", has_k)

    bu = env_non_empty("OPENAI_BASE_URL", has_bu)
    if (has_bu) then; c%openai_base_url = strip_trailing_slash(bu)
    else; c%openai_base_url = "https://api.openai.com/v1"; end if

    bu = env_non_empty("ANTHROPIC_BASE_URL", has_bu)
    if (has_bu) then; c%anthropic_base_url = strip_trailing_slash(bu)
    else; c%anthropic_base_url = "https://api.anthropic.com"; end if

    re = env_get("OPENAI_REASONING_EFFORT", has_re)
    if (has_re) then; c%reasoning_effort = re
    else; c%reasoning_effort = "none"; end if

    c%context_window = parse_env_int("TINYAGENT_CONTEXT_WINDOW", 1000000)
    c%idle_timeout_s = parse_env_int("TINYAGENT_IDLE_TIMEOUT", 120)
    load_config = .true.
  end function

  logical function validate_keys(c, emsg)
    type(config_t), intent(in) :: c
    character(len=:), allocatable, intent(out) :: emsg
    logical :: need_o, need_a
    integer :: k
    need_o = .false.; need_a = .false.
    do k = 1, 3
      if (c%agents(k)%provider == PROV_OPENAI)    need_o = .true.
      if (c%agents(k)%provider == PROV_ANTHROPIC) need_a = .true.
    end do
    if (need_o .and. len(c%openai_api_key) == 0) then
      emsg = "missing API key: OPENAI_API_KEY is not set"; validate_keys = .false.; return
    end if
    if (need_a .and. len(c%anthropic_api_key) == 0) then
      emsg = "missing API key: ANTHROPIC_API_KEY is not set"; validate_keys = .false.; return
    end if
    emsg = ""; validate_keys = .true.
  end function

  subroutine detect_git_branch(out_branch, has_b)
    character(len=:), allocatable, intent(out) :: out_branch
    logical, intent(out) :: has_b
    character(len=:), allocatable :: av, s
    type(subproc_res_t) :: sr
    av = "git" // c_null_char // "rev-parse" // c_null_char // "--abbrev-ref" // c_null_char // &
         "HEAD" // c_null_char // c_null_char
    call run_subproc_merged(av, 4, 5, sr)
    if (sr%spawn_error .or. sr%timed_out .or. sr%exit_code /= 0) then
      out_branch = ""; has_b = .false.; return
    end if
    s = trim_ws(sr%output)
    if (len(s) == 0) then
      out_branch = ""; has_b = .false.
    else
      out_branch = s; has_b = .true.
    end if
  end subroutine

end program tinyagent_fortran
