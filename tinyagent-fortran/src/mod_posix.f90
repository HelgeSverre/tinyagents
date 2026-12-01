module mod_posix
  use, intrinsic :: iso_c_binding
  use, intrinsic :: iso_fortran_env, only: int64
  implicit none

  interface
    function ta_isatty(fd) bind(c, name="ta_isatty") result(r)
      import :: c_int
      integer(c_int), value :: fd
      integer(c_int) :: r
    end function

    function ta_term_init() bind(c, name="ta_term_init") result(r)
      import :: c_int
      integer(c_int) :: r
    end function

    subroutine ta_term_enter_raw() bind(c, name="ta_term_enter_raw")
    end subroutine

    subroutine ta_term_enter_cooked_turn() bind(c, name="ta_term_enter_cooked_turn")
    end subroutine

    subroutine ta_term_restore_exact() bind(c, name="ta_term_restore_exact")
    end subroutine

    function ta_term_get_cols() bind(c, name="ta_term_get_cols") result(cols)
      import :: c_int
      integer(c_int) :: cols
    end function

    function ta_install_signals(stdin_is_tty) bind(c, name="ta_install_signals") result(was_ign)
      import :: c_int
      integer(c_int), value :: stdin_is_tty
      integer(c_int) :: was_ign
    end function

    function ta_is_interrupted() bind(c, name="ta_is_interrupted") result(r)
      import :: c_int
      integer(c_int) :: r
    end function

    subroutine ta_clear_interrupted() bind(c, name="ta_clear_interrupted")
    end subroutine

    subroutine ta_set_active_pgid(pgid) bind(c, name="ta_set_active_pgid")
      import :: c_int
      integer(c_int), value :: pgid
    end subroutine

    subroutine ta_write_fd(fd, buf, n) bind(c, name="ta_write_fd")
      import :: c_int, c_char
      integer(c_int), value :: fd, n
      character(kind=c_char), intent(in) :: buf(*)
    end subroutine

    function ta_read_byte_timeout(fd, timeout_ms, out_byte) bind(c, name="ta_read_byte_timeout") result(r)
      import :: c_int, c_int8_t
      integer(c_int), value :: fd, timeout_ms
      integer(c_int8_t), intent(out) :: out_byte
      integer(c_int) :: r
    end function

    function ta_poll_read(fd, timeout_ms, buf, buf_cap) bind(c, name="ta_poll_read") result(r)
      import :: c_int, c_char
      integer(c_int), value :: fd, timeout_ms, buf_cap
      character(kind=c_char), intent(out) :: buf(*)
      integer(c_int) :: r
    end function

    subroutine ta_close_fd(fd) bind(c, name="ta_close_fd")
      import :: c_int
      integer(c_int), value :: fd
    end subroutine

    function ta_spawn_merged(argv_flat, argc, out_fd) bind(c, name="ta_spawn_merged") result(pid)
      import :: c_int, c_char
      character(kind=c_char), intent(in) :: argv_flat(*)
      integer(c_int), value :: argc
      integer(c_int), intent(out) :: out_fd
      integer(c_int) :: pid
    end function

    function ta_spawn_curl(cfg_data, cfg_len, out_fd, err_fd) bind(c, name="ta_spawn_curl") result(pid)
      import :: c_int, c_char
      character(kind=c_char), intent(in) :: cfg_data(*)
      integer(c_int), value :: cfg_len
      integer(c_int), intent(out) :: out_fd, err_fd
      integer(c_int) :: pid
    end function

    subroutine ta_kill_group_and_reap(pid, grace_ms) bind(c, name="ta_kill_group_and_reap")
      import :: c_int
      integer(c_int), value :: pid, grace_ms
    end subroutine

    function ta_reap_child(pid) bind(c, name="ta_reap_child") result(code)
      import :: c_int
      integer(c_int), value :: pid
      integer(c_int) :: code
    end function

    function ta_mkdir_p(path, mode) bind(c, name="ta_mkdir_p") result(rc)
      import :: c_int, c_char
      character(kind=c_char), intent(in) :: path(*)
      integer(c_int), value :: mode
      integer(c_int) :: rc
    end function

    function ta_is_dir(path) bind(c, name="ta_is_dir") result(r)
      import :: c_int, c_char
      character(kind=c_char), intent(in) :: path(*)
      integer(c_int) :: r
    end function

    function ta_is_file(path) bind(c, name="ta_is_file") result(r)
      import :: c_int, c_char
      character(kind=c_char), intent(in) :: path(*)
      integer(c_int) :: r
    end function

    function ta_file_size(path) bind(c, name="ta_file_size") result(sz)
      import :: c_int64_t, c_char
      character(kind=c_char), intent(in) :: path(*)
      integer(c_int64_t) :: sz
    end function

    function ta_file_mtime_ns(path) bind(c, name="ta_file_mtime_ns") result(ns)
      import :: c_int64_t, c_char
      character(kind=c_char), intent(in) :: path(*)
      integer(c_int64_t) :: ns
    end function

    function ta_read_file_bytes(path, buf, cap) bind(c, name="ta_read_file_bytes") result(n)
      import :: c_int, c_int64_t, c_char
      character(kind=c_char), intent(in) :: path(*)
      character(kind=c_char), intent(out) :: buf(*)
      integer(c_int64_t), value :: cap
      integer(c_int) :: n
    end function

    function ta_write_file_bytes(path, buf, n, mode, append_mode) bind(c, name="ta_write_file_bytes") result(rc)
      import :: c_int, c_char
      character(kind=c_char), intent(in) :: path(*), buf(*)
      integer(c_int), value :: n, mode, append_mode
      integer(c_int) :: rc
    end function

    function ta_rename_file(src, dst) bind(c, name="ta_rename_file") result(rc)
      import :: c_int, c_char
      character(kind=c_char), intent(in) :: src(*), dst(*)
      integer(c_int) :: rc
    end function

    function ta_remove_file(path) bind(c, name="ta_remove_file") result(rc)
      import :: c_int, c_char
      character(kind=c_char), intent(in) :: path(*)
      integer(c_int) :: rc
    end function

    function ta_chdir(path) bind(c, name="ta_chdir") result(rc)
      import :: c_int, c_char
      character(kind=c_char), intent(in) :: path(*)
      integer(c_int) :: rc
    end function

    function ta_getcwd(buf, cap) bind(c, name="ta_getcwd") result(n)
      import :: c_int, c_char
      character(kind=c_char), intent(out) :: buf(*)
      integer(c_int), value :: cap
      integer(c_int) :: n
    end function

    function ta_list_dir_files(dir_path, buf, cap) bind(c, name="ta_list_dir_files") result(n)
      import :: c_int, c_char
      character(kind=c_char), intent(in) :: dir_path(*)
      character(kind=c_char), intent(out) :: buf(*)
      integer(c_int), value :: cap
      integer(c_int) :: n
    end function

    subroutine ta_rand_bytes(buf, n) bind(c, name="ta_rand_bytes")
      import :: c_int, c_int8_t
      integer(c_int8_t), intent(out) :: buf(*)
      integer(c_int), value :: n
    end subroutine

    function ta_unix_ms() bind(c, name="ta_unix_ms") result(ms)
      import :: c_int64_t
      integer(c_int64_t) :: ms
    end function

    function ta_monotonic_ms() bind(c, name="ta_monotonic_ms") result(ms)
      import :: c_int64_t
      integer(c_int64_t) :: ms
    end function

    subroutine ta_utc_parts(yr, mo, dy, hr, mn, sc, ms) bind(c, name="ta_utc_parts")
      import :: c_int
      integer(c_int), intent(out) :: yr, mo, dy, hr, mn, sc, ms
    end subroutine

    subroutine ta_exit(code) bind(c, name="ta_exit")
      import :: c_int
      integer(c_int), value :: code
    end subroutine
  end interface

contains

  subroutine write_stdout(s)
    character(len=*), intent(in) :: s
    if (len(s) > 0) call ta_write_fd(1_c_int, s, int(len(s), c_int))
  end subroutine

  subroutine write_stderr(s)
    character(len=*), intent(in) :: s
    if (len(s) > 0) call ta_write_fd(2_c_int, s, int(len(s), c_int))
  end subroutine

  logical function fs_is_dir(path)
    character(len=*), intent(in) :: path
    fs_is_dir = (ta_is_dir(path // c_null_char) /= 0)
  end function

  logical function fs_is_file(path)
    character(len=*), intent(in) :: path
    fs_is_file = (ta_is_file(path // c_null_char) /= 0)
  end function

  subroutine fs_mkdir_p(path, mode)
    character(len=*), intent(in) :: path
    integer, intent(in) :: mode
    integer(c_int) :: rc
    rc = ta_mkdir_p(path // c_null_char, int(mode, c_int))
  end subroutine

  subroutine fs_read_file(path, content, ok)
    character(len=*), intent(in) :: path
    character(len=:), allocatable, intent(out) :: content
    logical, intent(out) :: ok
    integer(int64) :: sz
    integer(c_int) :: n
    sz = ta_file_size(path // c_null_char)
    if (sz < 0) then
      content = ""
      ok = .false.
      return
    end if
    if (sz == 0) then
      content = ""
      ok = .true.
      return
    end if
    allocate(character(len=int(sz)) :: content)
    n = ta_read_file_bytes(path // c_null_char, content, sz)
    if (n < 0) then
      content = ""
      ok = .false.
      return
    end if
    if (n < int(sz)) content = content(1:n)
    ok = .true.
  end subroutine

  logical function fs_write_file(path, content, mode, append_mode)
    character(len=*), intent(in) :: path, content
    integer, intent(in) :: mode
    logical, intent(in) :: append_mode
    integer(c_int) :: rc, app
    app = merge(1_c_int, 0_c_int, append_mode)
    rc = ta_write_file_bytes(path // c_null_char, content, int(len(content), c_int), int(mode, c_int), app)
    fs_write_file = (rc == 0)
  end function

  function fs_getcwd() result(res)
    character(len=:), allocatable :: res
    character(len=4096) :: buf
    integer(c_int) :: n
    n = ta_getcwd(buf, 4096_c_int)
    if (n > 0) then
      res = buf(1:n)
    else
      res = "/"
    end if
  end function

  function env_get(name, is_set) result(val)
    character(len=*), intent(in) :: name
    logical, intent(out), optional :: is_set
    character(len=:), allocatable :: val
    integer :: l, st
    call get_environment_variable(name, length=l, status=st)
    if (st == 1 .or. st < 0) then
      val = ""
      if (present(is_set)) is_set = .false.
      return
    end if
    if (present(is_set)) is_set = .true.
    if (l <= 0) then
      val = ""
      return
    end if
    allocate(character(len=l) :: val)
    call get_environment_variable(name, value=val, status=st)
  end function

  function env_non_empty(name, found) result(val)
    character(len=*), intent(in) :: name
    logical, intent(out) :: found
    character(len=:), allocatable :: val
    logical :: is_set
    val = env_get(name, is_set)
    found = is_set .and. (len(val) > 0)
    if (.not. found) val = ""
  end function

end module mod_posix
