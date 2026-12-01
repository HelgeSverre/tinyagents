use "lib:ta_posix"

use @ta_write_stdout[None](buf: Pointer[U8] tag, len: USize)
use @ta_write_stderr[None](buf: Pointer[U8] tag, len: USize)
use @ta_isatty[I64](fd: I64)
use @ta_term_cols[I64]()
use @ta_term_save[I64]()
use @ta_term_raw[I64]()
use @ta_term_cooked_turn[I64]()
use @ta_term_restore[None]()
use @ta_sigint_init[I64]()
use @ta_sigint_clear[None]()
use @ta_sigint_check[I64]()
use @ta_read_byte[I64](timeout_ms: I64)
use @ta_read_line_plain[Pointer[U8]](status: Pointer[I64])
use @ta_run_bash[I64](
  cmd: Pointer[U8] tag,
  timeout_s: I64,
  out_buf: Pointer[Pointer[U8]],
  out_len: Pointer[USize],
  exit_code: Pointer[I64],
  timed_out: Pointer[I64],
  cancelled: Pointer[I64],
  truncated: Pointer[I64],
  original_bytes: Pointer[USize])
use @ta_run_grep[I64](
  pattern: Pointer[U8] tag,
  path: Pointer[U8] tag,
  glob_pat: Pointer[U8] tag,
  case_insensitive: I64,
  out_buf: Pointer[Pointer[U8]],
  out_len: Pointer[USize],
  exit_code: Pointer[I64],
  cancelled: Pointer[I64],
  truncated: Pointer[I64],
  original_bytes: Pointer[USize])
use @ta_git_branch[Pointer[U8]]()
use @ta_http_start[Pointer[U8]](
  url: Pointer[U8] tag,
  headers_cfg: Pointer[U8] tag,
  body: Pointer[U8] tag,
  body_len: USize,
  idle_timeout_s: I64)
use @ta_http_read_chunk[I64](h: Pointer[U8] tag, buf: Pointer[U8] tag, cap: USize)
use @ta_http_finish[I64](h: Pointer[U8] tag, abort_now: I64, stderr_out: Pointer[Pointer[U8]])
use @ta_mkdir_0700[I64](path: Pointer[U8] tag)
use @ta_mkdir_p[I64](path: Pointer[U8] tag)
use @ta_append_file_0600[I64](path: Pointer[U8] tag, data: Pointer[U8] tag, len: USize)
use @ta_write_file[I64](path: Pointer[U8] tag, data: Pointer[U8] tag, len: USize, mode: I64)
use @ta_read_file[I64](path: Pointer[U8] tag, out_buf: Pointer[Pointer[U8]], out_len: Pointer[USize])
use @ta_file_exists[I64](path: Pointer[U8] tag)
use @ta_is_dir[I64](path: Pointer[U8] tag)
use @ta_chdir[I64](path: Pointer[U8] tag)
use @ta_getcwd[Pointer[U8]]()
use @ta_rename[I64](oldp: Pointer[U8] tag, newp: Pointer[U8] tag)
use @ta_list_dir[Pointer[U8]](dir: Pointer[U8] tag)
use @ta_random_bytes[None](buf: Pointer[U8] tag, len: USize)
use @ta_now_ms[I64]()
use @ta_now_rfc3339[Pointer[U8]]()
use @ta_now_date[Pointer[U8]]()
use @ta_getenv[Pointer[U8]](name: Pointer[U8] tag)
use @ta_home_dir[Pointer[U8]]()
use @ta_free[None](p: Pointer[U8] tag)

primitive Posix
  fun write_out(s: String) =>
    if s.size() > 0 then
      @ta_write_stdout(s.cstring(), s.size())
    end

  fun write_err(s: String) =>
    if s.size() > 0 then
      @ta_write_stderr(s.cstring(), s.size())
    end

  fun isatty(fd: I64): Bool =>
    @ta_isatty(fd) != 0

  fun term_cols(): USize =>
    let c = @ta_term_cols()
    if c > 0 then c.usize() else 80 end

  fun term_save(): Bool =>
    @ta_term_save() == 0

  fun term_raw(): Bool =>
    @ta_term_raw() == 0

  fun term_cooked_turn(): Bool =>
    @ta_term_cooked_turn() == 0

  fun term_restore() =>
    @ta_term_restore()

  fun sigint_init(): Bool =>
    @ta_sigint_init() != 0

  fun sigint_clear() =>
    @ta_sigint_clear()

  fun sigint_check(): Bool =>
    @ta_sigint_check() != 0

  fun read_byte(timeout_ms: I64): I64 =>
    @ta_read_byte(timeout_ms)

  fun read_line_plain(): (String | None, I64) =>
    var status: I64 = 0
    let p = @ta_read_line_plain(addressof status)
    if p.is_null() then
      (None, status)
    else
      let s: String = String.from_cstring(p).clone()
      @ta_free(p)
      (s, status)
    end

  fun take_cstr(p: Pointer[U8]): (String | None) =>
    if p.is_null() then
      None
    else
      let s: String = String.from_cstring(p).clone()
      @ta_free(p)
      s
    end

  fun take_cbytes(p: Pointer[U8], len: USize): String =>
    if p.is_null() then
      ""
    else
      let s: String = String.copy_cpointer(p, len).clone()
      @ta_free(p)
      s
    end

  fun getenv(name: String): (String | None) =>
    take_cstr(@ta_getenv(name.cstring()))

  fun getenv_nonempty(name: String): (String | None) =>
    match getenv(name)
    | let s: String if s.size() > 0 => s
    else
      None
    end

  fun home_dir(): String =>
    match take_cstr(@ta_home_dir())
    | let s: String => s
    else "/"
    end

  fun getcwd(): String =>
    match take_cstr(@ta_getcwd())
    | let s: String => s
    else "."
    end

  fun chdir(path: String): Bool =>
    @ta_chdir(path.cstring()) == 0

  fun file_exists(path: String): Bool =>
    @ta_file_exists(path.cstring()) != 0

  fun is_dir(path: String): Bool =>
    @ta_is_dir(path.cstring()) != 0

  fun mkdir_0700(path: String): Bool =>
    @ta_mkdir_0700(path.cstring()) == 0

  fun mkdir_p(path: String): Bool =>
    @ta_mkdir_p(path.cstring()) == 0

  fun append_file_0600(path: String, data: String): Bool =>
    @ta_append_file_0600(path.cstring(), data.cstring(), data.size()) == 0

  fun write_file(path: String, data: String, mode: I64 = 0x1A4): Bool =>
    @ta_write_file(path.cstring(), data.cstring(), data.size(), mode) == 0

  fun read_file(path: String): (String | I64) =>
    var p = Pointer[U8]
    var len: USize = 0
    let rc = @ta_read_file(path.cstring(), addressof p, addressof len)
    if rc != 0 then
      rc
    else
      take_cbytes(p, len)
    end

  fun rename(oldp: String, newp: String): Bool =>
    @ta_rename(oldp.cstring(), newp.cstring()) == 0

  fun list_dir(dir: String): Array[String] iso^ =>
    let res = recover iso Array[String] end
    match take_cstr(@ta_list_dir(dir.cstring()))
    | let raw: String =>
      for line in raw.split_by("\n").values() do
        if line.size() > 0 then
          res.push(line)
        end
      end
    end
    consume res

  fun git_branch(): (String | None) =>
    take_cstr(@ta_git_branch())

  fun now_rfc3339(): String =>
    match take_cstr(@ta_now_rfc3339())
    | let s: String => s
    else "1970-01-01T00:00:00.000Z"
    end

  fun now_date(): String =>
    match take_cstr(@ta_now_date())
    | let s: String => s
    else "1970-01-01"
    end

  fun ulid(): String =>
    let alphabet: String = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    var ms: U64 = @ta_now_ms().u64()
    let out = recover iso Array[U8].init('0', 26) end
    var i: USize = 10
    while i > 0 do
      i = i - 1
      let idx = (ms and 31).usize()
      try out(i)? = alphabet(idx)? end
      ms = ms >> 5
    end
    let rnd = Array[U8].init(0, 10)
    @ta_random_bytes(rnd.cpointer(), 10)
    // Encode 80 random bits (10 bytes) into 16 base32 chars
    var bit_buf: U64 = 0
    var bits: U64 = 0
    var rpos: USize = 0
    var opos: USize = 10
    while opos < 26 do
      if bits < 5 then
        let b: U64 = try rnd(rpos)?.u64() else 0 end
        rpos = rpos + 1
        bit_buf = (bit_buf << 8) or b
        bits = bits + 8
      end
      bits = bits - 5
      let idx = ((bit_buf >> bits) and 31).usize()
      try out(opos)? = alphabet(idx)? end
      opos = opos + 1
    end
    recover val String.from_iso_array(consume out) end
