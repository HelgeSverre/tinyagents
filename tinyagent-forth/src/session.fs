\ Append-only JSONL session store, --resume, safe buffer, Rules 0-4 repair

\ Session metadata (heap-allocated strings)
0 value sess-id-a      0 value sess-id-n
0 value sess-path-a    0 value sess-path-n
0 value sess-cwd-a     0 value sess-cwd-n
0 value sess-branch-a  0 value sess-branch-n
0 value sess-model-a   0 value sess-model-n
AG_CODER value sess-agent
false value sess-created?

\ In-memory log of JSONL entry strings: array of (ptr, len) pairs
0 value entries-arr
0 value entries-count
0 value entries-cap

: entries-reset ( -- )
  entries-arr if
    entries-count 0 ?do
      entries-arr i 2* cells + @ ?dup if free drop then
    loop
    0 to entries-count
  else
    128 to entries-cap
    entries-cap 2* cells allocate throw to entries-arr
    0 to entries-count
  then ;

: entries-push ( a n -- )
  { a n }
  entries-count entries-cap >= if
    entries-cap 2* to entries-cap
    entries-arr entries-cap 2* cells resize throw to entries-arr
  then
  a n s-dup { da dn }
  entries-arr entries-count 2* cells + { slot }
  da slot !
  dn slot cell+ !
  entries-count 1+ to entries-count ;

: entry-at ( i -- a n )
  2* cells entries-arr + dup @ swap cell+ @ ;

: sessions-dir ( b -- )
  { b }
  b buf-clear
  get-home-dir strip-trailing-slash b buf-app
  s" /.tinyagent/sessions" b buf-app ;

: session-write-start-line ( -- )
  512 buf-new { b }
  s" {" b buf-app
  s" type" b jb-key s" session_start" b jb-str s" ," b buf-app
  s" id"   b jb-key generate-ulid b jb-str s" ," b buf-app
  s" ts"   b jb-key now-rfc3339 b jb-str s" ," b buf-app
  s" cwd"  b jb-key sess-cwd-a sess-cwd-n b jb-str s" ," b buf-app
  s" git_branch" b jb-key
  sess-branch-n 0> if sess-branch-a sess-branch-n b jb-str else s" null" b buf-app then
  s" ," b buf-app
  s" agent" b jb-key sess-agent agent-name b jb-str s" ," b buf-app
  s" model" b jb-key sess-model-a sess-model-n b jb-str
  s" }" b buf-app
  b buf-str entries-push
  s\" \n" b buf-app
  sess-path-a sess-path-n ensure-parent-dir
  sess-path-a sess-path-n b buf-str ta-append-file-0600 drop
  b buf-free
  true to sess-created? ;

: session-init-new ( cwd-a cwd-n br-a br-n ag mod-a mod-n -- )
  { ca cn ba bn ag ma mn }
  entries-reset
  generate-ulid s-dup to sess-id-n to sess-id-a
  256 buf-new { pb }
  pb sessions-dir
  [char] / pb buf-push
  sess-id-a sess-id-n pb buf-app
  s" .jsonl" pb buf-app
  pb buf-str s-dup to sess-path-n to sess-path-a
  pb buf-free
  ca cn s-dup to sess-cwd-n to sess-cwd-a
  ba bn s-dup to sess-branch-n to sess-branch-a
  ag to sess-agent
  ma mn s-dup to sess-model-n to sess-model-a
  false to sess-created? ;

\ Append a raw JSON object string (without trailing newline) to session log & memory.
\ Automatically injects "id" and "ts" if caller passes a body without outer braces,
\ OR caller passes complete JSON object string. We provide a helper that wraps body fields!
: session-append-body ( body-a body-n -- )
  { ba bn }
  sess-created? 0= if session-write-start-line then
  bn 128 + buf-new { b }
  s" {" b buf-app
  s" id" b jb-key generate-ulid b jb-str s" ," b buf-app
  s" ts" b jb-key now-rfc3339 b jb-str s" ," b buf-app
  ba bn b buf-app
  s" }" b buf-app
  b buf-str entries-push
  s\" \n" b buf-app
  sess-path-a sess-path-n b buf-str ta-append-file-0600 drop
  b buf-free ;

\ Resolve --resume <spec> ("last" or ULID/prefix) -> (ok?)
variable resume-list-ptr
variable resume-file-ptr

: find-resume-file ( spec-a spec-n out-path-buf -- ok? )
  { sa sn out }
  256 buf-new { dirb }
  dirb sessions-dir
  dirb buf-str resume-list-ptr ta-list-jsonl-desc { llen }
  resume-list-ptr @ { lptr }
  llen 0<= lptr 0= or if
    dirb buf-free false exit
  then
  \ Iterate newline-separated filenames in (lptr, llen)
  0 { off }
  false { found }
  begin off llen < found 0= and while
    lptr off + llen off - 10 s-index-char dup 0< if drop llen off - then { nl }
    lptr off + nl { fname fn }
    fn 6 > if
      fname fn 6 - { stem slen }
      sa sn s" last" s= if
        out buf-clear
        dirb buf-str out buf-app [char] / out buf-push fname fn out buf-app
        true to found
      else
        stem slen sa sn s= stem slen sa sn s-prefix? or if
          out buf-clear
          dirb buf-str out buf-app [char] / out buf-push fname fn out buf-app
          true to found
        then
      then
    then
    off nl + 1+ to off
  repeat
  lptr ta-free
  dirb buf-free
  found ;

: session-load ( spec-a spec-n -- ok? )
  { sa sn }
  256 buf-new { pb }
  sa sn pb find-resume-file 0= if pb buf-free false exit then
  entries-reset
  pb buf-str s-dup to sess-path-n to sess-path-a
  \ Extract id from filename stem
  sess-path-a sess-path-n [char] / s-rindex-char 1+ { sstart }
  sess-path-a sstart + sess-path-n sstart - 6 - s-dup to sess-id-n to sess-id-a
  pb buf-free

  sess-path-a sess-path-n resume-file-ptr ta-read-file-all { flen }
  resume-file-ptr @ { fptr }
  flen 0< fptr 0= or if false exit then

  \ Default metadata
  s" " s-dup to sess-cwd-n to sess-cwd-a
  s" " s-dup to sess-branch-n to sess-branch-a
  s" " s-dup to sess-model-n to sess-model-a
  AG_CODER to sess-agent

  \ Split lines and populate entries-arr + extract session_start metadata
  0 { off }
  begin off flen < while
    fptr off + flen off - 10 s-index-char dup 0< if drop flen off - then { nl }
    fptr off + nl s-trim { la ln }
    ln 0> if
      la ln entries-push
      la ln j-parse { root }
      root 0>= if
        root s" type" j-get-str s" session_start" s= if
          root s" cwd" j-get-str s-dup to sess-cwd-n to sess-cwd-a
          root s" git_branch" j-get dup 0>= over j-type JT_STR = and if
            j-str-val s-dup to sess-branch-n to sess-branch-a
          else drop then
          root s" agent" j-get-str parse-agent if to sess-agent else drop then
          root s" model" j-get-str s-dup to sess-model-n to sess-model-a
        then
      then
    then
    off nl + 1+ to off
  repeat
  fptr ta-free
  true to sess-created?
  true ;

\ Derive last-used tokens for agent from session entries
: session-last-used-tokens ( ag -- tokens )
  { ag }
  ag agent-name { aga agn }
  entries-count 0 ?do
    entries-count 1- i - entry-at j-parse { r }
    r 0>= if
      r s" type" j-get-str s" message" s=
      r s" role" j-get-str s" assistant" s= and
      r s" agent" j-get-str aga agn s= and if
        r s" usage" j-get { u }
        u 0>= u j-type JT_OBJ = and if
          u s" in" j-get 0 j-int-val
          u s" out" j-get 0 j-int-val +
          u s" cache_read" j-get 0 j-int-val +
          unloop exit
        then
      then
    then
  loop
  0 ;

\ ── Request Building + Safe Buffer + Rules 0-4 Repair ────────────────────────
\ Canonical message record stored in a temporary array:
\   role (0=user, 1=assistant)
\   content-json (heap string of JSON array `[...]`)
\   entry-index (index in entries-arr, for history manifest)
\   est-tokens (estimated tokens)
4 cells constant /cmsg

0 value cmsgs-arr
0 value cmsgs-cnt
0 value cmsgs-cap

: cmsgs-reset ( -- )
  cmsgs-arr if
    cmsgs-cnt 0 ?do
      cmsgs-arr i /cmsg * + cell+ @ ?dup if free drop then
    loop
    0 to cmsgs-cnt
  else
    64 to cmsgs-cap
    cmsgs-cap /cmsg * allocate throw to cmsgs-arr
    0 to cmsgs-cnt
  then ;

: cmsgs-push ( role ca cn eidx -- )
  { role ca cn eidx }
  cmsgs-cnt cmsgs-cap >= if
    cmsgs-cap 2* to cmsgs-cap
    cmsgs-arr cmsgs-cap /cmsg * resize throw to cmsgs-arr
  then
  ca cn s-dup { da dn }
  cmsgs-arr cmsgs-cnt /cmsg * + { s }
  role s !
  da   s cell+ !
  dn   s 2 cells + !
  eidx s 3 cells + !
  cmsgs-cnt 1+ to cmsgs-cnt ;

: cmsg-role ( i -- r )   /cmsg * cmsgs-arr + @ ;
: cmsg-json ( i -- a n ) /cmsg * cmsgs-arr + dup cell+ @ swap 2 cells + @ ;
: cmsg-eidx ( i -- idx ) /cmsg * cmsgs-arr + 3 cells + @ ;

: cmsg-set-json ( a n i -- )
  { a n i }
  i /cmsg * cmsgs-arr + { s }
  s cell+ @ ?dup if free drop then
  a n s-dup s 2 cells + ! s cell+ ! ;

\ Check if a canonical content JSON array contains a tool_use with id (ia, in)
: content-has-tool-use? ( json-a json-n ia in -- flag )
  { ja jn ia in }
  ja jn j-parse { arr }
  arr 0< if false exit then
  arr j-arr-len 0 ?do
    arr i j-arr-at { blk }
    blk s" type" j-get-str s" tool_use" s= if
      blk s" id" j-get-str ia in s= if true unloop exit then
    then
  loop false ;

\ Check if a canonical content JSON array contains a tool_result with tool_use_id (ia, in)
: content-has-tool-result? ( json-a json-n ia in -- flag )
  { ja jn ia in }
  ja jn j-parse { arr }
  arr 0< if false exit then
  arr j-arr-len 0 ?do
    arr i j-arr-at { blk }
    blk s" type" j-get-str s" tool_result" s= if
      blk s" tool_use_id" j-get-str ia in s= if true unloop exit then
    then
  loop false ;

\ Rule 0: strip empty text blocks from a JSON array string -> (out-buf non-empty?)
: filter-empty-text ( ja jn out -- nonempty? )
  { ja jn out }
  out buf-clear
  ja jn j-parse { arr }
  arr 0< if false exit then
  [char] [ out buf-push
  0 { kept }
  arr j-arr-len 0 ?do
    arr i j-arr-at { blk }
    blk s" type" j-get-str s" text" s= if
      blk s" text" j-get-str nip 0>
    else true then
    if
      kept 0> if [char] , out buf-push then
      blk j-raw-slice out buf-app
      kept 1+ to kept
    then
  loop
  [char] ] out buf-push
  kept 0> ;

\ Step 1 helper: extract messages & tool_results belonging to `ag`
: sbr-extract ( ag tb -- )
  { ag tb }
  ag agent-name { aga agn }
  entries-count 0 ?do
    i entry-at j-parse { r }
    r 0>= if
      r s" agent" j-get-str aga agn s= if
        r s" type" j-get-str { ta tn }
        ta tn s" message" s= if
          r s" role" j-get-str s" assistant" s= if 1 else 0 then { role }
          r s" content" j-get { cnode }
          cnode 0>= cnode j-type JT_ARR = and if
            cnode j-raw-slice tb filter-empty-text if
              role tb buf-str i cmsgs-push
            then
          then
        else ta tn s" tool_result" s= if
          tb buf-clear
          s" [{" tb buf-app
          s" type" tb jb-key s" tool_result" tb jb-str s" ," tb buf-app
          s" tool_use_id" tb jb-key r s" call_id" j-get-str tb jb-str s" ," tb buf-app
          s" content" tb jb-key r s" content" j-get-str tb jb-str s" ," tb buf-app
          s" is_error" tb jb-key r s" is_error" j-get false j-bool-val tb jb-bool
          s" }]" tb buf-app
          0 tb buf-str i cmsgs-push
        then then
      then
    then
  loop ;

\ Rule 2 helper: repair one user message ci given preceding message index prev (-1 if none)
: sbr-repair-one-rule2 ( ci prev kept tb -- )
  { ci prev kept tb }
  tb buf-clear
  [char] [ tb buf-push
  0 { bcnt }
  ci cmsg-json s-dup { cja cjn }
  cja cjn j-parse { arr }
  arr 0>= if
    prev 0< if
      arr j-arr-len 0 ?do
        arr i j-arr-at { blk }
        blk s" type" j-get-str s" tool_result" s= 0= if
          bcnt 0> if [char] , tb buf-push then
          blk j-raw-slice tb buf-app
          bcnt 1+ to bcnt
        then
      loop
    else
      prev cmsg-json { pja pjn }
      arr j-arr-len 0 ?do
        arr i j-arr-at { blk }
        blk s" type" j-get-str s" tool_result" s= if
          blk s" tool_use_id" j-get-str { tid tn }
          pja pjn tid tn s-contains?
        else true then
        if
          bcnt 0> if [char] , tb buf-push then
          blk j-raw-slice tb buf-app
          bcnt 1+ to bcnt
        then
      loop
    then
  then
  cja free drop
  [char] ] tb buf-push
  bcnt 0> if tb buf-str ci cmsg-set-json else 0 kept ci + c! then ;

\ Rule 3 helper: repair one assistant message ci given next message index nxt (-1 if none)
: sbr-repair-one-rule3 ( ci nxt kept tb -- )
  { ci nxt kept tb }
  tb buf-clear
  [char] [ tb buf-push
  0 { bcnt }
  ci cmsg-json s-dup { cja cjn }
  cja cjn j-parse { arr }
  arr 0>= if
    arr j-arr-len 0 ?do
      arr i j-arr-at { blk }
      blk s" type" j-get-str s" tool_use" s= if
        nxt 0< if false else
          blk s" id" j-get-str { tid tn }
          nxt cmsg-json tid tn s-contains?
        then
      else true then
      if
        bcnt 0> if [char] , tb buf-push then
        blk j-raw-slice tb buf-app
        bcnt 1+ to bcnt
      then
    loop
  then
  cja free drop
  [char] ] tb buf-push
  bcnt 0> if tb buf-str ci cmsg-set-json else 0 kept ci + c! then ;

\ Build canonical messages JSON array in out-msgs-buf, and history manifest in out-hist-buf.
: session-build-request ( ag ctx-win out-msgs out-hist -- )
  { ag ctx-win out-msgs out-hist }
  out-msgs buf-clear
  out-hist buf-clear
  cmsgs-reset
  256 buf-new { tb }
  ag tb sbr-extract

  \ Step 2: Safe buffer (keep most recent messages within 30% of ctx-win)
  ctx-win 30 * 100 / { budget }
  0 { used }
  cmsgs-cnt { keep-from }
  cmsgs-cnt 0 ?do
    cmsgs-cnt 1- i - { idx }
    idx cmsg-json nip 4 / 16 + { est }
    idx cmsgs-cnt 1- = used est + budget <= or if
      used est + to used
      idx to keep-from
    else
      leave
    then
  loop

  \ Step 3: Rule 1 — advance keep-from until first message is role=user (0)
  begin keep-from cmsgs-cnt < while
    keep-from cmsg-role 0<> while
      keep-from 1+ to keep-from
  repeat then

  \ Build history manifest if keep-from > 0
  keep-from 0> if
    s" Earlier turns in this session were omitted from the active window. Use `read_history` to inspect them (indices 0.." out-hist buf-app
    keep-from 1- cmsg-eidx out-hist buf-app-int
    s" )." out-hist buf-app
  then

  cmsgs-cnt 1 max allocate throw { kept }
  cmsgs-cnt 0 ?do i keep-from >= if 1 else 0 then kept i + c! loop

  \ Merge consecutive user tool_result messages so Rule 2 & Rule 3 are 1-to-1
  keep-from { prev-idx }
  cmsgs-cnt keep-from 1+ ?do
    i cmsg-role 0= prev-idx cmsg-role 0= and if
      i cmsg-json s" tool_result" s-contains?
      prev-idx cmsg-json s" tool_result" s-contains? and if
        tb buf-clear
        prev-idx cmsg-json 1- tb buf-app
        [char] , tb buf-push
        i cmsg-json 1 /string tb buf-app
        tb buf-str prev-idx cmsg-set-json
        0 kept i + c!
      else i to prev-idx then
    else i to prev-idx then
  loop

  cmsgs-cnt 1 max cells allocate throw { kidx }
  0 { kcnt }
  cmsgs-cnt keep-from ?do
    kept i + c@ if i kidx kcnt cells + ! kcnt 1+ to kcnt then
  loop

  \ Rule 2
  kcnt 0 ?do
    kidx i cells + @ { ci }
    ci cmsg-role 0= ci cmsg-json s" tool_result" s-contains? and if
      i 0> if kidx i 1- cells + @ else -1 then
      ci swap kept tb sbr-repair-one-rule2
    then
  loop

  \ Rule 3
  kcnt 0 ?do
    kidx i cells + @ { ci }
    kept ci + c@ ci cmsg-role 1 = and ci cmsg-json s" tool_use" s-contains? and if
      i 1+ kcnt < if kidx i 1+ cells + @ else -1 then
      dup 0>= if dup kept + c@ 0= if drop -1 then then
      ci swap kept tb sbr-repair-one-rule3
    then
  loop

  \ Emit final canonical JSON array
  [char] [ out-msgs buf-push
  0 { emitted }
  kcnt 0 ?do
    kidx i cells + @ { ci }
    kept ci + c@ if
      emitted 0= ci cmsg-role 1 = and 0= if
        emitted 0> if [char] , out-msgs buf-push then
        s" {" out-msgs buf-app
        s" role" out-msgs jb-key
        ci cmsg-role 1 = if s" assistant" else s" user" then out-msgs jb-str
        s" ," out-msgs buf-app
        s" content" out-msgs jb-key
        ci cmsg-json out-msgs buf-app
        s" }" out-msgs buf-app
        emitted 1+ to emitted
      then
    then
  loop
  [char] ] out-msgs buf-push

  kidx free drop
  kept free drop
  tb buf-free ;
