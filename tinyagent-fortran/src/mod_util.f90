module mod_util
  use, intrinsic :: iso_c_binding, only: c_int, c_int8_t
  use, intrinsic :: iso_fortran_env, only: int32, int64
  use mod_posix
  implicit none

  character(len=*), parameter :: NL = achar(10)
  character(len=*), parameter :: CR = achar(13)
  character(len=*), parameter :: ESC = achar(27)
  character(len=*), parameter :: CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

  type :: str_buf
    character(len=:), allocatable :: data
    integer :: len = 0
    integer :: cap = 0
  end type

contains

  subroutine buf_init(b, init_cap)
    type(str_buf), intent(inout) :: b
    integer, intent(in), optional :: init_cap
    integer :: c
    c = 256
    if (present(init_cap)) c = max(16, init_cap)
    if (allocated(b%data)) deallocate(b%data)
    allocate(character(len=c) :: b%data)
    b%len = 0
    b%cap = c
  end subroutine

  subroutine buf_clear(b)
    type(str_buf), intent(inout) :: b
    b%len = 0
  end subroutine

  subroutine buf_ensure(b, extra)
    type(str_buf), intent(inout) :: b
    integer, intent(in) :: extra
    integer :: need, new_cap
    character(len=:), allocatable :: tmp
    need = b%len + extra
    if (need <= b%cap .and. allocated(b%data)) return
    new_cap = max(256, b%cap)
    do while (new_cap < need)
      new_cap = new_cap * 2
    end do
    allocate(character(len=new_cap) :: tmp)
    if (b%len > 0 .and. allocated(b%data)) tmp(1:b%len) = b%data(1:b%len)
    call move_alloc(tmp, b%data)
    b%cap = new_cap
  end subroutine

  subroutine buf_append(b, s)
    type(str_buf), intent(inout) :: b
    character(len=*), intent(in) :: s
    integer :: n
    n = len(s)
    if (n <= 0) return
    call buf_ensure(b, n)
    b%data(b%len+1:b%len+n) = s
    b%len = b%len + n
  end subroutine

  subroutine buf_append_char(b, ch)
    type(str_buf), intent(inout) :: b
    character(len=1), intent(in) :: ch
    call buf_ensure(b, 1)
    b%len = b%len + 1
    b%data(b%len:b%len) = ch
  end subroutine

  function buf_str(b) result(res)
    type(str_buf), intent(in) :: b
    character(len=:), allocatable :: res
    if (b%len <= 0 .or. .not. allocated(b%data)) then
      res = ""
    else
      res = b%data(1:b%len)
    end if
  end function

  function int_to_str(n) result(res)
    integer, intent(in) :: n
    character(len=:), allocatable :: res
    character(len=32) :: tmp
    write(tmp, '(I0)') n
    res = trim(tmp)
  end function

  function int64_to_str(n) result(res)
    integer(int64), intent(in) :: n
    character(len=:), allocatable :: res
    character(len=32) :: tmp
    write(tmp, '(I0)') n
    res = trim(tmp)
  end function

  logical function parse_int_str(s, val)
    character(len=*), intent(in) :: s
    integer, intent(out) :: val
    integer :: ios
    character(len=:), allocatable :: t
    t = trim_ws(s)
    if (len(t) == 0) then
      val = 0
      parse_int_str = .false.
      return
    end if
    read(t, *, iostat=ios) val
    parse_int_str = (ios == 0)
    if (.not. parse_int_str) val = 0
  end function

  integer function parse_env_int(name, def_val)
    character(len=*), intent(in) :: name
    integer, intent(in) :: def_val
    character(len=:), allocatable :: s
    logical :: found
    integer :: v
    s = env_non_empty(name, found)
    if (.not. found) then
      parse_env_int = def_val
      return
    end if
    if (parse_int_str(s, v) .and. v > 0) then
      parse_env_int = v
    else
      parse_env_int = def_val
    end if
  end function

  function trim_ws(s) result(res)
    character(len=*), intent(in) :: s
    character(len=:), allocatable :: res
    integer :: i, j, n, c
    n = len(s)
    i = 1
    do while (i <= n)
      c = iachar(s(i:i))
      if (c /= 32 .and. c /= 9 .and. c /= 10 .and. c /= 13) exit
      i = i + 1
    end do
    j = n
    do while (j >= i)
      c = iachar(s(j:j))
      if (c /= 32 .and. c /= 9 .and. c /= 10 .and. c /= 13) exit
      j = j - 1
    end do
    if (i > j) then
      res = ""
    else
      res = s(i:j)
    end if
  end function

  function trim_spaces_only(s) result(res)
    character(len=*), intent(in) :: s
    character(len=:), allocatable :: res
    integer :: i, j, n
    n = len(s)
    i = 1
    do while (i <= n)
      if (s(i:i) /= ' ') exit
      i = i + 1
    end do
    j = n
    do while (j >= i)
      if (s(j:j) /= ' ') exit
      j = j - 1
    end do
    if (i > j) then
      res = ""
    else
      res = s(i:j)
    end if
  end function

  function to_lower_ascii(s) result(res)
    character(len=*), intent(in) :: s
    character(len=:), allocatable :: res
    integer :: i, c
    allocate(character(len=len(s)) :: res)
    do i = 1, len(s)
      c = iachar(s(i:i))
      if (c >= 65 .and. c <= 90) then
        res(i:i) = achar(c + 32)
      else
        res(i:i) = s(i:i)
      end if
    end do
  end function

  logical function starts_with(s, prefix)
    character(len=*), intent(in) :: s, prefix
    if (len(s) < len(prefix)) then
      starts_with = .false.
    else
      starts_with = (s(1:len(prefix)) == prefix)
    end if
  end function

  logical function ends_with(s, suffix)
    character(len=*), intent(in) :: s, suffix
    integer :: ls, lf
    ls = len(s); lf = len(suffix)
    if (ls < lf) then
      ends_with = .false.
    else
      ends_with = (s(ls-lf+1:ls) == suffix)
    end if
  end function

  function strip_trailing_slash(s) result(res)
    character(len=*), intent(in) :: s
    character(len=:), allocatable :: res
    if (len(s) > 0) then
      if (s(len(s):len(s)) == '/') then
        res = s(1:len(s)-1)
        return
      end if
    end if
    res = s
  end function

  function replace_all(s, needle, repl) result(res)
    character(len=*), intent(in) :: s, needle, repl
    character(len=:), allocatable :: res
    type(str_buf) :: b
    integer :: pos, idx, nl, sl
    nl = len(needle)
    sl = len(s)
    if (nl == 0 .or. sl == 0) then
      res = s
      return
    end if
    call buf_init(b, sl + 64)
    pos = 1
    do while (pos <= sl)
      idx = index(s(pos:sl), needle)
      if (idx == 0) then
        call buf_append(b, s(pos:sl))
        exit
      end if
      if (idx > 1) call buf_append(b, s(pos:pos+idx-2))
      call buf_append(b, repl)
      pos = pos + idx - 1 + nl
    end do
    res = buf_str(b)
  end function

  ! Elemental display width function — applies directly to Fortran integer arrays!
  elemental integer function rune_width(cp)
    integer(int32), intent(in) :: cp
    if ((cp >= int(z'0300', int32) .and. cp <= int(z'036F', int32)) .or. &
        (cp >= int(z'200B', int32) .and. cp <= int(z'200F', int32)) .or. &
        (cp >= int(z'FE00', int32) .and. cp <= int(z'FE0F', int32))) then
      rune_width = 0
    else if ((cp >= int(z'1100', int32) .and. cp <= int(z'115F', int32)) .or. &
             (cp >= int(z'2E80', int32) .and. cp <= int(z'303E', int32)) .or. &
             (cp >= int(z'3041', int32) .and. cp <= int(z'33FF', int32)) .or. &
             (cp >= int(z'3400', int32) .and. cp <= int(z'4DBF', int32)) .or. &
             (cp >= int(z'4E00', int32) .and. cp <= int(z'9FFF', int32)) .or. &
             (cp >= int(z'A000', int32) .and. cp <= int(z'A4CF', int32)) .or. &
             (cp >= int(z'AC00', int32) .and. cp <= int(z'D7A3', int32)) .or. &
             (cp >= int(z'F900', int32) .and. cp <= int(z'FAFF', int32)) .or. &
             (cp >= int(z'FE30', int32) .and. cp <= int(z'FE4F', int32)) .or. &
             (cp >= int(z'FF00', int32) .and. cp <= int(z'FF60', int32)) .or. &
             (cp >= int(z'FFE0', int32) .and. cp <= int(z'FFE6', int32)) .or. &
             (cp >= int(z'1F300', int32) .and. cp <= int(z'1F64F', int32)) .or. &
             (cp >= int(z'1F900', int32) .and. cp <= int(z'1F9FF', int32)) .or. &
             (cp >= int(z'20000', int32) .and. cp <= int(z'3FFFD', int32))) then
      rune_width = 2
    else
      rune_width = 1
    end if
  end function

  function encode_utf8_cp(cp) result(res)
    integer(int32), intent(in) :: cp
    character(len=:), allocatable :: res
    character(len=4) :: tmp
    if (cp < 128) then
      tmp(1:1) = achar(cp)
      res = tmp(1:1)
    else if (cp < 2048) then
      tmp(1:1) = achar(ior(192, ishft(cp, -6)))
      tmp(2:2) = achar(ior(128, iand(cp, 63)))
      res = tmp(1:2)
    else if (cp < 65536) then
      tmp(1:1) = achar(ior(224, ishft(cp, -12)))
      tmp(2:2) = achar(ior(128, iand(ishft(cp, -6), 63)))
      tmp(3:3) = achar(ior(128, iand(cp, 63)))
      res = tmp(1:3)
    else
      tmp(1:1) = achar(ior(240, ishft(cp, -18)))
      tmp(2:2) = achar(ior(128, iand(ishft(cp, -12), 63)))
      tmp(3:3) = achar(ior(128, iand(ishft(cp, -6), 63)))
      tmp(4:4) = achar(ior(128, iand(cp, 63)))
      res = tmp(1:4)
    end if
  end function

  subroutine decode_utf8_next(s, pos, cp, next_pos)
    character(len=*), intent(in) :: s
    integer, intent(in) :: pos
    integer(int32), intent(out) :: cp
    integer, intent(out) :: next_pos
    integer :: b0, b1, b2, b3, n
    n = len(s)
    if (pos > n) then
      cp = 0; next_pos = pos; return
    end if
    b0 = iachar(s(pos:pos))
    if (b0 < 128) then
      cp = b0; next_pos = pos + 1
    else if (b0 >= 192 .and. b0 < 224 .and. pos + 1 <= n) then
      b1 = iachar(s(pos+1:pos+1))
      cp = ior(ishft(iand(b0, 31), 6), iand(b1, 63))
      next_pos = pos + 2
    else if (b0 >= 224 .and. b0 < 240 .and. pos + 2 <= n) then
      b1 = iachar(s(pos+1:pos+1)); b2 = iachar(s(pos+2:pos+2))
      cp = ior(ior(ishft(iand(b0, 15), 12), ishft(iand(b1, 63), 6)), iand(b2, 63))
      next_pos = pos + 3
    else if (b0 >= 240 .and. b0 < 248 .and. pos + 3 <= n) then
      b1 = iachar(s(pos+1:pos+1)); b2 = iachar(s(pos+2:pos+2)); b3 = iachar(s(pos+3:pos+3))
      cp = ior(ior(ishft(iand(b0, 7), 18), ishft(iand(b1, 63), 12)), &
               ior(ishft(iand(b2, 63), 6), iand(b3, 63)))
      next_pos = pos + 4
    else
      cp = 65533; next_pos = pos + 1
    end if
  end subroutine

  integer function utf8_char_count(s)
    character(len=*), intent(in) :: s
    integer :: pos, next_pos
    integer(int32) :: cp
    utf8_char_count = 0
    pos = 1
    do while (pos <= len(s))
      call decode_utf8_next(s, pos, cp, next_pos)
      utf8_char_count = utf8_char_count + 1
      pos = next_pos
    end do
  end function

  function truncate_chars(s, max_chars, ellipsis) result(res)
    character(len=*), intent(in) :: s
    integer, intent(in) :: max_chars
    logical, intent(in) :: ellipsis
    character(len=:), allocatable :: res
    type(str_buf) :: b
    integer :: total, limit, cnt, pos, next_pos
    integer(int32) :: cp
    total = utf8_char_count(s)
    limit = max_chars
    if (ellipsis .and. total > max_chars .and. max_chars > 0) limit = max_chars - 1
    call buf_init(b, len(s) + 8)
    pos = 1
    cnt = 0
    do while (pos <= len(s) .and. cnt < limit)
      call decode_utf8_next(s, pos, cp, next_pos)
      if (cp == 10 .or. cp == 13) then
        call buf_append_char(b, ' ')
      else
        call buf_append(b, s(pos:next_pos-1))
      end if
      cnt = cnt + 1
      pos = next_pos
    end do
    if (ellipsis .and. total > max_chars) then
      call buf_append(b, achar(226) // achar(128) // achar(166)) ! UTF-8 U+2026 …
    end if
    res = buf_str(b)
  end function

  function first_line_truncated(s, max_chars) result(res)
    character(len=*), intent(in) :: s
    integer, intent(in) :: max_chars
    character(len=:), allocatable :: res
    integer :: i, cut
    cut = len(s)
    do i = 1, len(s)
      if (s(i:i) == NL .or. s(i:i) == CR) then
        cut = i - 1
        exit
      end if
    end do
    res = truncate_chars(s(1:cut), max_chars, .true.)
  end function

  integer function count_lines_spec(s)
    character(len=*), intent(in) :: s
    integer :: i, n
    n = len(s)
    if (n == 0) then
      count_lines_spec = 0
      return
    end if
    count_lines_spec = 0
    do i = 1, n
      if (s(i:i) == NL) count_lines_spec = count_lines_spec + 1
    end do
    if (s(n:n) /= NL) count_lines_spec = count_lines_spec + 1
  end function

  function generate_ulid() result(res)
    character(len=26) :: res
    integer(int64) :: ms, t, hi, lo
    integer(c_int8_t) :: rb(10)
    integer :: i, b(10), idx
    ms = ta_unix_ms()
    call ta_rand_bytes(rb, 10_c_int)
    do i = 1, 10
      b(i) = iand(int(rb(i)), 255)
    end do
    t = ms
    do i = 10, 1, -1
      idx = int(iand(t, 31_int64)) + 1
      res(i:i) = CROCKFORD(idx:idx)
      t = ishft(t, -5)
    end do
    hi = ior(ior(ior(ishft(int(b(1), int64), 32), ishft(int(b(2), int64), 24)), &
                 ior(ishft(int(b(3), int64), 16), ishft(int(b(4), int64), 8))), int(b(5), int64))
    lo = ior(ior(ior(ishft(int(b(6), int64), 32), ishft(int(b(7), int64), 24)), &
                 ior(ishft(int(b(8), int64), 16), ishft(int(b(9), int64), 8))), int(b(10), int64))
    do i = 18, 11, -1
      idx = int(iand(hi, 31_int64)) + 1
      res(i:i) = CROCKFORD(idx:idx)
      hi = ishft(hi, -5)
    end do
    do i = 26, 19, -1
      idx = int(iand(lo, 31_int64)) + 1
      res(i:i) = CROCKFORD(idx:idx)
      lo = ishft(lo, -5)
    end do
  end function

  function generate_uuid() result(res)
    character(len=36) :: res
    integer(c_int8_t) :: rb(16)
    integer :: b(16), i
    call ta_rand_bytes(rb, 16_c_int)
    do i = 1, 16
      b(i) = iand(int(rb(i)), 255)
    end do
    b(7) = ior(iand(b(7), 15), 64)
    b(9) = ior(iand(b(9), 63), 128)
    write(res, '(4Z2.2,"-",2Z2.2,"-",2Z2.2,"-",2Z2.2,"-",6Z2.2)') &
      b(1), b(2), b(3), b(4), b(5), b(6), b(7), b(8), b(9), b(10), &
      b(11), b(12), b(13), b(14), b(15), b(16)
    res = to_lower_ascii(res)
  end function

  function now_rfc3339_ms() result(res)
    character(len=24) :: res
    integer(c_int) :: yr, mo, dy, hr, mn, sc, ms
    call ta_utc_parts(yr, mo, dy, hr, mn, sc, ms)
    write(res, '(I4.4,"-",I2.2,"-",I2.2,"T",I2.2,":",I2.2,":",I2.2,".",I3.3,"Z")') &
      yr, mo, dy, hr, mn, sc, ms
  end function

  function today_iso() result(res)
    character(len=10) :: res
    integer(c_int) :: yr, mo, dy, hr, mn, sc, ms
    call ta_utc_parts(yr, mo, dy, hr, mn, sc, ms)
    write(res, '(I4.4,"-",I2.2,"-",I2.2)') yr, mo, dy
  end function

  function format_count(n) result(res)
    integer, intent(in) :: n
    character(len=:), allocatable :: res
    integer :: tenths, whole, frac, mt
    if (n < 1000) then
      res = int_to_str(n)
      return
    end if
    if (n < 1000000) then
      tenths = (n + 50) / 100
      if (tenths >= 10000) then
        mt = (n + 50000) / 100000
        whole = mt / 10; frac = mod(mt, 10)
        if (frac == 0) then
          res = int_to_str(whole) // "M"
        else
          res = int_to_str(whole) // "." // int_to_str(frac) // "M"
        end if
        return
      end if
      whole = tenths / 10; frac = mod(tenths, 10)
      if (frac == 0) then
        res = int_to_str(whole) // "k"
      else
        res = int_to_str(whole) // "." // int_to_str(frac) // "k"
      end if
      return
    end if
    tenths = (n + 50000) / 100000
    whole = tenths / 10; frac = mod(tenths, 10)
    if (frac == 0) then
      res = int_to_str(whole) // "M"
    else
      res = int_to_str(whole) // "." // int_to_str(frac) // "M"
    end if
  end function

  function get_home_dir() result(res)
    character(len=:), allocatable :: res
    logical :: found
    res = env_non_empty("HOME", found)
    if (.not. found) res = "/"
  end function

  function shorten_home(path) result(res)
    character(len=*), intent(in) :: path
    character(len=:), allocatable :: res
    character(len=:), allocatable :: h
    h = strip_trailing_slash(get_home_dir())
    if (len(h) > 0) then
      if (path == h) then
        res = "~"
        return
      else if (len(path) > len(h)) then
        if (path(1:len(h)) == h .and. path(len(h)+1:len(h)+1) == '/') then
          res = "~" // path(len(h)+1:len(path))
          return
        end if
      end if
    end if
    res = path
  end function

  function path_dirname(path) result(res)
    character(len=*), intent(in) :: path
    character(len=:), allocatable :: res
    integer :: i
    do i = len(path), 1, -1
      if (path(i:i) == '/') then
        if (i == 1) then
          res = "/"
        else
          res = path(1:i-1)
        end if
        return
      end if
    end do
    res = "."
  end function

  function path_basename(path) result(res)
    character(len=*), intent(in) :: path
    character(len=:), allocatable :: res
    integer :: i
    do i = len(path), 1, -1
      if (path(i:i) == '/') then
        res = path(i+1:len(path))
        return
      end if
    end do
    res = path
  end function

  subroutine buf_append_json_str(b, s)
    type(str_buf), intent(inout) :: b
    character(len=*), intent(in) :: s
    integer :: i, c
    character(len=6) :: uesc
    call buf_append_char(b, '"')
    do i = 1, len(s)
      c = iachar(s(i:i))
      select case (c)
      case (34)  ! "
        call buf_append(b, '\"')
      case (92)  ! \
        call buf_append(b, '\\')
      case (8)
        call buf_append(b, '\b')
      case (12)
        call buf_append(b, '\f')
      case (10)
        call buf_append(b, '\n')
      case (13)
        call buf_append(b, '\r')
      case (9)
        call buf_append(b, '\t')
      case default
        if (c < 32) then
          write(uesc, '("\u",Z4.4)') c
          call buf_append(b, to_lower_ascii(uesc))
        else
          call buf_append_char(b, s(i:i))
        end if
      end select
    end do
    call buf_append_char(b, '"')
  end subroutine

end module mod_util
