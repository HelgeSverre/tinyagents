\ Core utilities: ULID, UUIDv4, timestamps, UTF-8 width, format_count, paths

\ Scratch buffers for short conversions
create scratch-env 4096 allot
create scratch-ts  64 allot
create scratch-cwd 4096 allot
create scratch-ulid 32 allot
create scratch-uuid 40 allot
create scratch-rand 16 allot
create scratch-fmt  64 allot

: env-get ( name nlen -- val vlen found? )
  scratch-env 4096 ta-getenv
  dup 0< if drop 0 0 false else scratch-env swap true then ;

: env-non-empty ( name nlen -- val vlen found? )
  env-get if
    dup 0> if true else 2drop 0 0 false then
  else false then ;

: env-int ( name nlen default -- val )
  { na nl def }
  na nl env-non-empty if
    s-parse-int if else drop def then
  else 2drop def then ;

: get-home-dir ( -- a n )
  s" HOME" env-non-empty if else 2drop s" " then ;

: get-cwd-str ( -- a n )
  scratch-cwd 4096 ta-getcwd
  scratch-cwd swap ;

: strip-trailing-slash ( a n -- a n' )
  begin dup 1 > while
    2dup + 1- c@ [char] / = while 1-
  repeat then ;

: now-rfc3339 ( -- a n )
  scratch-ts 64 ta-now-rfc3339-ms scratch-ts swap ;

: today-iso ( -- a n )
  scratch-ts 64 ta-today-iso scratch-ts swap ;

\ Crockford Base32 ULID: 48-bit ms timestamp + 80-bit CSPRNG
: crockford-char ( n -- c )
  s" 0123456789ABCDEFGHJKMNPQRSTVWXYZ" drop + c@ ;

: generate-ulid ( -- a 26 )
  ta-now-ms { ms }
  scratch-rand 10 ta-random-bytes
  \ First 10 chars from 48-bit ms (MSB first)
  10 0 ?do
    9 i - 5 * { sh }
    ms sh rshift 31 and crockford-char scratch-ulid i + c!
  loop
  \ Next 16 chars from 80-bit random (10 bytes = 80 bits -> 16 x 5-bit groups)
  16 0 ?do
    i 5 * { bitpos }
    bitpos 8 / { bidx }
    bitpos 8 mod { boff }
    scratch-rand bidx + c@ { b0 }
    bidx 9 < if scratch-rand bidx 1+ + c@ else 0 then { b1 }
    b0 8 lshift b1 or
    11 boff - rshift 31 and
    crockford-char scratch-ulid 10 + i + c!
  loop
  scratch-ulid 26 ;

: hex-nibble ( n -- c )
  15 and dup 10 < if [char] 0 + else 10 - [char] a + then ;

: generate-uuid ( -- a 36 )
  scratch-rand 16 ta-random-bytes
  \ Version 4 and variant 10xx
  scratch-rand 6 + c@ 15 and 64 or scratch-rand 6 + c!
  scratch-rand 8 + c@ 63 and 128 or scratch-rand 8 + c!
  0 { pos }
  16 0 ?do
    i 4 = i 6 = or i 8 = or i 10 = or if
      [char] - scratch-uuid pos + c!
      pos 1+ to pos
    then
    scratch-rand i + c@ { b }
    b 4 rshift hex-nibble scratch-uuid pos + c!
    b 15 and   hex-nibble scratch-uuid pos 1+ + c!
    pos 2 + to pos
  loop
  scratch-uuid 36 ;

\ format-count: <1000 raw, <1_000_000 k (1 decimal, drop .0), else M
: format-count ( n b -- )
  { n b }
  n 1000 < if
    n b buf-app-int exit
  then
  n 1000000 < if
    n 50 + 100 / { tenths }
    tenths 10 / { whole }
    tenths 10 mod { frac }
    whole 1000 >= if
      s" 1M" b buf-app exit
    then
    whole b buf-app-int
    frac 0<> if
      [char] . b buf-push
      frac b buf-app-int
    then
    [char] k b buf-push exit
  then
  n 50000 + 100000 / { tenths }
  tenths 10 / { whole }
  tenths 10 mod { frac }
  whole b buf-app-int
  frac 0<> if
    [char] . b buf-push
    frac b buf-app-int
  then
  [char] M b buf-push ;

\ shorten-home: replace $HOME prefix with ~
: shorten-home ( path plen b -- )
  { p pl b }
  get-home-dir strip-trailing-slash { h hl }
  hl 0> if
    p pl h hl s= if
      [char] ~ b buf-push exit
    then
    pl hl > if
      p hl h hl s= p hl + c@ [char] / = and if
        [char] ~ b buf-push
        p hl + pl hl - b buf-app exit
      then
    then
  then
  p pl b buf-app ;

\ UTF-8 decode one codepoint at (addr len) -> (cp bytes-consumed)
: utf8-decode ( a n -- cp used )
  { a n }
  n 0<= if 0 0 exit then
  a c@ { b0 }
  b0 128 < if b0 1 exit then
  b0 $E0 and $C0 = n 2 >= and if
    b0 $1F and 6 lshift a 1+ c@ $3F and or 2 exit
  then
  b0 $F0 and $E0 = n 3 >= and if
    b0 $0F and 12 lshift
    a 1+ c@ $3F and 6 lshift or
    a 2 + c@ $3F and or 3 exit
  then
  b0 $F8 and $F0 = n 4 >= and if
    b0 $07 and 18 lshift
    a 1+ c@ $3F and 12 lshift or
    a 2 + c@ $3F and 6 lshift or
    a 3 + c@ $3F and or 4 exit
  then
  $FFFD 1 ;

\ Encode one codepoint into buffer b
: utf8-encode ( cp b -- )
  { cp b }
  cp $80 < if cp b buf-push exit then
  cp $800 < if
    $C0 cp 6 rshift or b buf-push
    $80 cp $3F and or b buf-push exit
  then
  cp $10000 < if
    $E0 cp 12 rshift or b buf-push
    $80 cp 6 rshift $3F and or b buf-push
    $80 cp $3F and or b buf-push exit
  then
  $F0 cp 18 rshift or b buf-push
  $80 cp 12 rshift $3F and or b buf-push
  $80 cp 6 rshift $3F and or b buf-push
  $80 cp $3F and or b buf-push ;

\ Spec §9 display width table
: in-range? ( x lo hi -- flag )
  { x lo hi } x lo >= x hi <= and ;

: rune-width ( cp -- w )
  { cp }
  cp $0300 $036F in-range? if 0 exit then
  cp $200B $200F in-range? if 0 exit then
  cp $FE00 $FE0F in-range? if 0 exit then
  cp $1100 $115F in-range? if 2 exit then
  cp $2E80 $303E in-range? if 2 exit then
  cp $3041 $33FF in-range? if 2 exit then
  cp $3400 $4DBF in-range? if 2 exit then
  cp $4E00 $9FFF in-range? if 2 exit then
  cp $A000 $A4CF in-range? if 2 exit then
  cp $AC00 $D7A3 in-range? if 2 exit then
  cp $F900 $FAFF in-range? if 2 exit then
  cp $FE30 $FE4F in-range? if 2 exit then
  cp $FF00 $FF60 in-range? if 2 exit then
  cp $FFE0 $FFE6 in-range? if 2 exit then
  cp $1F300 $1F64F in-range? if 2 exit then
  cp $1F900 $1F9FF in-range? if 2 exit then
  cp $20000 $3FFFD in-range? if 2 exit then
  1 ;

\ Spec line count: empty -> 0; otherwise count '\n' + (1 if not ending in '\n')
: count-lines-spec ( a n -- lines )
  { a n }
  n 0<= if 0 exit then
  0 { cnt }
  n 0 ?do a i + c@ 10 = if cnt 1+ to cnt then loop
  a n + 1- c@ 10 <> if cnt 1+ to cnt then
  cnt ;

\ Count UTF-8 codepoints in string
: utf8-char-count ( a n -- chars )
  { a n }
  0 { off } 0 { cnt }
  begin off n < while
    a off + n off - utf8-decode nip
    off + to off
    cnt 1+ to cnt
  repeat cnt ;

\ Truncate UTF-8 string to maxc codepoints, appending UTF-8 ellipsis if ell?
: truncate-chars ( a n maxc ell? b -- )
  { a n maxc ell? b }
  0 { off } 0 { cnt }
  begin off n < while
    cnt maxc >= if
      ell? if s" …" b buf-app then
      exit
    then
    a off + n off - utf8-decode nip { u }
    a off + u b buf-app
    off u + to off
    cnt 1+ to cnt
  repeat ;

\ First line (trimmed, truncated to maxc chars with ellipsis)
: first-line-trunc ( a n maxc b -- )
  { a n maxc b }
  a n 10 s-index-char dup 0>= if to n else drop then
  a n s-trim { ta tn }
  ta tn maxc true b truncate-chars ;

\ Ensure parent directory of path exists (0700)
: ensure-parent-dir ( a n -- )
  2dup [char] / s-rindex-char dup 0> if
    nip ta-mkdir-p-0700 drop
  else drop 2drop then ;
