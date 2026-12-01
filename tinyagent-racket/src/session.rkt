#lang racket/base

(require json
         racket/file
         racket/list
         racket/path
         racket/port
         racket/string
         "util.rkt")

(provide (struct-out session)
         sessions-dir
         new-session
         open-session
         find-session-path
         session-append!
         session-append-user-message!
         session-append-assistant-message!
         session-append-tool-use!
         session-append-tool-result!
         session-append-delegate-start!
         session-append-delegate-end!
         session-last-usage
         build-history-request
         render-history-line)

(struct session (id path agent model cwd git-branch
                    [started? #:mutable]
                    [entries #:mutable])
  #:transparent)

(define (tinyagent-dir)
  (build-path (get-home-dir) ".tinyagent"))

(define (sessions-dir)
  (build-path (tinyagent-dir) "sessions"))

(define (new-session #:agent agent #:model model #:cwd cwd #:git-branch git-branch)
  (define id (new-ulid))
  (define path (path->string (build-path (sessions-dir) (string-append id ".jsonl"))))
  (session id path agent model cwd git-branch #f '()))

(define (load-jsonl-entries path)
  (call-with-input-file path
    (lambda (in)
      (for/list ([line (in-lines in)]
                 #:when (not (string=? (string-trim line) "")))
        (string->jsexpr line)))))

(define (find-session-path id-or-last)
  (define dir (sessions-dir))
  (cond
    [(string=? id-or-last "last")
     (if (not (directory-exists? dir))
         #f
         (let* ([files (for/list ([p (in-list (directory-list dir #:build? #t))]
                                  #:when (and (file-exists? p)
                                              (string-suffix? (path->string p) ".jsonl")))
                         p)]
                [sorted (sort files > #:key file-or-directory-modify-seconds)])
           (if (null? sorted) #f (path->string (car sorted)))))]
    [else
     (define direct
       (if (string-suffix? id-or-last ".jsonl")
           (if (file-exists? id-or-last) id-or-last (path->string (build-path dir id-or-last)))
           (path->string (build-path dir (string-append id-or-last ".jsonl")))))
     (if (file-exists? direct) direct #f)]))

(define (open-session path)
  (define entries (load-jsonl-entries path))
  (when (null? entries)
    (error 'open-session "session file is empty: ~a" path))
  (define first-entry (car entries))
  (define base (path->string (file-name-from-path (string->path path))))
  (define id (if (string-suffix? base ".jsonl")
                 (substring base 0 (- (string-length base) 6))
                 base))
  (define agent (hash-ref first-entry 'agent "coder"))
  (define model (hash-ref first-entry 'model ""))
  (define cwd (hash-ref first-entry 'cwd (path->string (current-directory))))
  (define gb (hash-ref first-entry 'git_branch 'null))
  (define git-branch (if (eq? gb 'null) #f gb))
  (session id path agent model cwd git-branch #t entries))

(define (write-entry-line! sess entry)
  (define line (string-append (jsexpr->string entry) "\n"))
  (call-with-output-file (session-path sess)
    #:exists 'append
    (lambda (out)
      (display line out)
      (flush-output out)))
  (chmod-0600 (session-path sess))
  (set-session-entries! sess (append (session-entries sess) (list entry)))
  entry)

(define (ensure-session-started! sess)
  (unless (session-started? sess)
    (ensure-dir-0700 (tinyagent-dir))
    (ensure-dir-0700 (sessions-dir))
    (define start-entry
      (hasheq 'type "session_start"
              'id (new-ulid)
              'ts (utc-timestamp)
              'cwd (session-cwd sess)
              'git_branch (or (session-git-branch sess) 'null)
              'agent (session-agent sess)
              'model (session-model sess)))
    (set-session-started?! sess #t)
    (write-entry-line! sess start-entry)))

(define (session-append! sess entry)
  (ensure-session-started! sess)
  (write-entry-line! sess entry))

(define (session-append-user-message! sess agent text)
  (session-append! sess
    (hasheq 'type "message"
            'id (new-ulid)
            'ts (utc-timestamp)
            'role "user"
            'agent agent
            'content (list (hasheq 'type "text" 'text text)))))

(define (session-append-assistant-message! sess agent content-blocks
                                           #:usage [usage #f]
                                           #:stop-reason [stop-reason #f])
  (define base
    (hasheq 'type "message"
            'id (new-ulid)
            'ts (utc-timestamp)
            'role "assistant"
            'agent agent
            'content content-blocks))
  (define with-usage (if usage (hash-set base 'usage usage) base))
  (define with-stop (if stop-reason (hash-set with-usage 'stop_reason stop-reason) with-usage))
  (session-append! sess with-stop))

(define (session-append-tool-use! sess agent call-id name input)
  (session-append! sess
    (hasheq 'type "tool_use"
            'id (new-ulid)
            'ts (utc-timestamp)
            'agent agent
            'call_id call-id
            'name name
            'input input)))

(define (session-append-tool-result! sess agent call-id is-error content truncated original-bytes)
  (session-append! sess
    (hasheq 'type "tool_result"
            'id (new-ulid)
            'ts (utc-timestamp)
            'agent agent
            'call_id call-id
            'is_error is-error
            'content content
            'truncated truncated
            'original_bytes original-bytes)))

(define (session-append-delegate-start! sess from to parent-call-id brief)
  (session-append! sess
    (hasheq 'type "delegate_start"
            'id (new-ulid)
            'ts (utc-timestamp)
            'from from
            'to to
            'parent_call_id parent-call-id
            'brief brief)))

(define (session-append-delegate-end! sess from to parent-call-id summary)
  (session-append! sess
    (hasheq 'type "delegate_end"
            'id (new-ulid)
            'ts (utc-timestamp)
            'from from
            'to to
            'parent_call_id parent-call-id
            'summary summary)))

;; Returns in + out of the active agent's most recent assistant message with usage, or 0.
(define (session-last-usage sess agent)
  (for/fold ([used 0]) ([e (in-list (session-entries sess))])
    (if (and (equal? (hash-ref e 'type "") "message")
             (equal? (hash-ref e 'role "") "assistant")
             (equal? (hash-ref e 'agent "") agent)
             (hash-has-key? e 'usage))
        (let ([u (hash-ref e 'usage)])
          (+ (hash-ref u 'in 0) (hash-ref u 'out 0)))
        used)))

;; ── History request building & repair ────────────────────────────────────────

(define (entry-token-cost entry)
  (define b (utf8-byte-length (jsexpr->string entry)))
  (quotient (+ b 3) 4))

(define (filter-agent-entries entries active-agent)
  ;; Pair each entry with its 0-based JSONL index; drop everything between
  ;; delegate_start and delegate_end when building the caller's request.
  (define-values (acc _depth)
    (for/fold ([out '()] [skip-depth 0])
              ([e (in-list entries)] [idx (in-naturals)])
      (define typ (hash-ref e 'type ""))
      (cond
        [(and (string=? typ "delegate_start")
              (equal? (hash-ref e 'from "") active-agent)
              (not (equal? (hash-ref e 'to "") active-agent)))
         (values out (add1 skip-depth))]
        [(and (string=? typ "delegate_end")
              (positive? skip-depth)
              (equal? (hash-ref e 'from "") active-agent))
         (values out (sub1 skip-depth))]
        [(positive? skip-depth)
         (values out skip-depth)]
        [(and (or (string=? typ "message") (string=? typ "tool_result"))
              (equal? (hash-ref e 'agent "") active-agent))
         (values (cons (cons idx e) out) skip-depth)]
        [else (values out skip-depth)])))
  (reverse acc))

(define (repair-tool-history indexed-entries active-agent)
  ;; Step 2 & 3 & 4: dedupe call_ids, inject synthetic tool_results for missing ones,
  ;; drop orphaned tool_results.
  ;; First, collect all available tool_result entries by call_id (keeping first).
  (define results-by-id (make-hash))
  (for ([pair (in-list indexed-entries)])
    (define e (cdr pair))
    (when (equal? (hash-ref e 'type "") "tool_result")
      (define cid (hash-ref e 'call_id ""))
      (when (and (not (string=? cid "")) (not (hash-has-key? results-by-id cid)))
        (hash-set! results-by-id cid pair))))
  ;; Walk messages in order; dedupe tool_use call_ids; attach matching or synthetic tool_results
  ;; immediately after the assistant message that issued them.
  (define seen-use-ids (make-hash))
  (define out '())
  (for ([pair (in-list indexed-entries)])
    (define idx (car pair))
    (define e (cdr pair))
    (when (equal? (hash-ref e 'type "") "message")
      (define role (hash-ref e 'role ""))
      (cond
        [(string=? role "assistant")
         (define blocks (hash-ref e 'content '()))
         (define kept-blocks
           (for/list ([b (in-list blocks)]
                      #:when (if (equal? (hash-ref b 'type "") "tool_use")
                                 (let ([cid (hash-ref b 'id "")])
                                   (if (or (string=? cid "") (hash-has-key? seen-use-ids cid))
                                       #f
                                       (begin (hash-set! seen-use-ids cid #t) #t)))
                                 #t))
             b))
         (define clean-msg (hash-set e 'content kept-blocks))
         (set! out (cons (cons idx clean-msg) out))
         ;; Emit matching tool_results in order of kept tool_use blocks
         (for ([b (in-list kept-blocks)]
               #:when (equal? (hash-ref b 'type "") "tool_use"))
           (define cid (hash-ref b 'id ""))
           (define found (hash-ref results-by-id cid #f))
           (if found
               (set! out (cons found out))
               (let ([synth (hasheq 'type "tool_result"
                                    'id ""
                                    'ts ""
                                    'agent active-agent
                                    'call_id cid
                                    'is_error #t
                                    'content "[tool call interrupted: no result recorded]"
                                    'truncated #f
                                    'original_bytes 43)])
                 (set! out (cons (cons idx synth) out)))))]
        [else
         (set! out (cons pair out))])))
  (reverse out))

(define (drop-until-user indexed-entries)
  (let loop ([lst indexed-entries])
    (cond
      [(null? lst) '()]
      [(and (equal? (hash-ref (cdar lst) 'type "") "message")
            (equal? (hash-ref (cdar lst) 'role "") "user"))
       lst]
      [else (loop (cdr lst))])))

(define (apply-safe-buffer indexed-entries budget-tokens)
  (define rev (reverse indexed-entries))
  ;; Find newest user message index in rev so we always keep at least the newest user turn.
  (define-values (kept-rev dropped?)
    (let loop ([rem rev] [acc '()] [used 0] [seen-user? #f])
      (cond
        [(null? rem) (values acc #f)]
        [else
         (define pair (car rem))
         (define e (cdr pair))
         (define cost (entry-token-cost e))
         (define is-user? (and (equal? (hash-ref e 'type "") "message")
                               (equal? (hash-ref e 'role "") "user")))
         (cond
           [(or (not seen-user?) (<= (+ used cost) budget-tokens))
            (loop (cdr rem) (cons pair acc) (+ used cost) (or seen-user? is-user?))]
           [else
            (values acc #t)])])))
  (define trimmed (drop-until-user kept-rev))
  (values trimmed (or dropped? (< (length trimmed) (length indexed-entries)))))

(define (to-openai-messages indexed-entries)
  (for/list ([pair (in-list indexed-entries)])
    (define e (cdr pair))
    (define typ (hash-ref e 'type ""))
    (cond
      [(string=? typ "tool_result")
       (define is-err (hash-ref e 'is_error #f))
       (define content (hash-ref e 'content ""))
       (hasheq 'role "tool"
               'tool_call_id (hash-ref e 'call_id "")
               'content (if is-err (string-append "Error: " content) content))]
      [(equal? (hash-ref e 'role "") "user")
       (define texts
         (for/list ([b (in-list (hash-ref e 'content '()))]
                    #:when (equal? (hash-ref b 'type "") "text"))
           (hash-ref b 'text "")))
       (hasheq 'role "user" 'content (string-join texts ""))]
      [else
       (define blocks (hash-ref e 'content '()))
       (define texts
         (for/list ([b (in-list blocks)]
                    #:when (equal? (hash-ref b 'type "") "text"))
           (hash-ref b 'text "")))
       (define tool-calls
         (for/list ([b (in-list blocks)]
                    #:when (equal? (hash-ref b 'type "") "tool_use"))
           (hasheq 'id (hash-ref b 'id "")
                   'type "function"
                   'function (hasheq 'name (hash-ref b 'name "")
                                     'arguments (jsexpr->string (hash-ref b 'input (hasheq)))))))
       (define text-str (string-join texts ""))
       (if (null? tool-calls)
           (hasheq 'role "assistant" 'content text-str)
           (hasheq 'role "assistant"
                   'content (if (string=? text-str "") 'null text-str)
                   'tool_calls tool-calls))])))

(define (to-anthropic-messages indexed-entries)
  ;; Convert each entry to (role . blocks), then merge consecutive same-role messages,
  ;; placing tool_result blocks before text blocks in user messages.
  (define raw
    (for/list ([pair (in-list indexed-entries)])
      (define e (cdr pair))
      (define typ (hash-ref e 'type ""))
      (cond
        [(string=? typ "tool_result")
         (cons "user"
               (list (hasheq 'type "tool_result"
                             'tool_use_id (hash-ref e 'call_id "")
                             'content (hash-ref e 'content "")
                             'is_error (hash-ref e 'is_error #f))))]
        [(equal? (hash-ref e 'role "") "user")
         (cons "user" (hash-ref e 'content '()))]
        [else
         (define blocks
           (for/list ([b (in-list (hash-ref e 'content '()))]
                      #:when (let ([bt (hash-ref b 'type "")])
                               (or (string=? bt "text") (string=? bt "tool_use"))))
             (if (equal? (hash-ref b 'type "") "tool_use")
                 (hasheq 'type "tool_use"
                         'id (hash-ref b 'id "")
                         'name (hash-ref b 'name "")
                         'input (hash-ref b 'input (hasheq)))
                 (hasheq 'type "text" 'text (hash-ref b 'text "")))))
         (cons "assistant" blocks)])))
  ;; Merge consecutive same-role entries
  (define merged
    (let loop ([rem raw] [acc '()])
      (cond
        [(null? rem) (reverse acc)]
        [(and (pair? acc) (string=? (caar rem) (caar acc)))
         (define prev (car acc))
         (define role (car prev))
         (define combined (append (cdr prev) (cdar rem)))
         (define ordered
           (if (string=? role "user")
               (append (filter (lambda (b) (equal? (hash-ref b 'type "") "tool_result")) combined)
                       (filter (lambda (b) (not (equal? (hash-ref b 'type "") "tool_result"))) combined))
               combined))
         (loop (cdr rem) (cons (cons role ordered) (cdr acc)))]
        [else
         (loop (cdr rem) (cons (car rem) acc))])))
  (for/list ([m (in-list merged)])
    (hasheq 'role (car m) 'content (cdr m))))

;; Returns (values provider-messages manifest-string)
(define (build-history-request sess active-agent provider context-window)
  (define all-entries (session-entries sess))
  (define n-last (max 0 (sub1 (length all-entries))))
  (define filtered (filter-agent-entries all-entries active-agent))
  (define repaired (repair-tool-history filtered active-agent))
  (define budget (max 1 (inexact->exact (floor (* 0.30 context-window)))))
  (define-values (buffered dropped?) (apply-safe-buffer repaired budget))
  ;; Re-run repair after slicing so no orphaned tool_results remain
  (define final-entries (repair-tool-history buffered active-agent))
  (define manifest
    (if (and dropped? (pair? final-entries))
        (let* ([first-idx (caar final-entries)]
               [k (max 0 (sub1 first-idx))])
          (format "History: entries 0..~a are not in context; call read_history to fetch them. Entries ~a..~a follow."
                  k (add1 k) n-last))
        (format "History: entries 0..~a are all in context." n-last)))
  (define msgs
    (if (string=? provider "anthropic")
        (to-anthropic-messages final-entries)
        (to-openai-messages final-entries)))
  (values msgs manifest))

;; Renders one entry for read_history:
;; [<index>] <ts> <type> <who>: <preview, 200 chars>
(define (render-history-line idx e)
  (define typ (hash-ref e 'type ""))
  (define ts (hash-ref e 'ts ""))
  (define who
    (cond
      [(string=? typ "session_start") "-"]
      [(string=? typ "message")
       (format "~a/~a" (hash-ref e 'agent "-") (hash-ref e 'role "-"))]
      [(string=? typ "tool_use")
       (format "~a/~a" (hash-ref e 'agent "-") (hash-ref e 'name "-"))]
      [(string=? typ "tool_result")
       (format "~a/~a" (hash-ref e 'agent "-") (hash-ref e 'call_id "-"))]
      [(or (string=? typ "delegate_start") (string=? typ "delegate_end"))
       (format "~a→~a" (hash-ref e 'from "-") (hash-ref e 'to "-"))]
      [else "-"]))
  (define raw-preview
    (cond
      [(string=? typ "session_start")
       (format "agent=~a model=~a cwd=~a"
               (hash-ref e 'agent "") (hash-ref e 'model "") (hash-ref e 'cwd ""))]
      [(string=? typ "message")
       (define parts
         (for/list ([b (in-list (hash-ref e 'content '()))])
           (cond
             [(equal? (hash-ref b 'type "") "text") (hash-ref b 'text "")]
             [(equal? (hash-ref b 'type "") "tool_use")
              (format "[tool_use:~a]" (hash-ref b 'name ""))]
             [else ""])))
       (string-join parts " ")]
      [(string=? typ "tool_use")
       (jsexpr->string (hash-ref e 'input (hasheq)))]
      [(string=? typ "tool_result")
       (hash-ref e 'content "")]
      [(string=? typ "delegate_start")
       (hash-ref e 'brief "")]
      [(string=? typ "delegate_end")
       (hash-ref e 'summary "")]
      [else (jsexpr->string e)]))
  (define preview (truncate-oneline raw-preview 200))
  (format "[~a] ~a ~a ~a: ~a" idx ts typ who preview))
