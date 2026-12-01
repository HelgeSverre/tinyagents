module mod_term
  use, intrinsic :: iso_c_binding, only: c_int, c_int8_t
  use, intrinsic :: iso_fortran_env, only: int32
  use mod_posix
  use mod_util
  use mod_types
  implicit none

  character(len=*), parameter :: SYM_DOT   = achar(194) // achar(183)               ! ·
  character(len=*), parameter :: SYM_TOOL  = achar(226) // achar(138) // achar(153) ! ⊙
  character(len=*), parameter :: SYM_ARROW = achar(226) // achar(134) // achar(146) ! →
  character(len=*), parameter :: SYM_DELEG = achar(226) // achar(136) // achar(152) ! ∘

  logical :: g_stdin_tty  = .false.
  logical :: g_stdout_tty = .false.
  logical :: g_use_color  = .false.

  type :: str_item_t
    character(len=:), allocatable :: val
  end type

  type :: line_editor_t
    type(str_item_t), allocatable :: history(:)
    integer :: n_history = 0
  end type

contains

  subroutine init_terminal_caps()
    character(len=:), allocatable :: nc
    logical :: has_nc
    integer(c_int) :: r
    g_stdin_tty  = (ta_isatty(0_c_int) /= 0)
    g_stdout_tty = (ta_isatty(1_c_int) /= 0)
    nc = env_get("NO_COLOR", has_nc)
    g_use_color = g_stdout_tty .and. (.not. has_nc .or. len(nc) == 0)
    if (g_stdin_tty) r = ta_term_init()
  end subroutine

  logical function is_interactive_tty()
    is_interactive_tty = g_stdin_tty .and. g_stdout_tty
  end function

  ! ── Styled transcript rendering ────────────────────────────────────────────

  function format_status_line(cwd, agent, model, used_tokens, context_window) result(res)
    character(len=*), intent(in) :: cwd, model
    integer, intent(in) :: agent, used_tokens, context_window
    character(len=:), allocatable :: res
    res = shorten_home(cwd) // " " // SYM_DOT // " " // agent_name(agent) // &
          " " // SYM_DOT // " " // model // " " // SYM_DOT // " " // &
          format_count(used_tokens) // "/" // format_count(context_window)
  end function

  subroutine print_status_line(status)
    character(len=*), intent(in) :: status
    if (g_use_color) then
      call write_stdout(ESC // "[90m" // status // ESC // "[0m" // NL)
    else
      call write_stdout(status // NL)
    end if
  end subroutine

  subroutine print_agent_prefix(agent)
    integer, intent(in) :: agent
    character(len=:), allocatable :: code, nm
    nm = agent_name(agent)
    if (g_use_color) then
      select case (agent)
      case (AGENT_CODER);    code = "1;36"
      case (AGENT_PLANNER);  code = "1;33"
      case (AGENT_EXPLORER); code = "1;35"
      case default;          code = "1;36"
      end select
      call write_stdout(ESC // "[" // code // "m[" // nm // "]" // ESC // "[0m ")
    else
      call write_stdout("[" // nm // "] ")
    end if
  end subroutine

  subroutine print_tool_call_line(tool_name, arg_summary)
    character(len=*), intent(in) :: tool_name, arg_summary
    if (g_use_color) then
      call write_stdout("  " // ESC // "[33m" // SYM_TOOL // " " // tool_name // "(" // arg_summary // ")" // ESC // "[0m" // NL)
    else
      call write_stdout("  " // SYM_TOOL // " " // tool_name // "(" // arg_summary // ")" // NL)
    end if
  end subroutine

  subroutine print_tool_result_line(summary, is_err_style)
    character(len=*), intent(in) :: summary
    logical, intent(in) :: is_err_style
    if (g_use_color) then
      if (is_err_style) then
        call write_stdout("    " // ESC // "[31m" // SYM_ARROW // " " // summary // ESC // "[0m" // NL)
      else
        call write_stdout("    " // ESC // "[90m" // SYM_ARROW // " " // summary // ESC // "[0m" // NL)
      end if
    else
      call write_stdout("    " // SYM_ARROW // " " // summary // NL)
    end if
  end subroutine

  subroutine print_delegate_start_line(target_agent, brief)
    character(len=*), intent(in) :: target_agent, brief
    character(len=:), allocatable :: sb
    sb = truncate_chars(brief, 60, .false.)
    if (g_use_color) then
      call write_stdout("  " // ESC // '[35m' // SYM_DELEG // ' delegate(' // target_agent // ', "' // sb // '")' // ESC // '[0m' // NL)
    else
      call write_stdout("  " // SYM_DELEG // ' delegate(' // target_agent // ', "' // sb // '")' // NL)
    end if
  end subroutine

  subroutine print_delegate_end_line(summary_len)
    integer, intent(in) :: summary_len
    if (g_use_color) then
      call write_stdout("  " // ESC // "[35m" // SYM_DELEG // " delegate " // SYM_ARROW // " " // int_to_str(summary_len) // " chars" // ESC // "[0m" // NL)
    else
      call write_stdout("  " // SYM_DELEG // " delegate " // SYM_ARROW // " " // int_to_str(summary_len) // " chars" // NL)
    end if
  end subroutine

  subroutine print_delegate_cancelled_line()
    if (g_use_color) then
      call write_stdout("  " // ESC // "[35m" // SYM_DELEG // " delegate " // SYM_ARROW // " cancelled" // ESC // "[0m" // NL)
    else
      call write_stdout("  " // SYM_DELEG // " delegate " // SYM_ARROW // " cancelled" // NL)
    end if
  end subroutine

  subroutine print_delegate_error_line(msg)
    character(len=*), intent(in) :: msg
    if (g_use_color) then
      call write_stdout("  " // ESC // "[35m" // SYM_DELEG // " delegate " // SYM_ARROW // " error: " // msg // ESC // "[0m" // NL)
    else
      call write_stdout("  " // SYM_DELEG // " delegate " // SYM_ARROW // " error: " // msg // NL)
    end if
  end subroutine

  subroutine print_error_line(msg)
    character(len=*), intent(in) :: msg
    if (g_use_color) then
      call write_stdout(ESC // "[31merror: " // msg // ESC // "[0m" // NL)
    else
      call write_stdout("error: " // msg // NL)
    end if
  end subroutine

  subroutine print_cancelled_line()
    if (g_use_color) then
      call write_stdout(ESC // "[33m[cancelled]" // ESC // "[0m" // NL)
    else
      call write_stdout("[cancelled]" // NL)
    end if
  end subroutine

  ! ── Array-based UTF-8 line editor ──────────────────────────────────────────

  subroutine editor_add_history(ed, line)
    type(line_editor_t), intent(inout) :: ed
    character(len=*), intent(in) :: line
    type(str_item_t), allocatable :: tmp(:)
    integer :: cap
    if (len(line) == 0) return
    if (ed%n_history > 0) then
      if (ed%history(ed%n_history)%val == line) return
    end if
    if (.not. allocated(ed%history)) then
      allocate(ed%history(16))
    else if (ed%n_history >= size(ed%history)) then
      cap = size(ed%history) * 2
      allocate(tmp(cap))
      tmp(1:ed%n_history) = ed%history(1:ed%n_history)
      call move_alloc(tmp, ed%history)
    end if
    ed%n_history = ed%n_history + 1
    ed%history(ed%n_history)%val = line
  end subroutine

  function cps_to_utf8(buf) result(res)
    integer(int32), intent(in) :: buf(:)
    character(len=:), allocatable :: res
    type(str_buf) :: b
    integer :: i
    call buf_init(b, max(32, size(buf) * 2))
    do i = 1, size(buf)
      call buf_append(b, encode_utf8_cp(buf(i)))
    end do
    res = buf_str(b)
  end function

  subroutine utf8_to_cps(s, buf)
    character(len=*), intent(in) :: s
    integer(int32), allocatable, intent(out) :: buf(:)
    integer :: cnt, pos, next_pos, i
    integer(int32) :: cp
    cnt = utf8_char_count(s)
    allocate(buf(cnt))
    pos = 1; i = 0
    do while (pos <= len(s) .and. i < cnt)
      call decode_utf8_next(s, pos, cp, next_pos)
      i = i + 1
      buf(i) = cp
      pos = next_pos
    end do
  end subroutine

  subroutine insert_cp(buf, pos, cp)
    integer(int32), allocatable, intent(inout) :: buf(:)
    integer, intent(inout) :: pos
    integer(int32), intent(in) :: cp
    integer :: n
    n = size(buf)
    buf = [buf(1:pos), cp, buf(pos+1:n)]
    pos = pos + 1
  end subroutine

  subroutine write_prompt_into(b)
    type(str_buf), intent(inout) :: b
    if (g_use_color) then
      call buf_append(b, ESC // "[1m>" // ESC // "[0m ")
    else
      call buf_append(b, "> ")
    end if
  end subroutine

  subroutine redraw_line(buf, pos)
    integer(int32), intent(in) :: buf(:)
    integer, intent(in) :: pos
    integer :: cols, p_w, start_i, end_i, cursor_col, n
    type(str_buf) :: out
    cols = int(ta_term_get_cols())
    p_w = 2
    n = size(buf)

    start_i = 0
    do while (start_i < pos)
      if (p_w + sum(rune_width(buf(start_i+1:pos))) < cols) exit
      start_i = start_i + 1
    end do

    end_i = n
    do while (end_i > start_i)
      if (p_w + sum(rune_width(buf(start_i+1:end_i))) <= cols) exit
      end_i = end_i - 1
    end do

    if (pos > start_i) then
      cursor_col = p_w + sum(rune_width(buf(start_i+1:pos)))
    else
      cursor_col = p_w
    end if

    call buf_init(out, 128)
    call buf_append_char(out, CR)
    call write_prompt_into(out)
    if (end_i > start_i) call buf_append(out, cps_to_utf8(buf(start_i+1:end_i)))
    call buf_append(out, ESC // "[0K" // CR)
    if (cursor_col > 0) call buf_append(out, ESC // "[" // int_to_str(cursor_col) // "C")
    call write_stdout(buf_str(out))
  end subroutine

  subroutine redraw_full_submit(buf, suffix)
    integer(int32), intent(in) :: buf(:)
    character(len=*), intent(in) :: suffix
    type(str_buf) :: out
    call buf_init(out, 128)
    call buf_append_char(out, CR)
    call write_prompt_into(out)
    if (size(buf) > 0) call buf_append(out, cps_to_utf8(buf))
    call buf_append(out, ESC // "[0K" // suffix // CR // NL)
    call write_stdout(buf_str(out))
  end subroutine

  logical function read_byte_blocking(out_b)
    integer, intent(out) :: out_b
    integer(c_int8_t) :: raw
    integer(c_int) :: rc
    rc = ta_read_byte_timeout(0_c_int, -1_c_int, raw)
    if (rc /= 1) then
      out_b = 0; read_byte_blocking = .false.
    else
      out_b = iand(int(raw), 255); read_byte_blocking = .true.
    end if
  end function

  logical function read_byte_50ms(out_b)
    integer, intent(out) :: out_b
    integer(c_int8_t) :: raw
    integer(c_int) :: rc
    rc = ta_read_byte_timeout(0_c_int, 50_c_int, raw)
    if (rc /= 1) then
      out_b = 0; read_byte_50ms = .false.
    else
      out_b = iand(int(raw), 255); read_byte_50ms = .true.
    end if
  end function

  logical function read_utf8_cp(first_b, cp)
    integer, intent(in) :: first_b
    integer(int32), intent(out) :: cp
    integer :: need, i, nb
    character(len=4) :: seq
    integer :: next_pos
    if (first_b < 128) then
      cp = first_b; read_utf8_cp = .true.; return
    end if
    if (first_b >= 192 .and. first_b < 224) then
      need = 2
    else if (first_b >= 224 .and. first_b < 240) then
      need = 3
    else if (first_b >= 240 .and. first_b < 248) then
      need = 4
    else
      cp = 0; read_utf8_cp = .false.; return
    end if
    seq(1:1) = achar(first_b)
    do i = 2, need
      if (.not. read_byte_blocking(nb)) then
        cp = 0; read_utf8_cp = .false.; return
      end if
      seq(i:i) = achar(nb)
    end do
    call decode_utf8_next(seq(1:need), 1, cp, next_pos)
    read_utf8_cp = (cp /= 65533)
  end function

  subroutine paste_flush_byte(b, buf, pos, utf_seq, utf_len, utf_need)
    integer, intent(in) :: b
    integer(int32), allocatable, intent(inout) :: buf(:)
    integer, intent(inout) :: pos, utf_len, utf_need
    character(len=4), intent(inout) :: utf_seq
    integer(int32) :: cp
    integer :: next_pos
    if (utf_len > 0) then
      utf_len = utf_len + 1
      utf_seq(utf_len:utf_len) = achar(b)
      if (utf_len == utf_need) then
        call decode_utf8_next(utf_seq(1:utf_len), 1, cp, next_pos)
        if (cp /= 65533 .and. cp >= 32 .and. cp /= 127) call insert_cp(buf, pos, cp)
        utf_len = 0; utf_need = 0
      end if
      return
    end if
    if (b == 13 .or. b == 10 .or. b == 9) then
      call insert_cp(buf, pos, 32_int32)
    else if (b >= 32 .and. b < 127) then
      call insert_cp(buf, pos, int(b, int32))
    else if (b >= 192 .and. b < 248) then
      utf_seq(1:1) = achar(b)
      utf_len = 1
      if (b < 224) then
        utf_need = 2
      else if (b < 240) then
        utf_need = 3
      else
        utf_need = 4
      end if
    end if
  end subroutine

  subroutine read_bracketed_paste(buf, pos)
    integer(int32), allocatable, intent(inout) :: buf(:)
    integer, intent(inout) :: pos
    character(len=6), parameter :: END_SEQ = ESC // "[201~"
    integer :: matched, pending(6), b, i, utf_len, utf_need
    character(len=4) :: utf_seq
    matched = 0; utf_len = 0; utf_need = 0
    do
      if (.not. read_byte_blocking(b)) return
      if (b == iachar(END_SEQ(matched+1:matched+1))) then
        matched = matched + 1
        pending(matched) = b
        if (matched == 6) return
      else
        if (matched > 0) then
          do i = 1, matched
            call paste_flush_byte(pending(i), buf, pos, utf_seq, utf_len, utf_need)
          end do
          matched = 0
        end if
        if (b == iachar(END_SEQ(1:1))) then
          matched = 1; pending(1) = b
        else
          call paste_flush_byte(b, buf, pos, utf_seq, utf_len, utf_need)
        end if
      end if
    end do
  end subroutine

  subroutine read_plain_line(line, is_eof)
    character(len=:), allocatable, intent(out) :: line
    logical, intent(out) :: is_eof
    type(str_buf) :: b
    integer :: ch
    call buf_init(b, 128)
    is_eof = .false.
    do
      if (.not. read_byte_blocking(ch)) then
        if (b%len > 0) then
          line = buf_str(b)
          is_eof = .false.
        else
          line = ""
          is_eof = .true.
        end if
        return
      end if
      if (ch == 10) then
        line = buf_str(b)
        if (len(line) > 0) then
          if (iachar(line(len(line):len(line))) == 13) line = line(1:len(line)-1)
        end if
        return
      end if
      call buf_append_char(b, achar(ch))
    end do
  end subroutine

  subroutine editor_read_line(ed, status_line, line, is_eof)
    type(line_editor_t), intent(inout) :: ed
    character(len=*), intent(in) :: status_line
    character(len=:), allocatable, intent(out) :: line
    logical, intent(out) :: is_eof
    integer(int32), allocatable :: buf(:)
    integer :: pos, hist_idx, b, nb, cb, new_pos, n
    integer(int32) :: cp
    character(len=:), allocatable :: draft, cs
    type(str_buf) :: seq

    if (.not. is_interactive_tty()) then
      call read_plain_line(line, is_eof)
      return
    end if

    call ta_term_enter_raw()
    allocate(buf(0))
    pos = 0
    hist_idx = ed%n_history + 1
    draft = ""
    is_eof = .false.

    call redraw_line(buf, pos)

    do
      if (.not. read_byte_blocking(b)) then
        line = ""; is_eof = .true.; return
      end if

      select case (b)
      case (13, 10) ! Enter
        call redraw_full_submit(buf, "")
        line = cps_to_utf8(buf)
        return

      case (3) ! Ctrl-C
        call redraw_full_submit(buf, "^C")
        deallocate(buf); allocate(buf(0))
        pos = 0
        hist_idx = ed%n_history + 1
        draft = ""
        call redraw_line(buf, pos)

      case (4) ! Ctrl-D
        if (size(buf) == 0) then
          call write_stdout(CR // NL)
          line = ""; is_eof = .true.; return
        end if
        n = size(buf)
        if (pos < n) then
          buf = [buf(1:pos), buf(pos+2:n)]
          call redraw_line(buf, pos)
        end if

      case (127, 8) ! Backspace / Ctrl-H
        if (pos > 0) then
          n = size(buf)
          buf = [buf(1:pos-1), buf(pos+1:n)]
          pos = pos - 1
          call redraw_line(buf, pos)
        end if

      case (1) ! Ctrl-A (Home)
        pos = 0; call redraw_line(buf, pos)

      case (5) ! Ctrl-E (End)
        pos = size(buf); call redraw_line(buf, pos)

      case (2) ! Ctrl-B (Left)
        if (pos > 0) then; pos = pos - 1; call redraw_line(buf, pos); end if

      case (6) ! Ctrl-F (Right)
        if (pos < size(buf)) then; pos = pos + 1; call redraw_line(buf, pos); end if

      case (21) ! Ctrl-U
        if (pos > 0) then
          n = size(buf)
          buf = buf(pos+1:n)
          pos = 0
          call redraw_line(buf, pos)
        end if

      case (11) ! Ctrl-K
        if (pos < size(buf)) then
          buf = buf(1:pos)
          call redraw_line(buf, pos)
        end if

      case (23) ! Ctrl-W
        if (pos > 0) then
          new_pos = pos
          do while (new_pos > 0)
            if (buf(new_pos) /= 32) exit
            new_pos = new_pos - 1
          end do
          do while (new_pos > 0)
            if (buf(new_pos) == 32) exit
            new_pos = new_pos - 1
          end do
          n = size(buf)
          buf = [buf(1:new_pos), buf(pos+1:n)]
          pos = new_pos
          call redraw_line(buf, pos)
        end if

      case (16) ! Ctrl-P (Up)
        if (hist_idx > 1) then
          if (hist_idx == ed%n_history + 1) draft = cps_to_utf8(buf)
          hist_idx = hist_idx - 1
          call utf8_to_cps(ed%history(hist_idx)%val, buf)
          pos = size(buf)
          call redraw_line(buf, pos)
        end if

      case (14) ! Ctrl-N (Down)
        if (hist_idx <= ed%n_history) then
          hist_idx = hist_idx + 1
          if (hist_idx == ed%n_history + 1) then
            call utf8_to_cps(draft, buf)
          else
            call utf8_to_cps(ed%history(hist_idx)%val, buf)
          end if
          pos = size(buf)
          call redraw_line(buf, pos)
        end if

      case (12) ! Ctrl-L
        call write_stdout(ESC // "[H" // ESC // "[2J")
        if (g_use_color) then
          call write_stdout(ESC // "[90m" // status_line // ESC // "[0m" // CR // NL)
        else
          call write_stdout(status_line // CR // NL)
        end if
        call redraw_line(buf, pos)

      case (9) ! Tab -> ignored

      case (27) ! ESC
        if (.not. read_byte_50ms(nb)) cycle
        if (nb == iachar('[')) then
          call buf_init(seq, 16)
          do
            if (.not. read_byte_50ms(cb)) exit
            call buf_append_char(seq, achar(cb))
            if (cb >= 64 .and. cb <= 126) exit
          end do
          cs = buf_str(seq)
          select case (cs)
          case ("D")
            if (pos > 0) then; pos = pos - 1; call redraw_line(buf, pos); end if
          case ("C")
            if (pos < size(buf)) then; pos = pos + 1; call redraw_line(buf, pos); end if
          case ("A")
            if (hist_idx > 1) then
              if (hist_idx == ed%n_history + 1) draft = cps_to_utf8(buf)
              hist_idx = hist_idx - 1
              call utf8_to_cps(ed%history(hist_idx)%val, buf)
              pos = size(buf); call redraw_line(buf, pos)
            end if
          case ("B")
            if (hist_idx <= ed%n_history) then
              hist_idx = hist_idx + 1
              if (hist_idx == ed%n_history + 1) then
                call utf8_to_cps(draft, buf)
              else
                call utf8_to_cps(ed%history(hist_idx)%val, buf)
              end if
              pos = size(buf); call redraw_line(buf, pos)
            end if
          case ("H", "1~", "7~")
            pos = 0; call redraw_line(buf, pos)
          case ("F", "4~", "8~")
            pos = size(buf); call redraw_line(buf, pos)
          case ("3~")
            n = size(buf)
            if (pos < n) then
              buf = [buf(1:pos), buf(pos+2:n)]
              call redraw_line(buf, pos)
            end if
          case ("1;5D")
            do while (pos > 0)
              if (buf(pos) /= 32) exit
              pos = pos - 1
            end do
            do while (pos > 0)
              if (buf(pos) == 32) exit
              pos = pos - 1
            end do
            call redraw_line(buf, pos)
          case ("1;5C")
            n = size(buf)
            do while (pos < n)
              if (buf(pos+1) /= 32) exit
              pos = pos + 1
            end do
            do while (pos < n)
              if (buf(pos+1) == 32) exit
              pos = pos + 1
            end do
            call redraw_line(buf, pos)
          case ("200~")
            call read_bracketed_paste(buf, pos)
            call redraw_line(buf, pos)
          end select
        else if (nb == iachar('O')) then
          if (read_byte_50ms(cb)) then
            select case (achar(cb))
            case ('D')
              if (pos > 0) then; pos = pos - 1; call redraw_line(buf, pos); end if
            case ('C')
              if (pos < size(buf)) then; pos = pos + 1; call redraw_line(buf, pos); end if
            case ('A')
              if (hist_idx > 1) then
                if (hist_idx == ed%n_history + 1) draft = cps_to_utf8(buf)
                hist_idx = hist_idx - 1
                call utf8_to_cps(ed%history(hist_idx)%val, buf)
                pos = size(buf); call redraw_line(buf, pos)
              end if
            case ('B')
              if (hist_idx <= ed%n_history) then
                hist_idx = hist_idx + 1
                if (hist_idx == ed%n_history + 1) then
                  call utf8_to_cps(draft, buf)
                else
                  call utf8_to_cps(ed%history(hist_idx)%val, buf)
                end if
                pos = size(buf); call redraw_line(buf, pos)
              end if
            case ('H')
              pos = 0; call redraw_line(buf, pos)
            case ('F')
              pos = size(buf); call redraw_line(buf, pos)
            end select
          end if
        else if (nb == iachar('b')) then
          do while (pos > 0)
            if (buf(pos) /= 32) exit
            pos = pos - 1
          end do
          do while (pos > 0)
            if (buf(pos) == 32) exit
            pos = pos - 1
          end do
          call redraw_line(buf, pos)
        else if (nb == iachar('f')) then
          n = size(buf)
          do while (pos < n)
            if (buf(pos+1) /= 32) exit
            pos = pos + 1
          end do
          do while (pos < n)
            if (buf(pos+1) == 32) exit
            pos = pos + 1
          end do
          call redraw_line(buf, pos)
        end if

      case default
        if (b < 32) cycle
        if (read_utf8_cp(b, cp)) then
          if (cp >= 32 .and. cp /= 127) then
            call insert_cp(buf, pos, cp)
            call redraw_line(buf, pos)
          end if
        end if
      end select
    end do
  end subroutine

end module mod_term
