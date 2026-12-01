#lang racket/base

(require ffi/unsafe
         racket/list
         racket/port
         racket/string
         "util.rkt")

(provide (struct-out editor-history)
         make-editor-history
         history-push!
         term-init!
         term-enter-raw!
         term-enter-cooked-for-turn!
         term-restore!
         terminal-cols
         char-display-width
         read-prompt-line)

;; ── FFI: TIOCGWINSZ (variadic ioctl on Apple Silicon requires #:varargs-after 2) ─

(define TIOCGWINSZ
  (if (eq? (system-type 'os) 'macosx) #x40087468 #x5413))

(define c-ioctl
  (get-ffi-obj "ioctl" #f (_fun #:varargs-after 2 _int _ulong _pointer -> _int)))

(define (terminal-cols)
  (define buf (make-bytes 8 0))
  (define rc (c-ioctl 1 TIOCGWINSZ buf))
  (define cols (if (zero? rc) (integer-bytes->integer buf #f #f 2 4) 0))
  (cond
    [(positive? cols) cols]
    [else
     (define env-c (getenv "COLUMNS"))
     (define n (and env-c (string->number env-c)))
     (if (and (exact-integer? n) (positive? n)) n 80)]))

;; ── Terminal mode management via stty ────────────────────────────────────────

(define stty-exe (or (find-executable-path "stty") "/bin/stty"))
(define saved-stty #f)
(define in-raw-mode? #f)

(define (run-stty . args)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define-values (proc out _in err)
      (apply subprocess #f (current-input-port) #f stty-exe args))
    (define s (port->string out))
    (close-input-port out)
    (close-input-port err)
    (subprocess-wait proc)
    (if (zero? (subprocess-status proc)) (string-trim s) #f)))

(define (term-init!)
  (define s (run-stty "-g"))
  (when s
    (set! saved-stty s)
    (plumber-add-flush! (current-plumber)
                        (lambda (h)
                          (plumber-flush-handle-remove! h)
                          (term-restore!)))))

(define (term-enter-raw!)
  (unless in-raw-mode?
    (run-stty "-icanon" "-echo" "-isig" "-iexten" "-ixon" "-icrnl" "-brkint"
              "opost" "min" "1" "time" "0")
    (display "\e[?2004h")
    (flush-output)
    (set! in-raw-mode? #t)))

(define (term-enter-cooked-for-turn!)
  (when in-raw-mode?
    (display "\e[?2004l")
    (flush-output)
    (when saved-stty
      (run-stty saved-stty "-echoctl"))
    (set! in-raw-mode? #f)))

(define (term-restore!)
  (when saved-stty
    (when in-raw-mode?
      (display "\e[?2004l")
      (flush-output)
      (set! in-raw-mode? #f))
    (run-stty saved-stty)))

;; ── Display width (SPECIFICATION.md → Display width) ─────────────────────────

(define (char-display-width ch)
  (define cp (char->integer ch))
  (cond
    [(or (<= #x0300 cp #x036F)
         (<= #x200B cp #x200F)
         (<= #xFE00 cp #xFE0F))
     0]
    [(or (<= #x1100 cp #x115F)
         (<= #x2E80 cp #x303E)
         (<= #x3041 cp #x33FF)
         (<= #x3400 cp #x4DBF)
         (<= #x4E00 cp #x9FFF)
         (<= #xA000 cp #xA4CF)
         (<= #xAC00 cp #xD7A3)
         (<= #xF900 cp #xFAFF)
         (<= #xFE30 cp #xFE4F)
         (<= #xFF00 cp #xFF60)
         (<= #xFFE0 cp #xFFE6)
         (<= #x1F300 cp #x1F64F)
         (<= #x1F900 cp #x1F9FF)
         (<= #x20000 cp #x3FFFD))
     2]
    [else 1]))

(define (slice-width chars a b)
  (for/sum ([i (in-range a b)])
    (char-display-width (vector-ref chars i))))

;; ── Session-local history ────────────────────────────────────────────────────

(struct editor-history ([entries #:mutable]) #:transparent)

(define (make-editor-history) (editor-history '()))

(define (history-push! hist line)
  (define es (editor-history-entries hist))
  (when (and (not (string=? line ""))
             (or (null? es) (not (string=? (last es) line))))
    (set-editor-history-entries! hist (append es (list line)))))

;; ── UTF-8 byte reader ────────────────────────────────────────────────────────

(define (read-utf8-char first-byte in)
  (cond
    [(< first-byte #x80)
     (integer->char first-byte)]
    [(< first-byte #xC0)
     ;; stray continuation byte
     #\uFFFD]
    [(< first-byte #xE0)
     (define b2 (read-byte in))
     (if (eof-object? b2)
         #\uFFFD
         (string-ref (bytes->string/utf-8 (bytes first-byte b2) #\uFFFD) 0))]
    [(< first-byte #xF0)
     (define b2 (read-byte in))
     (define b3 (read-byte in))
     (if (or (eof-object? b2) (eof-object? b3))
         #\uFFFD
         (string-ref (bytes->string/utf-8 (bytes first-byte b2 b3) #\uFFFD) 0))]
    [else
     (define b2 (read-byte in))
     (define b3 (read-byte in))
     (define b4 (read-byte in))
     (if (or (eof-object? b2) (eof-object? b3) (eof-object? b4))
         #\uFFFD
         (string-ref (bytes->string/utf-8 (bytes first-byte b2 b3 b4) #\uFFFD) 0))]))

;; ── Bracketed paste reader ───────────────────────────────────────────────────

(define (read-bracketed-paste in)
  ;; Read until ESC [ 2 0 1 ~
  (define end-seq #(27 91 50 48 49 126))
  (define raw (open-output-bytes))
  (define match-pos 0)
  (let loop ()
    (define b (read-byte in))
    (cond
      [(eof-object? b) (void)]
      [(= b (vector-ref end-seq match-pos))
       (set! match-pos (add1 match-pos))
       (unless (= match-pos 6)
         (loop))]
      [(> match-pos 0)
       (for ([i (in-range match-pos)])
         (write-byte (vector-ref end-seq i) raw))
       (set! match-pos 0)
       (if (= b (vector-ref end-seq 0))
           (begin (set! match-pos 1) (loop))
           (begin (write-byte b raw) (loop)))]
      [else
       (write-byte b raw)
       (loop)]))
  (define s (bytes->string/utf-8 (get-output-bytes raw) #\uFFFD))
  (for/list ([ch (in-string s)]
             #:when (let ([cp (char->integer ch)])
                      (or (= cp 13) (= cp 10) (= cp 9)
                          (and (>= cp #x20) (not (= cp #x7F))))))
    (define cp (char->integer ch))
    (if (or (= cp 13) (= cp 10) (= cp 9)) #\space ch)))

;; ── Line editor ──────────────────────────────────────────────────────────────

(define (render-prompt-str)
  (sgr "1" "> "))

(define (draw-editor-line buf pos)
  (define cols (terminal-cols))
  (define P 2)
  (define n (vector-length buf))
  (define start
    (let loop ([s 0])
      (if (and (< s pos) (>= (+ P (slice-width buf s pos)) cols))
          (loop (add1 s))
          s)))
  (define end
    (let loop ([e n])
      (if (and (> e start) (> (+ P (slice-width buf start e)) cols))
          (loop (sub1 e))
          e)))
  (define visible
    (build-string (- end start) (lambda (i) (vector-ref buf (+ start i)))))
  (define cursor-col (+ P (slice-width buf start pos)))
  (display "\r")
  (display (render-prompt-str))
  (display visible)
  (display "\e[0K\r")
  (when (> cursor-col 0)
    (printf "\e[~aC" cursor-col))
  (flush-output))

(define (draw-full-buffer buf [suffix ""])
  (define full (build-string (vector-length buf) (lambda (i) (vector-ref buf i))))
  (display "\r")
  (display (render-prompt-str))
  (display full)
  (display suffix)
  (display "\e[0K\r\n")
  (flush-output))

(define (vec-insert v pos chars)
  (define n (vector-length v))
  (define k (length chars))
  (define out (make-vector (+ n k)))
  (for ([i (in-range pos)]) (vector-set! out i (vector-ref v i)))
  (for ([ch (in-list chars)] [i (in-naturals pos)]) (vector-set! out i ch))
  (for ([i (in-range pos n)]) (vector-set! out (+ i k) (vector-ref v i)))
  out)

(define (vec-delete-range v a b)
  (define n (vector-length v))
  (define out (make-vector (- n (- b a))))
  (for ([i (in-range a)]) (vector-set! out i (vector-ref v i)))
  (for ([i (in-range b n)]) (vector-set! out (+ a (- i b)) (vector-ref v i)))
  out)

(define (string->char-vec s)
  (build-vector (string-length s) (lambda (i) (string-ref s i))))

(define (char-vec->string v)
  (build-string (vector-length v) (lambda (i) (vector-ref v i))))

(define (prev-word-pos buf pos)
  (define p1
    (let loop ([i pos])
      (if (and (> i 0) (char=? (vector-ref buf (sub1 i)) #\space))
          (loop (sub1 i))
          i)))
  (let loop ([i p1])
    (if (and (> i 0) (not (char=? (vector-ref buf (sub1 i)) #\space)))
        (loop (sub1 i))
        i)))

(define (next-word-pos buf pos)
  (define n (vector-length buf))
  (define p1
    (let loop ([i pos])
      (if (and (< i n) (char=? (vector-ref buf i) #\space))
          (loop (add1 i))
          i)))
  (let loop ([i p1])
    (if (and (< i n) (not (char=? (vector-ref buf i) #\space)))
        (loop (add1 i))
        i)))

;; Reads one line in raw mode. Returns string or eof (on Ctrl-D on empty line / EOF).
(define (read-prompt-line hist on-redraw-status)
  (define in (current-input-port))
  (define buf (vector))
  (define pos 0)
  (define hist-entries (editor-history-entries hist))
  (define hist-idx (length hist-entries))
  (define draft "")

  (define (set-buf-from-string! s)
    (set! buf (string->char-vec s))
    (set! pos (vector-length buf)))

  (define (history-prev!)
    (when (> hist-idx 0)
      (when (= hist-idx (length hist-entries))
        (set! draft (char-vec->string buf)))
      (set! hist-idx (sub1 hist-idx))
      (set-buf-from-string! (list-ref hist-entries hist-idx))))

  (define (history-next!)
    (when (< hist-idx (length hist-entries))
      (set! hist-idx (add1 hist-idx))
      (if (= hist-idx (length hist-entries))
          (set-buf-from-string! draft)
          (set-buf-from-string! (list-ref hist-entries hist-idx)))))

  (define (delete-at-cursor!)
    (when (< pos (vector-length buf))
      (set! buf (vec-delete-range buf pos (add1 pos)))))

  (define (delete-before-cursor!)
    (when (> pos 0)
      (set! buf (vec-delete-range buf (sub1 pos) pos))
      (set! pos (sub1 pos))))

  (draw-editor-line buf pos)
  (let loop ()
    (define b (read-byte in))
    (cond
      [(eof-object? b)
       (display "\r\n")
       (flush-output)
       eof]
      ;; Enter (CR or LF)
      [(or (= b #x0D) (= b #x0A))
       (draw-full-buffer buf)
       (char-vec->string buf)]
      ;; Ctrl-C
      [(= b #x03)
       (draw-full-buffer buf "^C")
       (set! buf (vector))
       (set! pos 0)
       (set! hist-idx (length hist-entries))
       (set! draft "")
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-D
      [(= b #x04)
       (if (zero? (vector-length buf))
           (begin
             (display "\r\n")
             (flush-output)
             eof)
           (begin
             (delete-at-cursor!)
             (draw-editor-line buf pos)
             (loop)))]
      ;; Backspace (0x7F) / Ctrl-H (0x08)
      [(or (= b #x7F) (= b #x08))
       (delete-before-cursor!)
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-A (Home)
      [(= b #x01)
       (set! pos 0)
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-E (End)
      [(= b #x05)
       (set! pos (vector-length buf))
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-B (Left)
      [(= b #x02)
       (when (> pos 0) (set! pos (sub1 pos)))
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-F (Right)
      [(= b #x06)
       (when (< pos (vector-length buf)) (set! pos (add1 pos)))
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-U (Kill to start)
      [(= b #x15)
       (when (> pos 0)
         (set! buf (vec-delete-range buf 0 pos))
         (set! pos 0))
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-K (Kill to end)
      [(= b #x0B)
       (when (< pos (vector-length buf))
         (set! buf (vec-delete-range buf pos (vector-length buf))))
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-W (Delete word before cursor)
      [(= b #x17)
       (define new-pos (prev-word-pos buf pos))
       (when (< new-pos pos)
         (set! buf (vec-delete-range buf new-pos pos))
         (set! pos new-pos))
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-P (History prev)
      [(= b #x10)
       (history-prev!)
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-N (History next)
      [(= b #x0E)
       (history-next!)
       (draw-editor-line buf pos)
       (loop)]
      ;; Ctrl-L (Clear screen, status line, redraw prompt)
      [(= b #x0C)
       (display "\e[H\e[2J")
       (flush-output)
       (on-redraw-status)
       (draw-editor-line buf pos)
       (loop)]
      ;; Tab — ignored
      [(= b #x09)
       (loop)]
      ;; ESC — 50 ms lone-ESC timeout via sync/timeout
      [(= b #x1B)
       (define evt (sync/timeout 0.05 in))
       (when evt
         (define b1 (read-byte in))
         (unless (eof-object? b1)
           (cond
             ;; CSI: ESC [ ...
             [(= b1 #x5B)
              (define seq-bytes (open-output-bytes))
              (let csi-loop ()
                (define c (read-byte in))
                (unless (eof-object? c)
                  (write-byte c seq-bytes)
                  (when (<= #x20 c #x3F)
                    (csi-loop))))
              (define seq (bytes->string/latin-1 (get-output-bytes seq-bytes)))
              (case seq
                [("D") (when (> pos 0) (set! pos (sub1 pos)))]
                [("C") (when (< pos (vector-length buf)) (set! pos (add1 pos)))]
                [("A") (history-prev!)]
                [("B") (history-next!)]
                [("H" "1~" "7~") (set! pos 0)]
                [("F" "4~" "8~") (set! pos (vector-length buf))]
                [("3~") (delete-at-cursor!)]
                [("1;5D") (set! pos (prev-word-pos buf pos))]
                [("1;5C") (set! pos (next-word-pos buf pos))]
                [("200~")
                 (define pasted (read-bracketed-paste in))
                 (when (pair? pasted)
                   (set! buf (vec-insert buf pos pasted))
                   (set! pos (+ pos (length pasted))))]
                [else (void)])]
             ;; SS3: ESC O <ch>
             [(= b1 #x4F)
              (define b2 (read-byte in))
              (unless (eof-object? b2)
                (case (integer->char b2)
                  [(#\D) (when (> pos 0) (set! pos (sub1 pos)))]
                  [(#\C) (when (< pos (vector-length buf)) (set! pos (add1 pos)))]
                  [(#\A) (history-prev!)]
                  [(#\B) (history-next!)]
                  [(#\H) (set! pos 0)]
                  [(#\F) (set! pos (vector-length buf))]
                  [else (void)]))]
             ;; Alt-b / Alt-f
             [(= b1 #x62) (set! pos (prev-word-pos buf pos))]
             [(= b1 #x66) (set! pos (next-word-pos buf pos))]
             [else (void)]))
         (draw-editor-line buf pos))
       (loop)]
      ;; Other control bytes < 0x20 — ignored
      [(< b #x20)
       (loop)]
      ;; Printable UTF-8 character
      [else
       (define ch (read-utf8-char b in))
       (define cp (char->integer ch))
       (when (and (>= cp #x20) (not (= cp #x7F)))
         (set! buf (vec-insert buf pos (list ch)))
         (set! pos (add1 pos))
         (draw-editor-line buf pos))
       (loop)])))
