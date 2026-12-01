module mod_json
  use, intrinsic :: iso_fortran_env, only: int32, int64
  use mod_util
  implicit none

  integer, parameter :: J_NULL   = 0
  integer, parameter :: J_BOOL   = 1
  integer, parameter :: J_INT    = 2
  integer, parameter :: J_FLOAT  = 3
  integer, parameter :: J_STR    = 4
  integer, parameter :: J_ARRAY  = 5
  integer, parameter :: J_OBJECT = 6

  ! Flat arena-backed JSON tree (idiomatic Fortran: index pool, zero pointer leaks)
  type :: json_node
    integer :: kind = J_NULL
    character(len=:), allocatable :: key
    character(len=:), allocatable :: sval
    integer(int64) :: ival = 0
    logical :: bval = .false.
    integer :: first_child = 0
    integer :: next_sibling = 0
  end type

  type :: json_doc
    type(json_node), allocatable :: nodes(:)
    integer :: count = 0
    integer :: cap = 0
    integer :: root = 0
    logical :: ok = .false.
  end type

contains

  subroutine jdoc_ensure(doc)
    type(json_doc), intent(inout) :: doc
    type(json_node), allocatable :: tmp(:)
    integer :: new_cap
    if (.not. allocated(doc%nodes)) then
      doc%cap = 64
      allocate(doc%nodes(doc%cap))
      return
    end if
    if (doc%count < doc%cap) return
    new_cap = doc%cap * 2
    allocate(tmp(new_cap))
    tmp(1:doc%count) = doc%nodes(1:doc%count)
    call move_alloc(tmp, doc%nodes)
    doc%cap = new_cap
  end subroutine

  integer function jdoc_alloc_node(doc, kind)
    type(json_doc), intent(inout) :: doc
    integer, intent(in) :: kind
    call jdoc_ensure(doc)
    doc%count = doc%count + 1
    jdoc_alloc_node = doc%count
    doc%nodes(doc%count)%kind = kind
    doc%nodes(doc%count)%first_child = 0
    doc%nodes(doc%count)%next_sibling = 0
    doc%nodes(doc%count)%ival = 0
    doc%nodes(doc%count)%bval = .false.
  end function

  subroutine skip_ws(s, pos)
    character(len=*), intent(in) :: s
    integer, intent(inout) :: pos
    integer :: c, n
    n = len(s)
    do while (pos <= n)
      c = iachar(s(pos:pos))
      if (c /= 32 .and. c /= 9 .and. c /= 10 .and. c /= 13) exit
      pos = pos + 1
    end do
  end subroutine

  integer function hex_digit(ch)
    character(len=1), intent(in) :: ch
    integer :: c
    c = iachar(ch)
    if (c >= 48 .and. c <= 57) then
      hex_digit = c - 48
    else if (c >= 65 .and. c <= 70) then
      hex_digit = c - 55
    else if (c >= 97 .and. c <= 102) then
      hex_digit = c - 87
    else
      hex_digit = -1
    end if
  end function

  logical function parse_hex4(s, pos, out_val)
    character(len=*), intent(in) :: s
    integer, intent(in) :: pos
    integer(int32), intent(out) :: out_val
    integer :: i, d
    out_val = 0
    if (pos + 3 > len(s)) then
      parse_hex4 = .false.
      return
    end if
    do i = 0, 3
      d = hex_digit(s(pos+i:pos+i))
      if (d < 0) then
        parse_hex4 = .false.
        return
      end if
      out_val = out_val * 16 + d
    end do
    parse_hex4 = .true.
  end function

  subroutine parse_json_string(s, pos, out_str, ok)
    character(len=*), intent(in) :: s
    integer, intent(inout) :: pos
    character(len=:), allocatable, intent(out) :: out_str
    logical, intent(out) :: ok
    type(str_buf) :: b
    integer :: n
    integer(int32) :: u1, u2, cp
    character(len=1) :: ch
    n = len(s)
    ok = .false.
    out_str = ""
    if (pos > n) return
    if (s(pos:pos) /= '"') return
    pos = pos + 1
    call buf_init(b, 64)
    do while (pos <= n)
      ch = s(pos:pos)
      if (ch == '"') then
        pos = pos + 1
        out_str = buf_str(b)
        ok = .true.
        return
      else if (ch == '\') then
        pos = pos + 1
        if (pos > n) return
        ch = s(pos:pos)
        pos = pos + 1
        select case (ch)
        case ('"'); call buf_append_char(b, '"')
        case ('\'); call buf_append_char(b, '\')
        case ('/'); call buf_append_char(b, '/')
        case ('b'); call buf_append_char(b, achar(8))
        case ('f'); call buf_append_char(b, achar(12))
        case ('n'); call buf_append_char(b, achar(10))
        case ('r'); call buf_append_char(b, achar(13))
        case ('t'); call buf_append_char(b, achar(9))
        case ('u')
          if (.not. parse_hex4(s, pos, u1)) return
          pos = pos + 4
          if (u1 >= int(z'D800', int32) .and. u1 <= int(z'DBFF', int32)) then
            if (pos + 5 <= n .and. s(pos:pos+1) == '\u') then
              if (parse_hex4(s, pos + 2, u2)) then
                if (u2 >= int(z'DC00', int32) .and. u2 <= int(z'DFFF', int32)) then
                  pos = pos + 6
                  cp = int(z'10000', int32) + ishft(u1 - int(z'D800', int32), 10) + (u2 - int(z'DC00', int32))
                  call buf_append(b, encode_utf8_cp(cp))
                  cycle
                end if
              end if
            end if
          end if
          call buf_append(b, encode_utf8_cp(u1))
        case default
          call buf_append_char(b, ch)
        end select
      else
        call buf_append_char(b, ch)
        pos = pos + 1
      end if
    end do
  end subroutine

  recursive subroutine parse_json_value(doc, s, pos, node_idx, ok)
    type(json_doc), intent(inout) :: doc
    character(len=*), intent(in) :: s
    integer, intent(inout) :: pos
    integer, intent(out) :: node_idx
    logical, intent(out) :: ok
    integer :: n, start_p, child_idx, prev_child, ios
    logical :: is_float, key_ok
    character(len=:), allocatable :: str_val, key_val
    real(8) :: fval
    character(len=1) :: ch

    n = len(s)
    node_idx = 0
    ok = .false.
    call skip_ws(s, pos)
    if (pos > n) return
    ch = s(pos:pos)

    if (ch == '"') then
      call parse_json_string(s, pos, str_val, ok)
      if (.not. ok) return
      node_idx = jdoc_alloc_node(doc, J_STR)
      doc%nodes(node_idx)%sval = str_val
      return
    else if (ch == '{') then
      pos = pos + 1
      node_idx = jdoc_alloc_node(doc, J_OBJECT)
      prev_child = 0
      call skip_ws(s, pos)
      if (pos <= n .and. s(pos:pos) == '}') then
        pos = pos + 1
        ok = .true.
        return
      end if
      do
        call skip_ws(s, pos)
        call parse_json_string(s, pos, key_val, key_ok)
        if (.not. key_ok) return
        call skip_ws(s, pos)
        if (pos > n) return
        if (s(pos:pos) /= ':') return
        pos = pos + 1
        call parse_json_value(doc, s, pos, child_idx, ok)
        if (.not. ok) return
        doc%nodes(child_idx)%key = key_val
        if (prev_child == 0) then
          doc%nodes(node_idx)%first_child = child_idx
        else
          doc%nodes(prev_child)%next_sibling = child_idx
        end if
        prev_child = child_idx
        call skip_ws(s, pos)
        if (pos > n) then
          ok = .false.; return
        end if
        if (s(pos:pos) == '}') then
          pos = pos + 1
          ok = .true.
          return
        else if (s(pos:pos) == ',') then
          pos = pos + 1
        else
          ok = .false.; return
        end if
      end do
    else if (ch == '[') then
      pos = pos + 1
      node_idx = jdoc_alloc_node(doc, J_ARRAY)
      prev_child = 0
      call skip_ws(s, pos)
      if (pos <= n .and. s(pos:pos) == ']') then
        pos = pos + 1
        ok = .true.
        return
      end if
      do
        call parse_json_value(doc, s, pos, child_idx, ok)
        if (.not. ok) return
        if (prev_child == 0) then
          doc%nodes(node_idx)%first_child = child_idx
        else
          doc%nodes(prev_child)%next_sibling = child_idx
        end if
        prev_child = child_idx
        call skip_ws(s, pos)
        if (pos > n) then
          ok = .false.; return
        end if
        if (s(pos:pos) == ']') then
          pos = pos + 1
          ok = .true.
          return
        else if (s(pos:pos) == ',') then
          pos = pos + 1
        else
          ok = .false.; return
        end if
      end do
    else if (ch == 't') then
      if (pos + 3 <= n .and. s(pos:pos+3) == 'true') then
        pos = pos + 4
        node_idx = jdoc_alloc_node(doc, J_BOOL)
        doc%nodes(node_idx)%bval = .true.
        ok = .true.
      end if
      return
    else if (ch == 'f') then
      if (pos + 4 <= n .and. s(pos:pos+4) == 'false') then
        pos = pos + 5
        node_idx = jdoc_alloc_node(doc, J_BOOL)
        doc%nodes(node_idx)%bval = .false.
        ok = .true.
      end if
      return
    else if (ch == 'n') then
      if (pos + 3 <= n .and. s(pos:pos+3) == 'null') then
        pos = pos + 4
        node_idx = jdoc_alloc_node(doc, J_NULL)
        ok = .true.
      end if
      return
    else if (ch == '-' .or. (iachar(ch) >= 48 .and. iachar(ch) <= 57)) then
      start_p = pos
      is_float = .false.
      if (s(pos:pos) == '-') pos = pos + 1
      do while (pos <= n)
        ch = s(pos:pos)
        if (iachar(ch) >= 48 .and. iachar(ch) <= 57) then
          pos = pos + 1
        else if (ch == '.' .or. ch == 'e' .or. ch == 'E' .or. ch == '+' .or. ch == '-') then
          is_float = .true.
          pos = pos + 1
        else
          exit
        end if
      end do
      str_val = s(start_p:pos-1)
      if (is_float) then
        node_idx = jdoc_alloc_node(doc, J_FLOAT)
        doc%nodes(node_idx)%sval = str_val
        read(str_val, *, iostat=ios) fval
        if (ios == 0) doc%nodes(node_idx)%ival = nint(fval, int64)
        ok = (ios == 0)
      else
        node_idx = jdoc_alloc_node(doc, J_INT)
        doc%nodes(node_idx)%sval = str_val
        read(str_val, *, iostat=ios) doc%nodes(node_idx)%ival
        ok = (ios == 0)
      end if
      return
    end if
  end subroutine

  subroutine json_parse(s, doc)
    character(len=*), intent(in) :: s
    type(json_doc), intent(out) :: doc
    integer :: pos, root
    logical :: ok
    doc%count = 0
    doc%cap = 0
    doc%root = 0
    doc%ok = .false.
    pos = 1
    call parse_json_value(doc, s, pos, root, ok)
    if (ok) then
      doc%root = root
      doc%ok = .true.
    end if
  end subroutine

  integer function j_get_child(doc, obj_idx, key)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: obj_idx
    character(len=*), intent(in) :: key
    integer :: cur
    j_get_child = 0
    if (obj_idx <= 0 .or. obj_idx > doc%count) return
    if (doc%nodes(obj_idx)%kind /= J_OBJECT) return
    cur = doc%nodes(obj_idx)%first_child
    do while (cur > 0)
      if (allocated(doc%nodes(cur)%key)) then
        if (doc%nodes(cur)%key == key) then
          j_get_child = cur
          return
        end if
      end if
      cur = doc%nodes(cur)%next_sibling
    end do
  end function

  logical function j_get_str(doc, obj_idx, key, out_val)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: obj_idx
    character(len=*), intent(in) :: key
    character(len=:), allocatable, intent(out) :: out_val
    integer :: idx
    idx = j_get_child(doc, obj_idx, key)
    if (idx > 0) then
      if (doc%nodes(idx)%kind == J_STR) then
        if (allocated(doc%nodes(idx)%sval)) then
          out_val = doc%nodes(idx)%sval
        else
          out_val = ""
        end if
        j_get_str = .true.
        return
      end if
    end if
    out_val = ""
    j_get_str = .false.
  end function

  logical function j_get_int(doc, obj_idx, key, out_val)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: obj_idx
    character(len=*), intent(in) :: key
    integer, intent(out) :: out_val
    integer :: idx
    idx = j_get_child(doc, obj_idx, key)
    if (idx > 0) then
      if (doc%nodes(idx)%kind == J_INT .or. doc%nodes(idx)%kind == J_FLOAT) then
        out_val = int(doc%nodes(idx)%ival)
        j_get_int = .true.
        return
      end if
    end if
    out_val = 0
    j_get_int = .false.
  end function

  logical function j_get_bool(doc, obj_idx, key, out_val)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: obj_idx
    character(len=*), intent(in) :: key
    logical, intent(out) :: out_val
    integer :: idx
    idx = j_get_child(doc, obj_idx, key)
    if (idx > 0) then
      if (doc%nodes(idx)%kind == J_BOOL) then
        out_val = doc%nodes(idx)%bval
        j_get_bool = .true.
        return
      end if
    end if
    out_val = .false.
    j_get_bool = .false.
  end function

  integer function j_array_len(doc, arr_idx)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: arr_idx
    integer :: cur
    j_array_len = 0
    if (arr_idx <= 0 .or. arr_idx > doc%count) return
    if (doc%nodes(arr_idx)%kind /= J_ARRAY) return
    cur = doc%nodes(arr_idx)%first_child
    do while (cur > 0)
      j_array_len = j_array_len + 1
      cur = doc%nodes(cur)%next_sibling
    end do
  end function

  integer function j_array_item(doc, arr_idx, nth)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: arr_idx, nth
    integer :: cur, i
    j_array_item = 0
    if (arr_idx <= 0 .or. arr_idx > doc%count) return
    if (doc%nodes(arr_idx)%kind /= J_ARRAY) return
    cur = doc%nodes(arr_idx)%first_child
    i = 1
    do while (cur > 0)
      if (i == nth) then
        j_array_item = cur
        return
      end if
      i = i + 1
      cur = doc%nodes(cur)%next_sibling
    end do
  end function

  recursive subroutine j_serialize_into(doc, idx, b)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: idx
    type(str_buf), intent(inout) :: b
    integer :: cur
    logical :: first
    if (idx <= 0 .or. idx > doc%count) then
      call buf_append(b, "null")
      return
    end if
    select case (doc%nodes(idx)%kind)
    case (J_NULL)
      call buf_append(b, "null")
    case (J_BOOL)
      if (doc%nodes(idx)%bval) then
        call buf_append(b, "true")
      else
        call buf_append(b, "false")
      end if
    case (J_INT, J_FLOAT)
      if (allocated(doc%nodes(idx)%sval)) then
        call buf_append(b, doc%nodes(idx)%sval)
      else
        call buf_append(b, int64_to_str(doc%nodes(idx)%ival))
      end if
    case (J_STR)
      if (allocated(doc%nodes(idx)%sval)) then
        call buf_append_json_str(b, doc%nodes(idx)%sval)
      else
        call buf_append(b, '""')
      end if
    case (J_ARRAY)
      call buf_append_char(b, '[')
      cur = doc%nodes(idx)%first_child
      first = .true.
      do while (cur > 0)
        if (.not. first) call buf_append_char(b, ',')
        first = .false.
        call j_serialize_into(doc, cur, b)
        cur = doc%nodes(cur)%next_sibling
      end do
      call buf_append_char(b, ']')
    case (J_OBJECT)
      call buf_append_char(b, '{')
      cur = doc%nodes(idx)%first_child
      first = .true.
      do while (cur > 0)
        if (.not. first) call buf_append_char(b, ',')
        first = .false.
        if (allocated(doc%nodes(cur)%key)) then
          call buf_append_json_str(b, doc%nodes(cur)%key)
        else
          call buf_append(b, '""')
        end if
        call buf_append_char(b, ':')
        call j_serialize_into(doc, cur, b)
        cur = doc%nodes(cur)%next_sibling
      end do
      call buf_append_char(b, '}')
    end select
  end subroutine

  function j_serialize(doc, idx) result(res)
    type(json_doc), intent(in) :: doc
    integer, intent(in) :: idx
    character(len=:), allocatable :: res
    type(str_buf) :: b
    call buf_init(b, 128)
    call j_serialize_into(doc, idx, b)
    res = buf_str(b)
  end function

end module mod_json
