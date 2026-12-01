#lang racket/base

(require json
         racket/file
         racket/list
         racket/path
         racket/port
         racket/string
         "session.rkt"
         "tasks.rkt"
         "util.rkt")

(provide (struct-out tool-def)
         (struct-out tool-result)
         tools-for-agent
         find-tool
         render-tools-doc
         tools->openai-schema
         tools->anthropic-schema
         execute-tool
         format-tool-arg-summary
         format-tool-result-summary)

(struct tool-def (name description input-schema runner) #:transparent)
(struct tool-result (content is-error truncated original-bytes) #:transparent)

;; ── Tool implementations ─────────────────────────────────────────────────────

(define MAX-BASH-BYTES (* 100 1024))
(define MAX-BASH-LINES 2000)

(define (kill-process-group! pid)
  (posix-kill (- pid) SIGTERM)
  (sleep 0.05)
  (posix-kill (- pid) SIGKILL))

(define (run-bash input _ctx)
  (define command (hash-ref input 'command ""))
  (define timeout-s
    (let ([t (hash-ref input 'timeout_s 120)])
      (if (and (real? t) (positive? t)) t 120)))
  (define bash-exe (or (find-executable-path "bash") "/bin/bash"))
  (define devnull (open-input-file "/dev/null"))
  (define proc #f)
  (define out #f)
  (dynamic-wind
    void
    (lambda ()
      (with-handlers ([exn:break?
                       (lambda (ex)
                         (when proc
                           (define pid (subprocess-pid proc))
                           (kill-process-group! pid)
                           (with-handlers ([exn:fail? void]) (subprocess-wait proc)))
                         (raise ex))]
                      [exn:fail?
                       (lambda (ex)
                         (define msg (exn-message ex))
                         (tool-result msg #t #f (utf8-byte-length msg)))])
        (define-values (p p-out _p-in _p-err)
          (parameterize ([subprocess-group-enabled #t])
            (subprocess #f devnull 'stdout bash-exe "-c" command)))
        (set! proc p)
        (set! out p-out)
        (define deadline (+ (current-inexact-milliseconds) (* timeout-s 1000.0)))
        (define buf (open-output-bytes))
        (define total-bytes 0)
        (define kept-bytes 0)
        (define kept-lines 0)
        (define truncated? #f)
        (define timed-out? #f)
        (define chunk (make-bytes 4096))
        (let loop ()
          (define rem-s (/ (- deadline (current-inexact-milliseconds)) 1000.0))
          (cond
            [(<= rem-s 0)
             (set! timed-out? #t)]
            [else
             (define evt (sync/timeout rem-s out))
             (cond
               [(not evt)
                (set! timed-out? #t)]
               [else
                (define n (read-bytes-avail! chunk out))
                (cond
                  [(eof-object? n) (void)]
                  [(and (exact-integer? n) (positive? n))
                   (set! total-bytes (+ total-bytes n))
                   (unless truncated?
                     (for ([i (in-range n)])
                       (unless truncated?
                         (define b (bytes-ref chunk i))
                         (when (or (>= kept-bytes MAX-BASH-BYTES)
                                   (>= kept-lines MAX-BASH-LINES))
                           (set! truncated? #t))
                         (unless truncated?
                           (write-byte b buf)
                           (set! kept-bytes (add1 kept-bytes))
                           (when (= b 10)
                             (set! kept-lines (add1 kept-lines)))))))
                   (loop)]
                  [else (loop)])])]))
        (cond
          [timed-out?
           (define pid (subprocess-pid proc))
           (posix-kill (- pid) SIGTERM)
           (define wait-evt (sync/timeout 2.0 proc))
           (unless wait-evt
             (posix-kill (- pid) SIGKILL)
             (sync/timeout 2.0 proc))
           (define msg (format "killed after ~as timeout"
                               (if (integer? timeout-s) (inexact->exact timeout-s) timeout-s)))
           (tool-result msg #t truncated? total-bytes)]
          [else
           (subprocess-wait proc)
           (define code (subprocess-status proc))
           (define text (bytes->string/utf-8 (get-output-bytes buf) #\uFFFD))
           (define suffix (format "exit=~a" code))
           (define content
             (cond
               [(string=? text "") suffix]
               [(char=? (string-ref text (sub1 (string-length text))) #\newline)
                (string-append text suffix)]
               [else (string-append text "\n" suffix)]))
           (tool-result content #f truncated? total-bytes)])))
    (lambda ()
      (when out (with-handlers ([exn:fail? void]) (close-input-port out)))
      (with-handlers ([exn:fail? void]) (close-input-port devnull)))))

(define (run-grep input _ctx)
  (define pattern (hash-ref input 'pattern ""))
  (define path-arg (hash-ref input 'path #f))
  (define glob-arg (hash-ref input 'glob #f))
  (define ci? (hash-ref input 'case_insensitive #f))
  (define rg (find-executable-path "rg"))
  (define-values (exe args)
    (if rg
        (values rg
                (append (list "--no-heading" "--line-number" "--color" "never")
                        (if ci? (list "-i") '())
                        (if (and glob-arg (not (string=? glob-arg ""))) (list "--glob" glob-arg) '())
                        (list "--" pattern)
                        (if (and path-arg (not (string=? path-arg ""))) (list path-arg) '())))
        (values (or (find-executable-path "grep") "/usr/bin/grep")
                (append (list "-R" "-n")
                        (if ci? (list "-i") '())
                        (list "--" pattern
                              (if (and path-arg (not (string=? path-arg ""))) path-arg "."))))))
  (define devnull (open-input-file "/dev/null"))
  (dynamic-wind
    void
    (lambda ()
      (with-handlers ([exn:fail?
                       (lambda (ex)
                         (define msg (exn-message ex))
                         (tool-result msg #t #f (utf8-byte-length msg)))])
        (define-values (proc out _in err)
          (apply subprocess #f devnull #f exe args))
        (define out-str (port->string out))
        (define err-str (port->string err))
        (close-input-port out)
        (close-input-port err)
        (subprocess-wait proc)
        (define code (subprocess-status proc))
        (cond
          [(or (= code 0) (= code 1))
           (define orig (utf8-byte-length out-str))
           (if (> orig MAX-BASH-BYTES)
               (let ([cut (bytes->string/utf-8 (subbytes (string->bytes/utf-8 out-str) 0 MAX-BASH-BYTES) #\uFFFD)])
                 (tool-result cut #f #t orig))
               (tool-result out-str #f #f orig))]
          [else
           (define msg (if (not (string=? (string-trim err-str) "")) (string-trim err-str) (format "grep exited ~a" code)))
           (tool-result msg #t #f (utf8-byte-length msg))])))
    (lambda ()
      (with-handlers ([exn:fail? void]) (close-input-port devnull)))))

(define (binary-bytes? bs)
  (define limit (min (bytes-length bs) 8192))
  (for/or ([i (in-range limit)])
    (= (bytes-ref bs i) 0)))

(define (run-read input _ctx)
  (define path-str (hash-ref input 'path ""))
  (define offset (let ([o (hash-ref input 'offset 0)])
                   (if (and (exact-integer? o) (> o 0)) o 0)))
  (define limit (let ([l (hash-ref input 'limit 2000)])
                  (if (and (exact-integer? l) (positive? l)) l 2000)))
  (with-handlers ([exn:fail?
                   (lambda (ex)
                     (define msg (exn-message ex))
                     (tool-result msg #t #f (utf8-byte-length msg)))])
    (unless (file-exists? path-str)
      (error 'read "file not found: ~a" path-str))
    (define raw (file->bytes path-str))
    (when (binary-bytes? raw)
      (error 'read "binary file cannot be read: ~a" path-str))
    (define text (bytes->string/utf-8 raw #\uFFFD))
    (define orig-bytes (bytes-length raw))
    (if (and (zero? offset) (<= (count-lines text) limit))
        (tool-result text #f #f orig-bytes)
        (let* ([lines (string-split text "\n" #:trim? #f)]
               ;; If text ended with \n, string-split adds a trailing ""
               [had-trailing-nl? (and (> (string-length text) 0)
                                      (char=? (string-ref text (sub1 (string-length text))) #\newline))]
               [actual-lines (if had-trailing-nl? (drop-right lines 1) lines)]
               [total (length actual-lines)]
               [start (min offset total)]
               [end (min (+ start limit) total)]
               [slice (take (drop actual-lines start) (- end start))]
               [joined (string-join slice "\n")]
               [out (if (and had-trailing-nl? (pair? slice) (= end total))
                        (string-append joined "\n")
                        joined)])
          (tool-result out #f (< end total) orig-bytes)))))

(define (run-write input _ctx)
  (define path-str (hash-ref input 'path ""))
  (define content (hash-ref input 'content ""))
  (with-handlers ([exn:fail?
                   (lambda (ex)
                     (define msg (exn-message ex))
                     (tool-result msg #t #f (utf8-byte-length msg)))])
    (define p (string->path path-str))
    (make-parent-directory* p)
    (define bs (string->bytes/utf-8 content))
    (call-with-output-file p #:exists 'truncate/replace
      (lambda (out) (write-bytes bs out)))
    (define n (bytes-length bs))
    (define out-json (jsexpr->string (hasheq 'bytes_written n)))
    (tool-result out-json #f #f n)))

(define (run-read-history input ctx)
  (define sess (hash-ref ctx 'session))
  (define entries (session-entries sess))
  (define expand-idx (hash-ref input 'expand_index #f))
  (cond
    [(and expand-idx (not (eq? expand-idx 'null)))
     (if (and (exact-integer? expand-idx) (>= expand-idx 0) (< expand-idx (length entries)))
         (let ([s (jsexpr->string (list-ref entries expand-idx))])
           (tool-result s #f #f (utf8-byte-length s)))
         (let ([msg (format "expand_index ~a out of range (0..~a)" expand-idx (sub1 (length entries)))])
           (tool-result msg #t #f (utf8-byte-length msg))))]
    [else
     (define offset (let ([o (hash-ref input 'offset 0)])
                      (if (and (exact-integer? o) (>= o 0)) o 0)))
     (define limit (let ([l (hash-ref input 'limit 20)])
                     (if (and (exact-integer? l) (positive? l)) l 20)))
     (define types-filter (let ([t (hash-ref input 'types #f)])
                            (if (and (list? t) (pair? t)) t #f)))
     (define role-filter (let ([r (hash-ref input 'role #f)])
                           (if (and (string? r) (not (string=? r ""))) r #f)))
     (define query-filter (let ([q (hash-ref input 'query #f)])
                            (if (and (string? q) (not (string=? q ""))) (string-downcase q) #f)))
     (define matched
       (let loop ([i offset] [rem (if (< offset (length entries)) (drop entries offset) '())] [acc '()])
         (cond
           [(or (null? rem) (>= (length acc) limit)) (reverse acc)]
           [else
            (define e (car rem))
            (define line (render-history-line i e))
            (define ok?
              (and (or (not types-filter) (member (hash-ref e 'type "") types-filter))
                   (or (not role-filter) (equal? (hash-ref e 'role "") role-filter))
                   (or (not query-filter) (string-contains? (string-downcase line) query-filter))))
            (loop (add1 i) (cdr rem) (if ok? (cons line acc) acc))])))
     (define out (string-join matched "\n"))
     (tool-result out #f #f (utf8-byte-length out))]))

(define (run-task-create input ctx)
  (with-handlers ([exn:fail?
                   (lambda (ex)
                     (define msg (exn-message ex))
                     (tool-result msg #t #f (utf8-byte-length msg)))])
    (define sess (hash-ref ctx 'session))
    (define title (hash-ref input 'title ""))
    (define items (hash-ref input 'items '()))
    (define out (task-create! sess title items))
    (tool-result out #f #f (utf8-byte-length out))))

(define (run-task-update input ctx)
  (with-handlers ([exn:fail?
                   (lambda (ex)
                     (define msg (exn-message ex))
                     (tool-result msg #t #f (utf8-byte-length msg)))])
    (define sess (hash-ref ctx 'session))
    (define id (hash-ref input 'id ""))
    (define status (let ([s (hash-ref input 'status #f)])
                     (if (and (string? s) (not (string=? s ""))) s #f)))
    (define text (let ([t (hash-ref input 'text #f)])
                   (if (string? t) t #f)))
    (define out (task-update! sess id status text))
    (tool-result out #f #f (utf8-byte-length out))))

(define (run-task-list _input ctx)
  (define sess (hash-ref ctx 'session))
  (define out (task-list-markdown sess))
  (tool-result out #f #f (utf8-byte-length out)))

(define (run-task-get-active _input ctx)
  (define sess (hash-ref ctx 'session))
  (define out (task-get-active-json sess))
  (tool-result out #f #f (utf8-byte-length out)))

(define (run-delegate input ctx)
  (define cb (hash-ref ctx 'delegate-fn #f))
  (if cb
      (cb (hash-ref input 'agent "") (hash-ref input 'brief ""))
      (let ([msg "delegate not available"])
        (tool-result msg #t #f (utf8-byte-length msg)))))

;; ── Tool registry ────────────────────────────────────────────────────────────

(define ALL-TOOLS
  (list
   (tool-def "bash"
             "Run a bash command in the working directory. Returns stdout+stderr and exit status."
             (hasheq 'type "object"
                     'properties (hasheq 'command (hasheq 'type "string" 'description "Shell command to run via bash -c")
                                         'timeout_s (hasheq 'type "integer" 'description "Timeout in seconds (default 120)"))
                     'required (list "command"))
             run-bash)
   (tool-def "grep"
             "Search files using ripgrep (respecting .gitignore) or grep."
             (hasheq 'type "object"
                     'properties (hasheq 'pattern (hasheq 'type "string" 'description "Regex pattern to search for")
                                         'path (hasheq 'type "string" 'description "File or directory to search")
                                         'glob (hasheq 'type "string" 'description "Glob filter for files")
                                         'case_insensitive (hasheq 'type "boolean" 'description "Case-insensitive search"))
                     'required (list "pattern"))
             run-grep)
   (tool-def "read"
             "Read a UTF-8 text file with optional line offset and limit (default 2000)."
             (hasheq 'type "object"
                     'properties (hasheq 'path (hasheq 'type "string" 'description "Path to the file to read")
                                         'offset (hasheq 'type "integer" 'description "0-based starting line offset")
                                         'limit (hasheq 'type "integer" 'description "Maximum number of lines to read (default 2000)"))
                     'required (list "path"))
             run-read)
   (tool-def "write"
             "Write content to a file, creating parent directories and overwriting if it exists."
             (hasheq 'type "object"
                     'properties (hasheq 'path (hasheq 'type "string" 'description "Path to the file to write")
                                         'content (hasheq 'type "string" 'description "Exact file contents to write"))
                     'required (list "path" "content"))
             run-write)
   (tool-def "read_history"
             "Read rendered summaries of session history entries, or expand a single entry by index."
             (hasheq 'type "object"
                     'properties (hasheq 'offset (hasheq 'type "integer" 'description "Entry index to start scanning from (default 0)")
                                         'limit (hasheq 'type "integer" 'description "Max entries to return (default 20)")
                                         'types (hasheq 'type "array" 'items (hasheq 'type "string") 'description "Filter by entry types")
                                         'role (hasheq 'type "string" 'description "Filter by message role")
                                         'query (hasheq 'type "string" 'description "Case-insensitive substring filter")
                                         'expand_index (hasheq 'type "integer" 'description "Return full JSON of this single entry index"))
                     'required '())
             run-read-history)
   (tool-def "task_create"
             "Create a new active task list for this session, archiving any prior list."
             (hasheq 'type "object"
                     'properties (hasheq 'title (hasheq 'type "string" 'description "Title of the task list")
                                         'items (hasheq 'type "array" 'items (hasheq 'type "string") 'description "Task item descriptions"))
                     'required (list "title" "items"))
             run-task-create)
   (tool-def "task_update"
             "Update a task item's status (pending|in_progress|done|skipped) or text."
             (hasheq 'type "object"
                     'properties (hasheq 'id (hasheq 'type "string" 'description "Task item ID (e.g. t1)")
                                         'status (hasheq 'type "string" 'enum (list "pending" "in_progress" "done" "skipped"))
                                         'text (hasheq 'type "string" 'description "Updated item text"))
                     'required (list "id"))
             run-task-update)
   (tool-def "task_list"
             "Return the active task list formatted as markdown."
             (hasheq 'type "object" 'properties (hasheq) 'required '())
             run-task-list)
   (tool-def "task_get_active"
             "Return the active task file JSON verbatim, or null."
             (hasheq 'type "object" 'properties (hasheq) 'required '())
             run-task-get-active)
   (tool-def "delegate"
             "Delegate a subtask to another specialist agent (explorer or planner) and return its summary."
             (hasheq 'type "object"
                     'properties (hasheq 'agent (hasheq 'type "string" 'enum (list "explorer" "planner") 'description "Target specialist agent")
                                         'brief (hasheq 'type "string" 'description "Clear instructions for the sub-agent"))
                     'required (list "agent" "brief"))
             run-delegate)))

(define AGENT-TOOL-NAMES
  (hash "explorer" '("bash" "grep" "read" "read_history")
        "planner"  '("grep" "read" "read_history" "task_create" "task_update" "task_list" "task_get_active" "delegate")
        "coder"    '("bash" "grep" "read" "write" "read_history" "task_create" "task_update" "task_list" "task_get_active" "delegate")))

(define (tools-for-agent agent-kind)
  (define allowed (hash-ref AGENT-TOOL-NAMES agent-kind '()))
  (filter (lambda (t) (member (tool-def-name t) allowed)) ALL-TOOLS))

(define (find-tool tools name)
  (for/first ([t (in-list tools)] #:when (string=? (tool-def-name t) name)) t))

(define (render-tools-doc tools)
  (string-join
   (for/list ([t (in-list tools)])
     (format "- `~a`: ~a" (tool-def-name t) (tool-def-description t)))
   "\n"))

(define (tools->openai-schema tools)
  (for/list ([t (in-list tools)])
    (hasheq 'type "function"
            'function (hasheq 'name (tool-def-name t)
                              'description (tool-def-description t)
                              'parameters (tool-def-input-schema t)))))

(define (tools->anthropic-schema tools)
  (for/list ([t (in-list tools)])
    (hasheq 'name (tool-def-name t)
            'description (tool-def-description t)
            'input_schema (tool-def-input-schema t))))

(define (execute-tool tools name input ctx)
  (define td (find-tool tools name))
  (if td
      ((tool-def-runner td) input ctx)
      (let ([msg (format "unknown tool: ~a" name)])
        (tool-result msg #t #f (utf8-byte-length msg)))))

;; ── Transcript formatting helpers ────────────────────────────────────────────

(define (format-tool-arg-summary name input)
  (define raw
    (case name
      [("bash") (format "~a" (hash-ref input 'command ""))]
      [("read" "write") (format "~a" (hash-ref input 'path ""))]
      [("grep")
       (define pat (format "~a" (hash-ref input 'pattern "")))
       (define p (hash-ref input 'path #f))
       (if (and (string? p) (not (string=? p "")))
           (format "~a in ~a" pat p)
           pat)]
      [("read_history")
       (define ex (hash-ref input 'expand_index #f))
       (if (and ex (not (eq? ex 'null)))
           (format "expand ~a" ex)
           (format "~a+~a" (hash-ref input 'offset 0) (hash-ref input 'limit 20)))]
      [("task_create") (format "~a" (hash-ref input 'title ""))]
      [("task_update")
       (define id (hash-ref input 'id ""))
       (define st (hash-ref input 'status #f))
       (format "~a ~a" id (if (and (string? st) (not (string=? st ""))) st "text"))]
      [("task_list" "task_get_active") ""]
      [else (jsexpr->string input)]))
  (truncate-oneline raw 80))

(define (format-tool-result-summary name res)
  (define content (tool-result-content res))
  (define is-err (tool-result-is-error res))
  (cond
    [(and is-err (string=? content "[cancelled by user]"))
     "cancelled"]
    [(string=? name "bash")
     (cond
       [(regexp-match #px"^killed after [0-9.]+s timeout$" content)
        content]
       [is-err
        (format "error: ~a" (truncate-oneline (first-line content) 80))]
       [else
        ;; Extract exit=<n> from the final line and count output lines before it
        (define m (regexp-match #px"(?:^|\n)exit=([0-9]+)$" content))
        (define code (if m (cadr m) "0"))
        (define body
          (if m
              (let ([idx (- (string-length content) (string-length (car m)))])
                (substring content 0 idx))
              content))
        (format "exit=~a · ~a lines" code (count-lines body))])]
    [is-err
     (format "error: ~a" (truncate-oneline (first-line content) 80))]
    [(string=? name "read")
     (format "~a lines" (count-lines content))]
    [(string=? name "write")
     (format "~a bytes" (tool-result-original-bytes res))]
    [(string=? name "grep")
     (define k (count-lines content))
     (if (zero? k) "no matches" (format "~a matches" k))]
    [(string=? name "read_history")
     (format "~a entries" (count-lines content))]
    [(string-prefix? name "task_")
     "ok"]
    [else
     (truncate-oneline (first-line content) 80)]))
