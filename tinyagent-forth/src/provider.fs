\ OpenAI Chat Completions & Anthropic Messages streaming SSE provider via curl -K -

\ Provider IDs
0 constant PROV_OPENAI
1 constant PROV_ANTHROPIC

\ Config globals (populated by main.fs)
create cfg-ag-prov   3 cells allot    \ per-agent PROV_OPENAI / PROV_ANTHROPIC
create cfg-ag-mod-a  3 cells allot    \ per-agent model string ptr
create cfg-ag-mod-n  3 cells allot    \ per-agent model string len

0 value cfg-openai-key-a     0 value cfg-openai-key-n
0 value cfg-anthropic-key-a  0 value cfg-anthropic-key-n
0 value cfg-openai-base-a    0 value cfg-openai-base-n
0 value cfg-anthropic-base-a 0 value cfg-anthropic-base-n
0 value cfg-reasoning-a      0 value cfg-reasoning-n
1000000 value cfg-ctx-window
60 value cfg-idle-timeout-s

: ag-prov  ( ag -- p )   cells cfg-ag-prov + @ ;
: ag-model ( ag -- a n ) dup cells cfg-ag-mod-a + @ swap cells cfg-ag-mod-n + @ ;

\ ── Curl config quoting ──────────────────────────────────────────────────────
: curl-quote ( a n b -- )
  { a n b }
  [char] " b buf-push
  n 0 ?do
    a i + c@ dup [char] " = over [char] \ = or if [char] \ b buf-push then
    b buf-push
  loop
  [char] " b buf-push ;

: build-curl-config ( prov body-path-a body-path-n out -- )
  { prov ba bn out }
  out buf-clear
  256 buf-new { urlb }
  256 buf-new { authb }
  prov PROV_ANTHROPIC = if
    cfg-anthropic-base-a cfg-anthropic-base-n strip-trailing-slash urlb buf-app
    s" /v1/messages" urlb buf-app
    s" x-api-key: " authb buf-app
    cfg-anthropic-key-a cfg-anthropic-key-n authb buf-app
  else
    cfg-openai-base-a cfg-openai-base-n strip-trailing-slash urlb buf-app
    s" /chat/completions" urlb buf-app
    s" Authorization: Bearer " authb buf-app
    cfg-openai-key-a cfg-openai-key-n authb buf-app
  then
  s" url = " out buf-app urlb buf-str out curl-quote s\" \n" out buf-app
  s\" header = \"Content-Type: application/json\"\n" out buf-app
  s\" header = \"Expect:\"\n" out buf-app
  s" header = " out buf-app authb buf-str out curl-quote s\" \n" out buf-app
  prov PROV_ANTHROPIC = if
    s\" header = \"anthropic-version: 2023-06-01\"\n" out buf-app
  then
  256 buf-new { atb }
  [char] @ atb buf-push ba bn atb buf-app
  s" data-binary = " out buf-app atb buf-str out curl-quote s\" \n" out buf-app
  atb buf-free urlb buf-free authb buf-free ;

\ ── OpenAI & Anthropic Payload Builders ──────────────────────────────────────
\ Input `msgs-a msgs-n` is the canonical JSON array from session-build-request:
\   [ {"role":"user"|"assistant", "content":[...]}, ... ]

: build-openai-payload ( ag sys-a sys-n msgs-a msgs-n stream? max-tok out -- )
  { ag sa sn ma mn stream? maxt out }
  out buf-clear
  s" {" out buf-app
  s" model" out jb-key ag ag-model out jb-str s" ," out buf-app
  s" stream" out jb-key stream? out jb-bool s" ," out buf-app
  s" max_completion_tokens" out jb-key maxt out buf-app-int s" ," out buf-app
  stream? if
    s\" \"stream_options\":{\"include_usage\":true}," out buf-app
  then
  cfg-reasoning-n 0> if
    s" reasoning_effort" out jb-key cfg-reasoning-a cfg-reasoning-n out jb-str s" ," out buf-app
  then
  s" tools" out jb-key ag out append-openai-tools s" ," out buf-app
  s" messages" out jb-key [char] [ out buf-push
  \ System message
  s" {" out buf-app s" role" out jb-key s" system" out jb-str s" ," out buf-app
  s" content" out jb-key sa sn out jb-str s" }" out buf-app

  \ Convert canonical messages to OpenAI messages
  ma mn j-parse { arr }
  arr 0>= if
    arr j-arr-len 0 ?do
      arr i j-arr-at { m }
      m s" role" j-get-str s" assistant" s= { is-asst }
      m s" content" j-get { c }
      c 0>= c j-type JT_ARR = and if
        is-asst if
          \ Collect text blocks and tool_use blocks
          256 buf-new { tb }
          256 buf-new { tcb }
          0 { tccnt }
          c j-arr-len 0 ?do
            c i j-arr-at { b }
            b s" type" j-get-str { bt bn }
            bt bn s" text" s= if
              b s" text" j-get-str tb buf-app
            else bt bn s" tool_use" s= if
              tccnt 0> if [char] , tcb buf-push then
              s" {" tcb buf-app
              s" id" tcb jb-key b s" id" j-get-str tcb jb-str s" ," tcb buf-app
              s" type" tcb jb-key s" function" tcb jb-str s" ," tcb buf-app
              s" function" tcb jb-key s" {" tcb buf-app
              s" name" tcb jb-key b s" name" j-get-str tcb jb-str s" ," tcb buf-app
              s" arguments" tcb jb-key
              b s" input" j-get dup 0>= if j-raw-slice else drop s" {}" then tcb jb-str
              s" }}" tcb buf-app
              tccnt 1+ to tccnt
            then then
          loop
          s" ,{" out buf-app s" role" out jb-key s" assistant" out jb-str s" ," out buf-app
          s" content" out jb-key
          tb buf-len 0> if tb buf-str out jb-str else s" null" out buf-app then
          tccnt 0> if
            s" ," out buf-app s" tool_calls" out jb-key
            [char] [ out buf-push tcb buf-str out buf-app [char] ] out buf-push
          then
          s" }" out buf-app
          tb buf-free tcb buf-free
        else
          \ User message: emit tool_result blocks as separate role="tool" messages, text as role="user"
          256 buf-new { utb }
          c j-arr-len 0 ?do
            c i j-arr-at { b }
            b s" type" j-get-str { bt bn }
            bt bn s" tool_result" s= if
              s" ,{" out buf-app
              s" role" out jb-key s" tool" out jb-str s" ," out buf-app
              s" tool_call_id" out jb-key b s" tool_use_id" j-get-str out jb-str s" ," out buf-app
              s" content" out jb-key b s" content" j-get-str out jb-str
              s" }" out buf-app
            else bt bn s" text" s= if
              b s" text" j-get-str utb buf-app
            then then
          loop
          utb buf-len 0> if
            s" ,{" out buf-app
            s" role" out jb-key s" user" out jb-str s" ," out buf-app
            s" content" out jb-key utb buf-str out jb-str
            s" }" out buf-app
          then
          utb buf-free
        then
      then
    loop
  then
  s" ]}" out buf-app ;

: build-anthropic-payload ( ag sys-a sys-n msgs-a msgs-n stream? max-tok out -- )
  { ag sa sn ma mn stream? maxt out }
  out buf-clear
  s" {" out buf-app
  s" model" out jb-key ag ag-model out jb-str s" ," out buf-app
  s" stream" out jb-key stream? out jb-bool s" ," out buf-app
  s" max_tokens" out jb-key maxt out buf-app-int s" ," out buf-app
  s" system" out jb-key sa sn out jb-str s" ," out buf-app
  s" tools" out jb-key ag out append-anthropic-tools s" ," out buf-app
  s" messages" out jb-key [char] [ out buf-push

  \ Rule 5: merge consecutive same-role messages into one content array
  ma mn j-parse { arr }
  arr 0>= if
    -1 { cur-role }   \ -1=none, 0=user, 1=assistant
    0 { mcnt }
    arr j-arr-len 0 ?do
      arr i j-arr-at { m }
      m s" role" j-get-str s" assistant" s= if 1 else 0 then { r }
      m s" content" j-get { c }
      c 0>= c j-type JT_ARR = and c j-arr-len 0> and if
        r cur-role = if
          \ Append blocks inside currently open content array
          c j-arr-len 0 ?do
            [char] , out buf-push
            c i j-arr-at j-raw-slice out buf-app
          loop
        else
          cur-role 0>= if s" ]}" out buf-app then
          mcnt 0> if [char] , out buf-push then
          s" {" out buf-app
          s" role" out jb-key r 1 = if s" assistant" else s" user" then out jb-str
          s" ," out buf-app s" content" out jb-key [char] [ out buf-push
          c j-arr-len 0 ?do
            i 0> if [char] , out buf-push then
            c i j-arr-at j-raw-slice out buf-app
          loop
          r to cur-role
          mcnt 1+ to mcnt
        then
      then
    loop
    cur-role 0>= if s" ]}" out buf-app then
  then
  s" ]}" out buf-app ;

\ ── HTTP Header Parsing & Error Extraction ───────────────────────────────────
\ Find \r\n\r\n or \n\n in (a n) -> (hdr-len body-off found?)
: find-header-end ( a n -- hlen boff found? )
  { a n }
  n 0 ?do
    i 3 + n < if
      a i + c@ 13 = a i 1+ + c@ 10 = and a i 2 + + c@ 13 = and a i 3 + + c@ 10 = and if
        i i 4 + true unloop exit
      then
    then
    i 1+ n < if
      a i + c@ 10 = a i 1+ + c@ 10 = and if
        i i 2 + true unloop exit
      then
    then
  loop
  0 0 false ;

: parse-http-status ( a n -- code )
  { a n }
  a n 10 s-index-char dup 0>= if to n else drop then
  a n 32 s-index-char dup 0< if drop 0 exit then
  1+ { sp }
  sp n >= if 0 exit then
  a sp + n sp - s-trim { rest rn }
  rest rn 32 s-index-char dup 0>= if to rn else drop then
  rest rn s-parse-int if else drop 0 then ;

: extract-http-error ( status body-a body-n out -- )
  { st ba bn out }
  out buf-clear
  ba bn s-trim { ta tn }
  tn 0> if
    ta tn j-parse { d }
    d 0>= d j-type JT_OBJ = and if
      d s" error" j-get { ed }
      ed 0>= ed j-type JT_OBJ = and if
        ed s" message" j-get-str dup 0> if out buf-app exit else 2drop then
      then
      d s" message" j-get-str dup 0> if out buf-app exit else 2drop then
    then
    s" HTTP " out buf-app st out buf-app-int s" : " out buf-app
    ta tn 200 out first-line-trunc exit
  then
  s" HTTP " out buf-app st out buf-app-int ;

\ ── Streaming State & Results ────────────────────────────────────────────────
0 constant ST_OK
1 constant ST_ERROR
2 constant ST_CANCELLED

0 value st-status
0 value st-text-buf
0 value st-err-buf
0 value st-stop-buf
false value st-prefix-printed?
false value st-ended-nl?
false value st-done-seen?
false value st-has-usage?
0 value st-in-tok
0 value st-out-tok
0 value st-cache-tok

\ Accumulated tool calls (max 64 per turn)
\ Each slot: id-ptr, id-len, name-ptr, name-len, args-buf (dynamic buf), idx-key
6 cells constant /tcall
create st-tcalls 64 /tcall * allot
0 value st-tcall-cnt

: st-tcalls-clear ( -- )
  st-tcall-cnt 0 ?do
    st-tcalls i /tcall * + { s }
    s @ ?dup if free drop then
    s 2 cells + @ ?dup if free drop then
    s 4 cells + @ ?dup if buf-free then
  loop
  0 to st-tcall-cnt ;

: st-tcall-find-by-idx ( idxkey -- slot-i|-1 )
  { k }
  st-tcall-cnt 0 ?do
    st-tcalls i /tcall * + 5 cells + @ k = if i unloop exit then
  loop -1 ;

: st-tcall-get-or-add ( idxkey -- slot-i )
  { k }
  k st-tcall-find-by-idx dup 0>= if exit then drop
  st-tcall-cnt 64 >= if 63 exit then
  st-tcall-cnt { i }
  st-tcalls i /tcall * + { s }
  0 s ! 0 s cell+ !
  0 s 2 cells + ! 0 s 3 cells + !
  128 buf-new s 4 cells + !
  k s 5 cells + !
  st-tcall-cnt 1+ to st-tcall-cnt
  i ;

: st-tcall-set-id ( a n i -- )
  /tcall * st-tcalls + { s }
  s @ ?dup if free drop then
  s-dup s cell+ ! s ! ;

: st-tcall-set-name ( a n i -- )
  /tcall * st-tcalls + { s }
  s 2 cells + @ ?dup if free drop then
  s-dup s 3 cells + ! s 2 cells + ! ;

: st-tcall-app-args ( a n i -- )
  /tcall * st-tcalls + 4 cells + @ buf-app ;

: st-tcall-id   ( i -- a n ) /tcall * st-tcalls + dup @ swap cell+ @ ;
: st-tcall-name ( i -- a n ) /tcall * st-tcalls + dup 2 cells + @ swap 3 cells + @ ;
: st-tcall-args ( i -- a n ) /tcall * st-tcalls + 4 cells + @ buf-str ;

: st-reset ( -- )
  st-text-buf 0= if 1024 buf-new to st-text-buf then
  st-err-buf  0= if 256 buf-new to st-err-buf then
  st-stop-buf 0= if 64 buf-new to st-stop-buf then
  st-text-buf buf-clear
  st-err-buf buf-clear
  st-stop-buf buf-clear s" end_turn" st-stop-buf buf-app
  st-tcalls-clear
  ST_OK to st-status
  false to st-prefix-printed?
  false to st-ended-nl?
  false to st-done-seen?
  false to st-has-usage?
  0 to st-in-tok 0 to st-out-tok 0 to st-cache-tok ;

: st-emit-text ( ag a n -- )
  { ag a n }
  n 0<= if exit then
  st-prefix-printed? 0= if
    ag print-agent-prefix
    true to st-prefix-printed?
  then
  a n out-str
  a n st-text-buf buf-app
  a n + 1- c@ 10 = to st-ended-nl? ;

\ ── SSE Frame Processors (OpenAI & Anthropic) ────────────────────────────────
: process-openai-frame ( ag data-a data-n -- )
  { ag da dn }
  da dn s-trim { ta tn }
  tn 0= if exit then
  ta tn s" [DONE]" s= if true to st-done-seen? exit then
  ta tn j-parse { d }
  d 0< d j-type JT_OBJ <> or if exit then
  \ Check error object
  d s" error" j-get { ed }
  ed 0>= ed j-type JT_OBJ = and if
    ed s" message" j-get-str dup 0> if st-err-buf buf-app else 2drop s" provider error" st-err-buf buf-app then
    ST_ERROR to st-status exit
  then
  \ Check usage
  d s" usage" j-get { u }
  u 0>= u j-type JT_OBJ = and if
    u s" prompt_tokens" j-get 0 j-int-val to st-in-tok
    u s" completion_tokens" j-get 0 j-int-val to st-out-tok
    u s" prompt_tokens_details" j-get { ptd }
    ptd 0>= ptd j-type JT_OBJ = and if
      ptd s" cached_tokens" j-get 0 j-int-val to st-cache-tok
    then
    true to st-has-usage?
  then
  \ Check choices[0]
  d s" choices" j-get { chs }
  chs 0< chs j-type JT_ARR <> or chs j-arr-len 0= or if exit then
  chs 0 j-arr-at { ch }
  ch s" finish_reason" j-get-str dup 0> if
    st-stop-buf buf-clear
    2dup s" stop" s= if 2drop s" end_turn" st-stop-buf buf-app
    else 2dup s" tool_calls" s= if 2drop s" tool_use" st-stop-buf buf-app
    else 2dup s" length" s= if 2drop s" max_tokens" st-stop-buf buf-app
    else st-stop-buf buf-app then then then
  else 2drop then
  ch s" delta" j-get { dl }
  dl 0< dl j-type JT_OBJ <> or if exit then
  dl s" content" j-get-str dup 0> if ag -rot st-emit-text else 2drop then
  dl s" tool_calls" j-get { tcs }
  tcs 0>= tcs j-type JT_ARR = and if
    tcs j-arr-len 0 ?do
      tcs i j-arr-at { tc }
      tc s" index" j-get 0 j-int-val st-tcall-get-or-add { slot }
      tc s" id" j-get-str dup 0> if slot st-tcall-set-id else 2drop then
      tc s" function" j-get { fn }
      fn 0>= fn j-type JT_OBJ = and if
        fn s" name" j-get-str dup 0> if slot st-tcall-set-name else 2drop then
        fn s" arguments" j-get-str dup 0> if slot st-tcall-app-args else 2drop then
      then
    loop
  then ;

: process-anthropic-frame ( ag ev-a ev-n data-a data-n -- )
  { ag ea en da dn }
  da dn s-trim { ta tn }
  tn 0= if exit then
  ta tn j-parse { d }
  d 0< d j-type JT_OBJ <> or if exit then
  d s" type" j-get-str dup 0= if 2drop ea en then { typ tn2 }
  typ tn2 s" error" s= if
    d s" error" j-get { ed }
    ed 0>= ed j-type JT_OBJ = and if
      ed s" message" j-get-str dup 0> if st-err-buf buf-app else 2drop s" provider error" st-err-buf buf-app then
    else s" provider error" st-err-buf buf-app then
    ST_ERROR to st-status exit
  then
  typ tn2 s" message_stop" s= if true to st-done-seen? exit then
  typ tn2 s" message_start" s= if
    d s" message" j-get { msg }
    msg 0>= msg j-type JT_OBJ = and if
      msg s" usage" j-get { u }
      u 0>= u j-type JT_OBJ = and if
        u s" input_tokens" j-get 0 j-int-val to st-in-tok
        u s" cache_read_input_tokens" j-get 0 j-int-val to st-cache-tok
        true to st-has-usage?
      then
    then exit
  then
  typ tn2 s" message_delta" s= if
    d s" delta" j-get { dl }
    dl 0>= dl j-type JT_OBJ = and if
      dl s" stop_reason" j-get-str dup 0> if
        st-stop-buf buf-clear st-stop-buf buf-app
      else 2drop then
    then
    d s" usage" j-get { u }
    u 0>= u j-type JT_OBJ = and if
      u s" output_tokens" j-get 0 j-int-val to st-out-tok
      true to st-has-usage?
    then exit
  then
  typ tn2 s" content_block_start" s= if
    d s" index" j-get 0 j-int-val { idx }
    d s" content_block" j-get { cb }
    cb 0>= cb j-type JT_OBJ = and if
      cb s" type" j-get-str s" tool_use" s= if
        idx st-tcall-get-or-add { slot }
        cb s" id" j-get-str slot st-tcall-set-id
        cb s" name" j-get-str slot st-tcall-set-name
      then
    then exit
  then
  typ tn2 s" content_block_delta" s= if
    d s" index" j-get 0 j-int-val { idx }
    d s" delta" j-get { dl }
    dl 0>= dl j-type JT_OBJ = and if
      dl s" type" j-get-str { dt dn2 }
      dt dn2 s" text_delta" s= if
        dl s" text" j-get-str ag -rot st-emit-text
      else dt dn2 s" input_json_delta" s= if
        idx st-tcall-find-by-idx dup 0>= if
          dl s" partial_json" j-get-str rot st-tcall-app-args
        else drop then
      then then
    then exit
  then ;

\ ── Curl Execution (streaming & debug-prompt) ────────────────────────────────
variable curl-in-fd
variable curl-out-fd
variable curl-err-fd
create curl-tmp-path 512 allot
create curl-io-chunk 4096 allot

: dispatch-sse-frame ( prov ag ev-buf data-buf -- )
  { prov ag evb datab }
  datab buf-len 0= if exit then
  prov PROV_ANTHROPIC = if
    ag evb buf-str datab buf-str process-anthropic-frame
  else
    ag datab buf-str process-openai-frame
  then
  evb buf-clear
  datab buf-clear ;

: handle-sse-line ( prov ag la ln ev-buf data-buf -- )
  { prov ag la ln evb datab }
  \ Strip trailing \r
  ln 0> if la ln + 1- c@ 13 = if ln 1- to ln then then
  ln 0= if
    prov ag evb datab dispatch-sse-frame exit
  then
  la c@ [char] : = if exit then \ SSE comment
  la ln s" event:" s-prefix? if
    evb buf-clear
    la 6 + ln 6 - s-trim evb buf-app exit
  then
  la ln s" data:" s-prefix? if
    la 5 + ln 5 - { va vn }
    vn 0> if va c@ 32 = if va 1+ to va vn 1- to vn then then
    datab buf-len 0> if 10 datab buf-push then
    va vn datab buf-app exit
  then ;

: stream-consume-headers ( rawb in-hdr http-st -- in-hdr' http-st' )
  { rawb in-hdr http-st }
  true { more }
  begin in-hdr more and while
    rawb buf-str find-header-end if
      { hlen boff }
      rawb buf-data hlen parse-http-status to http-st
      rawb buf-len boff - { rem }
      rem 0> if rawb buf-data boff + rawb buf-data rem move then
      rem rawb cell+ !
      http-st 100 >= http-st 200 < and 0= if false to in-hdr then
    else
      2drop false to more
    then
  repeat
  in-hdr http-st ;

: stream-drain-lines ( prov ag rawb evb datab -- )
  { prov ag rawb evb datab }
  begin
    rawb buf-str 10 s-index-char dup 0>=
  while
    { nl }
    prov ag rawb buf-data nl evb datab handle-sse-line
    rawb buf-len nl - 1- { rem }
    rem 0> if rawb buf-data nl + 1+ rawb buf-data rem move then
    rem rawb cell+ !
    st-status ST_ERROR = st-done-seen? or if exit then
  repeat drop ;

: run-stream-once ( prov ag payload-a payload-n -- retryable? )
  { prov ag pa pn }
  st-reset
  curl-tmp-path 512 ta-mktemp-0600 { tlen }
  tlen 0<= if
    s" failed to create temp file" st-err-buf buf-app
    ST_ERROR to st-status false exit
  then
  curl-tmp-path tlen pa pn ta-write-file-0600 0<> if
    curl-tmp-path tlen ta-unlink drop
    s" failed to write temp body" st-err-buf buf-app
    ST_ERROR to st-status false exit
  then
  512 buf-new { cfgb }
  prov curl-tmp-path tlen cfgb build-curl-config

  curl-in-fd curl-out-fd curl-err-fd ta-spawn-curl { pid }
  pid 0<= if
    cfgb buf-free curl-tmp-path tlen ta-unlink drop
    s" failed to spawn curl" st-err-buf buf-app
    ST_ERROR to st-status false exit
  then
  curl-in-fd @ cfgb buf-str ta-write-fd drop
  curl-in-fd @ ta-close-fd
  cfgb buf-free

  pid ta-set-active-child
  4096 buf-new { rawb }
  512  buf-new { errb }
  128  buf-new { evb }
  1024 buf-new { datab }
  true { in-hdr }
  0 { http-st }
  false { timed-out }
  false { cancelled }
  ta-now-ms { last-data }

  false { done-loop }
  begin
    st-status ST_ERROR = st-done-seen? or done-loop or 0=
  while
    ta-sigint-flag if
      true to cancelled
      pid 500 ta-kill-pgrp
      true to done-loop
    else
      curl-out-fd @ curl-io-chunk 4096 100 ta-poll-read { n }
      n -2 = if
      else n -1 = if
        ta-now-ms last-data - cfg-idle-timeout-s 1000 * >= if
          true to timed-out
          pid 500 ta-kill-pgrp
          true to done-loop
        then
      else n 0= if
        true to done-loop
      else
        ta-now-ms to last-data
        curl-io-chunk n rawb buf-app
        rawb in-hdr http-st stream-consume-headers to http-st to in-hdr
        in-hdr 0= if
          http-st 200 < http-st 300 >= or if
            rawb buf-str errb buf-app
            rawb buf-clear
          else
            prov ag rawb evb datab stream-drain-lines
          then
        then
      then then then
    then
  repeat

  \ Flush trailing buffered SSE line/frame if clean EOF
  cancelled 0= timed-out 0= and in-hdr 0= and http-st 200 >= and http-st 300 < and
  st-status ST_ERROR <> and st-done-seen? 0= and if
    rawb buf-len 0> if
      prov ag rawb buf-str evb datab handle-sse-line
    then
    prov ag evb datab dispatch-sse-frame
  then

  0 ta-set-active-child
  st-prefix-printed? st-ended-nl? 0= and if out-nl then

  \ Drain curl stderr
  256 buf-new { cerr }
  begin
    curl-err-fd @ curl-io-chunk 4096 50 ta-poll-read dup 0>
  while
    curl-io-chunk swap cerr buf-app
  repeat drop

  curl-out-fd @ ta-close-fd
  curl-err-fd @ ta-close-fd
  curl-tmp-path tlen ta-unlink drop

  false { retryable }
  0 { ec }
  cancelled if
    ST_CANCELLED to st-status
    s" cancelled" st-stop-buf buf-clear st-stop-buf buf-app
  else timed-out if
    ST_ERROR to st-status
    s" no data from " st-err-buf buf-app
    prov PROV_ANTHROPIC = if s" anthropic" else s" openai" then st-err-buf buf-app
    s"  for " st-err-buf buf-app cfg-idle-timeout-s st-err-buf buf-app-int s" s" st-err-buf buf-app
  else st-status ST_ERROR = if
    pid 200 ta-kill-pgrp
  else in-hdr if
    pid ta-waitpid to ec
    ST_ERROR to st-status
    cerr buf-str s-trim dup 0> if st-err-buf buf-app
    else 2drop s" transport error (curl exit " st-err-buf buf-app ec st-err-buf buf-app-int s" )" st-err-buf buf-app then
    true to retryable
  else http-st 200 < http-st 300 >= or if
    pid ta-waitpid drop
    ST_ERROR to st-status
    http-st errb buf-str st-err-buf extract-http-error
    http-st 429 = http-st 500 >= or to retryable
  else
    pid ta-waitpid to ec
    ec 0<> st-done-seen? 0= and if
      ST_ERROR to st-status
      cerr buf-str s-trim dup 0> if st-err-buf buf-app
      else 2drop s" transport error (curl exit " st-err-buf buf-app ec st-err-buf buf-app-int s" )" st-err-buf buf-app then
      true to retryable
    else
      st-tcall-cnt 0> if
        st-stop-buf buf-clear s" tool_use" st-stop-buf buf-app
      then
    then
  then then then then then

  rawb buf-free errb buf-free evb buf-free datab buf-free cerr buf-free
  retryable ;

\ Streaming provider call with single 2s retry on 429/5xx/transport
: provider-stream ( ag sys-a sys-n msgs-a msgs-n -- )
  { ag sa sn ma mn }
  ag ag-prov { prov }
  4096 buf-new { pay }
  prov PROV_ANTHROPIC = if
    ag sa sn ma mn true 32000 pay build-anthropic-payload
  else
    ag sa sn ma mn true 32000 pay build-openai-payload
  then
  prov ag pay buf-str run-stream-once drop
  pay buf-free ;

\ Non-streaming --debug-prompt
: provider-debug-prompt ( ag sys-a sys-n user-a user-n out-json out-err -- ok? )
  { ag sa sn ua un outj oute }
  outj buf-clear oute buf-clear
  ag ag-prov { prov }
  \ Build single-message canonical array
  512 buf-new { mb }
  s" [{" mb buf-app
  s" role" mb jb-key s" user" mb jb-str s" ," mb buf-app
  s" content" mb jb-key s" [{" mb buf-app
  s" type" mb jb-key s" text" mb jb-str s" ," mb buf-app
  s" text" mb jb-key ua un mb jb-str
  s" }]}]" mb buf-app

  4096 buf-new { pay }
  prov PROV_ANTHROPIC = if
    ag sa sn mb buf-str false 1024 pay build-anthropic-payload
  else
    ag sa sn mb buf-str false 1024 pay build-openai-payload
  then
  mb buf-free

  curl-tmp-path 512 ta-mktemp-0600 { tlen }
  tlen 0<= if
    pay buf-free s" failed to create temp file" oute buf-app false exit
  then
  curl-tmp-path tlen pay buf-str ta-write-file-0600 drop
  pay buf-free

  512 buf-new { cfgb }
  prov curl-tmp-path tlen cfgb build-curl-config
  curl-in-fd curl-out-fd curl-err-fd ta-spawn-curl { pid }
  pid 0<= if
    cfgb buf-free curl-tmp-path tlen ta-unlink drop
    s" failed to spawn curl" oute buf-app false exit
  then
  curl-in-fd @ cfgb buf-str ta-write-fd drop
  curl-in-fd @ ta-close-fd
  cfgb buf-free

  4096 buf-new { raw }
  begin
    curl-out-fd @ curl-io-chunk 4096 60000 ta-poll-read dup 0>
  while
    curl-io-chunk swap raw buf-app
  repeat drop
  256 buf-new { cerr }
  begin
    curl-err-fd @ curl-io-chunk 4096 50 ta-poll-read dup 0>
  while
    curl-io-chunk swap cerr buf-app
  repeat drop
  curl-out-fd @ ta-close-fd
  curl-err-fd @ ta-close-fd
  pid ta-waitpid { ec }
  curl-tmp-path tlen ta-unlink drop

  ec 0<> if
    cerr buf-str s-trim dup 0> if oute buf-app else 2drop s" curl failed" oute buf-app then
    raw buf-free cerr buf-free false exit
  then
  \ Strip all headers (skip 1xx)
  raw true 0 stream-consume-headers { http-st } drop
  http-st 200 >= http-st 300 < and if
    raw buf-str outj buf-app
    raw buf-free cerr buf-free true
  else
    http-st raw buf-str oute extract-http-error
    raw buf-free cerr buf-free false
  then ;
