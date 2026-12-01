#lang racket/base

(require json
         racket/file
         racket/list
         racket/path
         racket/port
         racket/string
         "session.rkt"
         "util.rkt")

(provide task-create!
         task-update!
         task-list-markdown
         task-get-active-json)

(define (session-task-dir sess)
  (build-path (sessions-dir) (session-id sess)))

(define (find-active-task-file sess)
  (define dir (session-task-dir sess))
  (if (not (directory-exists? dir))
      #f
      (let* ([files (for/list ([p (in-list (directory-list dir #:build? #t))]
                               #:when (and (file-exists? p)
                                           (let ([name (path->string (file-name-from-path p))])
                                             (and (string-prefix? name "tasks-")
                                                  (string-suffix? name ".json")))))
                      p)]
             [sorted (sort files > #:key file-or-directory-modify-seconds)])
        (if (null? sorted) #f (car sorted)))))

(define (write-json-file! path data)
  (call-with-output-file path
    #:exists 'truncate/replace
    (lambda (out)
      (write-json data out)
      (newline out)))
  (chmod-0600 path))

(define (task-create! sess title items)
  (define dir (session-task-dir sess))
  (ensure-dir-0700 dir)
  ;; Archive any existing active task file unchanged
  (define existing (find-active-task-file sess))
  (when existing
    (define archive-dir (build-path dir "archive"))
    (ensure-dir-0700 archive-dir)
    (define dest (build-path archive-dir (file-name-from-path existing)))
    (rename-file-or-directory existing dest #t))
  (define tid (new-uuid))
  (define now (utc-timestamp))
  (define item-objs
    (for/list ([txt (in-list items)] [i (in-naturals 1)])
      (hasheq 'id (format "t~a" i)
              'status "pending"
              'text (if (string? txt) txt (format "~a" txt)))))
  (define doc
    (hasheq 'id tid
            'session_id (session-id sess)
            'created_at now
            'updated_at now
            'title title
            'items item-objs))
  (define path (build-path dir (format "tasks-~a.json" tid)))
  (write-json-file! path doc)
  (jsexpr->string doc))

(define VALID-STATUSES '("pending" "in_progress" "done" "skipped"))

(define (task-update! sess item-id status text)
  (define path (find-active-task-file sess))
  (unless path
    (error 'task-update! "no active task list"))
  (when (and status (not (member status VALID-STATUSES)))
    (error 'task-update! "invalid status ~s (expected pending, in_progress, done, or skipped)" status))
  (define doc (call-with-input-file path read-json))
  (define items (hash-ref doc 'items '()))
  (define found? #f)
  (define new-items
    (for/list ([it (in-list items)])
      (if (equal? (hash-ref it 'id "") item-id)
          (begin
            (set! found? #t)
            (let* ([it1 (if status (hash-set it 'status status) it)]
                   [it2 (if text (hash-set it1 'text text) it1)])
              it2))
          it)))
  (unless found?
    (error 'task-update! "task item ~s not found" item-id))
  (define new-doc
    (hash-set (hash-set doc 'items new-items) 'updated_at (utc-timestamp)))
  (write-json-file! path new-doc)
  (jsexpr->string new-doc))

(define (status-box st)
  (case st
    [("done")        "[x]"]
    [("in_progress") "[~]"]
    [("skipped")     "[-]"]
    [else            "[ ]"]))

(define (task-list-markdown sess)
  (define path (find-active-task-file sess))
  (if (not path)
      "no active task list"
      (let* ([doc (call-with-input-file path read-json)]
             [items (hash-ref doc 'items '())])
        (if (null? items)
            "no active task list"
            (string-join
             (for/list ([it (in-list items)])
               (format "- ~a ~a ~a"
                       (status-box (hash-ref it 'status "pending"))
                       (hash-ref it 'id "")
                       (hash-ref it 'text "")))
             "\n")))))

(define (task-get-active-json sess)
  (define path (find-active-task-file sess))
  (if (not path)
      "null"
      (string-trim (call-with-input-file path port->string))))
