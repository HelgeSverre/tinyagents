#lang racket/base

(require racket/list
         racket/string
         "config.rkt"
         "prompts.rkt"
         "provider.rkt"
         "session.rkt"
         "tasks.rkt"
         "tools.rkt"
         "util.rkt")

(provide (struct-out turn-outcome)
         agent-prefix
         print-status-line
         run-agent-turn
         replay-session-transcript)

(struct turn-outcome (status text) #:transparent)
;; status: 'end_turn | 'max_tokens | 'loop_cap | 'error | 'cancelled

(define MAX-ROUND-TRIPS 50)

(define (agent-sgr-code agent-kind)
  (case agent-kind
    [("coder")    "1;36"]
    [("planner")  "1;33"]
    [("explorer") "1;35"]
    [else         "1;36"]))

(define (agent-prefix agent-kind)
  (string-append (sgr (agent-sgr-code agent-kind) (format "[~a]" agent-kind)) " "))

(define (print-status-line cwd agent-kind model used-tokens budget-tokens)
  (define line (format "~a · ~a · ~a · ~a/~a"
                       (shorten-home cwd)
                       agent-kind
                       model
                       (format-tokens used-tokens)
                       (format-tokens budget-tokens)))
  (displayln (sgr "90" line))
  (flush-output))

(define (print-tool-call name input)
  (define summary (format-tool-arg-summary name input))
  (display "  ")
  (displayln (sgr "33" (format "⊙ ~a(~a)" name summary)))
  (flush-output))

(define (print-tool-result name res)
  (define summary (format-tool-result-summary name res))
  (define code (if (string-prefix? summary "error: ") "31" "90"))
  (display "    ")
  (displayln (sgr code (format "→ ~a" summary)))
  (flush-output))

(define (print-delegate-start to-agent brief)
  (define short-brief (truncate-oneline brief 60))
  (display "  ")
  (displayln (sgr "35" (format "∘ delegate(~a, \"~a\")" to-agent short-brief)))
  (flush-output))

(define (print-delegate-end text)
  (display "  ")
  (displayln (sgr "35" (format "∘ delegate → ~a" text)))
  (flush-output))

(define (print-error-line msg)
  (displayln (sgr "31" (format "error: ~a" msg)))
  (flush-output))

(define (print-cancelled-line)
  (displayln (sgr "33" "[cancelled]"))
  (flush-output))

(define (run-agent-turn sess configs agent-kind #:sub-agent? [sub-agent? #f])
  (define cfg (hash-ref configs agent-kind))
  (define provider (agent-config-provider cfg))
  (define model (agent-config-model cfg))
  (define tools (tools-for-agent agent-kind))
  (define ctx-window (context-window-tokens))
  (define cwd-str (path->string (current-directory)))

  (let loop ([round 0])
    (cond
      [(>= round MAX-ROUND-TRIPS)
       (unless sub-agent?
         (print-error-line (format "stopped after ~a model round-trips" MAX-ROUND-TRIPS)))
       (turn-outcome 'loop_cap "")]
      [else
       (define-values (msgs manifest)
         (build-history-request sess agent-kind provider ctx-window))
       (define task-md (task-list-markdown sess))
       (define sys-prompt
         (render-prompt agent-kind
                        #:pwd cwd-str
                        #:git-branch (session-git-branch sess)
                        #:date (utc-date)
                        #:model model
                        #:tools (render-tools-doc tools)
                        #:task (if (string=? task-md "no active task list") "none" task-md)
                        #:manifest manifest))
       (define printed-prefix? #f)
       (define ended-nl? #t)
       (define (on-delta chunk)
         (unless printed-prefix?
           (display (agent-prefix agent-kind))
           (set! printed-prefix? #t))
         (display chunk)
         (flush-output)
         (set! ended-nl? (and (> (string-length chunk) 0)
                              (char=? (string-ref chunk (sub1 (string-length chunk))) #\newline))))
       (define res (provider-stream provider model sys-prompt msgs tools on-delta))
       (when (and printed-prefix? (not ended-nl?))
         (newline)
         (flush-output))
       (case (stream-result-status res)
         [(error)
          (define emsg (or (stream-result-error-msg res) "provider error"))
          (unless sub-agent?
            (print-error-line emsg))
          (turn-outcome 'error emsg)]
         [(cancelled)
          (define partial (stream-result-text res))
          (when (not (string=? partial ""))
            (session-append-assistant-message!
             sess agent-kind
             (list (hasheq 'type "text" 'text partial))
             #:usage #f
             #:stop-reason "cancelled"))
          (unless sub-agent?
            (print-cancelled-line))
          (turn-outcome 'cancelled "")]
         [(ok)
          (define text (stream-result-text res))
          (define tcs (stream-result-tool-calls res))
          (define usage (stream-result-usage res))
          (define stop-r (stream-result-stop-reason res))
          (define blocks
            (append
             (if (not (string=? text ""))
                 (list (hasheq 'type "text" 'text text))
                 '())
             (for/list ([tc (in-list tcs)])
               (hasheq 'type "tool_use"
                       'id (tool-call-item-id tc)
                       'name (tool-call-item-name tc)
                       'input (tool-call-item-input tc)))))
          (when (pair? blocks)
            (session-append-assistant-message!
             sess agent-kind blocks
             #:usage usage
             #:stop-reason stop-r))
          (cond
            [(null? tcs)
             (turn-outcome (if (string=? stop-r "max_tokens") 'max_tokens 'end_turn) text)]
            [else
             ;; Execute all tool calls sequentially
             (define abort-outcome #f)
             (for ([tc (in-list tcs)] #:break abort-outcome)
               (define cid (tool-call-item-id tc))
               (define tname (tool-call-item-name tc))
               (define tinput (tool-call-item-input tc))
               (session-append-tool-use! sess agent-kind cid tname tinput)
               (cond
                 [(string=? tname "delegate")
                  (define to-agent (format "~a" (hash-ref tinput 'agent "")))
                  (define brief (format "~a" (hash-ref tinput 'brief "")))
                  (print-delegate-start to-agent brief)
                  (cond
                    [(string=? to-agent agent-kind)
                     (define msg (format "agent ~a cannot delegate to itself" agent-kind))
                     (display "    ")
                     (displayln (sgr "31" (format "→ error: ~a" msg)))
                     (flush-output)
                     (session-append-tool-result! sess agent-kind cid #t msg #f (utf8-byte-length msg))]
                    [(not (member to-agent '("explorer" "planner")))
                     (define msg (format "unknown delegate target: ~a" to-agent))
                     (display "    ")
                     (displayln (sgr "31" (format "→ error: ~a" msg)))
                     (flush-output)
                     (session-append-tool-result! sess agent-kind cid #t msg #f (utf8-byte-length msg))]
                    [else
                     (session-append-delegate-start! sess agent-kind to-agent cid brief)
                     (session-append-user-message! sess to-agent brief)
                     (define sub-out (run-agent-turn sess configs to-agent #:sub-agent? #t))
                     (case (turn-outcome-status sub-out)
                       [(end_turn max_tokens)
                        (define summary (turn-outcome-text sub-out))
                        (session-append-delegate-end! sess agent-kind to-agent cid summary)
                        (print-delegate-end (format "~a chars" (string-length summary)))
                        (session-append-tool-result! sess agent-kind cid #f summary #f (utf8-byte-length summary))]
                       [(loop_cap)
                        (define msg (format "stopped after ~a model round-trips" MAX-ROUND-TRIPS))
                        (session-append-delegate-end! sess agent-kind to-agent cid msg)
                        (print-delegate-end (format "error: ~a" msg))
                        (session-append-tool-result! sess agent-kind cid #t msg #f (utf8-byte-length msg))]
                       [(error)
                        (define msg (turn-outcome-text sub-out))
                        (print-delegate-end (format "error: ~a" msg))
                        (session-append-tool-result! sess agent-kind cid #t msg #f (utf8-byte-length msg))
                        (set! abort-outcome (turn-outcome 'error msg))]
                       [(cancelled)
                        (print-delegate-end "cancelled")
                        (session-append-tool-result! sess agent-kind cid #t "[cancelled by user]" #f 19)
                        (set! abort-outcome (turn-outcome 'cancelled ""))])])]
                 [else
                  (print-tool-call tname tinput)
                  (define ctx (hasheq 'session sess))
                  (define tres
                    (with-handlers ([exn:break?
                                     (lambda (_)
                                       (define r (tool-result "[cancelled by user]" #t #f 19))
                                       (print-tool-result tname r)
                                       (session-append-tool-result! sess agent-kind cid #t "[cancelled by user]" #f 19)
                                       (unless sub-agent?
                                         (print-cancelled-line))
                                       (set! abort-outcome (turn-outcome 'cancelled ""))
                                       #f)])
                      (execute-tool tools tname tinput ctx)))
                  (when tres
                    (print-tool-result tname tres)
                    (session-append-tool-result!
                     sess agent-kind cid
                     (tool-result-is-error tres)
                     (tool-result-content tres)
                     (tool-result-truncated tres)
                     (tool-result-original-bytes tres)))]))
             (if abort-outcome
                 abort-outcome
                 (loop (add1 round)))])])])))

;; Replay existing session entries into scrollback on --resume (interactive mode)
(define (replay-session-transcript sess)
  (define entries (session-entries sess))
  ;; Track tool_use name by call_id so tool_result can format its summary
  (define tool-names (make-hash))
  (define delegate-call-ids (make-hash))
  (for ([e (in-list entries)])
    (define typ (hash-ref e 'type ""))
    (cond
      [(string=? typ "message")
       (define role (hash-ref e 'role ""))
       (define agent (hash-ref e 'agent "coder"))
       (define blocks (hash-ref e 'content '()))
       (cond
         [(string=? role "user")
          ;; Only print user prompt lines for the top-level session agent
          (when (string=? agent (session-agent sess))
            (define txt
              (string-join
               (for/list ([b (in-list blocks)]
                          #:when (equal? (hash-ref b 'type "") "text"))
                 (hash-ref b 'text ""))
               ""))
            (displayln (string-append (sgr "1" "> ") txt)))]
         [(string=? role "assistant")
          (define txt
            (string-join
             (for/list ([b (in-list blocks)]
                        #:when (equal? (hash-ref b 'type "") "text"))
               (hash-ref b 'text ""))
             ""))
          (when (not (string=? txt ""))
            (display (agent-prefix agent))
            (displayln txt))])]
      [(string=? typ "tool_use")
       (define cid (hash-ref e 'call_id ""))
       (define name (hash-ref e 'name ""))
       (define input (hash-ref e 'input (hasheq)))
       (hash-set! tool-names cid name)
       (if (string=? name "delegate")
           (hash-set! delegate-call-ids cid #t)
           (print-tool-call name input))]
      [(string=? typ "tool_result")
       (define cid (hash-ref e 'call_id ""))
       (unless (hash-has-key? delegate-call-ids cid)
         (define name (hash-ref tool-names cid ""))
         (define res (tool-result (hash-ref e 'content "")
                                  (hash-ref e 'is_error #f)
                                  (hash-ref e 'truncated #f)
                                  (hash-ref e 'original_bytes 0)))
         (print-tool-result name res))]
      [(string=? typ "delegate_start")
       (print-delegate-start (hash-ref e 'to "") (hash-ref e 'brief ""))]
      [(string=? typ "delegate_end")
       (define summary (hash-ref e 'summary ""))
       (print-delegate-end (format "~a chars" (string-length summary)))]))
  (flush-output))
