#lang racket/base

(require ffi/unsafe
         racket/date
         racket/file
         racket/format
         racket/path
         racket/port
         racket/random
         racket/string)

(provide isatty?
         stdin-tty?
         stdout-tty?
         posix-kill
         SIGTERM
         SIGKILL
         color-enabled?
         sgr
         new-ulid
         new-uuid
         utc-timestamp
         utc-date
         format-tokens
         get-home-dir
         shorten-home
         ensure-dir-0700
         chmod-0600
         detect-git-branch
         truncate-oneline
         count-lines
         first-line
         utf8-byte-length)

(define SIGTERM 15)
(define SIGKILL 9)

(define c-isatty (get-ffi-obj "isatty" #f (_fun _int -> _int)))
(define c-kill (get-ffi-obj "kill" #f (_fun _int _int -> _int)))

(define (isatty? fd)
  (not (zero? (c-isatty fd))))

(define (stdin-tty?) (isatty? 0))
(define (stdout-tty?) (isatty? 1))

(define (posix-kill pid sig)
  (c-kill pid sig))

(define (color-enabled?)
  (and (stdout-tty?)
       (let ([nc (getenv "NO_COLOR")])
         (or (not nc) (string=? nc "")))))

(define (sgr code text)
  (if (color-enabled?)
      (string-append "\e[" code "m" text "\e[0m")
      text))

(define CROCKFORD "0123456789ABCDEFGHJKMNPQRSTVWXYZ")

(define (new-ulid)
  (define ms (inexact->exact (floor (current-inexact-milliseconds))))
  (define rnd (crypto-random-bytes 10))
  (define out (make-string 26 #\0))
  ;; 48-bit timestamp -> 10 base32 chars (most significant first)
  (for ([i (in-range 9 -1 -1)])
    (define shift (* (- 9 i) 5))
    (string-set! out i (string-ref CROCKFORD (bitwise-and (arithmetic-shift ms (- shift)) 31))))
  ;; 80-bit randomness -> 16 base32 chars
  (define rint
    (for/fold ([acc 0]) ([b (in-bytes rnd)])
      (bitwise-ior (arithmetic-shift acc 8) b)))
  (for ([i (in-range 25 9 -1)])
    (define shift (* (- 25 i) 5))
    (string-set! out i (string-ref CROCKFORD (bitwise-and (arithmetic-shift rint (- shift)) 31))))
  out)

(define (new-uuid)
  (define b (bytes-copy (crypto-random-bytes 16)))
  (bytes-set! b 6 (bitwise-ior (bitwise-and (bytes-ref b 6) #x0f) #x40))
  (bytes-set! b 8 (bitwise-ior (bitwise-and (bytes-ref b 8) #x3f) #x80))
  (define (hex i j)
    (apply string-append
           (for/list ([k (in-range i j)])
             (~r (bytes-ref b k) #:base 16 #:min-width 2 #:pad-string "0"))))
  (string-append (hex 0 4) "-" (hex 4 6) "-" (hex 6 8) "-" (hex 8 10) "-" (hex 10 16)))

(define (pad2 n) (~r n #:min-width 2 #:pad-string "0"))
(define (pad3 n) (~r n #:min-width 3 #:pad-string "0"))
(define (pad4 n) (~r n #:min-width 4 #:pad-string "0"))

(define (utc-timestamp)
  (define ms-total (inexact->exact (floor (current-inexact-milliseconds))))
  (define-values (secs ms) (quotient/remainder ms-total 1000))
  (define d (seconds->date secs #f))
  (format "~a-~a-~aT~a:~a:~a.~aZ"
          (pad4 (date-year d))
          (pad2 (date-month d))
          (pad2 (date-day d))
          (pad2 (date-hour d))
          (pad2 (date-minute d))
          (pad2 (date-second d))
          (pad3 ms)))

(define (utc-date)
  (define d (seconds->date (current-seconds) #f))
  (format "~a-~a-~a"
          (pad4 (date-year d))
          (pad2 (date-month d))
          (pad2 (date-day d))))

(define (format-tokens n)
  (cond
    [(< n 1000) (number->string n)]
    [(< n 1000000)
     (define tenths (quotient (+ n 50) 100))
     (if (>= tenths 10000)
         (format-tokens 1000000)
         (let-values ([(whole frac) (quotient/remainder tenths 10)])
           (if (zero? frac)
               (format "~ak" whole)
               (format "~a.~ak" whole frac))))]
    [else
     (define tenths (quotient (+ n 50000) 100000))
     (let-values ([(whole frac) (quotient/remainder tenths 10)])
       (if (zero? frac)
           (format "~aM" whole)
           (format "~a.~aM" whole frac)))]))

(define (get-home-dir)
  (define h (getenv "HOME"))
  (if (and h (not (string=? h "")))
      h
      (path->string (find-system-path 'home-dir))))

(define (shorten-home p)
  (define home (string-trim (get-home-dir) "/" #:left? #f #:right? #t))
  (define s (if (path? p) (path->string p) p))
  (define clean (if (and (> (string-length s) 1) (string-suffix? s "/"))
                    (substring s 0 (sub1 (string-length s)))
                    s))
  (cond
    [(string=? clean home) "~"]
    [(string-prefix? clean (string-append home "/"))
     (string-append "~" (substring clean (string-length home)))]
    [else clean]))

(define (ensure-dir-0700 dir)
  (make-directory* dir)
  (with-handlers ([exn:fail:filesystem? void])
    (file-or-directory-permissions dir #o700)))

(define (chmod-0600 path)
  (with-handlers ([exn:fail:filesystem? void])
    (file-or-directory-permissions path #o600)))

(define (detect-git-branch [cwd (current-directory)])
  (define git (find-executable-path "git"))
  (if (not git)
      #f
      (with-handlers ([exn:fail? (lambda (_) #f)])
        (parameterize ([current-directory cwd])
          (define-values (proc out in err)
            (subprocess #f #f #f git "rev-parse" "--abbrev-ref" "HEAD"))
          (close-output-port in)
          (define text (string-trim (port->string out)))
          (close-input-port out)
          (close-input-port err)
          (subprocess-wait proc)
          (if (and (zero? (subprocess-status proc)) (not (string=? text "")))
              text
              #f)))))

(define (truncate-oneline s [max-len 80])
  (define flat (regexp-replace* #rx"[\r\n]+" s " "))
  (if (> (string-length flat) max-len)
      (string-append (substring flat 0 (sub1 max-len)) "…")
      flat))

(define (count-lines s)
  (define len (string-length s))
  (if (zero? len)
      0
      (let ([nl (for/sum ([ch (in-string s)]) (if (char=? ch #\newline) 1 0))])
        (if (char=? (string-ref s (sub1 len)) #\newline)
            nl
            (add1 nl)))))

(define (first-line s)
  (define idx (for/first ([i (in-range (string-length s))]
                          #:when (char=? (string-ref s i) #\newline))
                i))
  (define line (if idx (substring s 0 idx) s))
  (if (and (> (string-length line) 0)
           (char=? (string-ref line (sub1 (string-length line))) #\return))
      (substring line 0 (sub1 (string-length line)))
      line))

(define (utf8-byte-length s)
  (bytes-length (string->bytes/utf-8 s)))
