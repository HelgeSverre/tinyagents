\ Declarative Forth tool registry, all tools, subprocess runner, transcript replay

\ Tool permission bitmasks per agent
\ Bits: 0=bash 1=grep 2=read 3=write 4=read_history 5=task_create 6=task_list 7=task_update 8=delegate
$1FF constant MASK_CODER      \ all 9 tools
$1F6 constant MASK_PLANNER    \ grep,read,read_history,task_create,task_list,task_update,delegate (no bash, no write)
$016 constant MASK_EXPLORER   \ grep,read,read_history

: agent-tool-mask ( ag -- mask )
  case
    AG_CODER    of MASK_CODER endof
    AG_PLANNER  of MASK_PLANNER endof
    AG_EXPLORER of MASK_EXPLORER endof
    MASK_CODER rot
  endcase ;

: tool-bit ( name-a name-n -- bit|-1 )
  2dup s" bash"         s= if 2drop 0 exit then
  2dup s" grep"         s= if 2drop 1 exit then
  2dup s" read"         s= if 2drop 2 exit then
  2dup s" write"        s= if 2drop 3 exit then
  2dup s" read_history" s= if 2drop 4 exit then
  2dup s" task_create"  s= if 2drop 5 exit then
  2dup s" task_list"    s= if 2drop 6 exit then
  2dup s" task_update"  s= if 2drop 7 exit then
  2dup s" delegate"     s= if 2drop 8 exit then
  2drop -1 ;

: tool-allowed? ( ag name-a name-n -- flag )
  tool-bit dup 0< if 2drop false exit then
  1 swap lshift swap agent-tool-mask and 0<> ;

\ Tool schemas (name, description, parameters JSON)
: tool-desc ( bit -- a n )
  case
    0 of s" Run a bash command and return merged stdout/stderr and exit code." endof
    1 of s" Search files for a regex pattern using ripgrep (or grep -R fallback)." endof
    2 of s" Read a UTF-8 text file, optionally slicing by 1-based offset and limit." endof
    3 of s" Create or overwrite a file with UTF-8 content, creating parent directories." endof
    4 of s" Inspect earlier session history entries omitted from the active context window." endof
    5 of s" Create a new task list with a title and items." endof
    6 of s" List tasks in the active task list." endof
    7 of s" Update a task item's status or text." endof
    8 of s" Delegate a focused subtask to another agent (explorer or planner)." endof
    s" " rot
  endcase ;

: tool-name-by-bit ( bit -- a n )
  case
    0 of s" bash" endof
    1 of s" grep" endof
    2 of s" read" endof
    3 of s" write" endof
    4 of s" read_history" endof
    5 of s" task_create" endof
    6 of s" task_list" endof
    7 of s" task_update" endof
    8 of s" delegate" endof
    s" " rot
  endcase ;

: tool-params-json ( bit -- a n )
  case
    0 of s\" {\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"},\"timeout_s\":{\"type\":\"integer\"}},\"required\":[\"command\"]}" endof
    1 of s\" {\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"},\"glob\":{\"type\":\"string\"},\"case_insensitive\":{\"type\":\"boolean\"}},\"required\":[\"pattern\"]}" endof
    2 of s\" {\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"path\"]}" endof
    3 of s\" {\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}" endof
    4 of s\" {\"type\":\"object\",\"properties\":{\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"},\"role\":{\"type\":\"string\"},\"tool\":{\"type\":\"string\"},\"expand_index\":{\"type\":\"integer\"}}}" endof
    5 of s\" {\"type\":\"object\",\"properties\":{\"title\":{\"type\":\"string\"},\"items\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},\"required\":[\"title\",\"items\"]}" endof
    6 of s\" {\"type\":\"object\",\"properties\":{\"status\":{\"type\":\"string\",\"enum\":[\"pending\",\"in_progress\",\"done\"]}}}" endof
    7 of s\" {\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"},\"status\":{\"type\":\"string\",\"enum\":[\"pending\",\"in_progress\",\"done\"]},\"text\":{\"type\":\"string\"}},\"required\":[\"id\"]}" endof
    8 of s\" {\"type\":\"object\",\"properties\":{\"agent\":{\"type\":\"string\",\"enum\":[\"explorer\",\"planner\",\"coder\"]},\"brief\":{\"type\":\"string\"}},\"required\":[\"agent\",\"brief\"]}" endof
    s" {}" rot
  endcase ;

: format-tools-markdown ( ag out -- )
  { ag out }
  out buf-clear
  ag agent-tool-mask { mask }
  9 0 ?do
    mask 1 i lshift and if
      s" - `" out buf-app
      i tool-name-by-bit out buf-app
      s" `: " out buf-app
      i tool-desc out buf-app
      s\" \n" out buf-app
    then
  loop ;

: append-openai-tools ( ag out -- )
  { ag out }
  ag agent-tool-mask { mask }
  [char] [ out buf-push
  0 { cnt }
  9 0 ?do
    mask 1 i lshift and if
      cnt 0> if [char] , out buf-push then
      s" {" out buf-app
      s" type" out jb-key s" function" out jb-str s" ," out buf-app
      s" function" out jb-key s" {" out buf-app
      s" name" out jb-key i tool-name-by-bit out jb-str s" ," out buf-app
      s" description" out jb-key i tool-desc out jb-str s" ," out buf-app
      s" parameters" out jb-key i tool-params-json out buf-app
      s" }}" out buf-app
      cnt 1+ to cnt
    then
  loop
  [char] ] out buf-push ;

: append-anthropic-tools ( ag out -- )
  { ag out }
  ag agent-tool-mask { mask }
  [char] [ out buf-push
  0 { cnt }
  9 0 ?do
    mask 1 i lshift and if
      cnt 0> if [char] , out buf-push then
      s" {" out buf-app
      s" name" out jb-key i tool-name-by-bit out jb-str s" ," out buf-app
      s" description" out jb-key i tool-desc out jb-str s" ," out buf-app
      s" input_schema" out jb-key i tool-params-json out buf-app
      s" }" out buf-app
      cnt 1+ to cnt
    then
  loop
  [char] ] out buf-push ;

\ ── Subprocess Runner (process group + timeout + SIGINT cancel) ──────────────
variable subproc-fd
0 value subproc-exit
false value subproc-timed-out?
false value subproc-cancelled?
create subproc-chunk 4096 allot

: run-bash-cmd ( cmd-a cmd-n timeout-s out-buf -- )
  { ca cn tos out }
  out buf-clear
  0 to subproc-exit
  false to subproc-timed-out?
  false to subproc-cancelled?
  ca cn subproc-fd ta-spawn-bash { pid }
  pid 0<= if
    127 to subproc-exit
    s" failed to spawn bash" out buf-app exit
  then
  subproc-fd @ { fd }
  pid ta-set-active-child
  ta-now-ms tos 1000 * + { deadline }
  begin
    ta-sigint-flag if
      true to subproc-cancelled?
      pid 500 ta-kill-pgrp
      0 ta-set-active-child
      fd ta-close-fd
      exit
    then
    tos 0> if
      ta-now-ms deadline >= if
        true to subproc-timed-out?
        pid 2000 ta-kill-pgrp
        0 ta-set-active-child
        fd ta-close-fd
        exit
      then
    then
    fd subproc-chunk 4096 50 ta-poll-read { n }
    n -2 = if
      \ EINTR -> loop checks ta-sigint-flag
      false
    else n -1 = if
      \ 50ms poll timeout -> keep polling
      false
    else n 0= if
      \ EOF
      true
    else
      subproc-chunk n out buf-app
      false
    then then then
  until
  0 ta-set-active-child
  fd ta-close-fd
  pid ta-waitpid to subproc-exit ;

: detect-git-branch ( out -- )
  { out }
  out buf-clear
  s" git rev-parse --abbrev-ref HEAD 2>/dev/null" 5 out run-bash-cmd
  subproc-timed-out? subproc-cancelled? or subproc-exit 0<> or if
    out buf-clear exit
  then
  out buf-str s-trim { ta tn }
  tn 0= if out buf-clear exit then
  ta tn s-dup { da dn }
  out buf-clear da dn out buf-app da free drop ;

\ ── Output truncation (100 KiB / 2000 lines) ─────────────────────────────────
0 value trunc-orig-bytes
false value trunc-happened?

: truncate-output ( in-a in-n out -- )
  { a n out }
  out buf-clear
  n to trunc-orig-bytes
  false to trunc-happened?
  n 102400 > if 102400 to n true to trunc-happened? then
  \ Count lines up to 2000
  0 { lines }
  n { cut }
  n 0 ?do
    a i + c@ 10 = if
      lines 1+ to lines
      lines 2000 = if
        i 1+ to cut
        i 1+ n < if true to trunc-happened? then
        leave
      then
    then
  loop
  a cut out buf-app
  trunc-happened? if
    s\" \n[output truncated: " out buf-app
    trunc-orig-bytes out buf-app-int
    s"  bytes total]" out buf-app
  then ;

\ ── Shell single-quote helper for grep ───────────────────────────────────────
: sh-quote ( a n b -- )
  { a n b }
  [char] ' b buf-push
  n 0 ?do
    a i + c@ dup [char] ' = if
      drop s" '\''" b buf-app
    else b buf-push then
  loop
  [char] ' b buf-push ;

\ ── Task Store (in-memory + active markdown + archive on task_create) ────────
\ Max 128 items per task list
0 value task-title-a   0 value task-title-n
0 value task-count
create task-ids    128 2* cells allot
create task-stats  128 cells allot     \ 0=pending, 1=in_progress, 2=done
create task-texts  128 2* cells allot

: task-status-str ( st -- a n )
  case
    0 of s" pending" endof
    1 of s" in_progress" endof
    2 of s" done" endof
    s" pending" rot
  endcase ;

: parse-task-status ( a n -- st ok )
  2dup s" pending"     s= if 2drop 0 true exit then
  2dup s" in_progress" s= if 2drop 1 true exit then
  2dup s" done"        s= if 2drop 2 true exit then
  2drop 0 false ;

: task-checkbox ( st -- a n )
  case
    0 of s" [ ]" endof
    1 of s" [~]" endof
    2 of s" [x]" endof
    s" [ ]" rot
  endcase ;

: render-task-md ( filter-st out -- )
  \ filter-st: -1 = all, else 0/1/2
  { fst out }
  out buf-clear
  task-title-n 0= task-count 0= and if exit then
  s" # " out buf-app task-title-a task-title-n out buf-app s\" \n" out buf-app
  task-count 0 ?do
    task-stats i cells + @ { st }
    fst 0< st fst = or if
      s" - " out buf-app
      st task-checkbox out buf-app
      bl out buf-push
      task-ids i 2* cells + dup @ swap cell+ @ out buf-app
      bl out buf-push
      task-texts i 2* cells + dup @ swap cell+ @ out buf-app
      s\" \n" out buf-app
    then
  loop ;

: get-active-task-md ( out -- ) -1 swap render-task-md ;

: archive-current-tasks ( -- )
  task-title-n 0= task-count 0= and if exit then
  256 buf-new { pb }
  \ Strip .jsonl from sess-path -> <session-dir>/archive/tasks-<ulid>.json
  sess-path-a sess-path-n 6 - pb buf-app
  s" /archive/tasks-" pb buf-app
  generate-ulid pb buf-app
  s" .json" pb buf-app
  pb buf-str ensure-parent-dir
  512 buf-new { jb }
  s" {" jb buf-app
  s" title" jb jb-key task-title-a task-title-n jb jb-str s" ," jb buf-app
  s" items" jb jb-key [char] [ jb buf-push
  task-count 0 ?do
    i 0> if [char] , jb buf-push then
    s" {" jb buf-app
    s" id" jb jb-key task-ids i 2* cells + dup @ swap cell+ @ jb jb-str s" ," jb buf-app
    s" status" jb jb-key task-stats i cells + @ task-status-str jb jb-str s" ," jb buf-app
    s" text" jb jb-key task-texts i 2* cells + dup @ swap cell+ @ jb jb-str
    s" }" jb buf-app
  loop
  s" ]}" jb buf-app
  pb buf-str jb buf-str ta-write-file-0600 drop
  jb buf-free
  pb buf-free ;

: task-clear ( -- )
  task-title-a ?dup if free drop then
  0 to task-title-a 0 to task-title-n
  task-count 0 ?do
    task-ids i 2* cells + @ ?dup if free drop then
    task-texts i 2* cells + @ ?dup if free drop then
  loop
  0 to task-count ;

\ ── Tool Result globals ──────────────────────────────────────────────────────
0 value tres-buf
false value tres-is-err?
false value tres-trunc?
0 value tres-orig-bytes
0 value tres-hint-buf
false value tres-cancelled?

: tres-init ( -- )
  tres-buf 0= if 1024 buf-new to tres-buf then
  tres-hint-buf 0= if 128 buf-new to tres-hint-buf then
  tres-buf buf-clear
  tres-hint-buf buf-clear
  false to tres-is-err?
  false to tres-trunc?
  0 to tres-orig-bytes
  false to tres-cancelled? ;

\ ── Tool Argument & Result Summary Formatters ────────────────────────────────
: format-tool-arg-summary ( name-a name-n input-json-a input-json-n out -- )
  { na nn ia in out }
  out buf-clear
  256 buf-new { raw }
  ia in j-parse { d }
  d 0>= if
    na nn s" bash" s= if
      d s" command" j-get-str raw buf-app
    else na nn s" read" s= na nn s" write" s= or if
      d s" path" j-get-str raw buf-app
    else na nn s" grep" s= if
      d s" pattern" j-get-str raw buf-app
      d s" path" j-get-str dup 0> if
        s"  in " raw buf-app raw buf-app
      else 2drop then
    else na nn s" read_history" s= if
      d s" expand_index" j-get dup 0>= over j-type JT_INT = and if
        j-val s" expand " raw buf-app raw buf-app-int
      else
        drop
        d s" offset" j-get 0 j-int-val raw buf-app-int
        [char] + raw buf-push
        d s" limit" j-get 20 j-int-val dup 0<= if drop 20 then raw buf-app-int
      then
    else na nn s" task_create" s= if
      d s" title" j-get-str raw buf-app
    else na nn s" task_update" s= if
      d s" id" j-get-str raw buf-app
      d s" status" j-get-str dup 0> if
        bl raw buf-push raw buf-app
      else 2drop s"  text" raw buf-app then
    then then then then then then
  then
  raw buf-str 80 true out truncate-chars
  raw buf-free ;

: format-tool-result-summary ( name-a name-n content-a content-n is-err? hint-a hint-n out -- err-style? )
  { na nn ca cn iserr ha hn out }
  out buf-clear
  ca cn s" [cancelled by user]" s= if
    s" cancelled" out buf-app false exit
  then
  hn 0> if
    ha hn out buf-app false exit
  then
  iserr if
    s" error: " out buf-app
    ca cn 80 out first-line-trunc
    true exit
  then
  na nn s" bash" s= if
    ca cn s" killed after " s-prefix? if
      ca cn 80 out first-line-trunc false exit
    then
    \ Find last "\nexit="
    ca cn s" exit=" s-prefix? if
      ca cn s-trim out buf-app s"  · 0 lines" out buf-app false exit
    then
    \ Scan backwards for \nexit=
    -1 { epos }
    cn 6 >= if
      cn 5 - 0 ?do
        ca i + 6 s\" \nexit=" s= if i to epos then
      loop
    then
    epos 0>= if
      ca epos + 1+ cn epos - 1- s-trim out buf-app
      s"  · " out buf-app
      ca epos 1+ count-lines-spec out buf-app-int
      s"  lines" out buf-app
    else
      s" exit=0 · " out buf-app
      ca cn count-lines-spec out buf-app-int
      s"  lines" out buf-app
    then
    false exit
  then
  na nn s" read" s= if
    ca cn count-lines-spec out buf-app-int s"  lines" out buf-app false exit
  then
  na nn s" write" s= if
    ca cn j-parse { wd }
    wd 0>= if
      wd s" bytes_written" j-get 0 j-int-val out buf-app-int s"  bytes" out buf-app
    else
      cn out buf-app-int s"  bytes" out buf-app
    then
    false exit
  then
  na nn s" grep" s= if
    ca cn s-trim nip 0= if
      s" no matches" out buf-app
    else
      ca cn count-lines-spec out buf-app-int s"  matches" out buf-app
    then
    false exit
  then
  na nn s" read_history" s= if
    ca cn s-trim { ta tn }
    tn 0> if ta c@ [char] { = else false then if
      s" 1 entries" out buf-app
    else
      ca cn count-lines-spec out buf-app-int s"  entries" out buf-app
    then
    false exit
  then
  s" ok" out buf-app false ;

\ ── Tool Implementations ─────────────────────────────────────────────────────
variable read-f-ptr

: exec-tool-bash ( input-a input-n -- )
  j-parse { d }
  d 0< if s" invalid json" tres-buf buf-app true to tres-is-err? exit then
  d s" command" j-get-str { ca cn }
  cn 0= if s" missing required parameter: command" tres-buf buf-app true to tres-is-err? exit then
  d s" timeout_s" j-get 120 j-int-val dup 0<= if drop 120 then { tos }
  ca cn s-dup { cmd-a cmd-n }
  4096 buf-new { raw }
  cmd-a cmd-n tos raw run-bash-cmd
  cmd-a free drop
  subproc-cancelled? if
    s" [cancelled by user]" tres-buf buf-app
    true to tres-is-err?
    19 to tres-orig-bytes
    s" cancelled" tres-hint-buf buf-app
    true to tres-cancelled?
    raw buf-free exit
  then
  subproc-timed-out? if
    s" killed after " tres-buf buf-app tos tres-buf buf-app-int s" s timeout" tres-buf buf-app
    tres-buf buf-str tres-hint-buf buf-app
    true to tres-is-err?
    raw buf-free exit
  then
  raw buf-str count-lines-spec { lines }
  raw buf-str tres-buf truncate-output
  trunc-happened? to tres-trunc?
  trunc-orig-bytes to tres-orig-bytes
  tres-buf buf-len 0= if
    s" exit=" tres-buf buf-app subproc-exit tres-buf buf-app-int
  else
    tres-buf buf-str + 1- c@ 10 <> if 10 tres-buf buf-push then
    s" exit=" tres-buf buf-app subproc-exit tres-buf buf-app-int
  then
  s" exit=" tres-hint-buf buf-app subproc-exit tres-hint-buf buf-app-int
  s"  · " tres-hint-buf buf-app lines tres-hint-buf buf-app-int s"  lines" tres-hint-buf buf-app
  raw buf-free ;

: exec-tool-grep ( input-a input-n -- )
  j-parse { d }
  d 0< if s" invalid json" tres-buf buf-app true to tres-is-err? exit then
  d s" pattern" j-get-str s-dup { pa pn }
  pn 0= if pa ?dup if free drop then s" missing required parameter: pattern" tres-buf buf-app true to tres-is-err? exit then
  d s" path" j-get-str s-dup { pha phn }
  d s" glob" j-get-str s-dup { ga gn }
  d s" case_insensitive" j-get false j-bool-val { ci }

  \ Build command: prefer rg, fallback to grep -R
  512 buf-new { cmd }
  s" if command -v rg >/dev/null 2>&1; then rg --line-number --no-heading --color=never" cmd buf-app
  ci if s"  -i" cmd buf-app then
  gn 0> if s"  -g " cmd buf-app ga gn cmd sh-quote then
  s"  -- " cmd buf-app pa pn cmd sh-quote
  phn 0> if bl cmd buf-push pha phn cmd sh-quote then
  s" ; else grep -Rn --color=never" cmd buf-app
  ci if s"  -i" cmd buf-app then
  gn 0> if s"  --include=" cmd buf-app ga gn cmd sh-quote then
  s"  -e " cmd buf-app pa pn cmd sh-quote
  bl cmd buf-push phn 0> if pha phn cmd sh-quote else s" ." cmd buf-app then
  s" ; fi" cmd buf-app

  pa free drop pha ?dup if free drop then ga ?dup if free drop then
  4096 buf-new { raw }
  cmd buf-str 60 raw run-bash-cmd
  cmd buf-free
  subproc-cancelled? if
    s" [cancelled by user]" tres-buf buf-app
    true to tres-is-err? 19 to tres-orig-bytes
    s" cancelled" tres-hint-buf buf-app true to tres-cancelled?
    raw buf-free exit
  then
  subproc-timed-out? if
    s" grep timed out" tres-buf buf-app true to tres-is-err?
    raw buf-free exit
  then
  subproc-exit 2 >= if
    raw buf-str s-trim dup 0> if tres-buf buf-app else 2drop s" grep failed" tres-buf buf-app then
    true to tres-is-err?
    raw buf-free exit
  then
  raw buf-str tres-buf truncate-output
  trunc-happened? to tres-trunc?
  trunc-orig-bytes to tres-orig-bytes
  raw buf-free ;

: exec-tool-read ( input-a input-n -- )
  j-parse { d }
  d 0< if s" invalid json" tres-buf buf-app true to tres-is-err? exit then
  d s" path" j-get-str s-dup { pa pn }
  pn 0= if pa ?dup if free drop then s" missing required parameter: path" tres-buf buf-app true to tres-is-err? exit then
  d s" offset" j-get 1 j-int-val dup 1 < if drop 1 then { off1 }
  d s" limit"  j-get 0 j-int-val { lim }
  pa pn read-f-ptr ta-read-file-all { flen }
  read-f-ptr @ { fptr }
  pa free drop
  flen 0< fptr 0= or if
    s" cannot read file" tres-buf buf-app true to tres-is-err? exit
  then
  \ Binary check: NUL byte in first 8192 bytes
  flen 8192 min 0 ?do
    fptr i + c@ 0= if
      fptr ta-free
      s" binary file" tres-buf buf-app true to tres-is-err? unloop exit
    then
  loop
  \ Slice by 1-based offset & limit
  4096 buf-new { sliced }
  1 { curline }
  0 { emitted }
  0 { pos }
  begin pos flen < while
    fptr pos + flen pos - 10 s-index-char { nl }
    nl 0< if flen pos - else nl 1+ then { lbytes }
    curline off1 >= if
      lim 0> emitted lim >= and if
        flen to pos \ stop
      else
        fptr pos + lbytes sliced buf-app
        emitted 1+ to emitted
        pos lbytes + to pos
      then
    else
      pos lbytes + to pos
    then
    curline 1+ to curline
  repeat
  fptr ta-free
  sliced buf-str tres-buf truncate-output
  trunc-happened? to tres-trunc?
  trunc-orig-bytes to tres-orig-bytes
  sliced buf-free ;

: exec-tool-write ( input-a input-n -- )
  j-parse { d }
  d 0< if s" invalid json" tres-buf buf-app true to tres-is-err? exit then
  d s" path" j-get-str s-dup { pa pn }
  pn 0= if pa ?dup if free drop then s" missing required parameter: path" tres-buf buf-app true to tres-is-err? exit then
  d s" content" j-get { cn }
  cn 0< cn j-type JT_STR <> or if
    pa free drop s" missing required parameter: content" tres-buf buf-app true to tres-is-err? exit
  then
  cn j-str-val s-dup { da dn }
  pa pn ensure-parent-dir
  pa pn da dn ta-write-file-0644 { rc }
  da ?dup if free drop then
  rc 0<> if
    pa free drop s" failed to write file" tres-buf buf-app true to tres-is-err? exit
  then
  s" {" tres-buf buf-app
  s" path" tres-buf jb-key pa pn tres-buf jb-str s" ," tres-buf buf-app
  s" bytes_written" tres-buf jb-key dn tres-buf buf-app-int
  s" }" tres-buf buf-app
  dn to tres-orig-bytes
  pa free drop ;

: exec-tool-read-history ( input-a input-n -- )
  j-parse { d }
  d 0< if s" invalid json" tres-buf buf-app true to tres-is-err? exit then
  d s" expand_index" j-get dup 0>= over j-type JT_INT = and if
    j-val { ei }
    ei 0< ei entries-count >= or if
      s" index out of range" tres-buf buf-app true to tres-is-err? exit
    then
    ei entry-at tres-buf buf-app
    tres-buf buf-len to tres-orig-bytes exit
  then drop
  d s" offset" j-get 0 j-int-val dup 0< if drop 0 then { off }
  d s" limit"  j-get 20 j-int-val dup 0<= if drop 20 then { lim }
  d s" role"   j-get-str s-dup { ra rn }
  d s" tool"   j-get-str s-dup { ta tn }
  0 { matched }
  0 { emitted }
  entries-count 0 ?do
    i entry-at j-parse { r }
    r 0>= if
      true { ok }
      rn 0> if r s" role" j-get-str ra rn s= 0= if false to ok then then
      tn 0> if r s" name" j-get-str ta tn s= 0= if false to ok then then
      ok if
        matched off >= emitted lim < and if
          emitted 0> if 10 tres-buf buf-push then
          [char] [ tres-buf buf-push i tres-buf buf-app-int s" ] " tres-buf buf-app
          r s" type" j-get-str tres-buf buf-app
          r s" role" j-get-str dup 0> if [char] / tres-buf buf-push tres-buf buf-app else 2drop then
          r s" name" j-get-str dup 0> if [char] ( tres-buf buf-push tres-buf buf-app [char] ) tres-buf buf-push else 2drop then
          s" : " tres-buf buf-app
          i entry-at 120 true tres-buf truncate-chars
          emitted 1+ to emitted
        then
        matched 1+ to matched
      then
    then
  loop
  ra ?dup if free drop then
  ta ?dup if free drop then
  tres-buf buf-len to tres-orig-bytes ;

: exec-tool-task-create ( input-a input-n -- )
  j-parse { d }
  d 0< if s" invalid json" tres-buf buf-app true to tres-is-err? exit then
  d s" title" j-get-str s-dup { ta tn }
  tn 0= if ta ?dup if free drop then s" missing required parameter: title" tres-buf buf-app true to tres-is-err? exit then
  d s" items" j-get { items }
  items 0< items j-type JT_ARR <> or if
    ta free drop s" missing required parameter: items" tres-buf buf-app true to tres-is-err? exit
  then
  archive-current-tasks
  task-clear
  ta to task-title-a tn to task-title-n
  items j-arr-len 128 min { n }
  n 0 ?do
    items i j-arr-at j-str-val s-dup { ia in }
    \ ID "t1", "t2", ...
    32 buf-new { idb } [char] t idb buf-push i 1+ idb buf-app-int
    idb buf-str s-dup
    task-ids i 2* cells + tuck cell+ ! !
    idb buf-free
    0 task-stats i cells + !
    in task-texts i 2* cells + cell+ !
    ia task-texts i 2* cells + !
  loop
  n to task-count
  -1 tres-buf render-task-md
  tres-buf buf-len to tres-orig-bytes ;

: exec-tool-task-list ( input-a input-n -- )
  j-parse { d }
  -1 { fst }
  d 0>= if
    d s" status" j-get-str dup 0> if
      parse-task-status if to fst else drop then
    else 2drop then
  then
  task-title-n 0= task-count 0= and if
    s" no active task list" tres-buf buf-app exit
  then
  fst tres-buf render-task-md
  tres-buf buf-len to tres-orig-bytes ;

: exec-tool-task-update ( input-a input-n -- )
  j-parse { d }
  d 0< if s" invalid json" tres-buf buf-app true to tres-is-err? exit then
  d s" id" j-get-str s-dup { ia in }
  in 0= if ia ?dup if free drop then s" missing required parameter: id" tres-buf buf-app true to tres-is-err? exit then
  d s" status" j-get-str s-dup { sa sn }
  d s" text"   j-get-str s-dup { ta tn }
  -1 { idx }
  task-count 0 ?do
    task-ids i 2* cells + dup @ swap cell+ @ ia in s= if i to idx leave then
  loop
  idx 0< if
    ia free drop sa ?dup if free drop then ta ?dup if free drop then
    s" unknown task id" tres-buf buf-app true to tres-is-err? exit
  then
  sn 0> if
    sa sn parse-task-status if
      task-stats idx cells + !
    else
      drop ia free drop sa free drop ta ?dup if free drop then
      s" invalid task status" tres-buf buf-app true to tres-is-err? exit
    then
  then
  tn 0> if
    task-texts idx 2* cells + @ ?dup if free drop then
    ta tn s-dup task-texts idx 2* cells + tuck cell+ ! !
  then
  ia free drop sa ?dup if free drop then ta ?dup if free drop then
  -1 tres-buf render-task-md
  tres-buf buf-len to tres-orig-bytes ;

: dispatch-tool ( ag name-a name-n input-a input-n -- )
  { ag na nn ia in }
  tres-init
  ag na nn tool-allowed? 0= if
    s" unknown or disallowed tool: " tres-buf buf-app na nn tres-buf buf-app
    true to tres-is-err? exit
  then
  na nn s" bash"         s= if ia in exec-tool-bash exit then
  na nn s" grep"         s= if ia in exec-tool-grep exit then
  na nn s" read"         s= if ia in exec-tool-read exit then
  na nn s" write"        s= if ia in exec-tool-write exit then
  na nn s" read_history" s= if ia in exec-tool-read-history exit then
  na nn s" task_create"  s= if ia in exec-tool-task-create exit then
  na nn s" task_list"    s= if ia in exec-tool-task-list exit then
  na nn s" task_update"  s= if ia in exec-tool-task-update exit then
  s" unknown tool: " tres-buf buf-app na nn tres-buf buf-app
  true to tres-is-err? ;

\ ── Transcript Replay on --resume ────────────────────────────────────────────
: session-replay-transcript ( -- )
  sess-agent agent-name { ra rn }
  256 buf-new { argb }
  256 buf-new { sumb }
  entries-count 0 ?do
    i entry-at j-parse { r }
    r 0>= if
      r s" type" j-get-str { ta tn }
      ta tn s" message" s= if
        r s" role" j-get-str s" user" s= r s" agent" j-get-str ra rn s= and if
          r s" content" j-get { c }
          c 0>= c j-type JT_ARR = and if
            use-color? if s\" \x1b[1m>\x1b[0m " out-str else s" > " out-str then
            c j-arr-len 0 ?do
              c i j-arr-at { b }
              b s" type" j-get-str s" text" s= if b s" text" j-get-str out-str then
            loop
            out-nl
          then
        else r s" role" j-get-str s" assistant" s= if
          r s" content" j-get { c }
          c 0>= c j-type JT_ARR = and if
            false { any }
            c j-arr-len 0 ?do
              c i j-arr-at { b }
              b s" type" j-get-str s" text" s= if
                b s" text" j-get-str dup 0> if
                  any 0= if
                    r s" agent" j-get-str parse-agent drop print-agent-prefix
                    true to any
                  then
                  out-str
                else 2drop then
              then
            loop
            any if out-nl then
          then
        then then
      else ta tn s" tool_use" s= if
        r s" name" j-get-str s-dup { na nn }
        r s" input" j-get j-raw-slice s-dup { ia in }
        na nn ia in argb format-tool-arg-summary
        na nn argb buf-str print-tool-call
        na free drop ia free drop
      else ta tn s" tool_result" s= if
        r s" content" j-get-str s-dup { ca cn }
        r s" is_error" j-get false j-bool-val { iserr }
        s" " ca cn iserr s" " sumb format-tool-result-summary
        sumb buf-str rot print-tool-result
        ca free drop
      then then then
    then
  loop
  argb buf-free sumb buf-free ;
