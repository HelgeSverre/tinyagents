package pkg_dpi;

  import "DPI-C" function int dpi_argc();
  import "DPI-C" function string dpi_argv(input int i);
  import "DPI-C" function int dpi_env_is_set(input string name);
  import "DPI-C" function string dpi_env_get(input string name);

  import "DPI-C" function int dpi_isatty(input int fd);
  import "DPI-C" function int dpi_term_init();
  import "DPI-C" function void dpi_term_enter_raw();
  import "DPI-C" function void dpi_term_enter_cooked_turn();
  import "DPI-C" function void dpi_term_restore_exact();
  import "DPI-C" function int dpi_term_get_cols();

  import "DPI-C" function int dpi_install_signals(input int stdin_is_tty);
  import "DPI-C" function int dpi_is_interrupted();
  import "DPI-C" function void dpi_clear_interrupted();
  import "DPI-C" function void dpi_set_active_pgid(input int pgid);

  import "DPI-C" function void dpi_write_stdout(input string s);
  import "DPI-C" function void dpi_write_stderr(input string s);
  import "DPI-C" function int dpi_read_byte(input int timeout_ms);
  import "DPI-C" function int dpi_poll_read(input int fd, input int timeout_ms);
  import "DPI-C" function string dpi_last_chunk();
  import "DPI-C" function void dpi_close_fd(input int fd);

  import "DPI-C" function void dpi_argv_clear();
  import "DPI-C" function void dpi_argv_push(input string arg);
  import "DPI-C" function int dpi_spawn_merged(output int out_fd);
  import "DPI-C" function int dpi_spawn_curl(input string cfg_data, output int out_fd, output int err_fd);
  import "DPI-C" function void dpi_kill_group_and_reap(input int pid, input int grace_ms);
  import "DPI-C" function int dpi_reap_child(input int pid);

  import "DPI-C" function int dpi_mkdir_p(input string path, input int mode);
  import "DPI-C" function int dpi_is_dir(input string path);
  import "DPI-C" function int dpi_is_file(input string path);
  import "DPI-C" function int dpi_file_has_nul(input string path);
  import "DPI-C" function longint dpi_file_mtime_ns(input string path);
  import "DPI-C" function int dpi_read_file(input string path);
  import "DPI-C" function string dpi_ret_str();
  import "DPI-C" function int dpi_write_file(input string path, input string content, input int mode, input int append_mode);
  import "DPI-C" function int dpi_rename(input string src, input string dst);
  import "DPI-C" function int dpi_remove(input string path);
  import "DPI-C" function int dpi_chdir(input string path);
  import "DPI-C" function string dpi_getcwd();
  import "DPI-C" function string dpi_list_dir(input string dir_path);

  import "DPI-C" function int unsigned dpi_rand_u32();
  import "DPI-C" function longint dpi_unix_ms();
  import "DPI-C" function longint dpi_monotonic_ms();
  import "DPI-C" function void dpi_utc_parts(
    output int yr, output int mo, output int dy,
    output int hr, output int mn, output int sc, output int ms
  );

  function automatic bit fs_read_file(input string path, output string content);
    int rc;
    rc = dpi_read_file(path);
    if (rc < 0) begin
      content = "";
      return 1'b0;
    end
    content = dpi_ret_str();
    return 1'b1;
  endfunction

  function automatic string env_non_empty(input string name, output bit found);
    string v;
    if (dpi_env_is_set(name) == 0) begin
      found = 1'b0;
      return "";
    end
    v = dpi_env_get(name);
    found = (v.len() > 0);
    return found ? v : "";
  endfunction

endpackage
