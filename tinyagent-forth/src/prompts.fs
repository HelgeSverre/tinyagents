\ Compile-time embedded prompts + {{key}} template renderer

include ../build/prompts_embedded.fs

\ Agent IDs
0 constant AG_CODER
1 constant AG_PLANNER
2 constant AG_EXPLORER

: agent-name ( ag -- a n )
  case
    AG_CODER    of s" coder" endof
    AG_PLANNER  of s" planner" endof
    AG_EXPLORER of s" explorer" endof
    s" coder" rot
  endcase ;

: agent-upper ( ag -- a n )
  case
    AG_CODER    of s" CODER" endof
    AG_PLANNER  of s" PLANNER" endof
    AG_EXPLORER of s" EXPLORER" endof
    s" CODER" rot
  endcase ;

: parse-agent ( a n -- ag ok )
  2dup s" coder"    s= if 2drop AG_CODER    true exit then
  2dup s" planner"  s= if 2drop AG_PLANNER  true exit then
  2dup s" explorer" s= if 2drop AG_EXPLORER true exit then
  2drop AG_CODER false ;

: prompt-raw ( ag -- a n )
  case
    AG_CODER    of prompt-coder-data    prompt-coder-len endof
    AG_PLANNER  of prompt-planner-data  prompt-planner-len endof
    AG_EXPLORER of prompt-explorer-data prompt-explorer-len endof
    prompt-coder-data prompt-coder-len rot
  endcase ;

\ Render variables stored in globals during template expansion
0 value pr-model-a   0 value pr-model-n
0 value pr-cwd-a     0 value pr-cwd-n
0 value pr-branch-a  0 value pr-branch-n
0 value pr-tools-a   0 value pr-tools-n
0 value pr-tasks-a   0 value pr-tasks-n
0 value pr-hist-a    0 value pr-hist-n

: lookup-template-var ( ka kn -- va vn found? )
  2dup s" model"   s= if 2drop pr-model-a  pr-model-n  true exit then
  2dup s" cwd"     s= if 2drop pr-cwd-a    pr-cwd-n    true exit then
  2dup s" date"    s= if 2drop today-iso               true exit then
  2dup s" git_branch" s= if
    2drop pr-branch-n 0> if pr-branch-a pr-branch-n else s" none" then true exit
  then
  2dup s" tools"   s= if 2drop pr-tools-a  pr-tools-n  true exit then
  2dup s" tasks"   s= if 2drop pr-tasks-a  pr-tasks-n  true exit then
  2dup s" history" s= if 2drop pr-hist-a   pr-hist-n   true exit then
  2drop 0 0 false ;

: render-system-prompt ( ag out-buf -- )
  { ag out }
  out buf-clear
  ag prompt-raw { src slen }
  0 { i }
  begin i slen < while
    i 1+ slen < if
      src i + c@ [char] { = src i 1+ + c@ [char] { = and
    else false then
    if
      \ Find matching "}}"
      i 2 + { j }
      -1 { close }
      begin j 1+ slen < close 0< and while
        src j + c@ [char] } = src j 1+ + c@ [char] } = and if
          j to close
        else
          j 1+ to j
        then
      repeat
      close 0>= if
        src i 2 + + close i 2 + - s-trim lookup-template-var if
          out buf-app
        else
          2drop
          src i + close 2 + i - out buf-app
        then
        close 2 + to i
      else
        src i + c@ out buf-push
        i 1+ to i
      then
    else
      src i + c@ out buf-push
      i 1+ to i
    then
  repeat ;
