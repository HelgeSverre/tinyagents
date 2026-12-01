\ Dynamic byte buffers & string helpers in pure Forth

\ Buffer struct: 3 cells [ data-ptr | len | cap ]
3 cells constant /buf

: buf-data ( b -- addr ) @ ;
: buf-len  ( b -- n )    cell+ @ ;
: buf-cap  ( b -- n )    2 cells + @ ;
: buf-str  ( b -- addr len ) dup buf-data swap buf-len ;
: buf-clear ( b -- ) 0 swap cell+ ! ;

: buf-new ( cap -- b )
  64 max { cap }
  /buf allocate throw { b }
  cap allocate throw b !
  0 b cell+ !
  cap b 2 cells + !
  b ;

: buf-free ( b -- )
  dup 0= if drop exit then
  dup buf-data ?dup if free drop then
  free drop ;

: buf-grow ( b need -- )
  { b need }
  b buf-len need + { req }
  b buf-cap req >= if exit then
  b buf-cap begin dup req < while 2* repeat { ncap }
  b buf-data ncap resize throw b !
  ncap b 2 cells + ! ;

: buf-push ( c b -- )
  { c b }
  b 1 buf-grow
  c b buf-data b buf-len + c!
  b buf-len 1+ b cell+ ! ;

: buf-app ( addr len b -- )
  { a n b }
  n 0<= if exit then
  b n buf-grow
  a b buf-data b buf-len + n move
  b buf-len n + b cell+ ! ;

: buf-app-int ( n b -- )
  { n b }
  n s>d tuck dabs <# #s rot sign #> b buf-app ;

\ String helpers
: s= ( a1 n1 a2 n2 -- flag ) compare 0= ;

: s-dup ( addr len -- addr' len )
  { a n }
  n 0<= if 0 0 exit then
  n allocate throw { dst }
  a dst n move
  dst n ;

: s-prefix? ( a n pa pn -- flag )
  { a n pa pn }
  n pn < if false exit then
  a pn pa pn compare 0= ;

: s-suffix? ( a n sa sn -- flag )
  { a n sa sn }
  n sn < if false exit then
  a n + sn - sn sa sn compare 0= ;

: ws-char? ( c -- flag )
  dup 32 = over 9 = or over 10 = or swap 13 = or ;

: s-trim ( a n -- a' n' )
  begin dup 0> while
    over c@ ws-char? while 1 /string
  repeat then
  begin dup 0> while
    2dup + 1- c@ ws-char? while 1-
  repeat then ;

: s-trim-spaces ( a n -- a' n' )
  begin dup 0> while
    over c@ dup 32 = swap 9 = or while 1 /string
  repeat then
  begin dup 0> while
    2dup + 1- c@ dup 32 = swap 9 = or while 1-
  repeat then ;

: s-index-char ( a n c -- idx|-1 )
  { a n c }
  n 0 ?do
    a i + c@ c = if i unloop exit then
  loop -1 ;

: s-rindex-char ( a n c -- idx|-1 )
  { a n c }
  n 0 ?do
    n 1- i - { idx }
    a idx + c@ c = if idx unloop exit then
  loop -1 ;

: s-contains? ( hay hn needle nn -- flag )
  { h hn nd nn }
  nn 0= if true exit then
  hn nn < if false exit then
  hn nn - 1+ 0 ?do
    h i + nn nd nn compare 0= if true unloop exit then
  loop false ;

: s-parse-int ( a n -- val ok )
  s-trim
  dup 0= if 2drop 0 false exit then
  0 0 2swap >number
  nip 0= if d>s true else 2drop 0 false then ;

\ Direct stdout / stderr writers (unbuffered POSIX fd)
: out-str ( a n -- ) 1 -rot ta-write-fd drop ;
: err-str ( a n -- ) 2 -rot ta-write-fd drop ;
: out-nl  ( -- ) s\" \n" out-str ;
: err-nl  ( -- ) s\" \n" err-str ;
