\ Gforth c-library bindings to build/libcc/ta_posix

include ../build/ffi_dir.fs

c-library ta_posix
\c extern long ta_isatty(long fd);
\c extern long ta_term_save(void);
\c extern void ta_term_restore(void);
\c extern void ta_term_raw(void);
\c extern void ta_term_cooked_turn(void);
\c extern long ta_term_cols(void);
\c extern void ta_install_signals(void);
\c extern long ta_sigint_flag(void);
\c extern void ta_sigint_clear(void);
\c extern void ta_set_active_child(long pid);
\c extern void ta_kill_pgrp(long pid, long grace_ms);
\c extern long ta_read_byte_timeout(long timeout_ms);
\c extern long ta_write_fd(long fd, const char *buf, long len);
\c extern long ta_now_ms(void);
\c extern long ta_now_rfc3339_ms(char *buf, long cap);
\c extern long ta_today_iso(char *buf, long cap);
\c extern void ta_random_bytes(unsigned char *buf, long len);
\c extern long ta_mkdir_p_0700(const char *path, long len);
\c extern long ta_file_exists(const char *path, long len);
\c extern long ta_dir_exists(const char *path, long len);
\c extern long ta_getcwd(char *buf, long cap);
\c extern long ta_chdir(const char *path, long len);
\c extern long ta_unlink(const char *path, long len);
\c extern long ta_file_size(const char *path, long len);
\c extern long ta_read_file_all(const char *path, long len, long *out_ptr);
\c extern void ta_free(long ptr);
\c extern long ta_write_file_0600(const char *path, long plen, const char *data, long dlen);
\c extern long ta_write_file_0644(const char *path, long plen, const char *data, long dlen);
\c extern long ta_append_file_0600(const char *path, long plen, const char *data, long dlen);
\c extern long ta_list_jsonl_desc(const char *dir, long dlen, long *out_ptr);
\c extern long ta_spawn_bash(const char *cmd, long clen, long *out_fd);
\c extern long ta_spawn_curl(long *out_in, long *out_out, long *out_err);
\c extern long ta_poll_read(long fd, char *buf, long cap, long timeout_ms);
\c extern void ta_close_fd(long fd);
\c extern long ta_waitpid(long pid);
\c extern long ta_getenv(const char *name, long nlen, char *buf, long cap);
\c extern long ta_mktemp_0600(char *buf, long cap);

include ../build/ffi_path.fs

c-function ta-isatty            ta_isatty            n -- n
c-function ta-term-save         ta_term_save         -- n
c-function ta-term-restore      ta_term_restore      -- void
c-function ta-term-raw          ta_term_raw          -- void
c-function ta-term-cooked-turn  ta_term_cooked_turn  -- void
c-function ta-term-cols         ta_term_cols         -- n
c-function ta-install-signals   ta_install_signals   -- void
c-function ta-sigint-flag       ta_sigint_flag       -- n
c-function ta-sigint-clear      ta_sigint_clear      -- void
c-function ta-set-active-child  ta_set_active_child  n -- void
c-function ta-kill-pgrp         ta_kill_pgrp         n n -- void
c-function ta-read-byte-timeout ta_read_byte_timeout n -- n
c-function ta-write-fd          ta_write_fd          n a n -- n
c-function ta-now-ms            ta_now_ms            -- n
c-function ta-now-rfc3339-ms    ta_now_rfc3339_ms    a n -- n
c-function ta-today-iso         ta_today_iso         a n -- n
c-function ta-random-bytes      ta_random_bytes      a n -- void
c-function ta-mkdir-p-0700      ta_mkdir_p_0700      a n -- n
c-function ta-file-exists       ta_file_exists       a n -- n
c-function ta-dir-exists        ta_dir_exists        a n -- n
c-function ta-getcwd            ta_getcwd            a n -- n
c-function ta-chdir             ta_chdir             a n -- n
c-function ta-unlink            ta_unlink            a n -- n
c-function ta-file-size         ta_file_size         a n -- n
c-function ta-read-file-all     ta_read_file_all     a n a -- n
c-function ta-free              ta_free              n -- void
c-function ta-write-file-0600   ta_write_file_0600   a n a n -- n
c-function ta-write-file-0644   ta_write_file_0644   a n a n -- n
c-function ta-append-file-0600  ta_append_file_0600  a n a n -- n
c-function ta-list-jsonl-desc   ta_list_jsonl_desc   a n a -- n
c-function ta-spawn-bash        ta_spawn_bash        a n a -- n
c-function ta-spawn-curl        ta_spawn_curl        a a a -- n
c-function ta-poll-read         ta_poll_read         n a n n -- n
c-function ta-close-fd          ta_close_fd          n -- void
c-function ta-waitpid           ta_waitpid           n -- n
c-function ta-getenv            ta_getenv            a n a n -- n
c-function ta-mktemp-0600       ta_mktemp_0600       a n -- n
end-c-library
