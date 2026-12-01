\ Terminal capabilities, transcript rendering, and one-line UTF-8 prompt editor

false value stdin-tty?
false value stdout-tty?
false value interactive-tty?
false value use-color?

: term-init ( -- )
  0 ta-isatty 0<> to stdin-tty?
  1 ta-isatty 0<> to stdout-tty?
  stdin-tty? stdout-tty? and to interactive-tty?
  stdout-tty? if
    s" NO_COLOR" env-get if 2drop false else 2drop
      s" TERM" env-non-empty if
        s" dumb" s= 0=
      else 2drop true then
    then
  else false then to use-color?
  stdin-tty? if ta-term-save drop then ;

\ ── SGR & Transcript Rendering ───────────────────────────────────────────────

: format-status-line ( cwd-a cwd-n ag mod-a mod-n used ctx-win out-buf -- )
  { ca cn ag ma mn used ctx out }
  out buf-clear
  ca cn out shorten-home
  s"  · " out buf-app
  ag agent-name out buf-app
  s"  · " out buf-app
  ma mn out buf-app
  s"  · " out buf-app
  used out format-count
  [char] / out buf-push
  ctx out format-count ;

: print-status-line ( a n -- )
  use-color? if
    s\" \x1b[90m" out-str out-str s\" \x1b[0m\n" out-str
  else
    out-str out-nl
  then ;

: print-agent-prefix ( ag -- )
  dup agent-name { ag a n }
  use-color? if
    ag case
      AG_EXPLORER of s\" \x1b[1;35m[" endof
      AG_PLANNER  of s\" \x1b[1;34m[" endof
      s\" \x1b[1;36m[" rot
    endcase
    out-str a n out-str s\" ]\x1b[0m " out-str
  else
    s" [" out-str a n out-str s" ] " out-str
  then ;

: print-tool-call ( name-a name-n arg-a arg-n -- )
  { na nn aa an }
  use-color? if
    s\"   \x1b[33m⊙ " out-str na nn out-str s" (" out-str aa an out-str s\" )\x1b[0m\n" out-str
  else
    s"   ⊙ " out-str na nn out-str s" (" out-str aa an out-str s\" )\n" out-str
  then ;

: print-tool-result ( sum-a sum-n err-style? -- )
  { sa sn errs }
  use-color? if
    errs if
      s\" \x1b[31m    → " out-str sa sn out-str s\" \x1b[0m\n" out-str
    else
      s\" \x1b[90m    → " out-str sa sn out-str s\" \x1b[0m\n" out-str
    then
  else
    s"     → " out-str sa sn out-str out-nl
  then ;

: print-delegate-start ( target-a target-n brief-a brief-n -- )
  { ta tn ba bn }
  use-color? if
    s\"   \x1b[35m∘ delegate(" out-str ta tn out-str s" , " out-str
    256 buf-new { jb } ba bn jb jb-str jb buf-str out-str jb buf-free
    s\" )\x1b[0m\n" out-str
  else
    s"   ∘ delegate(" out-str ta tn out-str s" , " out-str
    256 buf-new { jb } ba bn jb jb-str jb buf-str out-str jb buf-free
    s\" )\n" out-str
  then ;

: print-delegate-end ( sum-a sum-n err-style? -- )
  { sa sn errs }
  use-color? if
    errs if
      s\"   \x1b[31m∘ delegate → " out-str sa sn out-str s\" \x1b[0m\n" out-str
    else
      s\"   \x1b[35m∘ delegate → " out-str sa sn out-str s\" \x1b[0m\n" out-str
    then
  else
    s"   ∘ delegate → " out-str sa sn out-str out-nl
  then ;

: print-error-line ( msg-a msg-n -- )
  use-color? if
    s\" \x1b[31merror: " out-str out-str s\" \x1b[0m\n" out-str
  else
    s" error: " out-str out-str out-nl
  then ;

: print-cancelled-line ( -- )
  use-color? if
    s\" \x1b[33m[cancelled]\x1b[0m\n" out-str
  else
    s\" [cancelled]\n" out-str
  then ;

\ ── Prompt History ───────────────────────────────────────────────────────────
0 value hist-arr
0 value hist-cnt
0 value hist-cap

: hist-init ( -- )
  hist-arr 0= if
    64 to hist-cap
    hist-cap 2* cells allocate throw to hist-arr
    0 to hist-cnt
  then ;

: hist-add ( a n -- )
  { a n }
  n 0<= if exit then
  hist-init
  \ Deduplicate consecutive identical entry
  hist-cnt 0> if
    hist-arr hist-cnt 1- 2* cells + dup @ swap cell+ @ a n s= if exit then
  then
  hist-cnt hist-cap >= if
    hist-cap 2* to hist-cap
    hist-arr hist-cap 2* cells resize throw to hist-arr
  then
  a n s-dup { da dn }
  hist-arr hist-cnt 2* cells + { s }
  da s ! dn s cell+ !
  hist-cnt 1+ to hist-cnt ;

: hist-at ( i -- a n )
  2* cells hist-arr + dup @ swap cell+ @ ;

\ ── One-Line UTF-8 Prompt Editor ─────────────────────────────────────────────
0 value ed-cps     \ array of cells (Unicode codepoints)
0 value ed-len
0 value ed-cap
0 value ed-pos
0 value ed-hidx
0 value ed-draft   \ buf holding draft UTF-8 when navigating history
0 value ed-render  \ reusable render byte buffer
0 value ed-status-a
0 value ed-status-n

: ed-ensure-cap ( need -- )
  { need }
  ed-cps 0= if
    256 need max to ed-cap
    ed-cap cells allocate throw to ed-cps
    exit
  then
  need ed-cap <= if exit then
  ed-cap begin dup need < while 2* repeat to ed-cap
  ed-cps ed-cap cells resize throw to ed-cps ;

: ed-cp@ ( i -- cp ) cells ed-cps + @ ;
: ed-cp! ( cp i -- ) cells ed-cps + ! ;

: ed-clear ( -- ) 0 to ed-len 0 to ed-pos ;

: ed-insert-cp ( cp -- )
  { cp }
  ed-len 1+ ed-ensure-cap
  ed-pos ed-len < if
    ed-cps ed-pos cells +
    ed-cps ed-pos 1+ cells +
    ed-len ed-pos - cells move
  then
  cp ed-pos ed-cp!
  ed-len 1+ to ed-len
  ed-pos 1+ to ed-pos ;

: ed-delete-before ( -- )
  ed-pos 0<= if exit then
  ed-pos ed-len < if
    ed-cps ed-pos cells +
    ed-cps ed-pos 1- cells +
    ed-len ed-pos - cells move
  then
  ed-len 1- to ed-len
  ed-pos 1- to ed-pos ;

: ed-delete-at ( -- )
  ed-pos ed-len >= if exit then
  ed-pos 1+ ed-len < if
    ed-cps ed-pos 1+ cells +
    ed-cps ed-pos cells +
    ed-len ed-pos - 1- cells move
  then
  ed-len 1- to ed-len ;

: ed-kill-to-end ( -- ) ed-pos to ed-len ;

: ed-kill-to-start ( -- )
  ed-pos 0<= if exit then
  ed-pos ed-len < if
    ed-cps ed-pos cells + ed-cps ed-len ed-pos - cells move
  then
  ed-len ed-pos - to ed-len
  0 to ed-pos ;

: ed-space? ( cp -- flag )
  dup 32 = swap 9 = or ;

: ed-prev-word-pos ( -- p )
  ed-pos { p }
  begin p 0> while p 1- ed-cp@ ed-space? while p 1- to p repeat then
  begin p 0> while p 1- ed-cp@ ed-space? 0= while p 1- to p repeat then
  p ;

: ed-next-word-pos ( -- p )
  ed-pos { p }
  begin p ed-len < while p ed-cp@ ed-space? 0= while p 1+ to p repeat then
  begin p ed-len < while p ed-cp@ ed-space? while p 1+ to p repeat then
  p ;

: ed-kill-prev-word ( -- )
  ed-prev-word-pos { target }
  target ed-pos = if exit then
  ed-pos ed-len < if
    ed-cps ed-pos cells + ed-cps target cells + ed-len ed-pos - cells move
  then
  ed-len ed-pos target - - to ed-len
  target to ed-pos ;

: ed-to-utf8 ( b -- )
  { b }
  b buf-clear
  ed-len 0 ?do i ed-cp@ b utf8-encode loop ;

: ed-load-utf8 ( a n -- )
  { a n }
  ed-clear
  0 { off }
  begin off n < while
    a off + n off - utf8-decode { cp u }
    cp ed-insert-cp
    off u + to off
  repeat ;

: ed-width-range ( from to -- w )
  { f t }
  0 { w }
  t f ?do i ed-cp@ rune-width w + to w loop
  w ;

\ Redraw current prompt line using spec horizontal scroll with termination guards
: ed-redraw ( -- )
  ed-render 0= if 512 buf-new to ed-render then
  ed-render buf-clear
  ta-term-cols { cols }
  2 { pcol } \ "> " has width 2
  0 { st }
  begin st ed-pos < pcol st ed-pos ed-width-range + cols >= and while
    st 1+ to st
  repeat
  ed-len { en }
  begin en st > pcol st en ed-width-range + cols > and while
    en 1- to en
  repeat
  pcol st ed-pos ed-width-range + { curcol }

  \ Build atomic write: \r\x1b[K + prompt + visible slice + \r + move right curcol
  s\" \r\x1b[K" ed-render buf-app
  use-color? if
    s\" \x1b[1m>\x1b[0m " ed-render buf-app
  else
    s" > " ed-render buf-app
  then
  en st ?do i ed-cp@ ed-render utf8-encode loop
  s\" \r" ed-render buf-app
  curcol 0> if
    s\" \x1b[" ed-render buf-app
    curcol ed-render buf-app-int
    [char] C ed-render buf-push
  then
  ed-render buf-str out-str ;

: ed-hist-up ( -- )
  ed-hidx 0<= if exit then
  ed-hidx hist-cnt = if
    ed-draft ed-to-utf8
  then
  ed-hidx 1- to ed-hidx
  ed-hidx hist-at ed-load-utf8 ;

: ed-hist-down ( -- )
  ed-hidx hist-cnt >= if exit then
  ed-hidx 1+ to ed-hidx
  ed-hidx hist-cnt = if
    ed-draft buf-str ed-load-utf8
  else
    ed-hidx hist-at ed-load-utf8
  then ;

\ Bracketed paste loop: read until ESC[201~, flattening CR/LF to space
create csi-buf 64 allot
0 value csi-len

: ed-consume-paste ( -- )
  false { prev-cr }
  begin
    5000 ta-read-byte-timeout { b }
    b 0< if exit then
    b 27 = if
      false to prev-cr
      50 ta-read-byte-timeout { b1 }
      b1 [char] [ = if
        0 to csi-len
        begin
          50 ta-read-byte-timeout { bc }
          bc 0< if true else
            csi-len 60 < if bc csi-buf csi-len + c! csi-len 1+ to csi-len then
            bc $40 $7E in-range?
          then
        until
        csi-buf csi-len s" 201~" s= if exit then
      then
    else b 13 = if
      32 ed-insert-cp
      true to prev-cr
    else b 10 = if
      prev-cr 0= if 32 ed-insert-cp then
      false to prev-cr
    else b 9 = if
      32 ed-insert-cp
      false to prev-cr
    else b 128 < if
      false to prev-cr
      b 32 >= b 127 <> and if b ed-insert-cp then
    else
      false to prev-cr
      b $E0 and $C0 = if 2 else
      b $F0 and $E0 = if 3 else
      b $F8 and $F0 = if 4 else 1 then then then { need }
      csi-buf b swap c!
      1 { got }
      begin got need < while
        50 ta-read-byte-timeout dup 0< if drop need to got else
          csi-buf got + c! got 1+ to got
        then
      repeat
      csi-buf got utf8-decode drop ed-insert-cp
    then then then then then
  again ;

: ed-handle-csi ( -- )
  0 to csi-len
  begin
    50 ta-read-byte-timeout { b }
    b 0< if exit then
    csi-len 60 < if b csi-buf csi-len + c! csi-len 1+ to csi-len then
    b $40 $7E in-range?
  until
  csi-buf csi-len { ca cn }
  ca cn s" D"    s= if ed-pos 0> if ed-pos 1- to ed-pos then exit then
  ca cn s" C"    s= if ed-pos ed-len < if ed-pos 1+ to ed-pos then exit then
  ca cn s" A"    s= if ed-hist-up exit then
  ca cn s" B"    s= if ed-hist-down exit then
  ca cn s" H"    s= ca cn s" 1~" s= or ca cn s" 7~" s= or if 0 to ed-pos exit then
  ca cn s" F"    s= ca cn s" 4~" s= or ca cn s" 8~" s= or if ed-len to ed-pos exit then
  ca cn s" 3~"   s= if ed-delete-at exit then
  ca cn s" 1;5D" s= if ed-prev-word-pos to ed-pos exit then
  ca cn s" 1;5C" s= if ed-next-word-pos to ed-pos exit then
  ca cn s" 200~" s= if ed-consume-paste exit then ;

: ed-handle-ss3 ( -- )
  50 ta-read-byte-timeout { b }
  b case
    [char] D of ed-pos 0> if ed-pos 1- to ed-pos then endof
    [char] C of ed-pos ed-len < if ed-pos 1+ to ed-pos then endof
    [char] A of ed-hist-up endof
    [char] B of ed-hist-down endof
    [char] H of 0 to ed-pos endof
    [char] F of ed-len to ed-pos endof
  endcase ;

: ed-handle-esc ( -- )
  50 ta-read-byte-timeout { b1 }
  b1 0< if exit then \ lone ESC after 50ms timeout -> ignore
  b1 [char] [ = if ed-handle-csi exit then
  b1 [char] O = if ed-handle-ss3 exit then
  b1 [char] b = b1 [char] B = or if ed-prev-word-pos to ed-pos exit then
  b1 [char] f = b1 [char] F = or if ed-next-word-pos to ed-pos exit then
  b1 127 = b1 8 = or if ed-kill-prev-word exit then ;

\ Read one line in TTY mode -> (out-buf ok?)
\ ok?=false means EOF (Ctrl-D on empty line)
: prompt-read-tty ( status-a status-n out-buf -- ok? )
  { sa sn out }
  sa to ed-status-a sn to ed-status-n
  hist-init
  ed-draft 0= if 128 buf-new to ed-draft then
  ed-draft buf-clear
  ed-clear
  hist-cnt to ed-hidx
  ta-term-raw
  s\" \x1b[?2004h" out-str \ enable bracketed paste
  ed-redraw
  begin
    -1 ta-read-byte-timeout { b }
    b -1 = if
      s\" \x1b[?2004l" out-str
      ta-term-restore
      false exit
    then
    b -3 = if
      \ EINTR
      ta-sigint-clear
    else b 13 = b 10 = or if
      \ Enter: commit full line cleanly (print full line without truncation if scrolled, then \r\n)
      s\" \x1b[?2004l" out-str
      \ Redraw full line cleanly from col 0 so scrollback has the full submitted text
      s\" \r\x1b[K" out-str
      use-color? if s\" \x1b[1m>\x1b[0m " out-str else s" > " out-str then
      out ed-to-utf8
      out buf-str out-str
      s\" \r\n" out-str
      ta-term-restore
      true exit
    else b 3 = if
      \ Ctrl-C at prompt: move cursor to end, print ^C, newline, clear buffer, stay in prompt
      ed-len to ed-pos ed-redraw
      s\" ^C\r\n" out-str
      ed-clear
      ed-draft buf-clear
      hist-cnt to ed-hidx
      ed-redraw
    else b 4 = if
      \ Ctrl-D: EOF on empty, forward-delete on non-empty
      ed-len 0= if
        s\" \x1b[?2004l\r\n" out-str
        ta-term-restore
        false exit
      else
        ed-delete-at ed-redraw
      then
    else b 12 = if
      \ Ctrl-L: clear screen, reprint status line, redraw prompt
      s\" \x1b[2J\x1b[H" out-str
      ta-term-restore
      ed-status-a ed-status-n print-status-line
      ta-term-raw
      ed-redraw
    else b 127 = b 8 = or if
      ed-delete-before ed-redraw
    else b 1 = if
      0 to ed-pos ed-redraw
    else b 5 = if
      ed-len to ed-pos ed-redraw
    else b 2 = if
      ed-pos 0> if ed-pos 1- to ed-pos then ed-redraw
    else b 6 = if
      ed-pos ed-len < if ed-pos 1+ to ed-pos then ed-redraw
    else b 11 = if
      ed-kill-to-end ed-redraw
    else b 21 = if
      ed-kill-to-start ed-redraw
    else b 23 = if
      ed-kill-prev-word ed-redraw
    else b 16 = if
      ed-hist-up ed-redraw
    else b 14 = if
      ed-hist-down ed-redraw
    else b 27 = if
      ed-handle-esc ed-redraw
    else b 32 >= b 127 < and if
      b ed-insert-cp ed-redraw
    else b 128 >= if
      \ Multi-byte UTF-8 sequence
      b $E0 and $C0 = if 2 else
      b $F0 and $E0 = if 3 else
      b $F8 and $F0 = if 4 else 1 then then then { need }
      csi-buf b swap c!
      1 { got }
      begin got need < while
        50 ta-read-byte-timeout dup 0< if drop need to got else
          csi-buf got + c! got 1+ to got
        then
      repeat
      csi-buf got utf8-decode drop ed-insert-cp ed-redraw
    then then then then then then then then then then then then then then then then then then
  again ;

\ Non-TTY plain line reader
: prompt-read-plain ( out-buf -- ok? )
  { out }
  out buf-clear
  begin
    -1 ta-read-byte-timeout { b }
    b 0< if
      out buf-len 0> exit
    then
    b 10 = if true exit then
    b 13 <> if b out buf-push then
  again ;

: prompt-read-line ( status-a status-n out-buf -- ok? )
  interactive-tty? if
    prompt-read-tty
  else
    nip nip prompt-read-plain
  then ;
