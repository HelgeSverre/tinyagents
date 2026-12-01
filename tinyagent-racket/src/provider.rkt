#lang racket/base

(require json
         racket/file
         racket/list
         racket/port
         racket/string
         "config.rkt"
         "tools.rkt"
         "util.rkt")

(provide (struct-out stream-result)
         (struct-out tool-call-item)
         provider-debug-prompt
         provider-stream)

(struct tool-call-item (id name input) #:transparent)
(struct stream-result (status text tool-calls usage stop-reason error-msg) #:transparent)
;; status: 'ok | 'error | 'cancelled

(define (curl-quote s)
  (define escaped
    (string-replace (string-replace s "\\" "\\\\") "\"" "\\\""))
  (string-append "\"" escaped "\""))

(define (make-body-temp-file json-str)
  (define p (make-temporary-file "tinyagent-req-~a.json"))
  (chmod-0600 p)
  (call-with-output-file p #:exists 'truncate/replace
    (lambda (out)
      (write-bytes (string->bytes/utf-8 json-str) out)))
  (chmod-0600 p)
  p)

(define (build-curl-config url headers body-path)
  (string-join
   (append
    (list (format "url = ~a" (curl-quote url))
          "request = \"POST\""
          "header = \"Content-Type: application/json\""
          "header = \"Expect:\"")
    (for/list ([h (in-list headers)])
      (format "header = ~a" (curl-quote h)))
    (list (format "data-binary = ~a" (curl-quote (format "@~a" (path->string body-path))))))
   "\n"))

(define (provider-endpoint-and-headers provider)
  (define base (provider-base-url provider))
  (define key (provider-api-key provider))
  (cond
    [(string=? provider "openai")
     (values (string-append base "/chat/completions")
             (list (format "Authorization: Bearer ~a" key)))]
    [(string=? provider "anthropic")
     (values (string-append base "/v1/messages")
             (list (format "x-api-key: ~a" key)
                   "anthropic-version: 2023-06-01"))]
    [else (error 'provider-endpoint-and-headers "unknown provider: ~a" provider)]))

(define (build-request-body provider model system-prompt messages tools
                            #:stream? stream?
                            #:max-tokens max-tokens)
  (cond
    [(string=? provider "openai")
     (define all-msgs
       (cons (hasheq 'role "system" 'content system-prompt) messages))
     (define base
       (hasheq 'model model
               'stream stream?
               'max_completion_tokens max-tokens
               'messages all-msgs))
     (define with-stream-opts
       (if stream?
           (hash-set base 'stream_options (hasheq 'include_usage #t))
           base))
     (define effort (openai-reasoning-effort))
     (define with-effort
       (if effort
           (hash-set with-stream-opts 'reasoning_effort effort)
           with-stream-opts))
     (if (pair? tools)
         (hash-set with-effort 'tools (tools->openai-schema tools))
         with-effort)]
    [(string=? provider "anthropic")
     (define base
       (hasheq 'model model
               'max_tokens max-tokens
               'system system-prompt
               'messages messages
               'stream stream?))
     (if (pair? tools)
         (hash-set base 'tools (tools->anthropic-schema tools))
         base)]
    [else (error 'build-request-body "unknown provider: ~a" provider)]))

(define (extract-error-message body status-code)
  (with-handlers ([exn:fail?
                   (lambda (_)
                     (define trimmed (string-trim body))
                     (if (string=? trimmed "")
                         (format "HTTP ~a" status-code)
                         (truncate-oneline trimmed 200)))])
    (define j (string->jsexpr body))
    (define err-obj (and (hash? j) (hash-ref j 'error #f)))
    (cond
      [(and (hash? err-obj) (hash-has-key? err-obj 'message))
       (format "~a" (hash-ref err-obj 'message))]
      [(and (hash? j) (hash-has-key? j 'message))
       (format "~a" (hash-ref j 'message))]
      [else (format "HTTP ~a: ~a" status-code (truncate-oneline body 200))])))

;; ── Chunk-based line reader with exact per-chunk idle timeout ────────────────

(struct line-reader (port [buf #:mutable]) #:transparent)

(define (make-line-reader port) (line-reader port #""))

;; Returns: bytes line (without \r\n), eof, or 'timeout
(define (read-line-timeout! lr timeout-s)
  (let loop ()
    (define b (line-reader-buf lr))
    (define nl-idx
      (for/first ([i (in-range (bytes-length b))]
                  #:when (= (bytes-ref b i) 10))
        i))
    (cond
      [nl-idx
       (define raw-line (subbytes b 0 nl-idx))
       (set-line-reader-buf! lr (subbytes b (add1 nl-idx)))
       (if (and (> (bytes-length raw-line) 0)
                (= (bytes-ref raw-line (sub1 (bytes-length raw-line))) 13))
           (subbytes raw-line 0 (sub1 (bytes-length raw-line)))
           raw-line)]
      [else
       (define evt (sync/timeout timeout-s (line-reader-port lr)))
       (cond
         [(not evt) 'timeout]
         [else
          (define tmp (make-bytes 4096))
          (define n (read-bytes-avail! tmp (line-reader-port lr)))
          (cond
            [(eof-object? n)
             (if (> (bytes-length b) 0)
                 (begin
                   (set-line-reader-buf! lr #"")
                   (if (= (bytes-ref b (sub1 (bytes-length b))) 13)
                       (subbytes b 0 (sub1 (bytes-length b)))
                       b))
                 eof)]
            [(and (exact-integer? n) (positive? n))
             (set-line-reader-buf! lr (bytes-append b (subbytes tmp 0 n)))
             (loop)]
            [else (loop)])])])))

(define (read-remaining-timeout! lr timeout-s)
  (define out (open-output-bytes))
  (write-bytes (line-reader-buf lr) out)
  (set-line-reader-buf! lr #"")
  (define tmp (make-bytes 4096))
  (let loop ()
    (define evt (sync/timeout timeout-s (line-reader-port lr)))
    (cond
      [(not evt) 'timeout]
      [else
       (define n (read-bytes-avail! tmp (line-reader-port lr)))
       (cond
         [(eof-object? n) (bytes->string/utf-8 (get-output-bytes out) #\uFFFD)]
         [(and (exact-integer? n) (positive? n))
          (write-bytes tmp out 0 n)
          (loop)]
         [else (loop)])])))

;; Reads HTTP status line + headers from curl -i output.
;; Skips 1xx interim responses. Returns (values status-code) or 'timeout or #f.
(define (read-http-status! lr timeout-s)
  (let block-loop ()
    (define first (read-line-timeout! lr timeout-s))
    (cond
      [(eq? first 'timeout) 'timeout]
      [(eof-object? first) #f]
      [else
       (define s (bytes->string/utf-8 first #\uFFFD))
       (define m (regexp-match #px"^HTTP/[0-9.]+ ([0-9]{3})" s))
       (define code (if m (string->number (cadr m)) #f))
       ;; Drain headers until blank line
       (let hdr-loop ()
         (define h (read-line-timeout! lr timeout-s))
         (cond
           [(eq? h 'timeout) 'timeout]
           [(or (eof-object? h) (bytes=? h #""))
            (if (and code (>= code 100) (< code 200))
                (block-loop)
                code)]
           [else (hdr-loop)]))])))

(define (spawn-curl url headers body-path idle-s)
  (define curl (or (find-executable-path "curl") "/usr/bin/curl"))
  (define cfg (build-curl-config url headers body-path))
  (define-values (proc out in err)
    (subprocess #f #f #f curl
                "-sS" "-N" "-i"
                "--connect-timeout" "30"
                "--speed-limit" "1"
                "--speed-time" (number->string (inexact->exact (ceiling idle-s)))
                "-K" "-"))
  (write-bytes (string->bytes/utf-8 cfg) in)
  (close-output-port in)
  (values proc out err))

;; ── Non-streaming debug prompt ───────────────────────────────────────────────

;; Returns (values ok? body-or-error)
(define (provider-debug-prompt provider model system-prompt user-text tools)
  (define-values (url headers) (provider-endpoint-and-headers provider))
  (define msgs
    (if (string=? provider "anthropic")
        (list (hasheq 'role "user" 'content (list (hasheq 'type "text" 'text user-text))))
        (list (hasheq 'role "user" 'content user-text))))
  (define body-jsexpr
    (build-request-body provider model system-prompt msgs tools
                        #:stream? #f #:max-tokens 1024))
  (define body-path (make-body-temp-file (jsexpr->string body-jsexpr)))
  (define idle-s (idle-timeout-seconds))
  (define proc #f)
  (define out #f)
  (define err #f)
  (dynamic-wind
    void
    (lambda ()
      (define-values (p o e) (spawn-curl url headers body-path idle-s))
      (set! proc p) (set! out o) (set! err e)
      (define lr (make-line-reader out))
      (define status (read-http-status! lr idle-s))
      (cond
        [(eq? status 'timeout)
         (subprocess-kill proc #t)
         (values #f (format "no data from ~a for ~as" provider idle-s))]
        [(not status)
         (define err-txt (string-trim (port->string err)))
         (subprocess-wait proc)
         (values #f (if (string=? err-txt "") "empty response from provider" err-txt))]
        [else
         (define body (read-remaining-timeout! lr idle-s))
         (subprocess-wait proc)
         (cond
           [(eq? body 'timeout)
            (subprocess-kill proc #t)
            (values #f (format "no data from ~a for ~as" provider idle-s))]
           [(and (>= status 200) (< status 300))
            (values #t body)]
           [else
            (values #f (extract-error-message body status))])]))
    (lambda ()
      (when out (with-handlers ([exn:fail? void]) (close-input-port out)))
      (when err (with-handlers ([exn:fail? void]) (close-input-port err)))
      (when proc (with-handlers ([exn:fail? void]) (subprocess-wait proc)))
      (with-handlers ([exn:fail? void]) (delete-file body-path)))))

;; ── Streaming SSE ────────────────────────────────────────────────────────────

(define (parse-tool-args raw)
  (define trimmed (string-trim raw))
  (if (string=? trimmed "")
      (hasheq)
      (with-handlers ([exn:fail? (lambda (_) (hasheq))])
        (define v (string->jsexpr trimmed))
        (if (hash? v) v (hasheq)))))

(define (provider-stream provider model system-prompt messages tools on-text-delta)
  (define-values (url headers) (provider-endpoint-and-headers provider))
  (define body-jsexpr
    (build-request-body provider model system-prompt messages tools
                        #:stream? #t #:max-tokens 32000))
  (define body-path (make-body-temp-file (jsexpr->string body-jsexpr)))
  (define idle-s (idle-timeout-seconds))
  (define proc #f)
  (define out #f)
  (define err #f)
  (define text-buf (open-output-string))
  (dynamic-wind
    void
    (lambda ()
      (with-handlers ([exn:break?
                       (lambda (_)
                         (when proc (subprocess-kill proc #t))
                         (stream-result 'cancelled (get-output-string text-buf) '() #f "cancelled" #f))])
        (define-values (p o e) (spawn-curl url headers body-path idle-s))
        (set! proc p) (set! out o) (set! err e)
        (define lr (make-line-reader out))
        (define status (read-http-status! lr idle-s))
        (cond
          [(eq? status 'timeout)
           (subprocess-kill proc #t)
           (stream-result 'error "" '() #f #f (format "no data from ~a for ~as" provider idle-s))]
          [(not status)
           (define err-txt (string-trim (port->string err)))
           (subprocess-wait proc)
           (stream-result 'error "" '() #f #f
                          (if (string=? err-txt "") "transport error: no response" err-txt))]
          [(not (and (>= status 200) (< status 300)))
           (define body (read-remaining-timeout! lr idle-s))
           (subprocess-wait proc)
           (if (eq? body 'timeout)
               (stream-result 'error "" '() #f #f (format "no data from ~a for ~as" provider idle-s))
               (stream-result 'error "" '() #f #f (extract-error-message body status)))]
          [(string=? provider "openai")
           (parse-openai-sse lr proc idle-s text-buf on-text-delta)]
          [else
           (parse-anthropic-sse lr proc idle-s text-buf on-text-delta)])))
    (lambda ()
      (when out (with-handlers ([exn:fail? void]) (close-input-port out)))
      (when err (with-handlers ([exn:fail? void]) (close-input-port err)))
      (when proc
        (with-handlers ([exn:fail? void])
          (when (eq? (subprocess-status proc) 'running)
            (subprocess-kill proc #t))
          (subprocess-wait proc)))
      (with-handlers ([exn:fail? void]) (delete-file body-path)))))

(define (parse-openai-sse lr proc idle-s text-buf on-text-delta)
  (define tool-calls (make-hash)) ; index -> (vector id name args-buf)
  (define stop-reason "end_turn")
  (define usage #f)
  (define err-msg #f)
  (let loop ()
    (define line-bs (read-line-timeout! lr idle-s))
    (cond
      [(eq? line-bs 'timeout)
       (subprocess-kill proc #t)
       (set! err-msg (format "no data from openai for ~as" idle-s))]
      [(eof-object? line-bs) (void)]
      [else
       (define line (bytes->string/utf-8 line-bs #\uFFFD))
       (cond
         [(string-prefix? line "data: ")
          (define payload (string-trim (substring line 6)))
          (cond
            [(string=? payload "[DONE]") (void)]
            [(string=? payload "") (loop)]
            [else
             (define j (with-handlers ([exn:fail? (lambda (_) #f)]) (string->jsexpr payload)))
             (cond
               [(not (hash? j)) (loop)]
               [(and (hash-has-key? j 'error) (not (eq? (hash-ref j 'error) 'null)))
                (define eo (hash-ref j 'error))
                (set! err-msg (if (hash? eo) (format "~a" (hash-ref eo 'message eo)) (format "~a" eo)))]
               [else
                ;; Usage chunk
                (define u (hash-ref j 'usage 'null))
                (when (hash? u)
                  (define details (hash-ref u 'prompt_tokens_details #f))
                  (define cached (if (hash? details) (hash-ref details 'cached_tokens 0) 0))
                  (set! usage (hasheq 'in (hash-ref u 'prompt_tokens 0)
                                      'out (hash-ref u 'completion_tokens 0)
                                      'cache_read (if (number? cached) cached 0))))
                ;; Choices
                (define choices (hash-ref j 'choices '()))
                (when (and (list? choices) (pair? choices))
                  (define ch (car choices))
                  (define delta (hash-ref ch 'delta #f))
                  (when (hash? delta)
                    (define content (hash-ref delta 'content 'null))
                    (when (and (string? content) (not (string=? content "")))
                      (display content text-buf)
                      (on-text-delta content))
                    (define tcs (hash-ref delta 'tool_calls 'null))
                    (when (list? tcs)
                      (for ([tc (in-list tcs)])
                        (when (hash? tc)
                          (define idx (hash-ref tc 'index 0))
                          (define entry
                            (hash-ref! tool-calls idx
                                       (lambda () (vector "" "" (open-output-string)))))
                          (define cid (hash-ref tc 'id #f))
                          (when (and (string? cid) (not (string=? cid "")))
                            (vector-set! entry 0 cid))
                          (define fn (hash-ref tc 'function #f))
                          (when (hash? fn)
                            (define nm (hash-ref fn 'name #f))
                            (when (and (string? nm) (not (string=? nm "")))
                              (vector-set! entry 1 nm))
                            (define args (hash-ref fn 'arguments #f))
                            (when (string? args)
                              (display args (vector-ref entry 2))))))))
                  (define fr (hash-ref ch 'finish_reason 'null))
                  (when (string? fr)
                    (set! stop-reason
                          (case fr
                            [("stop") "end_turn"]
                            [("tool_calls") "tool_use"]
                            [("length") "max_tokens"]
                            [else "end_turn"]))))
                (loop)])])]
         [else (loop)])]))
  (if err-msg
      (stream-result 'error "" '() #f #f err-msg)
      (let* ([indices (sort (hash-keys tool-calls) <)]
             [items (for/list ([idx (in-list indices)])
                      (define v (hash-ref tool-calls idx))
                      (tool-call-item (vector-ref v 0)
                                      (vector-ref v 1)
                                      (parse-tool-args (get-output-string (vector-ref v 2)))))])
        (stream-result 'ok (get-output-string text-buf) items usage stop-reason #f))))

(define (parse-anthropic-sse lr proc idle-s text-buf on-text-delta)
  (define tool-calls (make-hash)) ; index -> (vector id name args-buf)
  (define stop-reason "end_turn")
  (define in-tok 0)
  (define out-tok 0)
  (define cache-read 0)
  (define saw-usage? #f)
  (define current-event "")
  (define err-msg #f)
  (let loop ()
    (define line-bs (read-line-timeout! lr idle-s))
    (cond
      [(eq? line-bs 'timeout)
       (subprocess-kill proc #t)
       (set! err-msg (format "no data from anthropic for ~as" idle-s))]
      [(eof-object? line-bs) (void)]
      [else
       (define line (bytes->string/utf-8 line-bs #\uFFFD))
       (cond
         [(string-prefix? line "event: ")
          (set! current-event (string-trim (substring line 7)))
          (loop)]
         [(string-prefix? line "data: ")
          (define payload (string-trim (substring line 6)))
          (define j (with-handlers ([exn:fail? (lambda (_) #f)]) (string->jsexpr payload)))
          (cond
            [(not (hash? j)) (loop)]
            [(or (string=? current-event "error")
                 (equal? (hash-ref j 'type "") "error"))
             (define eo (hash-ref j 'error #f))
             (set! err-msg (if (hash? eo) (format "~a" (hash-ref eo 'message eo)) (format "~a" j)))]
            [(or (string=? current-event "message_stop")
                 (equal? (hash-ref j 'type "") "message_stop"))
             (void)]
            [(or (string=? current-event "message_start")
                 (equal? (hash-ref j 'type "") "message_start"))
             (define msg (hash-ref j 'message #f))
             (define u (and (hash? msg) (hash-ref msg 'usage #f)))
             (when (hash? u)
               (set! saw-usage? #t)
               (set! in-tok (hash-ref u 'input_tokens 0))
               (set! cache-read (hash-ref u 'cache_read_input_tokens 0)))
             (loop)]
            [(or (string=? current-event "content_block_start")
                 (equal? (hash-ref j 'type "") "content_block_start"))
             (define idx (hash-ref j 'index 0))
             (define cb (hash-ref j 'content_block #f))
             (when (and (hash? cb) (equal? (hash-ref cb 'type "") "tool_use"))
               (hash-set! tool-calls idx
                          (vector (hash-ref cb 'id "")
                                  (hash-ref cb 'name "")
                                  (open-output-string))))
             (loop)]
            [(or (string=? current-event "content_block_delta")
                 (equal? (hash-ref j 'type "") "content_block_delta"))
             (define idx (hash-ref j 'index 0))
             (define delta (hash-ref j 'delta #f))
             (when (hash? delta)
               (define dtype (hash-ref delta 'type ""))
               (cond
                 [(string=? dtype "text_delta")
                  (define txt (hash-ref delta 'text ""))
                  (when (not (string=? txt ""))
                    (display txt text-buf)
                    (on-text-delta txt))]
                 [(string=? dtype "input_json_delta")
                  (define pj (hash-ref delta 'partial_json ""))
                  (define entry (hash-ref tool-calls idx #f))
                  (when entry
                    (display pj (vector-ref entry 2)))]))
             (loop)]
            [(or (string=? current-event "message_delta")
                 (equal? (hash-ref j 'type "") "message_delta"))
             (define delta (hash-ref j 'delta #f))
             (when (hash? delta)
               (define sr (hash-ref delta 'stop_reason 'null))
               (when (string? sr)
                 (set! stop-reason sr)))
             (define u (hash-ref j 'usage #f))
             (when (hash? u)
               (set! saw-usage? #t)
               (set! out-tok (hash-ref u 'output_tokens out-tok)))
             (loop)]
            [else (loop)])]
         [else (loop)])]))
  (if err-msg
      (stream-result 'error "" '() #f #f err-msg)
      (let* ([indices (sort (hash-keys tool-calls) <)]
             [items (for/list ([idx (in-list indices)])
                      (define v (hash-ref tool-calls idx))
                      (tool-call-item (vector-ref v 0)
                                      (vector-ref v 1)
                                      (parse-tool-args (get-output-string (vector-ref v 2)))))]
             [usage (if saw-usage?
                        (hasheq 'in in-tok 'out out-tok 'cache_read cache-read)
                        #f)])
        (stream-result 'ok (get-output-string text-buf) items usage stop-reason #f))))
