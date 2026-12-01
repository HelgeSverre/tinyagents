\ Hand-rolled JSON builder & arena parser in pure Forth

\ ── JSON Emitter ─────────────────────────────────────────────────────────────

: jb-hex ( n -- c )
  15 and dup 10 < if [char] 0 + else 10 - [char] a + then ;

: jb-str ( a n b -- )
  { a n b }
  [char] " b buf-push
  n 0 ?do
    a i + c@ { c }
    c case
      [char] " of s\" \\\"" b buf-app endof
      [char] \ of s\" \\\\" b buf-app endof
      8        of s" \b" b buf-app endof
      12       of s" \f" b buf-app endof
      10       of s" \n" b buf-app endof
      13       of s" \r" b buf-app endof
      9        of s" \t" b buf-app endof
      dup 32 < if
        s" \u00" b buf-app
        dup 4 rshift jb-hex b buf-push
        dup 15 and   jb-hex b buf-push
      else
        dup b buf-push
      then
    endcase
  loop
  [char] " b buf-push ;

: jb-key ( a n b -- )
  dup >r jb-str [char] : r> buf-push ;

: jb-bool ( flag b -- )
  swap if s" true" else s" false" then rot buf-app ;

\ ── JSON Arena Parser ────────────────────────────────────────────────────────
\ Node types:
0 constant JT_NULL
1 constant JT_BOOL
2 constant JT_INT
3 constant JT_STR
4 constant JT_ARR
5 constant JT_OBJ

\ Each node is 8 cells (64 bytes):
\  +0: type
\  +1: val (bool/int, or str ptr, or first-child node idx for arr/obj, -1 if empty)
\  +2: len (str len, or child count for arr/obj)
\  +3: raw-start (offset in source string)
\  +4: raw-len   (byte length in source string)
\  +5: next-sibling (node idx or -1)
\  +6: key-ptr (for object entries, 0 otherwise)
\  +7: key-len
8 cells constant /jnode

0 value j-nodes
0 value j-ncount
0 value j-ncap
0 value j-src-a
0 value j-src-n
0 value j-pos
0 value j-strbuf   \ single growable string pool for unescaped strings

: j-arena-init ( -- )
  j-nodes 0= if
    1024 to j-ncap
    j-ncap /jnode * allocate throw to j-nodes
    4096 buf-new to j-strbuf
  then
  0 to j-ncount
  j-strbuf buf-clear ;

: j-node-addr ( idx -- addr ) /jnode * j-nodes + ;
: j-type  ( idx -- t ) dup 0< if drop JT_NULL exit then j-node-addr @ ;
: j-val   ( idx -- v ) dup 0< if drop 0 exit then j-node-addr cell+ @ ;
: j-len   ( idx -- n ) dup 0< if drop 0 exit then j-node-addr 2 cells + @ ;
: j-rstart ( idx -- o ) j-node-addr 3 cells + @ ;
: j-rlen   ( idx -- n ) j-node-addr 4 cells + @ ;
: j-next  ( idx -- i ) dup 0< if drop -1 exit then j-node-addr 5 cells + @ ;
: j-kptr  ( idx -- a ) j-node-addr 6 cells + @ ;
: j-klen  ( idx -- n ) j-node-addr 7 cells + @ ;

: j-alloc-node ( type -- idx )
  { typ }
  j-ncount j-ncap >= if
    j-ncap 2* to j-ncap
    j-nodes j-ncap /jnode * resize throw to j-nodes
  then
  j-ncount { idx }
  idx 1+ to j-ncount
  idx j-node-addr { na }
  typ na !
  -1 na cell+ !
  0  na 2 cells + !
  0  na 3 cells + !
  0  na 4 cells + !
  -1 na 5 cells + !
  0  na 6 cells + !
  0  na 7 cells + !
  idx ;

: j-peek ( -- c|-1 )
  j-pos j-src-n >= if -1 else j-src-a j-pos + c@ then ;

: j-skip-ws ( -- )
  begin j-peek dup 0>= while
    ws-char? while j-pos 1+ to j-pos
  repeat else drop then ;

: hex-val ( c -- n|-1 )
  dup [char] 0 [char] 9 in-range? if [char] 0 - exit then
  dup [char] a [char] f in-range? if [char] a - 10 + exit then
  dup [char] A [char] F in-range? if [char] A - 10 + exit then
  drop -1 ;

: j-parse-hex4 ( -- val ok )
  j-pos 4 + j-src-n > if 0 false exit then
  0 { acc }
  4 0 ?do
    j-src-a j-pos + c@ hex-val dup 0< if drop 0 false unloop exit then
    acc 4 lshift or to acc
    j-pos 1+ to j-pos
  loop
  acc true ;

\ Parse JSON string starting at opening '"' -> (pool-off len ok)
: j-parse-str-pool ( -- off len ok )
  j-peek [char] " <> if 0 0 false exit then
  j-pos 1+ to j-pos
  j-strbuf buf-len { start-off }
  begin j-pos j-src-n < while
    j-src-a j-pos + c@ { c }
    j-pos 1+ to j-pos
    c [char] " = if
      start-off j-strbuf buf-len start-off - true exit
    then
    c [char] \ = if
      j-pos j-src-n >= if 0 0 false exit then
      j-src-a j-pos + c@ { e }
      j-pos 1+ to j-pos
      e case
        [char] " of [char] " j-strbuf buf-push endof
        [char] \ of [char] \ j-strbuf buf-push endof
        [char] / of [char] / j-strbuf buf-push endof
        [char] b of 8  j-strbuf buf-push endof
        [char] f of 12 j-strbuf buf-push endof
        [char] n of 10 j-strbuf buf-push endof
        [char] r of 13 j-strbuf buf-push endof
        [char] t of 9  j-strbuf buf-push endof
        [char] u of
          j-parse-hex4 0= if drop 0 0 false exit then { cp }
          \ Handle UTF-16 surrogate pair
          cp $D800 $DBFF in-range? if
            j-pos 2 + j-src-n <= if
              j-src-a j-pos + c@ [char] \ =
              j-src-a j-pos 1+ + c@ [char] u = and if
                j-pos 2 + to j-pos
                j-parse-hex4 if { lo }
                  lo $DC00 $DFFF in-range? if
                    $10000 cp $D800 - 10 lshift + lo $DC00 - + to cp
                  then
                else drop then
              then
            then
          then
          cp j-strbuf utf8-encode
        endof
        dup j-strbuf buf-push
      endcase
    else
      c j-strbuf buf-push
    then
  repeat
  0 0 false ;

defer j-parse-val ( -- idx|-1 )

: j-parse-string ( -- idx|-1 )
  j-pos { rs }
  j-parse-str-pool 0= if 2drop -1 exit then
  { off slen }
  JT_STR j-alloc-node { idx }
  off idx j-node-addr cell+ !
  slen idx j-node-addr 2 cells + !
  rs idx j-node-addr 3 cells + !
  j-pos rs - idx j-node-addr 4 cells + !
  idx ;

: j-parse-number ( -- idx|-1 )
  j-pos { rs }
  false { neg }
  j-peek [char] - = if true to neg j-pos 1+ to j-pos then
  0 { acc }
  0 { digits }
  begin j-peek dup [char] 0 [char] 9 in-range? while
    [char] 0 - acc 10 * + to acc
    digits 1+ to digits
    j-pos 1+ to j-pos
  repeat drop
  digits 0= if -1 exit then
  \ Skip optional fraction/exponent (store integer part)
  j-peek [char] . = if
    j-pos 1+ to j-pos
    begin j-peek dup [char] 0 [char] 9 in-range? while drop j-pos 1+ to j-pos repeat drop
  then
  j-peek dup [char] e = swap [char] E = or if
    j-pos 1+ to j-pos
    j-peek dup [char] + = swap [char] - = or if j-pos 1+ to j-pos then
    begin j-peek dup [char] 0 [char] 9 in-range? while drop j-pos 1+ to j-pos repeat drop
  then
  neg if acc negate to acc then
  JT_INT j-alloc-node { idx }
  acc idx j-node-addr cell+ !
  rs idx j-node-addr 3 cells + !
  j-pos rs - idx j-node-addr 4 cells + !
  idx ;

: j-parse-array ( -- idx|-1 )
  j-pos { rs }
  j-pos 1+ to j-pos \ skip '['
  JT_ARR j-alloc-node { arr }
  -1 { head } -1 { tail } 0 { cnt }
  j-skip-ws
  j-peek [char] ] = if
    j-pos 1+ to j-pos
    head arr j-node-addr cell+ !
    cnt  arr j-node-addr 2 cells + !
    rs   arr j-node-addr 3 cells + !
    j-pos rs - arr j-node-addr 4 cells + !
    arr exit
  then
  begin
    j-skip-ws
    j-parse-val dup 0< if drop -1 exit then { elem }
    head 0< if elem to head else elem tail j-node-addr 5 cells + ! then
    elem to tail
    cnt 1+ to cnt
    j-skip-ws
    j-peek [char] , = if
      j-pos 1+ to j-pos false
    else
      j-peek [char] ] = if j-pos 1+ to j-pos true else -1 exit then
    then
  until
  head arr j-node-addr cell+ !
  cnt  arr j-node-addr 2 cells + !
  rs   arr j-node-addr 3 cells + !
  j-pos rs - arr j-node-addr 4 cells + !
  arr ;

: j-parse-object ( -- idx|-1 )
  j-pos { rs }
  j-pos 1+ to j-pos \ skip '{'
  JT_OBJ j-alloc-node { obj }
  -1 { head } -1 { tail } 0 { cnt }
  j-skip-ws
  j-peek [char] } = if
    j-pos 1+ to j-pos
    head obj j-node-addr cell+ !
    cnt  obj j-node-addr 2 cells + !
    rs   obj j-node-addr 3 cells + !
    j-pos rs - obj j-node-addr 4 cells + !
    obj exit
  then
  begin
    j-skip-ws
    j-parse-str-pool 0= if 2drop -1 exit then { koff klen }
    j-skip-ws
    j-peek [char] : <> if -1 exit then
    j-pos 1+ to j-pos
    j-skip-ws
    j-parse-val dup 0< if drop -1 exit then { val }
    koff val j-node-addr 6 cells + !
    klen val j-node-addr 7 cells + !
    head 0< if val to head else val tail j-node-addr 5 cells + ! then
    val to tail
    cnt 1+ to cnt
    j-skip-ws
    j-peek [char] , = if
      j-pos 1+ to j-pos false
    else
      j-peek [char] } = if j-pos 1+ to j-pos true else -1 exit then
    then
  until
  head obj j-node-addr cell+ !
  cnt  obj j-node-addr 2 cells + !
  rs   obj j-node-addr 3 cells + !
  j-pos rs - obj j-node-addr 4 cells + !
  obj ;

: j-parse-val-impl ( -- idx|-1 )
  j-skip-ws
  j-peek { c }
  c 0< if -1 exit then
  c [char] " = if j-parse-string exit then
  c [char] [ = if j-parse-array exit then
  c [char] { = if j-parse-object exit then
  c [char] - = c [char] 0 [char] 9 in-range? or if j-parse-number exit then
  c [char] t = if
    j-pos 4 + j-src-n <= if
      j-src-a j-pos + 4 s" true" s= if
        j-pos { rs } j-pos 4 + to j-pos
        JT_BOOL j-alloc-node { idx }
        1 idx j-node-addr cell+ !
        rs idx j-node-addr 3 cells + !
        4  idx j-node-addr 4 cells + !
        idx exit
      then
    then -1 exit
  then
  c [char] f = if
    j-pos 5 + j-src-n <= if
      j-src-a j-pos + 5 s" false" s= if
        j-pos { rs } j-pos 5 + to j-pos
        JT_BOOL j-alloc-node { idx }
        0 idx j-node-addr cell+ !
        rs idx j-node-addr 3 cells + !
        5  idx j-node-addr 4 cells + !
        idx exit
      then
    then -1 exit
  then
  c [char] n = if
    j-pos 4 + j-src-n <= if
      j-src-a j-pos + 4 s" null" s= if
        j-pos { rs } j-pos 4 + to j-pos
        JT_NULL j-alloc-node { idx }
        rs idx j-node-addr 3 cells + !
        4  idx j-node-addr 4 cells + !
        idx exit
      then
    then -1 exit
  then
  -1 ;
' j-parse-val-impl is j-parse-val

\ Parse JSON string (addr len) -> (root-idx|-1)
\ NOTE: resets the shared JSON arena; raw slices point into (addr len).
: j-parse ( a n -- idx|-1 )
  j-arena-init
  to j-src-n to j-src-a
  0 to j-pos
  j-parse-val ;

\ Accessors (valid until next j-parse!)
: j-str-val ( idx -- a n )
  dup 0< if drop s" " exit then
  dup j-type JT_STR <> if drop s" " exit then
  dup j-val j-strbuf buf-data + swap j-len ;

: j-int-val ( idx def -- n )
  swap dup 0< if drop exit then
  dup j-type JT_INT = if nip j-val else drop then ;

: j-bool-val ( idx def -- flag )
  swap dup 0< if drop exit then
  dup j-type JT_BOOL = if nip j-val 0<> else drop then ;

: j-raw-slice ( idx -- a n )
  dup 0< if drop s" null" exit then
  dup j-rstart j-src-a + swap j-rlen ;

: j-key-str ( idx -- a n )
  dup j-kptr j-strbuf buf-data + swap j-klen ;

: j-get ( obj-idx ka kn -- child-idx|-1 )
  { obj ka kn }
  obj 0< if -1 exit then
  obj j-type JT_OBJ <> if -1 exit then
  obj j-val { cur }
  begin cur 0>= while
    cur j-key-str ka kn s= if cur exit then
    cur j-next to cur
  repeat -1 ;

: j-get-str ( obj-idx ka kn -- a n )
  j-get j-str-val ;

: j-arr-len ( arr-idx -- n )
  dup 0< if drop 0 exit then
  dup j-type JT_ARR <> if drop 0 exit then
  j-len ;

: j-arr-at ( arr-idx i -- elem-idx|-1 )
  { arr i }
  arr 0< if -1 exit then
  arr j-type JT_ARR <> if -1 exit then
  arr j-val { cur }
  0 { k }
  begin cur 0>= while
    k i = if cur exit then
    cur j-next to cur
    k 1+ to k
  repeat -1 ;
