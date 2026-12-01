#lang racket/base

(require (for-syntax racket/base
                     racket/path
                     racket/port)
         racket/string)

(provide prompt-template-for
         render-prompt)

;; Compile-time macro: reads prompts/*.md at compile time and embeds them as
;; string literals in the compiled bytecode — zero runtime disk reads.
(define-syntax (embed-prompt stx)
  (syntax-case stx ()
    [(_ rel-path)
     (let* ([src (syntax-source stx)]
            [src-path (cond
                        [(path? src) src]
                        [(string? src) (string->path src)]
                        [else (error 'embed-prompt "cannot resolve source path")])]
            [base-dir (path-only src-path)]
            [full-path (simplify-path (build-path base-dir (syntax-e #'rel-path)))]
            [content (call-with-input-file full-path port->string)])
       (datum->syntax stx content))]))

(define CODER-PROMPT    (embed-prompt "../prompts/coder.md"))
(define EXPLORER-PROMPT (embed-prompt "../prompts/explorer.md"))
(define PLANNER-PROMPT  (embed-prompt "../prompts/planner.md"))

(define (prompt-template-for agent-kind)
  (case agent-kind
    [("coder")    CODER-PROMPT]
    [("explorer") EXPLORER-PROMPT]
    [("planner")  PLANNER-PROMPT]
    [else (error 'prompt-template-for "unknown agent: ~a" agent-kind)]))

(define (render-prompt agent-kind
                       #:pwd pwd
                       #:git-branch git-branch
                       #:date date-str
                       #:model model
                       #:tools tools-doc
                       #:task task-doc
                       #:manifest manifest)
  (define tmpl (prompt-template-for agent-kind))
  (define branch-str (if git-branch git-branch "no git branch"))
  (define body
    (for/fold ([s tmpl])
              ([pair (in-list (list (cons "{{pwd}}" pwd)
                                    (cons "{{git_branch}}" branch-str)
                                    (cons "{{date}}" date-str)
                                    (cons "{{model}}" model)
                                    (cons "{{tools}}" tools-doc)
                                    (cons "{{task}}" task-doc)
                                    (cons "{{observations}}" "")))])
      (string-replace s (car pair) (cdr pair))))
  (if (and manifest (not (string=? manifest "")))
      (string-append body "\n\n" manifest)
      body))
