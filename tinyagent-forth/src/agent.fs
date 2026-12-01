\ 50-round-trip streaming agent loop + serial delegate

0 constant TR_OK
1 constant TR_ERROR
2 constant TR_CANCELLED
3 constant TR_LOOP_CAP

\ Render system prompt for `ag` with current cwd, branch, tools, tasks, history
: prepare-system-prompt ( ag hist-a hist-n out-sys -- )
  { ag ha hn out }
  512 buf-new { toolsb }
  512 buf-new { tasksb }
  ag toolsb format-tools-markdown
  tasksb get-active-task-md
  ag ag-model to pr-model-n to pr-model-a
  sess-cwd-a sess-cwd-n to pr-cwd-n to pr-cwd-a
  sess-branch-a sess-branch-n to pr-branch-n to pr-branch-a
  toolsb buf-str to pr-tools-n to pr-tools-a
  tasksb buf-str to pr-tasks-n to pr-tasks-a
  ha hn to pr-hist-n to pr-hist-a
  ag out render-system-prompt
  toolsb buf-free tasksb buf-free ;

\ Append assistant message entry to session log
: log-assistant-message ( ag text-a text-n tcalls-arr tcalls-cnt stop-a stop-n has-usage? in-t out-t cache-t -- )
  { ag ta tn tca tcc sa sn hasu it ot ct }
  1024 buf-new { b }
  s" " b buf-app
  s" type" b jb-key s" message" b jb-str s" ," b buf-app
  s" role" b jb-key s" assistant" b jb-str s" ," b buf-app
  s" agent" b jb-key ag agent-name b jb-str s" ," b buf-app
  s" content" b jb-key [char] [ b buf-push
  0 { cnt }
  tn 0> if
    s" {" b buf-app s" type" b jb-key s" text" b jb-str s" ," b buf-app
    s" text" b jb-key ta tn b jb-str s" }" b buf-app
    cnt 1+ to cnt
  then
  tcc 0 ?do
    tca i 6 * cells + { s }
    cnt 0> if [char] , b buf-push then
    s" {" b buf-app s" type" b jb-key s" tool_use" b jb-str s" ," b buf-app
    s" id" b jb-key s @ s cell+ @ b jb-str s" ," b buf-app
    s" name" b jb-key s 2 cells + @ s 3 cells + @ b jb-str s" ," b buf-app
    s" input" b jb-key
    s 4 cells + @ s 5 cells + @ { ia in }
    in 0> if ia in b buf-app else s" {}" b buf-app then
    s" }" b buf-app
    cnt 1+ to cnt
  loop
  [char] ] b buf-push
  s" ," b buf-app s" stop_reason" b jb-key sa sn b jb-str
  hasu if
    s" ," b buf-app s" usage" b jb-key s" {" b buf-app
    s" in" b jb-key it b buf-app-int s" ," b buf-app
    s" out" b jb-key ot b buf-app-int s" ," b buf-app
    s" cache_read" b jb-key ct b buf-app-int
    s" }" b buf-app
  then
  b buf-str session-append-body
  b buf-free ;

: log-tool-use ( ag cid-a cid-n name-a name-n input-a input-n -- )
  { ag ca cn na nn ia in }
  512 buf-new { b }
  s" type" b jb-key s" tool_use" b jb-str s" ," b buf-app
  s" agent" b jb-key ag agent-name b jb-str s" ," b buf-app
  s" call_id" b jb-key ca cn b jb-str s" ," b buf-app
  s" name" b jb-key na nn b jb-str s" ," b buf-app
  s" input" b jb-key in 0> if ia in b buf-app else s" {}" b buf-app then
  b buf-str session-append-body
  b buf-free ;

: log-tool-result ( ag cid-a cid-n content-a content-n is-err? trunc? orig-bytes -- )
  { ag ca cn xa xn iserr tr orig }
  xn 256 + buf-new { b }
  s" type" b jb-key s" tool_result" b jb-str s" ," b buf-app
  s" agent" b jb-key ag agent-name b jb-str s" ," b buf-app
  s" call_id" b jb-key ca cn b jb-str s" ," b buf-app
  s" content" b jb-key xa xn b jb-str s" ," b buf-app
  s" is_error" b jb-key iserr b jb-bool s" ," b buf-app
  s" truncated" b jb-key tr b jb-bool s" ," b buf-app
  s" original_bytes" b jb-key orig b buf-app-int
  b buf-str session-append-body
  b buf-free ;

: log-user-message ( ag text-a text-n -- )
  { ag ta tn }
  tn 256 + buf-new { b }
  s" type" b jb-key s" message" b jb-str s" ," b buf-app
  s" role" b jb-key s" user" b jb-str s" ," b buf-app
  s" agent" b jb-key ag agent-name b jb-str s" ," b buf-app
  s" content" b jb-key s" [{" b buf-app
  s" type" b jb-key s" text" b jb-str s" ," b buf-app
  s" text" b jb-key ta tn b jb-str
  s" }]" b buf-app
  b buf-str session-append-body
  b buf-free ;

: log-delegate-start ( ag target-a target-n pcid-a pcid-n prompt-a prompt-n -- )
  { ag ta tn ca cn pa pn }
  pn 256 + buf-new { b }
  s" type" b jb-key s" delegate_start" b jb-str s" ," b buf-app
  s" agent" b jb-key ag agent-name b jb-str s" ," b buf-app
  s" target" b jb-key ta tn b jb-str s" ," b buf-app
  s" parent_call_id" b jb-key ca cn b jb-str s" ," b buf-app
  s" brief" b jb-key pa pn b jb-str
  b buf-str session-append-body
  b buf-free ;

: log-delegate-end ( ag target-a target-n pcid-a pcid-n status-a status-n -- )
  { ag ta tn ca cn sa sn }
  256 buf-new { b }
  s" type" b jb-key s" delegate_end" b jb-str s" ," b buf-app
  s" agent" b jb-key ag agent-name b jb-str s" ," b buf-app
  s" target" b jb-key ta tn b jb-str s" ," b buf-app
  s" parent_call_id" b jb-key ca cn b jb-str s" ," b buf-app
  s" status" b jb-key sa sn b jb-str
  b buf-str session-append-body
  b buf-free ;

\ Snapshot current st-tcalls into a freshly allocated array (6 cells per call: id-a, id-n, name-a, name-n, args-a, args-n)
: snapshot-tcalls ( -- arr cnt )
  st-tcall-cnt { cnt }
  cnt 0= if 0 0 exit then
  cnt 6 * cells allocate throw { arr }
  cnt 0 ?do
    arr i 6 * cells + { dst }
    i st-tcall-id dup 0= if 2drop generate-uuid then s-dup dst cell+ ! dst !
    i st-tcall-name s-dup dst 3 cells + ! dst 2 cells + !
    i st-tcall-args s-trim { aa an }
    an 0= if s" {}" else
      \ Validate JSON; if invalid, fallback to "{}"
      aa an j-parse 0< if s" {}" else aa an then
    then
    s-dup dst 5 cells + ! dst 4 cells + !
  loop
  arr cnt ;

: free-tcalls-snap ( arr cnt -- )
  { arr cnt }
  arr 0= if exit then
  cnt 0 ?do
    arr i 6 * cells + { s }
    s @ ?dup if free drop then
    s 2 cells + @ ?dup if free drop then
    s 4 cells + @ ?dup if free drop then
  loop
  arr free drop ;

defer run-agent-loop ( ag is-sub? out-text-buf -- status )

: handle-delegate-call ( ag cid-a cid-n input-a input-n -- cancelled? )
  { ag ca cn ia in }
  ag ca cn s" delegate" ia in log-tool-use
  ia in j-parse { d }
  d 0< if
    ag ca cn s" invalid delegate arguments" true false 24 log-tool-result
    s" error: invalid delegate arguments" true print-delegate-end
    false exit
  then
  d s" agent" j-get-str s-dup { ta tn }
  d s" brief" j-get-str s-dup { pa pn }
  ta tn parse-agent 0= if
    drop
    ag ca cn s" unknown delegate agent" true false 22 log-tool-result
    s" error: unknown delegate agent" true print-delegate-end
    ta ?dup if free drop then pa ?dup if free drop then
    false exit
  then { target-ag }
  target-ag ag = if
    ag ca cn s" cannot delegate to self" true false 23 log-tool-result
    s" error: cannot delegate to self" true print-delegate-end
    ta free drop pa ?dup if free drop then
    false exit
  then
  pn 0= if
    ag ca cn s" missing required parameter: brief" true false 32 log-tool-result
    s" error: missing required parameter: brief" true print-delegate-end
    ta free drop pa ?dup if free drop then
    false exit
  then

  ta tn pa pn print-delegate-start
  ag ta tn ca cn pa pn log-delegate-start
  target-ag pa pn log-user-message

  1024 buf-new { sub-out }
  target-ag true sub-out run-agent-loop { sub-st }

  sub-st TR_CANCELLED = if
    ag ta tn ca cn s" cancelled" log-delegate-end
    s" cancelled" false print-delegate-end
    ag ca cn s" [cancelled by user]" true false 19 log-tool-result
    sub-out buf-free ta free drop pa free drop
    true exit
  then
  sub-st TR_OK = if
    ag ta tn ca cn s" ok" log-delegate-end
    64 buf-new { sb }
    sub-out buf-str utf8-char-count sb buf-app-int s"  chars" sb buf-app
    sb buf-str false print-delegate-end
    sb buf-free
    ag ca cn sub-out buf-str false false sub-out buf-len log-tool-result
  else
    ag ta tn ca cn s" error" log-delegate-end
    256 buf-new { eb }
    s" error: " eb buf-app
    sub-out buf-str dup 0> if 80 eb first-line-trunc else 2drop s" delegate failed" eb buf-app then
    eb buf-str true print-delegate-end
    eb buf-free
    ag ca cn sub-out buf-str dup 0= if 2drop s" delegate failed" then true false sub-out buf-len log-tool-result
  then
  sub-out buf-free ta free drop pa free drop
  false ;

: exec-tool-batch ( ag is-sub? tca tcc argb sumb -- cancelled? )
  { ag is-sub? tca tcc argb sumb }
  false { any-cancel }
  tcc 0 ?do
    tca i 6 * cells + { s }
    s @ s cell+ @ { cid-a cid-n }
    s 2 cells + @ s 3 cells + @ { nm-a nm-n }
    s 4 cells + @ s 5 cells + @ { in-a in-n }
    any-cancel 0= if
      nm-a nm-n s" delegate" s= if
        ag cid-a cid-n in-a in-n handle-delegate-call to any-cancel
      else
        ag cid-a cid-n nm-a nm-n in-a in-n log-tool-use
        nm-a nm-n in-a in-n argb format-tool-arg-summary
        nm-a nm-n argb buf-str print-tool-call
        ag nm-a nm-n in-a in-n dispatch-tool
        nm-a nm-n tres-buf buf-str tres-is-err? tres-hint-buf buf-str sumb format-tool-result-summary { errs }
        sumb buf-str errs print-tool-result
        ag cid-a cid-n tres-buf buf-str tres-is-err? tres-trunc? tres-orig-bytes log-tool-result
        tres-cancelled? if
          is-sub? 0= if print-cancelled-line then
          true to any-cancel
        then
      then
    then
  loop
  any-cancel ;

: run-agent-loop-impl ( ag is-sub? out-text-buf -- status )
  { ag is-sub? out-txt }
  out-txt buf-clear
  4096 buf-new { msgsb }
  512  buf-new { histb }
  4096 buf-new { sysb }
  256  buf-new { argb }
  256  buf-new { sumb }

  1 { round }
  TR_OK { final-st }

  begin
    round 50 > if
      is-sub? 0= if s" stopped after 50 model round-trips" print-error-line then
      out-txt buf-clear s" stopped after 50 model round-trips" out-txt buf-app
      TR_LOOP_CAP to final-st
      true
    else
      ag cfg-ctx-window msgsb histb session-build-request
      ag histb buf-str sysb prepare-system-prompt
      ag sysb buf-str msgsb buf-str provider-stream

      st-status ST_CANCELLED = if
        st-text-buf buf-len 0> if
          ag st-text-buf buf-str 0 0 s" cancelled" false 0 0 0 log-assistant-message
        then
        is-sub? 0= if print-cancelled-line then
        TR_CANCELLED to final-st
        true
      else st-status ST_ERROR = if
        is-sub? 0= if st-err-buf buf-str print-error-line then
        out-txt buf-clear st-err-buf buf-str out-txt buf-app
        TR_ERROR to final-st
        true
      else
        snapshot-tcalls { tca tcc }
        st-text-buf buf-str s-dup { txta txtn }
        st-stop-buf buf-str s-dup { stopa stopn }
        txtn 0> if out-txt buf-clear txta txtn out-txt buf-app then

        ag txta txtn tca tcc stopa stopn st-has-usage? st-in-tok st-out-tok st-cache-tok log-assistant-message
        txta ?dup if free drop then
        stopa ?dup if free drop then

        tcc 0= if
          tca tcc free-tcalls-snap
          TR_OK to final-st
          true
        else
          ag is-sub? tca tcc argb sumb exec-tool-batch { any-cancel }
          tca tcc free-tcalls-snap
          any-cancel if
            TR_CANCELLED to final-st
            true
          else
            round 1+ to round
            false
          then
        then
      then then
    then
  until

  msgsb buf-free histb buf-free sysb buf-free argb buf-free sumb buf-free
  final-st ;
' run-agent-loop-impl is run-agent-loop
