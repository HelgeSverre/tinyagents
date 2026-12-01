       IDENTIFICATION DIVISION.
       PROGRAM-ID. TINYAGENT.

       DATA DIVISION.
       WORKING-STORAGE SECTION.

       COPY "prompts_embedded.cpy".

      *> --- Byte constants ---
       01 WS-NL                   PIC X(1) VALUE X"0A".
       01 WS-CR                   PIC X(1) VALUE X"0D".
       01 WS-ESC                  PIC X(1) VALUE X"1B".
       01 WS-TAB                  PIC X(1) VALUE X"09".
       01 WS-BS                   PIC X(1) VALUE X"08".
       01 WS-QUOT                 PIC X(1) VALUE X"22".
       01 WS-CROCKFORD            PIC X(32)
          VALUE "0123456789ABCDEFGHJKMNPQRSTVWXYZ".
       01 WS-HEX                  PIC X(16)
          VALUE "0123456789abcdef".

      *> --- CLI arguments ---
       01 WS-ARGC                 PIC S9(9) COMP-5 VALUE 0.
       01 WS-ARGI                 PIC S9(9) COMP-5 VALUE 0.
       01 WS-ARGV                 PIC X(4096).
       01 WS-ARGV-LEN             PIC S9(9) COMP-5 VALUE 0.
       01 WS-ARG-AGENT            PIC X(32) VALUE "coder".
       01 WS-ARG-AGENT-LEN        PIC S9(9) COMP-5 VALUE 5.
       01 WS-HAS-AGENT            PIC S9(9) COMP-5 VALUE 0.
       01 WS-ARG-RESUME           PIC X(256) VALUE SPACES.
       01 WS-ARG-RESUME-LEN       PIC S9(9) COMP-5 VALUE 0.
       01 WS-HAS-RESUME           PIC S9(9) COMP-5 VALUE 0.
       01 WS-ARG-PROMPT           PIC X(8192) VALUE SPACES.
       01 WS-ARG-PROMPT-LEN       PIC S9(9) COMP-5 VALUE 0.
       01 WS-HAS-PROMPT           PIC S9(9) COMP-5 VALUE 0.
       01 WS-ARG-DEBUG            PIC X(8192) VALUE SPACES.
       01 WS-ARG-DEBUG-LEN        PIC S9(9) COMP-5 VALUE 0.
       01 WS-HAS-DEBUG            PIC S9(9) COMP-5 VALUE 0.

      *> --- Environment & terminal ---
       01 WS-IS-TTY               PIC S9(9) COMP-5 VALUE 0.
       01 WS-USE-COLOR            PIC S9(9) COMP-5 VALUE 0.
       01 WS-ENV-NAME             PIC X(128).
       01 WS-ENV-NAME-LEN         PIC S9(9) COMP-5.
       01 WS-ENV-VAL              PIC X(4096).
       01 WS-ENV-VAL-LEN          PIC S9(9) COMP-5.
       01 WS-HOME                 PIC X(1024).
       01 WS-HOME-LEN             PIC S9(9) COMP-5 VALUE 0.
       01 WS-CWD                  PIC X(2048).
       01 WS-CWD-LEN              PIC S9(9) COMP-5 VALUE 0.
       01 WS-BRANCH               PIC X(256).
       01 WS-BRANCH-LEN           PIC S9(9) COMP-5 VALUE 0.
       01 WS-TODAY                PIC X(32).
       01 WS-TODAY-LEN            PIC S9(9) COMP-5 VALUE 0.
       01 WS-RC                   PIC S9(9) COMP-5 VALUE 0.
       01 WS-DUMMY                PIC S9(9) COMP-5 VALUE 0.
       01 WS-FD-OUT               PIC S9(9) COMP-5 VALUE 1.
       01 WS-FD-ERR               PIC S9(9) COMP-5 VALUE 2.

      *> --- Session ---
       01 WS-SESS-DIR             PIC X(2048).
       01 WS-SESS-DIR-LEN         PIC S9(9) COMP-5 VALUE 0.
       01 WS-SESS-PATH            PIC X(2048).
       01 WS-SESS-PATH-LEN        PIC S9(9) COMP-5 VALUE 0.
       01 WS-SESS-ID              PIC X(64).
       01 WS-SESS-ID-LEN          PIC S9(9) COMP-5 VALUE 0.
       01 WS-ROOT-AGENT           PIC X(32).
       01 WS-ROOT-AGENT-LEN       PIC S9(9) COMP-5 VALUE 0.
       01 WS-ROOT-MODEL           PIC X(256).
       01 WS-ROOT-MODEL-LEN       PIC S9(9) COMP-5 VALUE 0.

      *> --- Resolved provider config for an agent ---
       01 WS-CFG-AGENT            PIC X(32).
       01 WS-CFG-AGENT-LEN        PIC S9(9) COMP-5.
       01 WS-CFG-AG-UP            PIC X(32).
       01 WS-CFG-PROV             PIC X(32).
       01 WS-CFG-PROV-LEN         PIC S9(9) COMP-5.
       01 WS-CFG-IS-ANTH          PIC S9(9) COMP-5.
       01 WS-CFG-MODEL            PIC X(256).
       01 WS-CFG-MODEL-LEN        PIC S9(9) COMP-5.
       01 WS-CFG-BASE             PIC X(512).
       01 WS-CFG-BASE-LEN         PIC S9(9) COMP-5.
       01 WS-CFG-KEY              PIC X(512).
       01 WS-CFG-KEY-LEN          PIC S9(9) COMP-5.
       01 WS-CFG-REAS             PIC X(64).
       01 WS-CFG-REAS-LEN         PIC S9(9) COMP-5.
       01 WS-CFG-CTX-WIN          PIC S9(18) COMP-5 VALUE 1000000.
       01 WS-CFG-IDLE-S           PIC S9(9) COMP-5 VALUE 120.
       01 WS-CFG-ERR              PIC X(512).
       01 WS-CFG-ERR-LEN          PIC S9(9) COMP-5 VALUE 0.

      *> --- ULID & UUIDv4 ---
       01 WS-ULID-OUT             PIC X(26).
       01 WS-UUID-OUT             PIC X(36).
       01 WS-RAND-BUF             PIC X(16).
       01 WS-NOW-MS               PIC S9(18) COMP-5.
       01 WS-TMP-I64              PIC S9(18) COMP-5.
       01 WS-TMP-Q                PIC S9(18) COMP-5.
       01 WS-TMP-R                PIC S9(18) COMP-5.
       01 WS-BYTE-VAL             PIC S9(9) COMP-5.
       01 WS-HI-NIB               PIC S9(9) COMP-5.
       01 WS-LO-NIB               PIC S9(9) COMP-5.
       01 WS-BIT-ACC              PIC S9(9) COMP-5.
       01 WS-BIT-CNT              PIC S9(9) COMP-5.
       01 WS-U-IDX                PIC S9(9) COMP-5.
       01 WS-U-POS                PIC S9(9) COMP-5.

      *> --- Formatting & general scratch ---
       01 WS-OUT-BUF              PIC X(32768).
       01 WS-OUT-LEN              PIC S9(9) COMP-5.
       01 WS-LINE-BUF             PIC X(8192).
       01 WS-LINE-LEN             PIC S9(9) COMP-5.
       01 WS-SHORT-CWD            PIC X(2048).
       01 WS-SHORT-CWD-LEN        PIC S9(9) COMP-5.
       01 WS-FMT-VAL              PIC S9(18) COMP-5.
       01 WS-FMT-OUT              PIC X(32).
       01 WS-FMT-LEN              PIC S9(9) COMP-5.
       01 WS-FMT-INT              PIC S9(18) COMP-5.
       01 WS-FMT-DEC              PIC S9(9) COMP-5.
       01 WS-FMT-NUM-STR          PIC Z(17)9.
       01 WS-FMT-TRIM             PIC X(32).
       01 WS-FMT-TRIM-LEN         PIC S9(9) COMP-5.
       01 WS-USED-TOK             PIC S9(18) COMP-5.
       01 WS-USED-STR             PIC X(32).
       01 WS-USED-LEN             PIC S9(9) COMP-5.
       01 WS-WIN-STR              PIC X(32).
       01 WS-WIN-LEN              PIC S9(9) COMP-5.
       01 WS-I                    PIC S9(9) COMP-5.
       01 WS-J                    PIC S9(9) COMP-5.
       01 WS-K                    PIC S9(9) COMP-5.
       01 WS-N                    PIC S9(9) COMP-5.
       01 WS-CH                   PIC X(1).
       01 WS-NUM-PARSE-STR        PIC X(64).
       01 WS-NUM-PARSE-LEN        PIC S9(9) COMP-5.
       01 WS-NUM-PARSE-VAL        PIC S9(18) COMP-5.
       01 WS-NUM-PARSE-OK         PIC S9(9) COMP-5.

      *> --- Prompt template rendering ---
       01 WS-SYS-PROMPT           PIC X(65536).
       01 WS-SYS-PROMPT-LEN       PIC S9(9) COMP-5.
       01 WS-TPL-SRC              PIC X(32768).
       01 WS-TPL-SRC-LEN          PIC S9(9) COMP-5.
       01 WS-TPL-TMP              PIC X(65536).
       01 WS-TPL-TMP-LEN          PIC S9(9) COMP-5.
       01 WS-TPL-PAT              PIC X(32).
       01 WS-TPL-PAT-LEN          PIC S9(9) COMP-5.
       01 WS-TPL-REP              PIC X(16384).
       01 WS-TPL-REP-LEN          PIC S9(9) COMP-5.
       01 WS-TOOLS-LIST           PIC X(256).
       01 WS-TOOLS-LIST-LEN       PIC S9(9) COMP-5.

      *> --- One-line UTF-8 Prompt Editor ---
       01 WS-ED-CPS-TBL.
          05 WS-ED-CP             PIC S9(9) COMP-5 OCCURS 4096 TIMES.
       01 WS-ED-LEN               PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-POS               PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-COLS              PIC S9(9) COMP-5 VALUE 80.
       01 WS-ED-PWIDTH            PIC S9(9) COMP-5 VALUE 2.
       01 WS-ED-STATUS            PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-RESULT            PIC X(16384).
       01 WS-ED-RESULT-LEN        PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-B                 PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-B2                PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-B3                PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-B4                PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-CP-IN             PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-W                 PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-AVAIL             PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-START             PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-END               PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-CUR-W             PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-TOT-W             PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-SEQ               PIC X(64).
       01 WS-ED-SEQ-LEN           PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-IN-PASTE          PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-PREV-CR           PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-DONE              PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-UTF8              PIC X(16384).
       01 WS-ED-UTF8-LEN          PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-LOAD-BUF          PIC X(16384).
       01 WS-ED-LOAD-LEN          PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-SHIFT-I           PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-NEW-POS           PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-IS-WORD           PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-PASTE-TAIL        PIC X(6).
       01 WS-ED-PASTE-TLEN        PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-ESC-BUF           PIC X(64).
       01 WS-ED-ESC-LEN           PIC S9(9) COMP-5 VALUE 0.
       01 WS-ED-CSI-FINAL         PIC S9(9) COMP-5 VALUE 0.

      *> --- Editor History ---
       01 WS-HIST-CNT             PIC S9(9) COMP-5 VALUE 0.
       01 WS-HIST-IDX             PIC S9(9) COMP-5 VALUE 0.
       01 WS-HIST-DRAFT           PIC X(4096).
       01 WS-HIST-DRAFT-LEN       PIC S9(9) COMP-5 VALUE 0.
       01 WS-HIST-TABLE.
          05 WS-HIST-ENTRY OCCURS 200 TIMES.
             10 WS-HIST-TXT       PIC X(4096).
             10 WS-HIST-LEN       PIC S9(9) COMP-5.

      *> --- Task Store (COBOL-owned) ---
       01 WS-TASK-CNT             PIC S9(9) COMP-5 VALUE 0.
       01 WS-TASK-TABLE.
          05 WS-TASK-ITEM OCCURS 128 TIMES.
             10 WS-TI-ID          PIC X(16).
             10 WS-TI-ID-LEN      PIC S9(9) COMP-5.
             10 WS-TI-ST          PIC X(16).
             10 WS-TI-ST-LEN      PIC S9(9) COMP-5.
             10 WS-TI-DESC        PIC X(512).
             10 WS-TI-DESC-LEN    PIC S9(9) COMP-5.
       01 WS-TASK-OUT             PIC X(32768).
       01 WS-TASK-OUT-LEN         PIC S9(9) COMP-5 VALUE 0.
       01 WS-TASK-ERR             PIC S9(9) COMP-5 VALUE 0.
       01 WS-TASK-SUM             PIC X(256).
       01 WS-TASK-SUM-LEN         PIC S9(9) COMP-5 VALUE 0.
       01 WS-ARCH-PATH            PIC X(2048).
       01 WS-ARCH-PATH-LEN        PIC S9(9) COMP-5 VALUE 0.
       01 WS-ARCH-JSON            PIC X(65536).
       01 WS-ARCH-JSON-LEN        PIC S9(9) COMP-5 VALUE 0.
       01 WS-JESC-IN              PIC X(512).
       01 WS-JESC-IN-LEN          PIC S9(9) COMP-5.
       01 WS-JESC-OUT             PIC X(1024).
       01 WS-JESC-OUT-LEN         PIC S9(9) COMP-5.

      *> --- Tool & Stream Scratch ---
       01 WS-CALL-ID              PIC X(128).
       01 WS-CALL-ID-LEN          PIC S9(9) COMP-5.
       01 WS-CALL-NAME            PIC X(64).
       01 WS-CALL-NAME-LEN        PIC S9(9) COMP-5.
       01 WS-CALL-ARGS            PIC X(16384).
       01 WS-CALL-ARGS-LEN        PIC S9(9) COMP-5.
       01 WS-ARG-SUM              PIC X(256).
       01 WS-ARG-SUM-LEN          PIC S9(9) COMP-5.
       01 WS-TOOL-IS-ERR          PIC S9(9) COMP-5.
       01 WS-TOOL-TRUNC           PIC S9(9) COMP-5.
       01 WS-TOOL-ORIG            PIC S9(9) COMP-5.
       01 WS-TOOL-CANC            PIC S9(9) COMP-5.
       01 WS-TOOL-HINT            PIC X(256).
       01 WS-TOOL-HINT-LEN        PIC S9(9) COMP-5.
       01 WS-TOOL-SUM             PIC X(256).
       01 WS-TOOL-SUM-LEN         PIC S9(9) COMP-5.
       01 WS-TOOL-ALLOWED         PIC S9(9) COMP-5.
       01 WS-ST-STATUS            PIC S9(9) COMP-5.
       01 WS-ST-ERR               PIC X(1024).
       01 WS-ST-ERR-LEN           PIC S9(9) COMP-5.
       01 WS-ST-TEXT              PIC X(16384).
       01 WS-ST-TEXT-LEN          PIC S9(9) COMP-5.
       01 WS-ST-CHARS             PIC S9(9) COMP-5.
       01 WS-ST-CCNT              PIC S9(9) COMP-5.
       01 WS-JSON-KEY             PIC X(64).
       01 WS-JSON-KEY-LEN         PIC S9(9) COMP-5.
       01 WS-JSON-VAL             PIC X(4096).
       01 WS-JSON-VAL-LEN         PIC S9(9) COMP-5.
       01 WS-JSON-VAL2            PIC X(4096).
       01 WS-JSON-VAL2-LEN        PIC S9(9) COMP-5.
       01 WS-JSON-ARR-LEN         PIC S9(9) COMP-5.
       01 WS-DEL-TARGET           PIC X(64).
       01 WS-DEL-TARGET-LEN       PIC S9(9) COMP-5.
       01 WS-DEL-BRIEF            PIC X(8192).
       01 WS-DEL-BRIEF-LEN        PIC S9(9) COMP-5.
       01 WS-DEL-SUMMARY          PIC X(256).
       01 WS-DEL-SUMMARY-LEN      PIC S9(9) COMP-5.
       01 WS-DEL-STATUS-STR       PIC X(16).
       01 WS-DEL-STATUS-LEN       PIC S9(9) COMP-5.
       01 WS-DEL-RES-TXT          PIC X(16384).
       01 WS-DEL-RES-LEN          PIC S9(9) COMP-5.
       01 WS-DEL-IS-ERR           PIC S9(9) COMP-5.

      *> --- Explicit Agent Call-Frame Stack (depth 1..4, no recursive PERFORM) ---
       01 WS-DEPTH                PIC S9(9) COMP-5 VALUE 0.
       01 WS-CHILD-D              PIC S9(9) COMP-5 VALUE 0.
       01 WS-FRAME-STACK.
          05 WS-FRAME OCCURS 4 TIMES.
             10 WS-FR-AGENT       PIC X(32).
             10 WS-FR-AGENT-LEN   PIC S9(9) COMP-5.
             10 WS-FR-STATE       PIC S9(9) COMP-5.
             10 WS-FR-ROUND       PIC S9(9) COMP-5.
             10 WS-FR-CALL-CNT    PIC S9(9) COMP-5.
             10 WS-FR-CALL-IDX    PIC S9(9) COMP-5.
             10 WS-FR-DEL-CID     PIC X(128).
             10 WS-FR-DEL-CID-LEN PIC S9(9) COMP-5.
             10 WS-FR-DEL-TGT     PIC X(32).
             10 WS-FR-DEL-TGT-LEN PIC S9(9) COMP-5.
             10 WS-FR-OUT-TEXT    PIC X(16384).
             10 WS-FR-OUT-LEN     PIC S9(9) COMP-5.
             10 WS-FR-OUT-CHARS   PIC S9(9) COMP-5.
             10 WS-FR-STATUS      PIC S9(9) COMP-5.
             10 WS-FR-ERR         PIC X(1024).
             10 WS-FR-ERR-LEN     PIC S9(9) COMP-5.
             10 WS-FR-CALLS OCCURS 32 TIMES.
                15 WS-FC-ID       PIC X(128).
                15 WS-FC-ID-LEN   PIC S9(9) COMP-5.
                15 WS-FC-NAME     PIC X(64).
                15 WS-FC-NAME-LEN PIC S9(9) COMP-5.
                15 WS-FC-ARGS     PIC X(16384).
                15 WS-FC-ARGS-LEN PIC S9(9) COMP-5.

      *> --- REPL input & trim scratch ---
       01 WS-INP-BUF              PIC X(16384).
       01 WS-INP-LEN              PIC S9(9) COMP-5.
       01 WS-TRIM-START           PIC S9(9) COMP-5.
       01 WS-TRIM-END             PIC S9(9) COMP-5.
       01 WS-REPL-DONE            PIC S9(9) COMP-5 VALUE 0.
       01 WS-EXIT-CODE            PIC S9(9) COMP-5 VALUE 0.

       PROCEDURE DIVISION.

       MAIN-ENTRY.
           CALL "ta_install_signals"
           CALL "ta_isatty" USING BY VALUE 0 RETURNING WS-IS-TTY
           IF WS-IS-TTY = 1
               CALL "ta_isatty" USING BY VALUE 1 RETURNING WS-IS-TTY
           END-IF
           MOVE WS-IS-TTY TO WS-USE-COLOR
           MOVE "NO_COLOR" TO WS-ENV-NAME
           MOVE 8 TO WS-ENV-NAME-LEN
           PERFORM GET-ENV-VAR
           IF WS-ENV-VAL-LEN > 0
               MOVE 0 TO WS-USE-COLOR
           END-IF
           MOVE "TERM" TO WS-ENV-NAME
           MOVE 4 TO WS-ENV-NAME-LEN
           PERFORM GET-ENV-VAR
           IF WS-ENV-VAL-LEN = 4 AND WS-ENV-VAL(1:4) = "dumb"
               MOVE 0 TO WS-USE-COLOR
           END-IF
           CALL "ta_set_use_color" USING BY VALUE WS-USE-COLOR

           PERFORM PARSE-CLI-ARGS
           PERFORM INIT-ENV-AND-CWD

           IF WS-HAS-DEBUG = 1
               PERFORM DO-DEBUG-PROMPT
               CALL "ta_exit" USING BY VALUE WS-EXIT-CODE
           END-IF

           PERFORM INIT-SESSION

           IF WS-HAS-PROMPT = 1
               PERFORM DO-SINGLE-PROMPT
               CALL "ta_exit" USING BY VALUE WS-EXIT-CODE
           END-IF

           IF WS-IS-TTY = 1
               CALL "ta_term_save" RETURNING WS-DUMMY
           END-IF

           PERFORM RUN-REPL
           PERFORM PRINT-SESSION-FOOTER
           CALL "ta_exit" USING BY VALUE WS-EXIT-CODE
           STOP RUN.

      *> =================================================================
      *> CLI ARGUMENT PARSING
      *> =================================================================
       PARSE-CLI-ARGS.
           ACCEPT WS-ARGC FROM ARGUMENT-NUMBER
           MOVE 1 TO WS-ARGI
           PERFORM UNTIL WS-ARGI > WS-ARGC
               DISPLAY WS-ARGI UPON ARGUMENT-NUMBER
               MOVE SPACES TO WS-ARGV
               ACCEPT WS-ARGV FROM ARGUMENT-VALUE
               PERFORM COMPUTE-ARGV-LEN
               EVALUATE TRUE
                 WHEN (WS-ARGV-LEN = 2 AND WS-ARGV(1:2) = "-h") OR
                      (WS-ARGV-LEN = 6 AND WS-ARGV(1:6) = "--help")
                   PERFORM PRINT-HELP
                   CALL "ta_exit" USING BY VALUE 0
                 WHEN WS-ARGV-LEN = 7 AND WS-ARGV(1:7) = "--agent"
                   ADD 1 TO WS-ARGI
                   IF WS-ARGI > WS-ARGC
                       MOVE "error: --agent requires a value"
                         TO WS-LINE-BUF
                       MOVE 31 TO WS-LINE-LEN
                       PERFORM WRITE-STDERR-LN
                       CALL "ta_exit" USING BY VALUE 1
                   END-IF
                   DISPLAY WS-ARGI UPON ARGUMENT-NUMBER
                   MOVE SPACES TO WS-ARGV
                   ACCEPT WS-ARGV FROM ARGUMENT-VALUE
                   PERFORM COMPUTE-ARGV-LEN
                   IF NOT ((WS-ARGV-LEN = 5 AND WS-ARGV(1:5) = "coder")
                       OR (WS-ARGV-LEN = 7 AND WS-ARGV(1:7) = "planner")
                       OR (WS-ARGV-LEN = 8
                           AND WS-ARGV(1:8) = "explorer"))
                       MOVE SPACES TO WS-LINE-BUF
                       STRING "error: unknown agent: "
                              WS-ARGV(1:WS-ARGV-LEN)
                              DELIMITED BY SIZE INTO WS-LINE-BUF
                       COMPUTE WS-LINE-LEN = 22 + WS-ARGV-LEN
                       PERFORM WRITE-STDERR-LN
                       CALL "ta_exit" USING BY VALUE 1
                   END-IF
                   MOVE WS-ARGV(1:WS-ARGV-LEN) TO WS-ARG-AGENT
                   MOVE WS-ARGV-LEN TO WS-ARG-AGENT-LEN
                   MOVE 1 TO WS-HAS-AGENT
                 WHEN WS-ARGV-LEN = 8 AND WS-ARGV(1:8) = "--resume"
                   MOVE 1 TO WS-HAS-RESUME
                   IF WS-ARGI < WS-ARGC
                       COMPUTE WS-J = WS-ARGI + 1
                       DISPLAY WS-J UPON ARGUMENT-NUMBER
                       MOVE SPACES TO WS-ARGV
                       ACCEPT WS-ARGV FROM ARGUMENT-VALUE
                       PERFORM COMPUTE-ARGV-LEN
                       IF WS-ARGV-LEN > 0 AND WS-ARGV(1:1) NOT = "-"
                           ADD 1 TO WS-ARGI
                           MOVE WS-ARGV(1:WS-ARGV-LEN) TO WS-ARG-RESUME
                           MOVE WS-ARGV-LEN TO WS-ARG-RESUME-LEN
                       END-IF
                   END-IF
                 WHEN WS-ARGV-LEN = 8 AND WS-ARGV(1:8) = "--prompt"
                   ADD 1 TO WS-ARGI
                   IF WS-ARGI > WS-ARGC
                       MOVE "error: --prompt requires a value"
                         TO WS-LINE-BUF
                       MOVE 32 TO WS-LINE-LEN
                       PERFORM WRITE-STDERR-LN
                       CALL "ta_exit" USING BY VALUE 1
                   END-IF
                   DISPLAY WS-ARGI UPON ARGUMENT-NUMBER
                   MOVE SPACES TO WS-ARGV
                   ACCEPT WS-ARGV FROM ARGUMENT-VALUE
                   PERFORM COMPUTE-ARGV-LEN
                   MOVE WS-ARGV(1:WS-ARGV-LEN) TO WS-ARG-PROMPT
                   MOVE WS-ARGV-LEN TO WS-ARG-PROMPT-LEN
                   MOVE 1 TO WS-HAS-PROMPT
                 WHEN WS-ARGV-LEN = 14 AND
                      WS-ARGV(1:14) = "--debug-prompt"
                   ADD 1 TO WS-ARGI
                   IF WS-ARGI > WS-ARGC
                       MOVE "error: --debug-prompt requires a value"
                         TO WS-LINE-BUF
                       MOVE 38 TO WS-LINE-LEN
                       PERFORM WRITE-STDERR-LN
                       CALL "ta_exit" USING BY VALUE 1
                   END-IF
                   DISPLAY WS-ARGI UPON ARGUMENT-NUMBER
                   MOVE SPACES TO WS-ARGV
                   ACCEPT WS-ARGV FROM ARGUMENT-VALUE
                   PERFORM COMPUTE-ARGV-LEN
                   MOVE WS-ARGV(1:WS-ARGV-LEN) TO WS-ARG-DEBUG
                   MOVE WS-ARGV-LEN TO WS-ARG-DEBUG-LEN
                   MOVE 1 TO WS-HAS-DEBUG
                 WHEN OTHER
                   MOVE SPACES TO WS-LINE-BUF
                   STRING "error: unknown flag: "
                          WS-ARGV(1:WS-ARGV-LEN)
                          DELIMITED BY SIZE INTO WS-LINE-BUF
                   COMPUTE WS-LINE-LEN = 21 + WS-ARGV-LEN
                   PERFORM WRITE-STDERR-LN
                   CALL "ta_exit" USING BY VALUE 1
               END-EVALUATE
               ADD 1 TO WS-ARGI
           END-PERFORM.

       COMPUTE-ARGV-LEN.
           MOVE 4096 TO WS-ARGV-LEN
           PERFORM UNTIL WS-ARGV-LEN = 0
                      OR WS-ARGV(WS-ARGV-LEN:1) NOT = SPACE
               SUBTRACT 1 FROM WS-ARGV-LEN
           END-PERFORM.

       PRINT-HELP.
           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           STRING
             "Usage: tinyagent-cobol [OPTIONS]" WS-NL
             WS-NL
             "Options:" WS-NL
             "  --agent NAME          Active agent: coder, planner, "
             "explorer (default: coder)" WS-NL
             "  --resume [ID|PREFIX]  Resume latest session or one "
             "matching ID/prefix" WS-NL
             "  --prompt TEXT         Run a single non-interactive "
             "turn and exit" WS-NL
             "  --debug-prompt TEXT   Send a single unstreamed "
             "request and print raw JSON to stderr" WS-NL
             "  -h, --help            Show this help message" WS-NL
             DELIMITED BY SIZE INTO WS-OUT-BUF WITH POINTER WS-OUT-LEN
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY.

      *> =================================================================
      *> ENVIRONMENT, CWD, GIT BRANCH, DATE, SESSION INIT
      *> =================================================================
       INIT-ENV-AND-CWD.
           MOVE "HOME" TO WS-ENV-NAME
           MOVE 4 TO WS-ENV-NAME-LEN
           PERFORM GET-ENV-VAR
           MOVE WS-ENV-VAL(1:1024) TO WS-HOME
           MOVE WS-ENV-VAL-LEN TO WS-HOME-LEN

           CALL "ta_getcwd" USING BY REFERENCE WS-CWD BY VALUE 2048
                RETURNING WS-CWD-LEN
           CALL "ta_detect_git_branch" USING BY REFERENCE WS-BRANCH
                BY VALUE 256 RETURNING WS-BRANCH-LEN
           CALL "ta_today_iso" USING BY REFERENCE WS-TODAY
                BY VALUE 32 RETURNING WS-TODAY-LEN

           MOVE "TINYAGENT_SESSION_DIR" TO WS-ENV-NAME
           MOVE 21 TO WS-ENV-NAME-LEN
           PERFORM GET-ENV-VAR
           IF WS-ENV-VAL-LEN > 0
               MOVE WS-ENV-VAL(1:2048) TO WS-SESS-DIR
               MOVE WS-ENV-VAL-LEN TO WS-SESS-DIR-LEN
           ELSE
               MOVE SPACES TO WS-SESS-DIR
               MOVE 1 TO WS-SESS-DIR-LEN
               STRING WS-HOME(1:WS-HOME-LEN) "/.tinyagent/sessions"
                 DELIMITED BY SIZE INTO WS-SESS-DIR
                 WITH POINTER WS-SESS-DIR-LEN
               SUBTRACT 1 FROM WS-SESS-DIR-LEN
           END-IF.

       INIT-SESSION.
           IF WS-HAS-RESUME = 1
               CALL "ta_sess_load" USING
                 BY REFERENCE WS-SESS-DIR BY VALUE WS-SESS-DIR-LEN
                 BY REFERENCE WS-ARG-RESUME BY VALUE WS-ARG-RESUME-LEN
                 BY REFERENCE WS-SESS-PATH BY REFERENCE WS-SESS-PATH-LEN
                 BY REFERENCE WS-SESS-ID BY REFERENCE WS-SESS-ID-LEN
                 BY REFERENCE WS-CWD BY REFERENCE WS-CWD-LEN
                 BY REFERENCE WS-BRANCH BY REFERENCE WS-BRANCH-LEN
                 BY REFERENCE WS-ROOT-AGENT
                 BY REFERENCE WS-ROOT-AGENT-LEN
                 BY REFERENCE WS-ROOT-MODEL
                 BY REFERENCE WS-ROOT-MODEL-LEN
                 RETURNING WS-RC
               IF WS-RC = 0
                   MOVE "error: no matching session found"
                     TO WS-LINE-BUF
                   MOVE 32 TO WS-LINE-LEN
                   PERFORM WRITE-STDERR-LN
                   CALL "ta_exit" USING BY VALUE 1
               END-IF
               IF WS-HAS-AGENT = 1
                   IF WS-ROOT-AGENT-LEN > 0 AND NOT (
                      WS-ARG-AGENT-LEN = WS-ROOT-AGENT-LEN
                      AND WS-ARG-AGENT(1:WS-ARG-AGENT-LEN) =
                          WS-ROOT-AGENT(1:WS-ROOT-AGENT-LEN))
                       MOVE "error: cannot change agent on resume"
                         TO WS-LINE-BUF
                       MOVE 35 TO WS-LINE-LEN
                       PERFORM WRITE-STDERR-LN
                       CALL "ta_exit" USING BY VALUE 2
                   END-IF
                   MOVE WS-ARG-AGENT TO WS-ROOT-AGENT
                   MOVE WS-ARG-AGENT-LEN TO WS-ROOT-AGENT-LEN
               END-IF
               IF WS-ROOT-AGENT-LEN = 0
                   MOVE "coder" TO WS-ROOT-AGENT
                   MOVE 5 TO WS-ROOT-AGENT-LEN
               END-IF
               IF WS-CWD-LEN > 0
                   CALL "ta_dir_exists" USING BY REFERENCE WS-CWD
                        BY VALUE WS-CWD-LEN RETURNING WS-RC
                   IF WS-RC = 1
                       CALL "ta_chdir" USING BY REFERENCE WS-CWD
                            BY VALUE WS-CWD-LEN RETURNING WS-DUMMY
                       CALL "ta_detect_git_branch"
                            USING BY REFERENCE WS-BRANCH BY VALUE 256
                            RETURNING WS-BRANCH-LEN
                   ELSE
                       MOVE SPACES TO WS-LINE-BUF
                       MOVE 1 TO WS-LINE-LEN
                       STRING "warning: session directory missing: "
                              WS-CWD(1:WS-CWD-LEN)
                              DELIMITED BY SIZE INTO WS-LINE-BUF
                              WITH POINTER WS-LINE-LEN
                       SUBTRACT 1 FROM WS-LINE-LEN
                       PERFORM WRITE-STDERR-LN
                       CALL "ta_getcwd" USING BY REFERENCE WS-CWD
                            BY VALUE 2048 RETURNING WS-CWD-LEN
                   END-IF
               END-IF
               MOVE WS-ROOT-AGENT TO WS-CFG-AGENT
               MOVE WS-ROOT-AGENT-LEN TO WS-CFG-AGENT-LEN
               PERFORM RESOLVE-AGENT-CFG
               MOVE WS-CFG-MODEL TO WS-ROOT-MODEL
               MOVE WS-CFG-MODEL-LEN TO WS-ROOT-MODEL-LEN
           ELSE
               MOVE WS-ARG-AGENT TO WS-ROOT-AGENT
               MOVE WS-ARG-AGENT-LEN TO WS-ROOT-AGENT-LEN
               MOVE WS-ROOT-AGENT TO WS-CFG-AGENT
               MOVE WS-ROOT-AGENT-LEN TO WS-CFG-AGENT-LEN
               PERFORM RESOLVE-AGENT-CFG
               MOVE WS-CFG-MODEL TO WS-ROOT-MODEL
               MOVE WS-CFG-MODEL-LEN TO WS-ROOT-MODEL-LEN
               PERFORM GENERATE-UUID4
               MOVE WS-UUID-OUT TO WS-SESS-ID
               MOVE 36 TO WS-SESS-ID-LEN
               MOVE SPACES TO WS-SESS-PATH
               MOVE 1 TO WS-SESS-PATH-LEN
               STRING WS-SESS-DIR(1:WS-SESS-DIR-LEN) "/"
                      WS-SESS-ID(1:WS-SESS-ID-LEN) ".jsonl"
                      DELIMITED BY SIZE INTO WS-SESS-PATH
                      WITH POINTER WS-SESS-PATH-LEN
               SUBTRACT 1 FROM WS-SESS-PATH-LEN
               CALL "ta_sess_init" USING
                 BY REFERENCE WS-SESS-PATH BY VALUE WS-SESS-PATH-LEN
                 BY REFERENCE WS-SESS-ID BY VALUE WS-SESS-ID-LEN
                 BY REFERENCE WS-CWD BY VALUE WS-CWD-LEN
                 BY REFERENCE WS-BRANCH BY VALUE WS-BRANCH-LEN
                 BY REFERENCE WS-ROOT-AGENT BY VALUE WS-ROOT-AGENT-LEN
                 BY REFERENCE WS-ROOT-MODEL BY VALUE WS-ROOT-MODEL-LEN
           END-IF.

      *> =================================================================
      *> PROVIDER & CONFIG RESOLUTION (PER AGENT)
      *> =================================================================
       RESOLVE-AGENT-CFG.
           MOVE SPACES TO WS-CFG-ERR
           MOVE 0 TO WS-CFG-ERR-LEN
           MOVE FUNCTION UPPER-CASE(
                WS-CFG-AGENT(1:WS-CFG-AGENT-LEN)) TO WS-CFG-AG-UP

      *>    Provider: TINYAGENT_<AGENT>_PROVIDER > TINYAGENT_PROVIDER > openai
           MOVE SPACES TO WS-ENV-NAME
           MOVE 1 TO WS-ENV-NAME-LEN
           STRING "TINYAGENT_"
                  WS-CFG-AG-UP(1:WS-CFG-AGENT-LEN) "_PROVIDER"
                  DELIMITED BY SIZE INTO WS-ENV-NAME
                  WITH POINTER WS-ENV-NAME-LEN
           SUBTRACT 1 FROM WS-ENV-NAME-LEN
           PERFORM GET-ENV-VAR
           IF WS-ENV-VAL-LEN = 0
               MOVE "TINYAGENT_PROVIDER" TO WS-ENV-NAME
               MOVE 18 TO WS-ENV-NAME-LEN
               PERFORM GET-ENV-VAR
           END-IF
           IF WS-ENV-VAL-LEN > 0
               MOVE FUNCTION LOWER-CASE(
                    WS-ENV-VAL(1:WS-ENV-VAL-LEN)) TO WS-CFG-PROV
               MOVE WS-ENV-VAL-LEN TO WS-CFG-PROV-LEN
           ELSE
               MOVE "openai" TO WS-CFG-PROV
               MOVE 6 TO WS-CFG-PROV-LEN
           END-IF

           EVALUATE TRUE
             WHEN WS-CFG-PROV-LEN = 9 AND WS-CFG-PROV(1:9) = "anthropic"
               MOVE 1 TO WS-CFG-IS-ANTH
             WHEN WS-CFG-PROV-LEN = 6 AND WS-CFG-PROV(1:6) = "openai"
               MOVE 0 TO WS-CFG-IS-ANTH
             WHEN OTHER
               MOVE 0 TO WS-CFG-IS-ANTH
               MOVE SPACES TO WS-CFG-ERR
               MOVE 1 TO WS-CFG-ERR-LEN
               STRING "unknown provider: "
                      WS-CFG-PROV(1:WS-CFG-PROV-LEN)
                      DELIMITED BY SIZE INTO WS-CFG-ERR
                      WITH POINTER WS-CFG-ERR-LEN
               SUBTRACT 1 FROM WS-CFG-ERR-LEN
           END-EVALUATE

      *>    Model: TINYAGENT_<AGENT>_MODEL > TINYAGENT_MODEL > default
           MOVE SPACES TO WS-ENV-NAME
           MOVE 1 TO WS-ENV-NAME-LEN
           STRING "TINYAGENT_"
                  WS-CFG-AG-UP(1:WS-CFG-AGENT-LEN) "_MODEL"
                  DELIMITED BY SIZE INTO WS-ENV-NAME
                  WITH POINTER WS-ENV-NAME-LEN
           SUBTRACT 1 FROM WS-ENV-NAME-LEN
           PERFORM GET-ENV-VAR
           IF WS-ENV-VAL-LEN = 0
               MOVE "TINYAGENT_MODEL" TO WS-ENV-NAME
               MOVE 15 TO WS-ENV-NAME-LEN
               PERFORM GET-ENV-VAR
           END-IF
           IF WS-ENV-VAL-LEN > 0
               MOVE WS-ENV-VAL(1:256) TO WS-CFG-MODEL
               MOVE WS-ENV-VAL-LEN TO WS-CFG-MODEL-LEN
           ELSE
               IF WS-CFG-IS-ANTH = 1
                   MOVE "claude-sonnet-4-6" TO WS-CFG-MODEL
                   MOVE 17 TO WS-CFG-MODEL-LEN
               ELSE
                   MOVE "gpt-6-luna" TO WS-CFG-MODEL
                   MOVE 10 TO WS-CFG-MODEL-LEN
               END-IF
           END-IF

      *>    Base URL and API key
           IF WS-CFG-IS-ANTH = 1
               MOVE "ANTHROPIC_BASE_URL" TO WS-ENV-NAME
               MOVE 18 TO WS-ENV-NAME-LEN
               PERFORM GET-ENV-VAR
               IF WS-ENV-VAL-LEN > 0
                   MOVE WS-ENV-VAL(1:512) TO WS-CFG-BASE
                   MOVE WS-ENV-VAL-LEN TO WS-CFG-BASE-LEN
               ELSE
                   MOVE "https://api.anthropic.com" TO WS-CFG-BASE
                   MOVE 25 TO WS-CFG-BASE-LEN
               END-IF
               MOVE "ANTHROPIC_API_KEY" TO WS-ENV-NAME
               MOVE 17 TO WS-ENV-NAME-LEN
               PERFORM GET-ENV-VAR
               MOVE WS-ENV-VAL(1:512) TO WS-CFG-KEY
               MOVE WS-ENV-VAL-LEN TO WS-CFG-KEY-LEN
           ELSE
               MOVE "OPENAI_BASE_URL" TO WS-ENV-NAME
               MOVE 15 TO WS-ENV-NAME-LEN
               PERFORM GET-ENV-VAR
               IF WS-ENV-VAL-LEN > 0
                   MOVE WS-ENV-VAL(1:512) TO WS-CFG-BASE
                   MOVE WS-ENV-VAL-LEN TO WS-CFG-BASE-LEN
               ELSE
                   MOVE "https://api.openai.com/v1" TO WS-CFG-BASE
                   MOVE 25 TO WS-CFG-BASE-LEN
               END-IF
               MOVE "OPENAI_API_KEY" TO WS-ENV-NAME
               MOVE 14 TO WS-ENV-NAME-LEN
               PERFORM GET-ENV-VAR
               MOVE WS-ENV-VAL(1:512) TO WS-CFG-KEY
               MOVE WS-ENV-VAL-LEN TO WS-CFG-KEY-LEN
           END-IF
           PERFORM UNTIL WS-CFG-BASE-LEN = 0
                      OR WS-CFG-BASE(WS-CFG-BASE-LEN:1) NOT = "/"
               SUBTRACT 1 FROM WS-CFG-BASE-LEN
           END-PERFORM

           MOVE "OPENAI_REASONING_EFFORT" TO WS-ENV-NAME
           MOVE 23 TO WS-ENV-NAME-LEN
           PERFORM GET-ENV-VAR
           IF WS-ENV-VAL-LEN > 0
               MOVE WS-ENV-VAL(1:64) TO WS-CFG-REAS
               MOVE WS-ENV-VAL-LEN TO WS-CFG-REAS-LEN
           ELSE
               MOVE "none" TO WS-CFG-REAS
               MOVE 4 TO WS-CFG-REAS-LEN
           END-IF

           MOVE 1000000 TO WS-CFG-CTX-WIN
           MOVE "TINYAGENT_CONTEXT_WINDOW" TO WS-ENV-NAME
           MOVE 24 TO WS-ENV-NAME-LEN
           PERFORM GET-ENV-VAR
           IF WS-ENV-VAL-LEN > 0
               MOVE WS-ENV-VAL(1:64) TO WS-NUM-PARSE-STR
               MOVE WS-ENV-VAL-LEN TO WS-NUM-PARSE-LEN
               PERFORM PARSE-POS-INT
               IF WS-NUM-PARSE-OK = 1 AND WS-NUM-PARSE-VAL > 0
                   MOVE WS-NUM-PARSE-VAL TO WS-CFG-CTX-WIN
               END-IF
           END-IF

           MOVE 120 TO WS-CFG-IDLE-S
           MOVE "TINYAGENT_IDLE_TIMEOUT_S" TO WS-ENV-NAME
           MOVE 24 TO WS-ENV-NAME-LEN
           PERFORM GET-ENV-VAR
           IF WS-ENV-VAL-LEN = 0
               MOVE "TINYAGENT_IDLE_TIMEOUT" TO WS-ENV-NAME
               MOVE 22 TO WS-ENV-NAME-LEN
               PERFORM GET-ENV-VAR
           END-IF
           IF WS-ENV-VAL-LEN > 0
               MOVE WS-ENV-VAL(1:64) TO WS-NUM-PARSE-STR
               MOVE WS-ENV-VAL-LEN TO WS-NUM-PARSE-LEN
               PERFORM PARSE-POS-INT
               IF WS-NUM-PARSE-OK = 1 AND WS-NUM-PARSE-VAL > 0
                   MOVE WS-NUM-PARSE-VAL TO WS-CFG-IDLE-S
               END-IF
           END-IF.

       CHECK-CFG-READY.
           IF WS-CFG-ERR-LEN = 0 AND WS-CFG-KEY-LEN = 0
               IF WS-CFG-IS-ANTH = 1
                   MOVE "missing ANTHROPIC_API_KEY" TO WS-CFG-ERR
                   MOVE 25 TO WS-CFG-ERR-LEN
               ELSE
                   MOVE "missing OPENAI_API_KEY" TO WS-CFG-ERR
                   MOVE 22 TO WS-CFG-ERR-LEN
               END-IF
           END-IF.

       GET-ENV-VAR.
           MOVE SPACES TO WS-ENV-VAL
           CALL "ta_getenv" USING BY REFERENCE WS-ENV-NAME
                BY VALUE WS-ENV-NAME-LEN BY REFERENCE WS-ENV-VAL
                BY VALUE 4096 RETURNING WS-ENV-VAL-LEN.

       PARSE-POS-INT.
           MOVE 0 TO WS-NUM-PARSE-VAL
           MOVE 1 TO WS-NUM-PARSE-OK
           IF WS-NUM-PARSE-LEN <= 0
               MOVE 0 TO WS-NUM-PARSE-OK
               EXIT PARAGRAPH
           END-IF
           PERFORM VARYING WS-I FROM 1 BY 1
                   UNTIL WS-I > WS-NUM-PARSE-LEN
               MOVE WS-NUM-PARSE-STR(WS-I:1) TO WS-CH
               IF WS-CH >= "0" AND WS-CH <= "9"
                   COMPUTE WS-NUM-PARSE-VAL = WS-NUM-PARSE-VAL * 10
                       + (FUNCTION ORD(WS-CH) - FUNCTION ORD("0"))
               ELSE
                   MOVE 0 TO WS-NUM-PARSE-OK
               END-IF
           END-PERFORM.

      *> =================================================================
      *> ULID & UUIDv4 GENERATION (PURE COBOL)
      *> =================================================================
       GENERATE-ULID.
           CALL "ta_now_ms" RETURNING WS-NOW-MS
           MOVE WS-NOW-MS TO WS-TMP-I64
           PERFORM VARYING WS-U-IDX FROM 10 BY -1 UNTIL WS-U-IDX < 1
               DIVIDE WS-TMP-I64 BY 32 GIVING WS-TMP-Q
                      REMAINDER WS-TMP-R
               COMPUTE WS-U-POS = WS-TMP-R + 1
               MOVE WS-CROCKFORD(WS-U-POS:1) TO WS-ULID-OUT(WS-U-IDX:1)
               MOVE WS-TMP-Q TO WS-TMP-I64
           END-PERFORM
           CALL "ta_random_bytes" USING BY REFERENCE WS-RAND-BUF
                BY VALUE 10
           MOVE 0 TO WS-BIT-ACC
           MOVE 0 TO WS-BIT-CNT
           MOVE 11 TO WS-U-IDX
           PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > 10
               COMPUTE WS-BYTE-VAL = FUNCTION ORD(WS-RAND-BUF(WS-I:1))
                                     - 1
               COMPUTE WS-BIT-ACC = WS-BIT-ACC * 256 + WS-BYTE-VAL
               ADD 8 TO WS-BIT-CNT
               PERFORM UNTIL WS-BIT-CNT < 5 OR WS-U-IDX > 26
                   SUBTRACT 5 FROM WS-BIT-CNT
                   COMPUTE WS-TMP-Q = 1
                   PERFORM WS-BIT-CNT TIMES
                       MULTIPLY 2 BY WS-TMP-Q
                   END-PERFORM
                   DIVIDE WS-BIT-ACC BY WS-TMP-Q GIVING WS-TMP-R
                   COMPUTE WS-U-POS = FUNCTION MOD(WS-TMP-R, 32) + 1
                   MOVE WS-CROCKFORD(WS-U-POS:1)
                     TO WS-ULID-OUT(WS-U-IDX:1)
                   ADD 1 TO WS-U-IDX
               END-PERFORM
           END-PERFORM.

       GENERATE-UUID4.
           CALL "ta_random_bytes" USING BY REFERENCE WS-RAND-BUF
                BY VALUE 16
           MOVE 1 TO WS-U-POS
           PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > 16
               COMPUTE WS-BYTE-VAL = FUNCTION ORD(WS-RAND-BUF(WS-I:1))
                                     - 1
               IF WS-I = 7
                   COMPUTE WS-BYTE-VAL = 64 + FUNCTION MOD(WS-BYTE-VAL,
                                                           16)
               END-IF
               IF WS-I = 9
                   COMPUTE WS-BYTE-VAL = 128 + FUNCTION MOD(WS-BYTE-VAL,
                                                            64)
               END-IF
               DIVIDE WS-BYTE-VAL BY 16 GIVING WS-HI-NIB
                      REMAINDER WS-LO-NIB
               MOVE WS-HEX(WS-HI-NIB + 1:1) TO WS-UUID-OUT(WS-U-POS:1)
               ADD 1 TO WS-U-POS
               MOVE WS-HEX(WS-LO-NIB + 1:1) TO WS-UUID-OUT(WS-U-POS:1)
               ADD 1 TO WS-U-POS
               IF WS-I = 4 OR WS-I = 6 OR WS-I = 8 OR WS-I = 10
                   MOVE "-" TO WS-UUID-OUT(WS-U-POS:1)
                   ADD 1 TO WS-U-POS
               END-IF
           END-PERFORM.

      *> =================================================================
      *> FORMATTING & STATUS / TUI OUTPUT
      *> =================================================================
       FORMAT-COUNT.
           MOVE SPACES TO WS-FMT-OUT
           EVALUATE TRUE
             WHEN WS-FMT-VAL < 1000
               MOVE WS-FMT-VAL TO WS-FMT-NUM-STR
               PERFORM TRIM-FMT-NUM
               MOVE WS-FMT-TRIM(1:WS-FMT-TRIM-LEN) TO WS-FMT-OUT
               MOVE WS-FMT-TRIM-LEN TO WS-FMT-LEN
             WHEN WS-FMT-VAL < 1000000
               COMPUTE WS-FMT-INT = WS-FMT-VAL / 1000
               COMPUTE WS-FMT-DEC = FUNCTION MOD(WS-FMT-VAL, 1000) / 100
               MOVE WS-FMT-INT TO WS-FMT-NUM-STR
               PERFORM TRIM-FMT-NUM
               MOVE 1 TO WS-FMT-LEN
               IF WS-FMT-DEC > 0 AND WS-FMT-INT < 100
                   STRING WS-FMT-TRIM(1:WS-FMT-TRIM-LEN) "."
                          WS-HEX(WS-FMT-DEC + 1:1) "k"
                          DELIMITED BY SIZE INTO WS-FMT-OUT
                          WITH POINTER WS-FMT-LEN
               ELSE
                   STRING WS-FMT-TRIM(1:WS-FMT-TRIM-LEN) "k"
                          DELIMITED BY SIZE INTO WS-FMT-OUT
                          WITH POINTER WS-FMT-LEN
               END-IF
               SUBTRACT 1 FROM WS-FMT-LEN
             WHEN OTHER
               COMPUTE WS-FMT-INT = WS-FMT-VAL / 1000000
               COMPUTE WS-FMT-DEC =
                   FUNCTION MOD(WS-FMT-VAL, 1000000) / 100000
               MOVE WS-FMT-INT TO WS-FMT-NUM-STR
               PERFORM TRIM-FMT-NUM
               MOVE 1 TO WS-FMT-LEN
               IF WS-FMT-DEC > 0
                   STRING WS-FMT-TRIM(1:WS-FMT-TRIM-LEN) "."
                          WS-HEX(WS-FMT-DEC + 1:1) "M"
                          DELIMITED BY SIZE INTO WS-FMT-OUT
                          WITH POINTER WS-FMT-LEN
               ELSE
                   STRING WS-FMT-TRIM(1:WS-FMT-TRIM-LEN) "M"
                          DELIMITED BY SIZE INTO WS-FMT-OUT
                          WITH POINTER WS-FMT-LEN
               END-IF
               SUBTRACT 1 FROM WS-FMT-LEN
           END-EVALUATE.

       TRIM-FMT-NUM.
           MOVE 1 TO WS-I
           PERFORM UNTIL WS-I > 18 OR WS-FMT-NUM-STR(WS-I:1) NOT = SPACE
               ADD 1 TO WS-I
           END-PERFORM
           IF WS-I > 18
               MOVE "0" TO WS-FMT-TRIM
               MOVE 1 TO WS-FMT-TRIM-LEN
           ELSE
               COMPUTE WS-FMT-TRIM-LEN = 19 - WS-I
               MOVE WS-FMT-NUM-STR(WS-I:WS-FMT-TRIM-LEN) TO WS-FMT-TRIM
           END-IF.

       SHORTEN-HOME.
           MOVE WS-CWD TO WS-SHORT-CWD
           MOVE WS-CWD-LEN TO WS-SHORT-CWD-LEN
           IF WS-HOME-LEN > 0 AND WS-CWD-LEN >= WS-HOME-LEN
               IF WS-CWD(1:WS-HOME-LEN) = WS-HOME(1:WS-HOME-LEN)
                   EVALUATE TRUE
                     WHEN WS-CWD-LEN = WS-HOME-LEN
                       MOVE "~" TO WS-SHORT-CWD
                       MOVE 1 TO WS-SHORT-CWD-LEN
                     WHEN WS-CWD(WS-HOME-LEN + 1:1) = "/"
                       COMPUTE WS-K = WS-CWD-LEN - WS-HOME-LEN
                       MOVE SPACES TO WS-SHORT-CWD
                       MOVE 1 TO WS-SHORT-CWD-LEN
                       STRING "~" WS-CWD(WS-HOME-LEN + 1:WS-K)
                              DELIMITED BY SIZE INTO WS-SHORT-CWD
                              WITH POINTER WS-SHORT-CWD-LEN
                       SUBTRACT 1 FROM WS-SHORT-CWD-LEN
                   END-EVALUATE
               END-IF
           END-IF.

       PRINT-STATUS-LINE.
           PERFORM SHORTEN-HOME
           CALL "ta_sess_last_used" USING BY REFERENCE WS-ROOT-AGENT
                BY VALUE WS-ROOT-AGENT-LEN RETURNING WS-USED-TOK
           MOVE WS-USED-TOK TO WS-FMT-VAL
           PERFORM FORMAT-COUNT
           MOVE WS-FMT-OUT TO WS-USED-STR
           MOVE WS-FMT-LEN TO WS-USED-LEN
           MOVE WS-CFG-CTX-WIN TO WS-FMT-VAL
           PERFORM FORMAT-COUNT
           MOVE WS-FMT-OUT TO WS-WIN-STR
           MOVE WS-FMT-LEN TO WS-WIN-LEN

           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           IF WS-USE-COLOR = 1
               STRING WS-ESC "[90m"
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           STRING WS-SHORT-CWD(1:WS-SHORT-CWD-LEN)
                  DELIMITED BY SIZE INTO WS-OUT-BUF
                  WITH POINTER WS-OUT-LEN
           IF WS-BRANCH-LEN > 0
               STRING " (" WS-BRANCH(1:WS-BRANCH-LEN) ")"
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           STRING " " X"C2B7" " "
                  WS-ROOT-AGENT(1:WS-ROOT-AGENT-LEN)
                  " " X"C2B7" " "
                  WS-ROOT-MODEL(1:WS-ROOT-MODEL-LEN)
                  " " X"C2B7" " "
                  WS-USED-STR(1:WS-USED-LEN) "/"
                  WS-WIN-STR(1:WS-WIN-LEN)
                  DELIMITED BY SIZE INTO WS-OUT-BUF
                  WITH POINTER WS-OUT-LEN
           IF WS-USE-COLOR = 1
               STRING WS-ESC "[0m"
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           STRING WS-NL DELIMITED BY SIZE INTO WS-OUT-BUF
                  WITH POINTER WS-OUT-LEN
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY.

       PRINT-TOOL-CALL.
           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           IF WS-USE-COLOR = 1
               STRING "  " WS-ESC "[33m" X"E28A99" " "
                      WS-CALL-NAME(1:WS-CALL-NAME-LEN) "("
                      WS-ARG-SUM(1:WS-ARG-SUM-LEN) ")"
                      WS-ESC "[0m" WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           ELSE
               STRING "  " X"E28A99" " "
                      WS-CALL-NAME(1:WS-CALL-NAME-LEN) "("
                      WS-ARG-SUM(1:WS-ARG-SUM-LEN) ")" WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY.

       PRINT-TOOL-RESULT.
           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           IF WS-USE-COLOR = 1
               IF WS-TOOL-IS-ERR = 1
                   STRING WS-ESC "[31m    " X"E28692" " "
                          WS-TOOL-SUM(1:WS-TOOL-SUM-LEN)
                          WS-ESC "[0m" WS-NL
                          DELIMITED BY SIZE INTO WS-OUT-BUF
                          WITH POINTER WS-OUT-LEN
               ELSE
                   STRING WS-ESC "[90m    " X"E28692" " "
                          WS-TOOL-SUM(1:WS-TOOL-SUM-LEN)
                          WS-ESC "[0m" WS-NL
                          DELIMITED BY SIZE INTO WS-OUT-BUF
                          WITH POINTER WS-OUT-LEN
               END-IF
           ELSE
               STRING "    " X"E28692" " "
                      WS-TOOL-SUM(1:WS-TOOL-SUM-LEN) WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY.

       PRINT-DELEGATE-START.
           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           IF WS-USE-COLOR = 1
               STRING "  " WS-ESC "[35m" X"E28898" " delegate("
                      WS-ARG-SUM(1:WS-ARG-SUM-LEN) ")"
                      WS-ESC "[0m" WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           ELSE
               STRING "  " X"E28898" " delegate("
                      WS-ARG-SUM(1:WS-ARG-SUM-LEN) ")" WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY.

       PRINT-DELEGATE-END.
           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           IF WS-USE-COLOR = 1
               IF WS-DEL-IS-ERR = 1
                   STRING "  " WS-ESC "[31m" X"E28898" " delegate "
                          X"E28692" " "
                          WS-DEL-SUMMARY(1:WS-DEL-SUMMARY-LEN)
                          WS-ESC "[0m" WS-NL
                          DELIMITED BY SIZE INTO WS-OUT-BUF
                          WITH POINTER WS-OUT-LEN
               ELSE
                   STRING "  " WS-ESC "[35m" X"E28898" " delegate "
                          X"E28692" " "
                          WS-DEL-SUMMARY(1:WS-DEL-SUMMARY-LEN)
                          WS-ESC "[0m" WS-NL
                          DELIMITED BY SIZE INTO WS-OUT-BUF
                          WITH POINTER WS-OUT-LEN
               END-IF
           ELSE
               STRING "  " X"E28898" " delegate " X"E28692" " "
                      WS-DEL-SUMMARY(1:WS-DEL-SUMMARY-LEN) WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY.

       PRINT-ERROR-LINE.
           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           IF WS-USE-COLOR = 1
               STRING WS-ESC "[31merror: "
                      WS-LINE-BUF(1:WS-LINE-LEN)
                      WS-ESC "[0m" WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           ELSE
               STRING "error: " WS-LINE-BUF(1:WS-LINE-LEN) WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-ERR
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY.

       PRINT-CANCELLED-LINE.
           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           IF WS-USE-COLOR = 1
               STRING WS-ESC "[33m[cancelled]" WS-ESC "[0m" WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           ELSE
               STRING "[cancelled]" WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY.

       WRITE-STDERR-LN.
           MOVE WS-NL TO WS-LINE-BUF(WS-LINE-LEN + 1:1)
           ADD 1 TO WS-LINE-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-ERR
                BY REFERENCE WS-LINE-BUF BY VALUE WS-LINE-LEN
                RETURNING WS-DUMMY.

      *> =================================================================
      *> SYSTEM PROMPT TEMPLATE RENDERING (EMBEDDED PROMPTS)
      *> =================================================================
       BUILD-SYSTEM-PROMPT.
           EVALUATE TRUE
             WHEN WS-CFG-AGENT-LEN = 7 AND
                  WS-CFG-AGENT(1:7) = "planner"
               MOVE WS-PROMPT-PLANNER(1:WS-PROMPT-PLANNER-LEN)
                 TO WS-TPL-SRC
               MOVE WS-PROMPT-PLANNER-LEN TO WS-TPL-SRC-LEN
               MOVE "read, grep, task_create, task_list, task_update, "
                 & "read_history, delegate" TO WS-TOOLS-LIST
               MOVE 68 TO WS-TOOLS-LIST-LEN
             WHEN WS-CFG-AGENT-LEN = 8 AND
                  WS-CFG-AGENT(1:8) = "explorer"
               MOVE WS-PROMPT-EXPLORER(1:WS-PROMPT-EXPLORER-LEN)
                 TO WS-TPL-SRC
               MOVE WS-PROMPT-EXPLORER-LEN TO WS-TPL-SRC-LEN
               MOVE "read, grep, read_history" TO WS-TOOLS-LIST
               MOVE 24 TO WS-TOOLS-LIST-LEN
             WHEN OTHER
               MOVE WS-PROMPT-CODER(1:WS-PROMPT-CODER-LEN)
                 TO WS-TPL-SRC
               MOVE WS-PROMPT-CODER-LEN TO WS-TPL-SRC-LEN
               MOVE "bash, read, write, grep, task_create, task_list, "
                 & "task_update, read_history, delegate"
                 TO WS-TOOLS-LIST
               MOVE 81 TO WS-TOOLS-LIST-LEN
           END-EVALUATE

           MOVE WS-TPL-SRC(1:WS-TPL-SRC-LEN) TO WS-SYS-PROMPT
           MOVE WS-TPL-SRC-LEN TO WS-SYS-PROMPT-LEN

           MOVE "{{tools}}" TO WS-TPL-PAT
           MOVE 9 TO WS-TPL-PAT-LEN
           MOVE WS-TOOLS-LIST(1:WS-TOOLS-LIST-LEN) TO WS-TPL-REP
           MOVE WS-TOOLS-LIST-LEN TO WS-TPL-REP-LEN
           PERFORM REPLACE-IN-SYS-PROMPT

           MOVE "{{pwd}}" TO WS-TPL-PAT
           MOVE 7 TO WS-TPL-PAT-LEN
           MOVE WS-CWD(1:WS-CWD-LEN) TO WS-TPL-REP
           MOVE WS-CWD-LEN TO WS-TPL-REP-LEN
           PERFORM REPLACE-IN-SYS-PROMPT

           MOVE "{{git_branch}}" TO WS-TPL-PAT
           MOVE 14 TO WS-TPL-PAT-LEN
           IF WS-BRANCH-LEN > 0
               MOVE WS-BRANCH(1:WS-BRANCH-LEN) TO WS-TPL-REP
               MOVE WS-BRANCH-LEN TO WS-TPL-REP-LEN
           ELSE
               MOVE "(none)" TO WS-TPL-REP
               MOVE 6 TO WS-TPL-REP-LEN
           END-IF
           PERFORM REPLACE-IN-SYS-PROMPT

           MOVE "{{date}}" TO WS-TPL-PAT
           MOVE 8 TO WS-TPL-PAT-LEN
           MOVE WS-TODAY(1:WS-TODAY-LEN) TO WS-TPL-REP
           MOVE WS-TODAY-LEN TO WS-TPL-REP-LEN
           PERFORM REPLACE-IN-SYS-PROMPT

           MOVE "{{task}}" TO WS-TPL-PAT
           MOVE 8 TO WS-TPL-PAT-LEN
           PERFORM FORMAT-TASKS-FOR-PROMPT
           MOVE WS-TASK-OUT(1:WS-TASK-OUT-LEN) TO WS-TPL-REP
           MOVE WS-TASK-OUT-LEN TO WS-TPL-REP-LEN
           PERFORM REPLACE-IN-SYS-PROMPT.

       REPLACE-IN-SYS-PROMPT.
           MOVE SPACES TO WS-TPL-TMP
           MOVE 0 TO WS-TPL-TMP-LEN
           MOVE 1 TO WS-I
           PERFORM UNTIL WS-I > WS-SYS-PROMPT-LEN
               IF WS-I + WS-TPL-PAT-LEN - 1 <= WS-SYS-PROMPT-LEN
                  AND WS-SYS-PROMPT(WS-I:WS-TPL-PAT-LEN) =
                      WS-TPL-PAT(1:WS-TPL-PAT-LEN)
                   IF WS-TPL-REP-LEN > 0
                      AND WS-TPL-TMP-LEN + WS-TPL-REP-LEN <= 65536
                       MOVE WS-TPL-REP(1:WS-TPL-REP-LEN)
                         TO WS-TPL-TMP(WS-TPL-TMP-LEN + 1:
                                       WS-TPL-REP-LEN)
                       ADD WS-TPL-REP-LEN TO WS-TPL-TMP-LEN
                   END-IF
                   ADD WS-TPL-PAT-LEN TO WS-I
               ELSE
                   IF WS-TPL-TMP-LEN < 65536
                       ADD 1 TO WS-TPL-TMP-LEN
                       MOVE WS-SYS-PROMPT(WS-I:1)
                         TO WS-TPL-TMP(WS-TPL-TMP-LEN:1)
                   END-IF
                   ADD 1 TO WS-I
               END-IF
           END-PERFORM
           MOVE WS-TPL-TMP(1:WS-TPL-TMP-LEN) TO WS-SYS-PROMPT
           MOVE WS-TPL-TMP-LEN TO WS-SYS-PROMPT-LEN.

       FORMAT-TASKS-FOR-PROMPT.
           IF WS-TASK-CNT = 0
               MOVE "(none)" TO WS-TASK-OUT
               MOVE 6 TO WS-TASK-OUT-LEN
               EXIT PARAGRAPH
           END-IF
           PERFORM FORMAT-TASK-LIST-MD.

       FORMAT-TASK-LIST-MD.
           MOVE SPACES TO WS-TASK-OUT
           MOVE 1 TO WS-TASK-OUT-LEN
           PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > WS-TASK-CNT
               IF WS-I > 1
                   STRING WS-NL DELIMITED BY SIZE INTO WS-TASK-OUT
                          WITH POINTER WS-TASK-OUT-LEN
               END-IF
               EVALUATE TRUE
                 WHEN WS-TI-ST(WS-I)(1:4) = "done"
                   STRING "- [x] "
                          DELIMITED BY SIZE INTO WS-TASK-OUT
                          WITH POINTER WS-TASK-OUT-LEN
                 WHEN WS-TI-ST(WS-I)(1:11) = "in_progress"
                   STRING "- [~] "
                          DELIMITED BY SIZE INTO WS-TASK-OUT
                          WITH POINTER WS-TASK-OUT-LEN
                 WHEN OTHER
                   STRING "- [ ] "
                          DELIMITED BY SIZE INTO WS-TASK-OUT
                          WITH POINTER WS-TASK-OUT-LEN
               END-EVALUATE
               STRING WS-TI-ID(WS-I)(1:WS-TI-ID-LEN(WS-I)) " "
                      WS-TI-DESC(WS-I)(1:WS-TI-DESC-LEN(WS-I))
                      DELIMITED BY SIZE INTO WS-TASK-OUT
                      WITH POINTER WS-TASK-OUT-LEN
           END-PERFORM
           SUBTRACT 1 FROM WS-TASK-OUT-LEN.

      *> =================================================================
      *> TASK STORE (COBOL-OWNED: task_create, task_list, task_update)
      *> =================================================================
       EXEC-TASK-CREATE.
           MOVE 0 TO WS-TASK-ERR
           MOVE "items" TO WS-JSON-KEY
           MOVE 5 TO WS-JSON-KEY-LEN
           CALL "ta_json_get_arr_len" USING
                BY REFERENCE WS-CALL-ARGS BY VALUE WS-CALL-ARGS-LEN
                BY REFERENCE WS-JSON-KEY BY VALUE WS-JSON-KEY-LEN
                RETURNING WS-JSON-ARR-LEN
           IF WS-JSON-ARR-LEN <= 0
               MOVE 1 TO WS-TASK-ERR
               MOVE "error: items must be a non-empty array of strings"
                 TO WS-TASK-OUT
               MOVE 48 TO WS-TASK-OUT-LEN
               MOVE "error: items required" TO WS-TASK-SUM
               MOVE 21 TO WS-TASK-SUM-LEN
               EXIT PARAGRAPH
           END-IF
           IF WS-TASK-CNT > 0
               PERFORM ARCHIVE-EXISTING-TASKS
           END-IF
           MOVE 0 TO WS-TASK-CNT
           IF WS-JSON-ARR-LEN > 128
               MOVE 128 TO WS-JSON-ARR-LEN
           END-IF
           PERFORM VARYING WS-I FROM 1 BY 1
                   UNTIL WS-I > WS-JSON-ARR-LEN
               COMPUTE WS-J = WS-I - 1
               CALL "ta_json_get_arr_str" USING
                    BY REFERENCE WS-CALL-ARGS BY VALUE WS-CALL-ARGS-LEN
                    BY REFERENCE WS-JSON-KEY BY VALUE WS-JSON-KEY-LEN
                    BY VALUE WS-J
                    BY REFERENCE WS-JSON-VAL BY VALUE 512
                    RETURNING WS-JSON-VAL-LEN
               ADD 1 TO WS-TASK-CNT
               MOVE WS-TASK-CNT TO WS-FMT-NUM-STR
               PERFORM TRIM-FMT-NUM
               MOVE SPACES TO WS-TI-ID(WS-TASK-CNT)
               MOVE 1 TO WS-TI-ID-LEN(WS-TASK-CNT)
               STRING "t" WS-FMT-TRIM(1:WS-FMT-TRIM-LEN)
                      DELIMITED BY SIZE INTO WS-TI-ID(WS-TASK-CNT)
                      WITH POINTER WS-TI-ID-LEN(WS-TASK-CNT)
               SUBTRACT 1 FROM WS-TI-ID-LEN(WS-TASK-CNT)
               MOVE "pending" TO WS-TI-ST(WS-TASK-CNT)
               MOVE 7 TO WS-TI-ST-LEN(WS-TASK-CNT)
               MOVE WS-JSON-VAL(1:512) TO WS-TI-DESC(WS-TASK-CNT)
               MOVE WS-JSON-VAL-LEN TO WS-TI-DESC-LEN(WS-TASK-CNT)
           END-PERFORM
           PERFORM FORMAT-TASK-LIST-MD
           MOVE WS-TASK-CNT TO WS-FMT-NUM-STR
           PERFORM TRIM-FMT-NUM
           MOVE SPACES TO WS-TASK-SUM
           MOVE 1 TO WS-TASK-SUM-LEN
           STRING WS-FMT-TRIM(1:WS-FMT-TRIM-LEN) " tasks"
                  DELIMITED BY SIZE INTO WS-TASK-SUM
                  WITH POINTER WS-TASK-SUM-LEN
           SUBTRACT 1 FROM WS-TASK-SUM-LEN.

       ARCHIVE-EXISTING-TASKS.
           PERFORM GENERATE-ULID
           MOVE SPACES TO WS-ARCH-PATH
           MOVE 1 TO WS-ARCH-PATH-LEN
           COMPUTE WS-K = WS-SESS-PATH-LEN - 6
           IF WS-K < 1
               MOVE WS-SESS-PATH-LEN TO WS-K
           END-IF
           STRING WS-SESS-PATH(1:WS-K) "/archive/tasks-"
                  WS-ULID-OUT ".json"
                  DELIMITED BY SIZE INTO WS-ARCH-PATH
                  WITH POINTER WS-ARCH-PATH-LEN
           SUBTRACT 1 FROM WS-ARCH-PATH-LEN

           MOVE SPACES TO WS-ARCH-JSON
           MOVE 1 TO WS-ARCH-JSON-LEN
           STRING "[" DELIMITED BY SIZE INTO WS-ARCH-JSON
                  WITH POINTER WS-ARCH-JSON-LEN
           PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > WS-TASK-CNT
               IF WS-I > 1
                   STRING "," DELIMITED BY SIZE INTO WS-ARCH-JSON
                          WITH POINTER WS-ARCH-JSON-LEN
               END-IF
               MOVE WS-TI-DESC(WS-I) TO WS-JESC-IN
               MOVE WS-TI-DESC-LEN(WS-I) TO WS-JESC-IN-LEN
               PERFORM JSON-ESCAPE-STR
               STRING "{" WS-QUOT "id" WS-QUOT ":" WS-QUOT
                      WS-TI-ID(WS-I)(1:WS-TI-ID-LEN(WS-I)) WS-QUOT ","
                      WS-QUOT "status" WS-QUOT ":" WS-QUOT
                      WS-TI-ST(WS-I)(1:WS-TI-ST-LEN(WS-I)) WS-QUOT ","
                      WS-QUOT "description" WS-QUOT ":" WS-QUOT
                      WS-JESC-OUT(1:WS-JESC-OUT-LEN) WS-QUOT "}"
                      DELIMITED BY SIZE INTO WS-ARCH-JSON
                      WITH POINTER WS-ARCH-JSON-LEN
           END-PERFORM
           STRING "]" WS-NL DELIMITED BY SIZE INTO WS-ARCH-JSON
                  WITH POINTER WS-ARCH-JSON-LEN
           SUBTRACT 1 FROM WS-ARCH-JSON-LEN
           CALL "ta_write_file_0600" USING
                BY REFERENCE WS-ARCH-PATH BY VALUE WS-ARCH-PATH-LEN
                BY REFERENCE WS-ARCH-JSON BY VALUE WS-ARCH-JSON-LEN
                RETURNING WS-DUMMY.

       JSON-ESCAPE-STR.
           MOVE SPACES TO WS-JESC-OUT
           MOVE 0 TO WS-JESC-OUT-LEN
           PERFORM VARYING WS-K FROM 1 BY 1
                   UNTIL WS-K > WS-JESC-IN-LEN
               MOVE WS-JESC-IN(WS-K:1) TO WS-CH
               EVALUATE WS-CH
                 WHEN WS-QUOT
                   MOVE "\" TO WS-JESC-OUT(WS-JESC-OUT-LEN + 1:1)
                   MOVE WS-QUOT TO WS-JESC-OUT(WS-JESC-OUT-LEN + 2:1)
                   ADD 2 TO WS-JESC-OUT-LEN
                 WHEN "\"
                   MOVE "\\" TO WS-JESC-OUT(WS-JESC-OUT-LEN + 1:2)
                   ADD 2 TO WS-JESC-OUT-LEN
                 WHEN WS-NL
                   MOVE "\n" TO WS-JESC-OUT(WS-JESC-OUT-LEN + 1:2)
                   ADD 2 TO WS-JESC-OUT-LEN
                 WHEN WS-CR
                   MOVE "\r" TO WS-JESC-OUT(WS-JESC-OUT-LEN + 1:2)
                   ADD 2 TO WS-JESC-OUT-LEN
                 WHEN WS-TAB
                   MOVE "\t" TO WS-JESC-OUT(WS-JESC-OUT-LEN + 1:2)
                   ADD 2 TO WS-JESC-OUT-LEN
                 WHEN OTHER
                   ADD 1 TO WS-JESC-OUT-LEN
                   MOVE WS-CH TO WS-JESC-OUT(WS-JESC-OUT-LEN:1)
               END-EVALUATE
           END-PERFORM.

       EXEC-TASK-LIST.
           MOVE 0 TO WS-TASK-ERR
           IF WS-TASK-CNT = 0
               MOVE "no active tasks" TO WS-TASK-OUT
               MOVE 15 TO WS-TASK-OUT-LEN
               MOVE "0 tasks" TO WS-TASK-SUM
               MOVE 7 TO WS-TASK-SUM-LEN
           ELSE
               PERFORM FORMAT-TASK-LIST-MD
               MOVE WS-TASK-CNT TO WS-FMT-NUM-STR
               PERFORM TRIM-FMT-NUM
               MOVE SPACES TO WS-TASK-SUM
               MOVE 1 TO WS-TASK-SUM-LEN
               STRING WS-FMT-TRIM(1:WS-FMT-TRIM-LEN) " tasks"
                      DELIMITED BY SIZE INTO WS-TASK-SUM
                      WITH POINTER WS-TASK-SUM-LEN
               SUBTRACT 1 FROM WS-TASK-SUM-LEN
           END-IF.

       EXEC-TASK-UPDATE.
           MOVE 0 TO WS-TASK-ERR
           MOVE "id" TO WS-JSON-KEY
           MOVE 2 TO WS-JSON-KEY-LEN
           CALL "ta_json_get_str" USING
                BY REFERENCE WS-CALL-ARGS BY VALUE WS-CALL-ARGS-LEN
                BY REFERENCE WS-JSON-KEY BY VALUE WS-JSON-KEY-LEN
                BY REFERENCE WS-JSON-VAL BY VALUE 64
                RETURNING WS-JSON-VAL-LEN
           MOVE "status" TO WS-JSON-KEY
           MOVE 6 TO WS-JSON-KEY-LEN
           CALL "ta_json_get_str" USING
                BY REFERENCE WS-CALL-ARGS BY VALUE WS-CALL-ARGS-LEN
                BY REFERENCE WS-JSON-KEY BY VALUE WS-JSON-KEY-LEN
                BY REFERENCE WS-JSON-VAL2 BY VALUE 64
                RETURNING WS-JSON-VAL2-LEN
           IF NOT ((WS-JSON-VAL2-LEN = 7
                    AND WS-JSON-VAL2(1:7) = "pending")
               OR (WS-JSON-VAL2-LEN = 11
                   AND WS-JSON-VAL2(1:11) = "in_progress")
               OR (WS-JSON-VAL2-LEN = 4
                   AND WS-JSON-VAL2(1:4) = "done"))
               MOVE 1 TO WS-TASK-ERR
               MOVE "error: invalid status" TO WS-TASK-OUT
               MOVE 21 TO WS-TASK-OUT-LEN
               MOVE "error: invalid status" TO WS-TASK-SUM
               MOVE 21 TO WS-TASK-SUM-LEN
               EXIT PARAGRAPH
           END-IF
           MOVE 0 TO WS-K
           PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > WS-TASK-CNT
               IF WS-TI-ID-LEN(WS-I) = WS-JSON-VAL-LEN
                  AND WS-TI-ID(WS-I)(1:WS-TI-ID-LEN(WS-I)) =
                      WS-JSON-VAL(1:WS-JSON-VAL-LEN)
                   MOVE WS-I TO WS-K
               END-IF
           END-PERFORM
           IF WS-K = 0
               MOVE 1 TO WS-TASK-ERR
               MOVE SPACES TO WS-TASK-OUT
               MOVE 1 TO WS-TASK-OUT-LEN
               STRING "error: task not found: "
                      WS-JSON-VAL(1:WS-JSON-VAL-LEN)
                      DELIMITED BY SIZE INTO WS-TASK-OUT
                      WITH POINTER WS-TASK-OUT-LEN
               SUBTRACT 1 FROM WS-TASK-OUT-LEN
               MOVE WS-TASK-OUT(1:WS-TASK-OUT-LEN) TO WS-TASK-SUM
               MOVE WS-TASK-OUT-LEN TO WS-TASK-SUM-LEN
               EXIT PARAGRAPH
           END-IF
           MOVE WS-JSON-VAL2(1:WS-JSON-VAL2-LEN) TO WS-TI-ST(WS-K)
           MOVE WS-JSON-VAL2-LEN TO WS-TI-ST-LEN(WS-K)
           PERFORM FORMAT-TASK-LIST-MD
           MOVE SPACES TO WS-TASK-SUM
           MOVE 1 TO WS-TASK-SUM-LEN
           STRING WS-JSON-VAL(1:WS-JSON-VAL-LEN) " "
                  WS-JSON-VAL2(1:WS-JSON-VAL2-LEN)
                  DELIMITED BY SIZE INTO WS-TASK-SUM
                  WITH POINTER WS-TASK-SUM-LEN
           SUBTRACT 1 FROM WS-TASK-SUM-LEN.

      *> =================================================================
      *> TOOL PERMISSIONS
      *> =================================================================
       CHECK-TOOL-ALLOWED.
           MOVE 0 TO WS-TOOL-ALLOWED
           EVALUATE TRUE
             WHEN WS-FR-AGENT-LEN(WS-DEPTH) = 5
                  AND WS-FR-AGENT(WS-DEPTH)(1:5) = "coder"
               IF (WS-CALL-NAME-LEN = 4 AND WS-CALL-NAME(1:4) = "bash")
               OR (WS-CALL-NAME-LEN = 4 AND WS-CALL-NAME(1:4) = "read")
               OR (WS-CALL-NAME-LEN = 5 AND WS-CALL-NAME(1:5) = "write")
               OR (WS-CALL-NAME-LEN = 4 AND WS-CALL-NAME(1:4) = "grep")
               OR (WS-CALL-NAME-LEN = 11
                   AND WS-CALL-NAME(1:11) = "task_create")
               OR (WS-CALL-NAME-LEN = 9
                   AND WS-CALL-NAME(1:9) = "task_list")
               OR (WS-CALL-NAME-LEN = 11
                   AND WS-CALL-NAME(1:11) = "task_update")
               OR (WS-CALL-NAME-LEN = 12
                   AND WS-CALL-NAME(1:12) = "read_history")
               OR (WS-CALL-NAME-LEN = 8
                   AND WS-CALL-NAME(1:8) = "delegate")
                   MOVE 1 TO WS-TOOL-ALLOWED
               END-IF
             WHEN WS-FR-AGENT-LEN(WS-DEPTH) = 7
                  AND WS-FR-AGENT(WS-DEPTH)(1:7) = "planner"
               IF (WS-CALL-NAME-LEN = 4 AND WS-CALL-NAME(1:4) = "read")
               OR (WS-CALL-NAME-LEN = 4 AND WS-CALL-NAME(1:4) = "grep")
               OR (WS-CALL-NAME-LEN = 11
                   AND WS-CALL-NAME(1:11) = "task_create")
               OR (WS-CALL-NAME-LEN = 9
                   AND WS-CALL-NAME(1:9) = "task_list")
               OR (WS-CALL-NAME-LEN = 11
                   AND WS-CALL-NAME(1:11) = "task_update")
               OR (WS-CALL-NAME-LEN = 12
                   AND WS-CALL-NAME(1:12) = "read_history")
               OR (WS-CALL-NAME-LEN = 8
                   AND WS-CALL-NAME(1:8) = "delegate")
                   MOVE 1 TO WS-TOOL-ALLOWED
               END-IF
             WHEN WS-FR-AGENT-LEN(WS-DEPTH) = 8
                  AND WS-FR-AGENT(WS-DEPTH)(1:8) = "explorer"
               IF (WS-CALL-NAME-LEN = 4 AND WS-CALL-NAME(1:4) = "read")
               OR (WS-CALL-NAME-LEN = 4 AND WS-CALL-NAME(1:4) = "grep")
               OR (WS-CALL-NAME-LEN = 12
                   AND WS-CALL-NAME(1:12) = "read_history")
                   MOVE 1 TO WS-TOOL-ALLOWED
               END-IF
           END-EVALUATE.

      *> =================================================================
      *> AGENT LOOP (ITERATIVE STACK OVER WS-DEPTH 1..4)
      *> =================================================================
       START-ROOT-TURN.
           MOVE WS-ROOT-AGENT TO WS-CFG-AGENT
           MOVE WS-ROOT-AGENT-LEN TO WS-CFG-AGENT-LEN
           PERFORM RESOLVE-AGENT-CFG
           PERFORM CHECK-CFG-READY
           IF WS-CFG-ERR-LEN > 0
               MOVE WS-CFG-ERR(1:WS-CFG-ERR-LEN) TO WS-LINE-BUF
               MOVE WS-CFG-ERR-LEN TO WS-LINE-LEN
               PERFORM PRINT-ERROR-LINE
               MOVE 3 TO WS-FR-STATUS(1)
               EXIT PARAGRAPH
           END-IF
           IF WS-IS-TTY = 1
               CALL "ta_term_cooked_turn"
           END-IF
           CALL "ta_sigint_clear"
           PERFORM GENERATE-ULID
           CALL "ta_sess_log_user" USING
                BY REFERENCE WS-ULID-OUT BY VALUE 26
                BY REFERENCE WS-ROOT-AGENT BY VALUE WS-ROOT-AGENT-LEN
                BY REFERENCE WS-INP-BUF BY VALUE WS-INP-LEN

           MOVE 1 TO WS-DEPTH
           MOVE WS-ROOT-AGENT TO WS-FR-AGENT(1)
           MOVE WS-ROOT-AGENT-LEN TO WS-FR-AGENT-LEN(1)
           MOVE 0 TO WS-FR-STATE(1)
           MOVE 0 TO WS-FR-ROUND(1)
           MOVE 0 TO WS-FR-CALL-CNT(1)
           MOVE 0 TO WS-FR-CALL-IDX(1)
           MOVE 0 TO WS-FR-OUT-LEN(1)
           MOVE 0 TO WS-FR-OUT-CHARS(1)
           MOVE 0 TO WS-FR-STATUS(1)
           MOVE 0 TO WS-FR-ERR-LEN(1)

           PERFORM RUN-AGENT-STACK.

       RUN-AGENT-STACK.
           PERFORM UNTIL WS-DEPTH <= 0
               EVALUATE WS-FR-STATE(WS-DEPTH)
                 WHEN 0
                   PERFORM AGENT-STEP-STREAM
                 WHEN 1
                   PERFORM AGENT-STEP-TOOL
                 WHEN 2
                   PERFORM AGENT-STEP-DELEGATE-DONE
                 WHEN OTHER
                   SUBTRACT 1 FROM WS-DEPTH
               END-EVALUATE
           END-PERFORM.

       AGENT-STEP-STREAM.
           IF WS-FR-ROUND(WS-DEPTH) >= 50
               MOVE 1 TO WS-FR-STATUS(WS-DEPTH)
               MOVE "maximum tool round-trips (50) exceeded"
                 TO WS-FR-ERR(WS-DEPTH)
               MOVE 38 TO WS-FR-ERR-LEN(WS-DEPTH)
               IF WS-DEPTH = 1
                   MOVE WS-FR-ERR(1)(1:38) TO WS-LINE-BUF
                   MOVE 38 TO WS-LINE-LEN
                   PERFORM PRINT-ERROR-LINE
               END-IF
               SUBTRACT 1 FROM WS-DEPTH
               EXIT PARAGRAPH
           END-IF
           ADD 1 TO WS-FR-ROUND(WS-DEPTH)

           MOVE WS-FR-AGENT(WS-DEPTH) TO WS-CFG-AGENT
           MOVE WS-FR-AGENT-LEN(WS-DEPTH) TO WS-CFG-AGENT-LEN
           PERFORM RESOLVE-AGENT-CFG
           PERFORM CHECK-CFG-READY
           IF WS-CFG-ERR-LEN > 0
               MOVE 1 TO WS-FR-STATUS(WS-DEPTH)
               MOVE WS-CFG-ERR(1:WS-CFG-ERR-LEN)
                 TO WS-FR-ERR(WS-DEPTH)
               MOVE WS-CFG-ERR-LEN TO WS-FR-ERR-LEN(WS-DEPTH)
               IF WS-DEPTH = 1
                   MOVE WS-CFG-ERR(1:WS-CFG-ERR-LEN) TO WS-LINE-BUF
                   MOVE WS-CFG-ERR-LEN TO WS-LINE-LEN
                   PERFORM PRINT-ERROR-LINE
               END-IF
               SUBTRACT 1 FROM WS-DEPTH
               EXIT PARAGRAPH
           END-IF

           PERFORM BUILD-SYSTEM-PROMPT

           CALL "ta_provider_stream" USING
                BY VALUE WS-CFG-IS-ANTH
                BY REFERENCE WS-CFG-AGENT BY VALUE WS-CFG-AGENT-LEN
                BY REFERENCE WS-CFG-MODEL BY VALUE WS-CFG-MODEL-LEN
                BY REFERENCE WS-CFG-BASE BY VALUE WS-CFG-BASE-LEN
                BY REFERENCE WS-CFG-KEY BY VALUE WS-CFG-KEY-LEN
                BY REFERENCE WS-CFG-REAS BY VALUE WS-CFG-REAS-LEN
                BY REFERENCE WS-SYS-PROMPT BY VALUE WS-SYS-PROMPT-LEN
                BY REFERENCE WS-CFG-CTX-WIN
                BY REFERENCE WS-CFG-IDLE-S
                RETURNING WS-ST-STATUS

           IF WS-ST-STATUS = 2
               PERFORM GENERATE-ULID
               CALL "ta_sess_log_stream_asst" USING
                    BY REFERENCE WS-ULID-OUT BY VALUE 26
                    BY REFERENCE WS-CFG-AGENT BY VALUE WS-CFG-AGENT-LEN
                    BY VALUE 1
               IF WS-DEPTH = 1
                   PERFORM PRINT-CANCELLED-LINE
               END-IF
               MOVE 2 TO WS-FR-STATUS(WS-DEPTH)
               SUBTRACT 1 FROM WS-DEPTH
               EXIT PARAGRAPH
           END-IF

           IF WS-ST-STATUS NOT = 0
               CALL "ta_stream_get_err" USING BY REFERENCE WS-ST-ERR
                    BY VALUE 1024 RETURNING WS-ST-ERR-LEN
               MOVE 1 TO WS-FR-STATUS(WS-DEPTH)
               MOVE WS-ST-ERR(1:WS-ST-ERR-LEN) TO WS-FR-ERR(WS-DEPTH)
               MOVE WS-ST-ERR-LEN TO WS-FR-ERR-LEN(WS-DEPTH)
               IF WS-DEPTH = 1
                   MOVE WS-ST-ERR(1:WS-ST-ERR-LEN) TO WS-LINE-BUF
                   MOVE WS-ST-ERR-LEN TO WS-LINE-LEN
                   PERFORM PRINT-ERROR-LINE
               END-IF
               SUBTRACT 1 FROM WS-DEPTH
               EXIT PARAGRAPH
           END-IF

           PERFORM GENERATE-ULID
           CALL "ta_sess_log_stream_asst" USING
                BY REFERENCE WS-ULID-OUT BY VALUE 26
                BY REFERENCE WS-CFG-AGENT BY VALUE WS-CFG-AGENT-LEN
                BY VALUE 0

           CALL "ta_stream_get_text" USING BY REFERENCE WS-ST-TEXT
                BY VALUE 16384 RETURNING WS-ST-TEXT-LEN
           CALL "ta_stream_get_text_chars" RETURNING WS-ST-CHARS
           MOVE WS-ST-TEXT(1:WS-ST-TEXT-LEN)
             TO WS-FR-OUT-TEXT(WS-DEPTH)
           MOVE WS-ST-TEXT-LEN TO WS-FR-OUT-LEN(WS-DEPTH)
           MOVE WS-ST-CHARS TO WS-FR-OUT-CHARS(WS-DEPTH)

           CALL "ta_stream_get_call_cnt" RETURNING WS-ST-CCNT
           IF WS-ST-CCNT <= 0
               MOVE 0 TO WS-FR-STATUS(WS-DEPTH)
               SUBTRACT 1 FROM WS-DEPTH
               EXIT PARAGRAPH
           END-IF

           IF WS-ST-CCNT > 32
               MOVE 32 TO WS-ST-CCNT
           END-IF
           MOVE WS-ST-CCNT TO WS-FR-CALL-CNT(WS-DEPTH)
           MOVE 0 TO WS-FR-CALL-IDX(WS-DEPTH)
           PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > WS-ST-CCNT
               COMPUTE WS-J = WS-I - 1
               CALL "ta_stream_get_call" USING
                    BY VALUE WS-J
                    BY REFERENCE WS-CALL-ID BY REFERENCE WS-CALL-ID-LEN
                    BY REFERENCE WS-CALL-NAME
                    BY REFERENCE WS-CALL-NAME-LEN
                    BY REFERENCE WS-CALL-ARGS
                    BY REFERENCE WS-CALL-ARGS-LEN
               MOVE WS-CALL-ID TO WS-FC-ID(WS-DEPTH, WS-I)
               MOVE WS-CALL-ID-LEN TO WS-FC-ID-LEN(WS-DEPTH, WS-I)
               MOVE WS-CALL-NAME TO WS-FC-NAME(WS-DEPTH, WS-I)
               MOVE WS-CALL-NAME-LEN TO WS-FC-NAME-LEN(WS-DEPTH, WS-I)
               MOVE WS-CALL-ARGS TO WS-FC-ARGS(WS-DEPTH, WS-I)
               MOVE WS-CALL-ARGS-LEN TO WS-FC-ARGS-LEN(WS-DEPTH, WS-I)
           END-PERFORM
           MOVE 1 TO WS-FR-STATE(WS-DEPTH).

       AGENT-STEP-TOOL.
           ADD 1 TO WS-FR-CALL-IDX(WS-DEPTH)
           MOVE WS-FR-CALL-IDX(WS-DEPTH) TO WS-I
           IF WS-I > WS-FR-CALL-CNT(WS-DEPTH)
               MOVE 0 TO WS-FR-STATE(WS-DEPTH)
               EXIT PARAGRAPH
           END-IF

           MOVE WS-FC-ID(WS-DEPTH, WS-I) TO WS-CALL-ID
           MOVE WS-FC-ID-LEN(WS-DEPTH, WS-I) TO WS-CALL-ID-LEN
           MOVE WS-FC-NAME(WS-DEPTH, WS-I) TO WS-CALL-NAME
           MOVE WS-FC-NAME-LEN(WS-DEPTH, WS-I) TO WS-CALL-NAME-LEN
           MOVE WS-FC-ARGS(WS-DEPTH, WS-I) TO WS-CALL-ARGS
           MOVE WS-FC-ARGS-LEN(WS-DEPTH, WS-I) TO WS-CALL-ARGS-LEN

           PERFORM GENERATE-ULID
           CALL "ta_sess_log_tool_use" USING
                BY REFERENCE WS-ULID-OUT BY VALUE 26
                BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
                BY REFERENCE WS-CALL-NAME BY VALUE WS-CALL-NAME-LEN
                BY REFERENCE WS-CALL-ARGS BY VALUE WS-CALL-ARGS-LEN

           CALL "ta_format_arg_sum" USING
                BY REFERENCE WS-CALL-NAME BY VALUE WS-CALL-NAME-LEN
                BY REFERENCE WS-CALL-ARGS BY VALUE WS-CALL-ARGS-LEN
                BY REFERENCE WS-ARG-SUM BY VALUE 256
                RETURNING WS-ARG-SUM-LEN

           PERFORM CHECK-TOOL-ALLOWED
           IF WS-TOOL-ALLOWED = 0
               PERFORM PRINT-TOOL-CALL
               MOVE SPACES TO WS-TASK-OUT
               MOVE 1 TO WS-TASK-OUT-LEN
               STRING "tool '" WS-CALL-NAME(1:WS-CALL-NAME-LEN)
                      "' is not permitted for agent '"
                      WS-FR-AGENT(WS-DEPTH)(1:WS-FR-AGENT-LEN(WS-DEPTH))
                      "'"
                      DELIMITED BY SIZE INTO WS-TASK-OUT
                      WITH POINTER WS-TASK-OUT-LEN
               SUBTRACT 1 FROM WS-TASK-OUT-LEN
               MOVE 1 TO WS-TOOL-IS-ERR
               MOVE "error: not permitted" TO WS-TOOL-SUM
               MOVE 20 TO WS-TOOL-SUM-LEN
               PERFORM PRINT-TOOL-RESULT
               PERFORM GENERATE-ULID
               CALL "ta_sess_log_tool_result" USING
                    BY REFERENCE WS-ULID-OUT BY VALUE 26
                    BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                    BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                    BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
                    BY REFERENCE WS-TASK-OUT BY VALUE WS-TASK-OUT-LEN
                    BY VALUE 1 BY VALUE 0 BY VALUE WS-TASK-OUT-LEN
               EXIT PARAGRAPH
           END-IF

      *>    Delegate tool
           IF WS-CALL-NAME-LEN = 8 AND WS-CALL-NAME(1:8) = "delegate"
               PERFORM DISPATCH-DELEGATE
               EXIT PARAGRAPH
           END-IF

           PERFORM PRINT-TOOL-CALL

      *>    COBOL-owned task tools
           IF (WS-CALL-NAME-LEN = 11
               AND WS-CALL-NAME(1:11) = "task_create")
           OR (WS-CALL-NAME-LEN = 9
               AND WS-CALL-NAME(1:9) = "task_list")
           OR (WS-CALL-NAME-LEN = 11
               AND WS-CALL-NAME(1:11) = "task_update")
               EVALUATE TRUE
                 WHEN WS-CALL-NAME-LEN = 11
                      AND WS-CALL-NAME(1:11) = "task_create"
                   PERFORM EXEC-TASK-CREATE
                 WHEN WS-CALL-NAME-LEN = 9
                      AND WS-CALL-NAME(1:9) = "task_list"
                   PERFORM EXEC-TASK-LIST
                 WHEN OTHER
                   PERFORM EXEC-TASK-UPDATE
               END-EVALUATE
               MOVE WS-TASK-ERR TO WS-TOOL-IS-ERR
               MOVE WS-TASK-SUM(1:WS-TASK-SUM-LEN) TO WS-TOOL-SUM
               MOVE WS-TASK-SUM-LEN TO WS-TOOL-SUM-LEN
               PERFORM PRINT-TOOL-RESULT
               PERFORM GENERATE-ULID
               CALL "ta_sess_log_tool_result" USING
                    BY REFERENCE WS-ULID-OUT BY VALUE 26
                    BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                    BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                    BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
                    BY REFERENCE WS-TASK-OUT BY VALUE WS-TASK-OUT-LEN
                    BY VALUE WS-TASK-ERR BY VALUE 0
                    BY VALUE WS-TASK-OUT-LEN
               EXIT PARAGRAPH
           END-IF

      *>    POSIX tools (bash, read, write, grep, read_history)
           CALL "ta_exec_tool" USING
                BY REFERENCE WS-CALL-NAME BY VALUE WS-CALL-NAME-LEN
                BY REFERENCE WS-CALL-ARGS BY VALUE WS-CALL-ARGS-LEN
           CALL "ta_tool_get_result" USING
                BY REFERENCE WS-TOOL-IS-ERR
                BY REFERENCE WS-TOOL-TRUNC
                BY REFERENCE WS-TOOL-ORIG
                BY REFERENCE WS-TOOL-CANC
                BY REFERENCE WS-TOOL-HINT BY REFERENCE WS-TOOL-HINT-LEN
                BY REFERENCE WS-TOOL-SUM BY REFERENCE WS-TOOL-SUM-LEN
                BY REFERENCE WS-CALL-NAME BY VALUE WS-CALL-NAME-LEN
           PERFORM PRINT-TOOL-RESULT
           PERFORM GENERATE-ULID
           CALL "ta_sess_log_last_tool_result" USING
                BY REFERENCE WS-ULID-OUT BY VALUE 26
                BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
           IF WS-TOOL-CANC = 1
               IF WS-DEPTH = 1
                   PERFORM PRINT-CANCELLED-LINE
               END-IF
               MOVE 2 TO WS-FR-STATUS(WS-DEPTH)
               SUBTRACT 1 FROM WS-DEPTH
           END-IF.

       DISPATCH-DELEGATE.
           MOVE "agent" TO WS-JSON-KEY
           MOVE 5 TO WS-JSON-KEY-LEN
           CALL "ta_json_get_str" USING
                BY REFERENCE WS-CALL-ARGS BY VALUE WS-CALL-ARGS-LEN
                BY REFERENCE WS-JSON-KEY BY VALUE WS-JSON-KEY-LEN
                BY REFERENCE WS-DEL-TARGET BY VALUE 64
                RETURNING WS-DEL-TARGET-LEN
           MOVE "brief" TO WS-JSON-KEY
           MOVE 5 TO WS-JSON-KEY-LEN
           CALL "ta_json_get_str" USING
                BY REFERENCE WS-CALL-ARGS BY VALUE WS-CALL-ARGS-LEN
                BY REFERENCE WS-JSON-KEY BY VALUE WS-JSON-KEY-LEN
                BY REFERENCE WS-DEL-BRIEF BY VALUE 8192
                RETURNING WS-DEL-BRIEF-LEN

           PERFORM PRINT-DELEGATE-START

           IF NOT ((WS-DEL-TARGET-LEN = 5
                    AND WS-DEL-TARGET(1:5) = "coder")
               OR (WS-DEL-TARGET-LEN = 7
                   AND WS-DEL-TARGET(1:7) = "planner")
               OR (WS-DEL-TARGET-LEN = 8
                   AND WS-DEL-TARGET(1:8) = "explorer"))
               MOVE 1 TO WS-DEL-IS-ERR
               MOVE "error: unknown target agent" TO WS-DEL-SUMMARY
               MOVE 27 TO WS-DEL-SUMMARY-LEN
               PERFORM PRINT-DELEGATE-END
               PERFORM GENERATE-ULID
               CALL "ta_sess_log_tool_result" USING
                    BY REFERENCE WS-ULID-OUT BY VALUE 26
                    BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                    BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                    BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
                    BY REFERENCE WS-DEL-SUMMARY
                    BY VALUE WS-DEL-SUMMARY-LEN
                    BY VALUE 1 BY VALUE 0 BY VALUE WS-DEL-SUMMARY-LEN
               EXIT PARAGRAPH
           END-IF

           IF WS-DEL-TARGET-LEN = WS-FR-AGENT-LEN(WS-DEPTH)
              AND WS-DEL-TARGET(1:WS-DEL-TARGET-LEN) =
                  WS-FR-AGENT(WS-DEPTH)(1:WS-FR-AGENT-LEN(WS-DEPTH))
               MOVE 1 TO WS-DEL-IS-ERR
               MOVE "error: cannot delegate to self" TO WS-DEL-SUMMARY
               MOVE 30 TO WS-DEL-SUMMARY-LEN
               PERFORM PRINT-DELEGATE-END
               PERFORM GENERATE-ULID
               CALL "ta_sess_log_tool_result" USING
                    BY REFERENCE WS-ULID-OUT BY VALUE 26
                    BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                    BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                    BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
                    BY REFERENCE WS-DEL-SUMMARY
                    BY VALUE WS-DEL-SUMMARY-LEN
                    BY VALUE 1 BY VALUE 0 BY VALUE WS-DEL-SUMMARY-LEN
               EXIT PARAGRAPH
           END-IF

           IF WS-DEL-BRIEF-LEN = 0
               MOVE 1 TO WS-DEL-IS-ERR
               MOVE "error: brief is required" TO WS-DEL-SUMMARY
               MOVE 24 TO WS-DEL-SUMMARY-LEN
               PERFORM PRINT-DELEGATE-END
               PERFORM GENERATE-ULID
               CALL "ta_sess_log_tool_result" USING
                    BY REFERENCE WS-ULID-OUT BY VALUE 26
                    BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                    BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                    BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
                    BY REFERENCE WS-DEL-SUMMARY
                    BY VALUE WS-DEL-SUMMARY-LEN
                    BY VALUE 1 BY VALUE 0 BY VALUE WS-DEL-SUMMARY-LEN
               EXIT PARAGRAPH
           END-IF

           IF WS-DEPTH >= 4
               MOVE 1 TO WS-DEL-IS-ERR
               MOVE "error: max delegation depth exceeded"
                 TO WS-DEL-SUMMARY
               MOVE 36 TO WS-DEL-SUMMARY-LEN
               PERFORM PRINT-DELEGATE-END
               PERFORM GENERATE-ULID
               CALL "ta_sess_log_tool_result" USING
                    BY REFERENCE WS-ULID-OUT BY VALUE 26
                    BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                    BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                    BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
                    BY REFERENCE WS-DEL-SUMMARY
                    BY VALUE WS-DEL-SUMMARY-LEN
                    BY VALUE 1 BY VALUE 0 BY VALUE WS-DEL-SUMMARY-LEN
               EXIT PARAGRAPH
           END-IF

           PERFORM GENERATE-ULID
           CALL "ta_sess_log_delegate_start" USING
                BY REFERENCE WS-ULID-OUT BY VALUE 26
                BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                BY REFERENCE WS-DEL-TARGET BY VALUE WS-DEL-TARGET-LEN
                BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
                BY REFERENCE WS-DEL-BRIEF BY VALUE WS-DEL-BRIEF-LEN

           PERFORM GENERATE-ULID
           CALL "ta_sess_log_user" USING
                BY REFERENCE WS-ULID-OUT BY VALUE 26
                BY REFERENCE WS-DEL-TARGET BY VALUE WS-DEL-TARGET-LEN
                BY REFERENCE WS-DEL-BRIEF BY VALUE WS-DEL-BRIEF-LEN

           MOVE WS-CALL-ID TO WS-FR-DEL-CID(WS-DEPTH)
           MOVE WS-CALL-ID-LEN TO WS-FR-DEL-CID-LEN(WS-DEPTH)
           MOVE WS-DEL-TARGET(1:WS-DEL-TARGET-LEN)
             TO WS-FR-DEL-TGT(WS-DEPTH)
           MOVE WS-DEL-TARGET-LEN TO WS-FR-DEL-TGT-LEN(WS-DEPTH)
           MOVE 2 TO WS-FR-STATE(WS-DEPTH)

           ADD 1 TO WS-DEPTH
           MOVE WS-DEL-TARGET(1:WS-DEL-TARGET-LEN)
             TO WS-FR-AGENT(WS-DEPTH)
           MOVE WS-DEL-TARGET-LEN TO WS-FR-AGENT-LEN(WS-DEPTH)
           MOVE 0 TO WS-FR-STATE(WS-DEPTH)
           MOVE 0 TO WS-FR-ROUND(WS-DEPTH)
           MOVE 0 TO WS-FR-CALL-CNT(WS-DEPTH)
           MOVE 0 TO WS-FR-CALL-IDX(WS-DEPTH)
           MOVE 0 TO WS-FR-OUT-LEN(WS-DEPTH)
           MOVE 0 TO WS-FR-OUT-CHARS(WS-DEPTH)
           MOVE 0 TO WS-FR-STATUS(WS-DEPTH)
           MOVE 0 TO WS-FR-ERR-LEN(WS-DEPTH).

       AGENT-STEP-DELEGATE-DONE.
           COMPUTE WS-CHILD-D = WS-DEPTH + 1
           MOVE WS-FR-DEL-CID(WS-DEPTH) TO WS-CALL-ID
           MOVE WS-FR-DEL-CID-LEN(WS-DEPTH) TO WS-CALL-ID-LEN
           MOVE WS-FR-DEL-TGT(WS-DEPTH) TO WS-DEL-TARGET
           MOVE WS-FR-DEL-TGT-LEN(WS-DEPTH) TO WS-DEL-TARGET-LEN

           EVALUATE WS-FR-STATUS(WS-CHILD-D)
             WHEN 0
               MOVE "ok" TO WS-DEL-STATUS-STR
               MOVE 2 TO WS-DEL-STATUS-LEN
               MOVE 0 TO WS-DEL-IS-ERR
               MOVE WS-FR-OUT-TEXT(WS-CHILD-D) TO WS-DEL-RES-TXT
               MOVE WS-FR-OUT-LEN(WS-CHILD-D) TO WS-DEL-RES-LEN
               MOVE WS-FR-OUT-CHARS(WS-CHILD-D) TO WS-FMT-NUM-STR
               PERFORM TRIM-FMT-NUM
               MOVE SPACES TO WS-DEL-SUMMARY
               MOVE 1 TO WS-DEL-SUMMARY-LEN
               STRING WS-FMT-TRIM(1:WS-FMT-TRIM-LEN) " chars"
                      DELIMITED BY SIZE INTO WS-DEL-SUMMARY
                      WITH POINTER WS-DEL-SUMMARY-LEN
               SUBTRACT 1 FROM WS-DEL-SUMMARY-LEN
             WHEN 2
               MOVE "cancelled" TO WS-DEL-STATUS-STR
               MOVE 9 TO WS-DEL-STATUS-LEN
               MOVE 1 TO WS-DEL-IS-ERR
               MOVE "cancelled" TO WS-DEL-RES-TXT
               MOVE 9 TO WS-DEL-RES-LEN
               MOVE "cancelled" TO WS-DEL-SUMMARY
               MOVE 9 TO WS-DEL-SUMMARY-LEN
             WHEN OTHER
               MOVE "error" TO WS-DEL-STATUS-STR
               MOVE 5 TO WS-DEL-STATUS-LEN
               MOVE 1 TO WS-DEL-IS-ERR
               MOVE WS-FR-ERR(WS-CHILD-D) TO WS-DEL-RES-TXT
               MOVE WS-FR-ERR-LEN(WS-CHILD-D) TO WS-DEL-RES-LEN
               MOVE SPACES TO WS-DEL-SUMMARY
               MOVE 1 TO WS-DEL-SUMMARY-LEN
               STRING "error: "
                      WS-DEL-RES-TXT(1:WS-DEL-RES-LEN)
                      DELIMITED BY SIZE INTO WS-DEL-SUMMARY
                      WITH POINTER WS-DEL-SUMMARY-LEN
               SUBTRACT 1 FROM WS-DEL-SUMMARY-LEN
           END-EVALUATE

           PERFORM GENERATE-ULID
           CALL "ta_sess_log_delegate_end" USING
                BY REFERENCE WS-ULID-OUT BY VALUE 26
                BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                BY REFERENCE WS-DEL-TARGET BY VALUE WS-DEL-TARGET-LEN
                BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
                BY REFERENCE WS-DEL-STATUS-STR
                BY VALUE WS-DEL-STATUS-LEN

           PERFORM PRINT-DELEGATE-END

           PERFORM GENERATE-ULID
           CALL "ta_sess_log_tool_result" USING
                BY REFERENCE WS-ULID-OUT BY VALUE 26
                BY REFERENCE WS-FR-AGENT(WS-DEPTH)
                BY VALUE WS-FR-AGENT-LEN(WS-DEPTH)
                BY REFERENCE WS-CALL-ID BY VALUE WS-CALL-ID-LEN
                BY REFERENCE WS-DEL-RES-TXT BY VALUE WS-DEL-RES-LEN
                BY VALUE WS-DEL-IS-ERR BY VALUE 0
                BY VALUE WS-DEL-RES-LEN

           IF WS-FR-STATUS(WS-CHILD-D) = 2
               IF WS-DEPTH = 1
                   PERFORM PRINT-CANCELLED-LINE
               END-IF
               MOVE 2 TO WS-FR-STATUS(WS-DEPTH)
               SUBTRACT 1 FROM WS-DEPTH
           ELSE
               MOVE 1 TO WS-FR-STATE(WS-DEPTH)
           END-IF.

      *> =================================================================
      *> --debug-prompt & --prompt MODES
      *> =================================================================
       DO-DEBUG-PROMPT.
           MOVE WS-ARG-AGENT TO WS-CFG-AGENT
           MOVE WS-ARG-AGENT-LEN TO WS-CFG-AGENT-LEN
           PERFORM RESOLVE-AGENT-CFG
           PERFORM CHECK-CFG-READY
           IF WS-CFG-ERR-LEN > 0
               MOVE WS-CFG-ERR(1:WS-CFG-ERR-LEN) TO WS-LINE-BUF
               MOVE WS-CFG-ERR-LEN TO WS-LINE-LEN
               PERFORM PRINT-ERROR-LINE
               MOVE 2 TO WS-EXIT-CODE
               EXIT PARAGRAPH
           END-IF
           PERFORM BUILD-SYSTEM-PROMPT
           CALL "ta_provider_debug" USING
                BY VALUE WS-CFG-IS-ANTH
                BY REFERENCE WS-CFG-AGENT BY VALUE WS-CFG-AGENT-LEN
                BY REFERENCE WS-CFG-MODEL BY VALUE WS-CFG-MODEL-LEN
                BY REFERENCE WS-CFG-BASE BY VALUE WS-CFG-BASE-LEN
                BY REFERENCE WS-CFG-KEY BY VALUE WS-CFG-KEY-LEN
                BY REFERENCE WS-CFG-REAS BY VALUE WS-CFG-REAS-LEN
                BY REFERENCE WS-SYS-PROMPT BY VALUE WS-SYS-PROMPT-LEN
                BY REFERENCE WS-ARG-DEBUG BY VALUE WS-ARG-DEBUG-LEN
                RETURNING WS-RC
           IF WS-RC = 1
               MOVE 0 TO WS-EXIT-CODE
           ELSE
               MOVE 1 TO WS-EXIT-CODE
           END-IF.

       DO-SINGLE-PROMPT.
           MOVE WS-ARG-PROMPT TO WS-INP-BUF
           MOVE WS-ARG-PROMPT-LEN TO WS-INP-LEN
           PERFORM START-ROOT-TURN
           PERFORM PRINT-SESSION-FOOTER
           EVALUATE WS-FR-STATUS(1)
             WHEN 0
               MOVE 0 TO WS-EXIT-CODE
             WHEN 3
               MOVE 2 TO WS-EXIT-CODE
             WHEN OTHER
               MOVE 1 TO WS-EXIT-CODE
           END-EVALUATE.

       PRINT-SESSION-FOOTER.
           CALL "ta_sess_was_created" RETURNING WS-RC
           IF WS-RC = 1 AND WS-SESS-PATH-LEN > 0
               MOVE SPACES TO WS-LINE-BUF
               MOVE 1 TO WS-LINE-LEN
               STRING "session: "
                      WS-SESS-PATH(1:WS-SESS-PATH-LEN)
                      DELIMITED BY SIZE INTO WS-LINE-BUF
                      WITH POINTER WS-LINE-LEN
               SUBTRACT 1 FROM WS-LINE-LEN
               PERFORM WRITE-STDERR-LN
           END-IF.

      *> =================================================================
      *> INTERACTIVE REPL & SLASH COMMANDS
      *> =================================================================
       RUN-REPL.
           IF WS-HAS-RESUME = 1
               CALL "ta_replay_transcript" USING
                    BY REFERENCE WS-ROOT-AGENT
                    BY VALUE WS-ROOT-AGENT-LEN
                    BY VALUE WS-USE-COLOR
           END-IF
           PERFORM PRINT-STATUS-LINE
           MOVE 0 TO WS-REPL-DONE
           PERFORM UNTIL WS-REPL-DONE = 1
               IF WS-IS-TTY = 1
                   PERFORM READ-LINE-TTY
               ELSE
                   PERFORM READ-LINE-PLAIN
               END-IF
               IF WS-ED-STATUS = 1
                   MOVE 1 TO WS-REPL-DONE
                   EXIT PERFORM
               END-IF
               IF WS-ED-STATUS = 2
                   EXIT PERFORM CYCLE
               END-IF
               MOVE WS-ED-RESULT(1:WS-ED-RESULT-LEN) TO WS-INP-BUF
               MOVE WS-ED-RESULT-LEN TO WS-INP-LEN
               PERFORM TRIM-INP-BUF
               IF WS-INP-LEN = 0
                   EXIT PERFORM CYCLE
               END-IF
               PERFORM PUSH-HISTORY
               IF WS-INP-BUF(1:1) = "/"
                   PERFORM HANDLE-SLASH-CMD
               ELSE
                   PERFORM START-ROOT-TURN
                   PERFORM PRINT-STATUS-LINE
               END-IF
           END-PERFORM.

       TRIM-INP-BUF.
           MOVE 1 TO WS-TRIM-START
           PERFORM UNTIL WS-TRIM-START > WS-INP-LEN
                      OR (WS-INP-BUF(WS-TRIM-START:1) NOT = SPACE
                          AND WS-INP-BUF(WS-TRIM-START:1) NOT = WS-TAB
                          AND WS-INP-BUF(WS-TRIM-START:1) NOT = WS-CR
                          AND WS-INP-BUF(WS-TRIM-START:1) NOT = WS-NL)
               ADD 1 TO WS-TRIM-START
           END-PERFORM
           MOVE WS-INP-LEN TO WS-TRIM-END
           PERFORM UNTIL WS-TRIM-END < WS-TRIM-START
                      OR (WS-INP-BUF(WS-TRIM-END:1) NOT = SPACE
                          AND WS-INP-BUF(WS-TRIM-END:1) NOT = WS-TAB
                          AND WS-INP-BUF(WS-TRIM-END:1) NOT = WS-CR
                          AND WS-INP-BUF(WS-TRIM-END:1) NOT = WS-NL)
               SUBTRACT 1 FROM WS-TRIM-END
           END-PERFORM
           IF WS-TRIM-START > WS-TRIM-END
               MOVE 0 TO WS-INP-LEN
           ELSE
               COMPUTE WS-INP-LEN = WS-TRIM-END - WS-TRIM-START + 1
               IF WS-TRIM-START > 1
                   MOVE WS-INP-BUF(WS-TRIM-START:WS-INP-LEN)
                     TO WS-INP-BUF(1:WS-INP-LEN)
               END-IF
           END-IF.

       HANDLE-SLASH-CMD.
           EVALUATE TRUE
             WHEN (WS-INP-LEN = 5 AND WS-INP-BUF(1:5) = "/exit")
               OR (WS-INP-LEN = 5 AND WS-INP-BUF(1:5) = "/quit")
               MOVE 1 TO WS-REPL-DONE
             WHEN WS-INP-LEN = 5 AND WS-INP-BUF(1:5) = "/help"
               MOVE SPACES TO WS-OUT-BUF
               MOVE 1 TO WS-OUT-LEN
               STRING "/help" WS-NL
                      "/exit" WS-NL
                      "/quit" WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
               SUBTRACT 1 FROM WS-OUT-LEN
               CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                    BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                    RETURNING WS-DUMMY
             WHEN OTHER
               MOVE SPACES TO WS-OUT-BUF
               MOVE 1 TO WS-OUT-LEN
               STRING "unknown command: "
                      WS-INP-BUF(1:WS-INP-LEN)
                      "  (try /help)" WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
               SUBTRACT 1 FROM WS-OUT-LEN
               CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                    BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                    RETURNING WS-DUMMY
           END-EVALUATE.

       PUSH-HISTORY.
           IF WS-HIST-CNT > 0
               IF WS-HIST-LEN(WS-HIST-CNT) = WS-INP-LEN
                  AND WS-HIST-TXT(WS-HIST-CNT)(1:WS-INP-LEN) =
                      WS-INP-BUF(1:WS-INP-LEN)
                   EXIT PARAGRAPH
               END-IF
           END-IF
           IF WS-HIST-CNT >= 200
               PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I >= 200
                   MOVE WS-HIST-ENTRY(WS-I + 1) TO WS-HIST-ENTRY(WS-I)
               END-PERFORM
               MOVE 199 TO WS-HIST-CNT
           END-IF
           ADD 1 TO WS-HIST-CNT
           MOVE WS-INP-LEN TO WS-K
           IF WS-K > 4096
               MOVE 4096 TO WS-K
           END-IF
           MOVE WS-INP-BUF(1:WS-K) TO WS-HIST-TXT(WS-HIST-CNT)
           MOVE WS-K TO WS-HIST-LEN(WS-HIST-CNT).

      *> =================================================================
      *> NON-TTY PLAIN LINE READER
      *> =================================================================
       READ-LINE-PLAIN.
           MOVE 0 TO WS-ED-RESULT-LEN
           MOVE 0 TO WS-ED-STATUS
           PERFORM FOREVER
               CALL "ta_read_byte_timeout" USING BY VALUE -1
                    RETURNING WS-ED-B
               IF WS-ED-B < 0
                   IF WS-ED-RESULT-LEN = 0
                       MOVE 1 TO WS-ED-STATUS
                   END-IF
                   EXIT PERFORM
               END-IF
               IF WS-ED-B = 10
                   EXIT PERFORM
               END-IF
               IF WS-ED-B NOT = 13 AND WS-ED-RESULT-LEN < 16384
                   ADD 1 TO WS-ED-RESULT-LEN
                   MOVE FUNCTION CHAR(WS-ED-B + 1)
                     TO WS-ED-RESULT(WS-ED-RESULT-LEN:1)
               END-IF
           END-PERFORM.

      *> =================================================================
      *> INTERACTIVE ONE-LINE UTF-8 PROMPT EDITOR (PURE COBOL)
      *> =================================================================
       READ-LINE-TTY.
           MOVE 0 TO WS-ED-LEN
           MOVE 0 TO WS-ED-POS
           MOVE 0 TO WS-ED-STATUS
           MOVE 0 TO WS-ED-RESULT-LEN
           MOVE 0 TO WS-ED-IN-PASTE
           MOVE 0 TO WS-ED-PREV-CR
           MOVE 0 TO WS-ED-DONE
           MOVE WS-HIST-CNT TO WS-HIST-IDX
           MOVE 0 TO WS-HIST-DRAFT-LEN

           CALL "ta_term_raw"
           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           STRING WS-ESC "[?2004h"
                  DELIMITED BY SIZE INTO WS-OUT-BUF
                  WITH POINTER WS-OUT-LEN
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY

           PERFORM ED-REDRAW

           PERFORM UNTIL WS-ED-DONE = 1
               CALL "ta_read_byte_timeout" USING BY VALUE -1
                    RETURNING WS-ED-B
               IF WS-ED-B < 0
                   MOVE 1 TO WS-ED-STATUS
                   MOVE 1 TO WS-ED-DONE
                   EXIT PERFORM
               END-IF

               IF WS-ED-IN-PASTE = 1
                   PERFORM ED-HANDLE-PASTE-BYTE
               ELSE
                   PERFORM ED-HANDLE-NORMAL-BYTE
               END-IF
           END-PERFORM

           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           STRING WS-ESC "[?2004l"
                  DELIMITED BY SIZE INTO WS-OUT-BUF
                  WITH POINTER WS-OUT-LEN
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY
           CALL "ta_term_restore".

       ED-HANDLE-PASTE-BYTE.
           IF WS-ED-B = 27
               MOVE 0 TO WS-ED-PREV-CR
               CALL "ta_read_byte_timeout" USING BY VALUE 50
                    RETURNING WS-ED-B2
               IF WS-ED-B2 = 91
                   PERFORM ED-READ-PASTE-CSI
               END-IF
               EXIT PARAGRAPH
           END-IF
           IF WS-ED-B = 13
               MOVE 1 TO WS-ED-PREV-CR
               MOVE 32 TO WS-ED-CP-IN
               PERFORM ED-INSERT-CP
               EXIT PARAGRAPH
           END-IF
           IF WS-ED-B = 10
               IF WS-ED-PREV-CR = 1
                   MOVE 0 TO WS-ED-PREV-CR
               ELSE
                   MOVE 32 TO WS-ED-CP-IN
                   PERFORM ED-INSERT-CP
               END-IF
               EXIT PARAGRAPH
           END-IF
           MOVE 0 TO WS-ED-PREV-CR
           IF WS-ED-B = 9
               MOVE 32 TO WS-ED-CP-IN
               PERFORM ED-INSERT-CP
               EXIT PARAGRAPH
           END-IF
           IF WS-ED-B >= 32
               PERFORM ED-DECODE-UTF8
               IF WS-ED-CP-IN >= 32
                   PERFORM ED-INSERT-CP
               END-IF
           END-IF.

       ED-READ-PASTE-CSI.
           MOVE SPACES TO WS-ED-ESC-BUF
           MOVE 0 TO WS-ED-ESC-LEN
           PERFORM FOREVER
               CALL "ta_read_byte_timeout" USING BY VALUE 50
                    RETURNING WS-ED-B3
               IF WS-ED-B3 < 0
                   EXIT PERFORM
               END-IF
               IF WS-ED-ESC-LEN < 64
                   ADD 1 TO WS-ED-ESC-LEN
                   MOVE FUNCTION CHAR(WS-ED-B3 + 1)
                     TO WS-ED-ESC-BUF(WS-ED-ESC-LEN:1)
               END-IF
               IF WS-ED-B3 >= 64 AND WS-ED-B3 <= 126
                   EXIT PERFORM
               END-IF
           END-PERFORM
           IF WS-ED-ESC-LEN = 4 AND WS-ED-ESC-BUF(1:4) = "201~"
               MOVE 0 TO WS-ED-IN-PASTE
               MOVE 0 TO WS-ED-PREV-CR
               PERFORM ED-REDRAW
           END-IF.

       ED-HANDLE-NORMAL-BYTE.
           EVALUATE WS-ED-B
             WHEN 13
             WHEN 10
               PERFORM ED-ENCODE-TO-UTF8
               MOVE SPACES TO WS-OUT-BUF
               MOVE 1 TO WS-OUT-LEN
               IF WS-USE-COLOR = 1
                   STRING WS-CR WS-ESC "[2K" WS-ESC "[1m>"
                          WS-ESC "[0m "
                          DELIMITED BY SIZE INTO WS-OUT-BUF
                          WITH POINTER WS-OUT-LEN
               ELSE
                   STRING WS-CR WS-ESC "[2K> "
                          DELIMITED BY SIZE INTO WS-OUT-BUF
                          WITH POINTER WS-OUT-LEN
               END-IF
               IF WS-ED-UTF8-LEN > 0
                   STRING WS-ED-UTF8(1:WS-ED-UTF8-LEN)
                          DELIMITED BY SIZE INTO WS-OUT-BUF
                          WITH POINTER WS-OUT-LEN
               END-IF
               STRING WS-CR WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
               SUBTRACT 1 FROM WS-OUT-LEN
               CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                    BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                    RETURNING WS-DUMMY
               MOVE WS-ED-UTF8(1:WS-ED-UTF8-LEN) TO WS-ED-RESULT
               MOVE WS-ED-UTF8-LEN TO WS-ED-RESULT-LEN
               MOVE 0 TO WS-ED-STATUS
               MOVE 1 TO WS-ED-DONE
             WHEN 3
               PERFORM ED-MOVE-TO-EOL
               MOVE SPACES TO WS-OUT-BUF
               MOVE 1 TO WS-OUT-LEN
               STRING "^C" WS-CR WS-NL
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
               SUBTRACT 1 FROM WS-OUT-LEN
               CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                    BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                    RETURNING WS-DUMMY
               MOVE 2 TO WS-ED-STATUS
               MOVE 1 TO WS-ED-DONE
             WHEN 4
               EVALUATE TRUE
                 WHEN WS-ED-LEN = 0
                   MOVE SPACES TO WS-OUT-BUF
                   MOVE WS-CR TO WS-OUT-BUF(1:1)
                   MOVE WS-NL TO WS-OUT-BUF(2:1)
                   CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                        BY REFERENCE WS-OUT-BUF BY VALUE 2
                        RETURNING WS-DUMMY
                   MOVE 1 TO WS-ED-STATUS
                   MOVE 1 TO WS-ED-DONE
                 WHEN WS-ED-POS < WS-ED-LEN
                   PERFORM ED-DELETE-AT-POS
                   PERFORM ED-REDRAW
               END-EVALUATE
             WHEN 1
               MOVE 0 TO WS-ED-POS
               PERFORM ED-REDRAW
             WHEN 5
               MOVE WS-ED-LEN TO WS-ED-POS
               PERFORM ED-REDRAW
             WHEN 2
               IF WS-ED-POS > 0
                   SUBTRACT 1 FROM WS-ED-POS
                   PERFORM ED-REDRAW
               END-IF
             WHEN 6
               IF WS-ED-POS < WS-ED-LEN
                   ADD 1 TO WS-ED-POS
                   PERFORM ED-REDRAW
               END-IF
             WHEN 11
               MOVE WS-ED-POS TO WS-ED-LEN
               PERFORM ED-REDRAW
             WHEN 21
               IF WS-ED-POS > 0
                   COMPUTE WS-N = WS-ED-LEN - WS-ED-POS
                   PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > WS-N
                       MOVE WS-ED-CP(WS-ED-POS + WS-I) TO WS-ED-CP(WS-I)
                   END-PERFORM
                   MOVE WS-N TO WS-ED-LEN
                   MOVE 0 TO WS-ED-POS
                   PERFORM ED-REDRAW
               END-IF
             WHEN 23
               PERFORM ED-KILL-PREV-WORD
               PERFORM ED-REDRAW
             WHEN 127
             WHEN 8
               IF WS-ED-POS > 0
                   SUBTRACT 1 FROM WS-ED-POS
                   PERFORM ED-DELETE-AT-POS
                   PERFORM ED-REDRAW
               END-IF
             WHEN 16
               PERFORM ED-HIST-PREV
             WHEN 14
               PERFORM ED-HIST-NEXT
             WHEN 12
               MOVE SPACES TO WS-OUT-BUF
               MOVE 1 TO WS-OUT-LEN
               STRING WS-ESC "[2J" WS-ESC "[H"
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
               SUBTRACT 1 FROM WS-OUT-LEN
               CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                    BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                    RETURNING WS-DUMMY
               PERFORM PRINT-STATUS-LINE
               PERFORM ED-REDRAW
             WHEN 27
               PERFORM ED-HANDLE-ESC
             WHEN OTHER
               IF WS-ED-B >= 32
                   PERFORM ED-DECODE-UTF8
                   IF WS-ED-CP-IN >= 32
                       PERFORM ED-INSERT-CP
                       PERFORM ED-REDRAW
                   END-IF
               END-IF
           END-EVALUATE.

       ED-HANDLE-ESC.
           CALL "ta_read_byte_timeout" USING BY VALUE 50
                RETURNING WS-ED-B2
           IF WS-ED-B2 < 0
               EXIT PARAGRAPH
           END-IF
           IF WS-ED-B2 = 91
               PERFORM ED-HANDLE-CSI
               EXIT PARAGRAPH
           END-IF
           IF WS-ED-B2 = 79
               CALL "ta_read_byte_timeout" USING BY VALUE 50
                    RETURNING WS-ED-B3
               EVALUATE WS-ED-B3
                 WHEN 72
                   MOVE 0 TO WS-ED-POS
                   PERFORM ED-REDRAW
                 WHEN 70
                   MOVE WS-ED-LEN TO WS-ED-POS
                   PERFORM ED-REDRAW
                 WHEN 65
                   PERFORM ED-HIST-PREV
                 WHEN 66
                   PERFORM ED-HIST-NEXT
                 WHEN 67
                   IF WS-ED-POS < WS-ED-LEN
                       ADD 1 TO WS-ED-POS
                       PERFORM ED-REDRAW
                   END-IF
                 WHEN 68
                   IF WS-ED-POS > 0
                       SUBTRACT 1 FROM WS-ED-POS
                       PERFORM ED-REDRAW
                   END-IF
               END-EVALUATE
               EXIT PARAGRAPH
           END-IF
           EVALUATE WS-ED-B2
             WHEN 98
             WHEN 66
               PERFORM ED-WORD-LEFT
               PERFORM ED-REDRAW
             WHEN 102
             WHEN 70
               PERFORM ED-WORD-RIGHT
               PERFORM ED-REDRAW
             WHEN 127
             WHEN 8
               PERFORM ED-KILL-PREV-WORD
               PERFORM ED-REDRAW
             WHEN 100
             WHEN 68
               PERFORM ED-KILL-NEXT-WORD
               PERFORM ED-REDRAW
           END-EVALUATE.

       ED-HANDLE-CSI.
           MOVE SPACES TO WS-ED-ESC-BUF
           MOVE 0 TO WS-ED-ESC-LEN
           MOVE 0 TO WS-ED-CSI-FINAL
           PERFORM FOREVER
               CALL "ta_read_byte_timeout" USING BY VALUE 50
                    RETURNING WS-ED-B3
               IF WS-ED-B3 < 0
                   EXIT PARAGRAPH
               END-IF
               IF WS-ED-ESC-LEN < 64
                   ADD 1 TO WS-ED-ESC-LEN
                   MOVE FUNCTION CHAR(WS-ED-B3 + 1)
                     TO WS-ED-ESC-BUF(WS-ED-ESC-LEN:1)
               END-IF
               IF WS-ED-B3 >= 64 AND WS-ED-B3 <= 126
                   MOVE WS-ED-B3 TO WS-ED-CSI-FINAL
                   EXIT PERFORM
               END-IF
           END-PERFORM
           EVALUATE TRUE
             WHEN WS-ED-ESC-LEN = 4 AND WS-ED-ESC-BUF(1:4) = "200~"
               MOVE 1 TO WS-ED-IN-PASTE
               MOVE 0 TO WS-ED-PREV-CR
             WHEN WS-ED-ESC-LEN = 1 AND WS-ED-ESC-BUF(1:1) = "A"
               PERFORM ED-HIST-PREV
             WHEN WS-ED-ESC-LEN = 1 AND WS-ED-ESC-BUF(1:1) = "B"
               PERFORM ED-HIST-NEXT
             WHEN WS-ED-ESC-LEN = 1 AND WS-ED-ESC-BUF(1:1) = "C"
               IF WS-ED-POS < WS-ED-LEN
                   ADD 1 TO WS-ED-POS
                   PERFORM ED-REDRAW
               END-IF
             WHEN WS-ED-ESC-LEN = 1 AND WS-ED-ESC-BUF(1:1) = "D"
               IF WS-ED-POS > 0
                   SUBTRACT 1 FROM WS-ED-POS
                   PERFORM ED-REDRAW
               END-IF
             WHEN WS-ED-ESC-LEN = 1 AND WS-ED-ESC-BUF(1:1) = "H"
               MOVE 0 TO WS-ED-POS
               PERFORM ED-REDRAW
             WHEN WS-ED-ESC-LEN = 1 AND WS-ED-ESC-BUF(1:1) = "F"
               MOVE WS-ED-LEN TO WS-ED-POS
               PERFORM ED-REDRAW
             WHEN (WS-ED-ESC-LEN = 2 AND WS-ED-ESC-BUF(1:2) = "1~")
               OR (WS-ED-ESC-LEN = 2 AND WS-ED-ESC-BUF(1:2) = "7~")
               MOVE 0 TO WS-ED-POS
               PERFORM ED-REDRAW
             WHEN (WS-ED-ESC-LEN = 2 AND WS-ED-ESC-BUF(1:2) = "4~")
               OR (WS-ED-ESC-LEN = 2 AND WS-ED-ESC-BUF(1:2) = "8~")
               MOVE WS-ED-LEN TO WS-ED-POS
               PERFORM ED-REDRAW
             WHEN WS-ED-ESC-LEN = 2 AND WS-ED-ESC-BUF(1:2) = "3~"
               IF WS-ED-POS < WS-ED-LEN
                   PERFORM ED-DELETE-AT-POS
                   PERFORM ED-REDRAW
               END-IF
             WHEN (WS-ED-ESC-LEN = 4 AND WS-ED-ESC-BUF(1:4) = "1;5D")
               OR (WS-ED-ESC-LEN = 4 AND WS-ED-ESC-BUF(1:4) = "1;3D")
               OR (WS-ED-ESC-LEN = 4 AND WS-ED-ESC-BUF(1:4) = "1;9D")
               PERFORM ED-WORD-LEFT
               PERFORM ED-REDRAW
             WHEN (WS-ED-ESC-LEN = 4 AND WS-ED-ESC-BUF(1:4) = "1;5C")
               OR (WS-ED-ESC-LEN = 4 AND WS-ED-ESC-BUF(1:4) = "1;3C")
               OR (WS-ED-ESC-LEN = 4 AND WS-ED-ESC-BUF(1:4) = "1;9C")
               PERFORM ED-WORD-RIGHT
               PERFORM ED-REDRAW
           END-EVALUATE.

       ED-DECODE-UTF8.
           IF WS-ED-B < 128
               MOVE WS-ED-B TO WS-ED-CP-IN
               EXIT PARAGRAPH
           END-IF
           EVALUATE TRUE
             WHEN WS-ED-B >= 192 AND WS-ED-B < 224
               CALL "ta_read_byte_timeout" USING BY VALUE 50
                    RETURNING WS-ED-B2
               IF WS-ED-B2 < 128
                   MOVE 0 TO WS-ED-CP-IN
                   EXIT PARAGRAPH
               END-IF
               COMPUTE WS-ED-CP-IN = (WS-ED-B - 192) * 64
                                     + (WS-ED-B2 - 128)
             WHEN WS-ED-B >= 224 AND WS-ED-B < 240
               CALL "ta_read_byte_timeout" USING BY VALUE 50
                    RETURNING WS-ED-B2
               CALL "ta_read_byte_timeout" USING BY VALUE 50
                    RETURNING WS-ED-B3
               IF WS-ED-B2 < 128 OR WS-ED-B3 < 128
                   MOVE 0 TO WS-ED-CP-IN
                   EXIT PARAGRAPH
               END-IF
               COMPUTE WS-ED-CP-IN = (WS-ED-B - 224) * 4096
                                     + (WS-ED-B2 - 128) * 64
                                     + (WS-ED-B3 - 128)
             WHEN WS-ED-B >= 240 AND WS-ED-B < 248
               CALL "ta_read_byte_timeout" USING BY VALUE 50
                    RETURNING WS-ED-B2
               CALL "ta_read_byte_timeout" USING BY VALUE 50
                    RETURNING WS-ED-B3
               CALL "ta_read_byte_timeout" USING BY VALUE 50
                    RETURNING WS-ED-B4
               IF WS-ED-B2 < 128 OR WS-ED-B3 < 128 OR WS-ED-B4 < 128
                   MOVE 0 TO WS-ED-CP-IN
                   EXIT PARAGRAPH
               END-IF
               COMPUTE WS-ED-CP-IN = (WS-ED-B - 240) * 262144
                                     + (WS-ED-B2 - 128) * 4096
                                     + (WS-ED-B3 - 128) * 64
                                     + (WS-ED-B4 - 128)
             WHEN OTHER
               MOVE 0 TO WS-ED-CP-IN
           END-EVALUATE.

       ED-INSERT-CP.
           IF WS-ED-LEN >= 4096
               EXIT PARAGRAPH
           END-IF
           PERFORM VARYING WS-ED-SHIFT-I FROM WS-ED-LEN BY -1
                   UNTIL WS-ED-SHIFT-I <= WS-ED-POS
               MOVE WS-ED-CP(WS-ED-SHIFT-I)
                 TO WS-ED-CP(WS-ED-SHIFT-I + 1)
           END-PERFORM
           ADD 1 TO WS-ED-POS
           ADD 1 TO WS-ED-LEN
           MOVE WS-ED-CP-IN TO WS-ED-CP(WS-ED-POS).

       ED-DELETE-AT-POS.
           IF WS-ED-POS >= WS-ED-LEN
               EXIT PARAGRAPH
           END-IF
           COMPUTE WS-J = WS-ED-POS + 1
           PERFORM VARYING WS-ED-SHIFT-I FROM WS-J BY 1
                   UNTIL WS-ED-SHIFT-I >= WS-ED-LEN
               MOVE WS-ED-CP(WS-ED-SHIFT-I + 1)
                 TO WS-ED-CP(WS-ED-SHIFT-I)
           END-PERFORM
           SUBTRACT 1 FROM WS-ED-LEN.

       ED-IS-WORD-CP.
           MOVE 0 TO WS-ED-IS-WORD
           IF (WS-ED-CP-IN >= 48 AND WS-ED-CP-IN <= 57)
           OR (WS-ED-CP-IN >= 65 AND WS-ED-CP-IN <= 90)
           OR (WS-ED-CP-IN >= 97 AND WS-ED-CP-IN <= 122)
           OR WS-ED-CP-IN = 95
           OR WS-ED-CP-IN >= 128
               MOVE 1 TO WS-ED-IS-WORD
           END-IF.

       ED-WORD-LEFT.
           PERFORM UNTIL WS-ED-POS <= 0
               MOVE WS-ED-CP(WS-ED-POS) TO WS-ED-CP-IN
               PERFORM ED-IS-WORD-CP
               IF WS-ED-IS-WORD = 1
                   EXIT PERFORM
               END-IF
               SUBTRACT 1 FROM WS-ED-POS
           END-PERFORM
           PERFORM UNTIL WS-ED-POS <= 0
               MOVE WS-ED-CP(WS-ED-POS) TO WS-ED-CP-IN
               PERFORM ED-IS-WORD-CP
               IF WS-ED-IS-WORD = 0
                   EXIT PERFORM
               END-IF
               SUBTRACT 1 FROM WS-ED-POS
           END-PERFORM.

       ED-WORD-RIGHT.
           PERFORM UNTIL WS-ED-POS >= WS-ED-LEN
               MOVE WS-ED-CP(WS-ED-POS + 1) TO WS-ED-CP-IN
               PERFORM ED-IS-WORD-CP
               IF WS-ED-IS-WORD = 0
                   EXIT PERFORM
               END-IF
               ADD 1 TO WS-ED-POS
           END-PERFORM
           PERFORM UNTIL WS-ED-POS >= WS-ED-LEN
               MOVE WS-ED-CP(WS-ED-POS + 1) TO WS-ED-CP-IN
               PERFORM ED-IS-WORD-CP
               IF WS-ED-IS-WORD = 1
                   EXIT PERFORM
               END-IF
               ADD 1 TO WS-ED-POS
           END-PERFORM.

       ED-KILL-PREV-WORD.
           MOVE WS-ED-POS TO WS-ED-NEW-POS
           PERFORM UNTIL WS-ED-NEW-POS <= 0
               MOVE WS-ED-CP(WS-ED-NEW-POS) TO WS-ED-CP-IN
               PERFORM ED-IS-WORD-CP
               IF WS-ED-IS-WORD = 1
                   EXIT PERFORM
               END-IF
               SUBTRACT 1 FROM WS-ED-NEW-POS
           END-PERFORM
           PERFORM UNTIL WS-ED-NEW-POS <= 0
               MOVE WS-ED-CP(WS-ED-NEW-POS) TO WS-ED-CP-IN
               PERFORM ED-IS-WORD-CP
               IF WS-ED-IS-WORD = 0
                   EXIT PERFORM
               END-IF
               SUBTRACT 1 FROM WS-ED-NEW-POS
           END-PERFORM
           IF WS-ED-NEW-POS < WS-ED-POS
               COMPUTE WS-N = WS-ED-LEN - WS-ED-POS
               PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > WS-N
                   MOVE WS-ED-CP(WS-ED-POS + WS-I)
                     TO WS-ED-CP(WS-ED-NEW-POS + WS-I)
               END-PERFORM
               COMPUTE WS-ED-LEN = WS-ED-NEW-POS + WS-N
               MOVE WS-ED-NEW-POS TO WS-ED-POS
           END-IF.

       ED-KILL-NEXT-WORD.
           MOVE WS-ED-POS TO WS-ED-NEW-POS
           PERFORM UNTIL WS-ED-NEW-POS >= WS-ED-LEN
               MOVE WS-ED-CP(WS-ED-NEW-POS + 1) TO WS-ED-CP-IN
               PERFORM ED-IS-WORD-CP
               IF WS-ED-IS-WORD = 1
                   EXIT PERFORM
               END-IF
               ADD 1 TO WS-ED-NEW-POS
           END-PERFORM
           PERFORM UNTIL WS-ED-NEW-POS >= WS-ED-LEN
               MOVE WS-ED-CP(WS-ED-NEW-POS + 1) TO WS-ED-CP-IN
               PERFORM ED-IS-WORD-CP
               IF WS-ED-IS-WORD = 0
                   EXIT PERFORM
               END-IF
               ADD 1 TO WS-ED-NEW-POS
           END-PERFORM
           IF WS-ED-NEW-POS > WS-ED-POS
               COMPUTE WS-N = WS-ED-LEN - WS-ED-NEW-POS
               PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > WS-N
                   MOVE WS-ED-CP(WS-ED-NEW-POS + WS-I)
                     TO WS-ED-CP(WS-ED-POS + WS-I)
               END-PERFORM
               COMPUTE WS-ED-LEN = WS-ED-POS + WS-N
           END-IF.

       ED-HIST-PREV.
           IF WS-HIST-IDX <= 0
               EXIT PARAGRAPH
           END-IF
           IF WS-HIST-IDX = WS-HIST-CNT
               PERFORM ED-ENCODE-TO-UTF8
               MOVE WS-ED-UTF8-LEN TO WS-K
               IF WS-K > 4096
                   MOVE 4096 TO WS-K
               END-IF
               MOVE WS-ED-UTF8(1:WS-K) TO WS-HIST-DRAFT
               MOVE WS-K TO WS-HIST-DRAFT-LEN
           END-IF
           SUBTRACT 1 FROM WS-HIST-IDX
           MOVE WS-HIST-TXT(WS-HIST-IDX + 1) TO WS-ED-LOAD-BUF
           MOVE WS-HIST-LEN(WS-HIST-IDX + 1) TO WS-ED-LOAD-LEN
           PERFORM ED-LOAD-FROM-UTF8
           PERFORM ED-REDRAW.

       ED-HIST-NEXT.
           IF WS-HIST-IDX >= WS-HIST-CNT
               EXIT PARAGRAPH
           END-IF
           ADD 1 TO WS-HIST-IDX
           IF WS-HIST-IDX = WS-HIST-CNT
               MOVE WS-HIST-DRAFT TO WS-ED-LOAD-BUF
               MOVE WS-HIST-DRAFT-LEN TO WS-ED-LOAD-LEN
           ELSE
               MOVE WS-HIST-TXT(WS-HIST-IDX + 1) TO WS-ED-LOAD-BUF
               MOVE WS-HIST-LEN(WS-HIST-IDX + 1) TO WS-ED-LOAD-LEN
           END-IF
           PERFORM ED-LOAD-FROM-UTF8
           PERFORM ED-REDRAW.

       ED-LOAD-FROM-UTF8.
           MOVE 0 TO WS-ED-LEN
           MOVE 1 TO WS-I
           PERFORM UNTIL WS-I > WS-ED-LOAD-LEN OR WS-ED-LEN >= 4096
               COMPUTE WS-ED-B =
                   FUNCTION ORD(WS-ED-LOAD-BUF(WS-I:1)) - 1
               EVALUATE TRUE
                 WHEN WS-ED-B < 128
                   ADD 1 TO WS-ED-LEN
                   MOVE WS-ED-B TO WS-ED-CP(WS-ED-LEN)
                   ADD 1 TO WS-I
                 WHEN WS-ED-B >= 192 AND WS-ED-B < 224
                      AND WS-I + 1 <= WS-ED-LOAD-LEN
                   COMPUTE WS-ED-B2 =
                       FUNCTION ORD(WS-ED-LOAD-BUF(WS-I + 1:1)) - 1
                   ADD 1 TO WS-ED-LEN
                   COMPUTE WS-ED-CP(WS-ED-LEN) =
                       (WS-ED-B - 192) * 64 + (WS-ED-B2 - 128)
                   ADD 2 TO WS-I
                 WHEN WS-ED-B >= 224 AND WS-ED-B < 240
                      AND WS-I + 2 <= WS-ED-LOAD-LEN
                   COMPUTE WS-ED-B2 =
                       FUNCTION ORD(WS-ED-LOAD-BUF(WS-I + 1:1)) - 1
                   COMPUTE WS-ED-B3 =
                       FUNCTION ORD(WS-ED-LOAD-BUF(WS-I + 2:1)) - 1
                   ADD 1 TO WS-ED-LEN
                   COMPUTE WS-ED-CP(WS-ED-LEN) =
                       (WS-ED-B - 224) * 4096 + (WS-ED-B2 - 128) * 64
                       + (WS-ED-B3 - 128)
                   ADD 3 TO WS-I
                 WHEN WS-ED-B >= 240 AND WS-ED-B < 248
                      AND WS-I + 3 <= WS-ED-LOAD-LEN
                   COMPUTE WS-ED-B2 =
                       FUNCTION ORD(WS-ED-LOAD-BUF(WS-I + 1:1)) - 1
                   COMPUTE WS-ED-B3 =
                       FUNCTION ORD(WS-ED-LOAD-BUF(WS-I + 2:1)) - 1
                   COMPUTE WS-ED-B4 =
                       FUNCTION ORD(WS-ED-LOAD-BUF(WS-I + 3:1)) - 1
                   ADD 1 TO WS-ED-LEN
                   COMPUTE WS-ED-CP(WS-ED-LEN) =
                       (WS-ED-B - 240) * 262144
                       + (WS-ED-B2 - 128) * 4096
                       + (WS-ED-B3 - 128) * 64 + (WS-ED-B4 - 128)
                   ADD 4 TO WS-I
                 WHEN OTHER
                   ADD 1 TO WS-I
               END-EVALUATE
           END-PERFORM
           MOVE WS-ED-LEN TO WS-ED-POS.

       ED-ENCODE-TO-UTF8.
           MOVE 0 TO WS-ED-UTF8-LEN
           PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > WS-ED-LEN
               MOVE WS-ED-CP(WS-I) TO WS-ED-CP-IN
               PERFORM APPEND-CP-TO-UTF8
           END-PERFORM.

       APPEND-CP-TO-UTF8.
           EVALUATE TRUE
             WHEN WS-ED-CP-IN < 128
               ADD 1 TO WS-ED-UTF8-LEN
               MOVE FUNCTION CHAR(WS-ED-CP-IN + 1)
                 TO WS-ED-UTF8(WS-ED-UTF8-LEN:1)
             WHEN WS-ED-CP-IN < 2048
               COMPUTE WS-ED-B = 192 + (WS-ED-CP-IN / 64)
               COMPUTE WS-ED-B2 = 128 + FUNCTION MOD(WS-ED-CP-IN, 64)
               ADD 1 TO WS-ED-UTF8-LEN
               MOVE FUNCTION CHAR(WS-ED-B + 1)
                 TO WS-ED-UTF8(WS-ED-UTF8-LEN:1)
               ADD 1 TO WS-ED-UTF8-LEN
               MOVE FUNCTION CHAR(WS-ED-B2 + 1)
                 TO WS-ED-UTF8(WS-ED-UTF8-LEN:1)
             WHEN WS-ED-CP-IN < 65536
               COMPUTE WS-ED-B = 224 + (WS-ED-CP-IN / 4096)
               COMPUTE WS-ED-B2 =
                   128 + FUNCTION MOD(WS-ED-CP-IN / 64, 64)
               COMPUTE WS-ED-B3 = 128 + FUNCTION MOD(WS-ED-CP-IN, 64)
               ADD 1 TO WS-ED-UTF8-LEN
               MOVE FUNCTION CHAR(WS-ED-B + 1)
                 TO WS-ED-UTF8(WS-ED-UTF8-LEN:1)
               ADD 1 TO WS-ED-UTF8-LEN
               MOVE FUNCTION CHAR(WS-ED-B2 + 1)
                 TO WS-ED-UTF8(WS-ED-UTF8-LEN:1)
               ADD 1 TO WS-ED-UTF8-LEN
               MOVE FUNCTION CHAR(WS-ED-B3 + 1)
                 TO WS-ED-UTF8(WS-ED-UTF8-LEN:1)
             WHEN OTHER
               COMPUTE WS-ED-B = 240 + (WS-ED-CP-IN / 262144)
               COMPUTE WS-ED-B2 =
                   128 + FUNCTION MOD(WS-ED-CP-IN / 4096, 64)
               COMPUTE WS-ED-B3 =
                   128 + FUNCTION MOD(WS-ED-CP-IN / 64, 64)
               COMPUTE WS-ED-B4 = 128 + FUNCTION MOD(WS-ED-CP-IN, 64)
               ADD 1 TO WS-ED-UTF8-LEN
               MOVE FUNCTION CHAR(WS-ED-B + 1)
                 TO WS-ED-UTF8(WS-ED-UTF8-LEN:1)
               ADD 1 TO WS-ED-UTF8-LEN
               MOVE FUNCTION CHAR(WS-ED-B2 + 1)
                 TO WS-ED-UTF8(WS-ED-UTF8-LEN:1)
               ADD 1 TO WS-ED-UTF8-LEN
               MOVE FUNCTION CHAR(WS-ED-B3 + 1)
                 TO WS-ED-UTF8(WS-ED-UTF8-LEN:1)
               ADD 1 TO WS-ED-UTF8-LEN
               MOVE FUNCTION CHAR(WS-ED-B4 + 1)
                 TO WS-ED-UTF8(WS-ED-UTF8-LEN:1)
           END-EVALUATE.

       RUNE-WIDTH.
           MOVE 1 TO WS-ED-W
           EVALUATE TRUE
             WHEN WS-ED-CP-IN = 0
                  OR (WS-ED-CP-IN >= 768 AND WS-ED-CP-IN <= 879)
                  OR (WS-ED-CP-IN >= 65024 AND WS-ED-CP-IN <= 65039)
                  OR WS-ED-CP-IN = 8205
               MOVE 0 TO WS-ED-W
             WHEN (WS-ED-CP-IN >= 4352 AND WS-ED-CP-IN <= 4447)
                  OR (WS-ED-CP-IN >= 11904 AND WS-ED-CP-IN <= 42191)
                  OR (WS-ED-CP-IN >= 44032 AND WS-ED-CP-IN <= 55203)
                  OR (WS-ED-CP-IN >= 63744 AND WS-ED-CP-IN <= 64255)
                  OR (WS-ED-CP-IN >= 65281 AND WS-ED-CP-IN <= 65376)
                  OR (WS-ED-CP-IN >= 127744 AND WS-ED-CP-IN <= 129791)
                  OR (WS-ED-CP-IN >= 131072 AND WS-ED-CP-IN <= 196605)
               MOVE 2 TO WS-ED-W
           END-EVALUATE.

       ED-MOVE-TO-EOL.
           MOVE WS-ED-LEN TO WS-ED-POS
           PERFORM ED-REDRAW.

       ED-REDRAW.
           CALL "ta_term_cols" RETURNING WS-ED-COLS
           COMPUTE WS-ED-AVAIL = WS-ED-COLS - WS-ED-PWIDTH
           IF WS-ED-AVAIL < 1
               MOVE 1 TO WS-ED-AVAIL
           END-IF

      *>    Compute window [WS-ED-START, WS-ED-END) (0-based indices)
           MOVE 0 TO WS-ED-START
           MOVE 0 TO WS-ED-CUR-W
           PERFORM VARYING WS-I FROM 1 BY 1 UNTIL WS-I > WS-ED-POS
               MOVE WS-ED-CP(WS-I) TO WS-ED-CP-IN
               PERFORM RUNE-WIDTH
               ADD WS-ED-W TO WS-ED-CUR-W
           END-PERFORM
           PERFORM UNTIL WS-ED-CUR-W < WS-ED-AVAIL
                      OR WS-ED-START >= WS-ED-POS
               MOVE WS-ED-CP(WS-ED-START + 1) TO WS-ED-CP-IN
               PERFORM RUNE-WIDTH
               SUBTRACT WS-ED-W FROM WS-ED-CUR-W
               ADD 1 TO WS-ED-START
           END-PERFORM

           MOVE WS-ED-START TO WS-ED-END
           MOVE 0 TO WS-ED-TOT-W
           PERFORM UNTIL WS-ED-END >= WS-ED-LEN
               MOVE WS-ED-CP(WS-ED-END + 1) TO WS-ED-CP-IN
               PERFORM RUNE-WIDTH
               IF WS-ED-TOT-W + WS-ED-W > WS-ED-AVAIL
                  AND WS-ED-END > WS-ED-START
                   EXIT PERFORM
               END-IF
               ADD WS-ED-W TO WS-ED-TOT-W
               ADD 1 TO WS-ED-END
           END-PERFORM

           MOVE 0 TO WS-ED-UTF8-LEN
           COMPUTE WS-J = WS-ED-START + 1
           PERFORM VARYING WS-I FROM WS-J BY 1 UNTIL WS-I > WS-ED-END
               MOVE WS-ED-CP(WS-I) TO WS-ED-CP-IN
               PERFORM APPEND-CP-TO-UTF8
           END-PERFORM

           MOVE SPACES TO WS-OUT-BUF
           MOVE 1 TO WS-OUT-LEN
           IF WS-USE-COLOR = 1
               STRING WS-CR WS-ESC "[2K" WS-ESC "[1m>" WS-ESC "[0m "
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           ELSE
               STRING WS-CR WS-ESC "[2K> "
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           IF WS-ED-UTF8-LEN > 0
               STRING WS-ED-UTF8(1:WS-ED-UTF8-LEN)
                      DELIMITED BY SIZE INTO WS-OUT-BUF
                      WITH POINTER WS-OUT-LEN
           END-IF
           COMPUTE WS-K = WS-ED-PWIDTH + WS-ED-CUR-W + 1
           MOVE WS-K TO WS-FMT-NUM-STR
           PERFORM TRIM-FMT-NUM
           STRING WS-ESC "[" WS-FMT-TRIM(1:WS-FMT-TRIM-LEN) "G"
                  DELIMITED BY SIZE INTO WS-OUT-BUF
                  WITH POINTER WS-OUT-LEN
           SUBTRACT 1 FROM WS-OUT-LEN
           CALL "ta_write_fd" USING BY VALUE WS-FD-OUT
                BY REFERENCE WS-OUT-BUF BY VALUE WS-OUT-LEN
                RETURNING WS-DUMMY.
