#lang racket/base

(require racket/list
         racket/path
         racket/string
         "agent.rkt"
         "config.rkt"
         "prompts.rkt"
         "provider.rkt"
         "session.rkt"
         "terminal.rkt"
         "tools.rkt"
         "util.rkt")

(define (print-help)
  (displayln "tinyagent — minimal single-binary AI coding agent (Racket)")
  (displayln "")
  (displayln "Usage:")
  (displayln "  tinyagent [options]")
  (displayln "")
  (displayln "Options:")
  (displayln "  --agent <coder|planner|explorer>   Select session agent (default: coder)")
  (displayln "  --resume <id|last>                 Resume an existing session")
  (displayln "  --prompt <text>                    Run one headless turn and exit")
  (displayln "  --debug-prompt <text>              Send one non-streaming debug request to stderr")
  (displayln "  -h, --help                         Show this help and exit"))

(define (parse-args argv)
  (define agent #f)
  (define resume #f)
  (define prompt-text #f)
  (define debug-prompt #f)
  (define help? #f)
  (let loop ([i 0])
    (when (< i (vector-length argv))
      (define arg (vector-ref argv i))
      (define (need-val flag)
        (if (>= (add1 i) (vector-length argv))
            (begin
              (eprintf "error: ~a requires a value\n" flag)
              (exit 2))
            (vector-ref argv (add1 i))))
      (cond
        [(or (string=? arg "-h") (string=? arg "--help"))
         (set! help? #t)
         (loop (add1 i))]
        [(string=? arg "--agent")
         (set! agent (need-val "--agent"))
         (loop (+ i 2))]
        [(string=? arg "--resume")
         (set! resume (need-val "--resume"))
         (loop (+ i 2))]
        [(string=? arg "--prompt")
         (set! prompt-text (need-val "--prompt"))
         (loop (+ i 2))]
        [(string=? arg "--debug-prompt")
         (set! debug-prompt (need-val "--debug-prompt"))
         (loop (+ i 2))]
        [else
         (eprintf "error: unknown option: ~a\n" arg)
         (exit 2)])))
  (values help? agent resume prompt-text debug-prompt))

(define (handle-command line on-exit)
  (cond
    [(string=? line "/help")
     (displayln "/help")
     (displayln "/exit")
     (displayln "/quit")
     (flush-output)]
    [(or (string=? line "/exit") (string=? line "/quit"))
     (on-exit)
     (exit 0)]
    [else
     (printf "unknown command: ~a  (try /help)\n" line)
     (flush-output)]))

(define (run-debug-prompt configs text)
  (check-required-keys! configs)
  (define cfg (hash-ref configs "coder"))
  (define provider (agent-config-provider cfg))
  (define model (agent-config-model cfg))
  (define tools (tools-for-agent "coder"))
  (define cwd-str (path->string (current-directory)))
  (define sys-prompt
    (render-prompt "coder"
                   #:pwd cwd-str
                   #:git-branch (detect-git-branch)
                   #:date (utc-date)
                   #:model model
                   #:tools (render-tools-doc tools)
                   #:task "none"
                   #:manifest ""))
  (define-values (ok? out)
    (provider-debug-prompt provider model sys-prompt text tools))
  (cond
    [ok?
     (displayln out (current-error-port))
     (flush-output (current-error-port))
     (exit 0)]
    [else
     (eprintf "error: ~a\n" out)
     (exit 1)]))

(define (run-headless-prompt sess configs active-agent text)
  (check-required-keys! configs)
  (session-append-user-message! sess active-agent text)
  (define outcome
    (with-handlers ([exn:break? (lambda (_) (turn-outcome 'cancelled ""))])
      (run-agent-turn sess configs active-agent)))
  (eprintf "session: ~a\n" (session-path sess))
  (flush-output (current-error-port))
  (exit (if (eq? (turn-outcome-status outcome) 'end_turn) 0 1)))

(define (run-tty-repl sess configs active-agent resumed?)
  (define cfg (hash-ref configs active-agent))
  (define model (agent-config-model cfg))
  (define budget (context-window-tokens))
  (define hist (make-editor-history))
  (define (show-status)
    (print-status-line (path->string (current-directory))
                       active-agent
                       model
                       (session-last-usage sess active-agent)
                       budget))
  (term-init!)
  (dynamic-wind
    void
    (lambda ()
      (show-status)
      (when resumed?
        (replay-session-transcript sess))
      (let loop ()
        (term-enter-raw!)
        (define raw-line (read-prompt-line hist show-status))
        (cond
          [(eof-object? raw-line)
           (term-restore!)
           (exit 0)]
          [else
           (define trimmed (string-trim raw-line))
           (cond
             [(string=? trimmed "")
              (loop)]
             [(string-prefix? trimmed "/")
              (handle-command trimmed term-restore!)
              (loop)]
             [else
              (history-push! hist trimmed)
              (term-enter-cooked-for-turn!)
              (check-required-keys! configs term-restore!)
              (session-append-user-message! sess active-agent trimmed)
              (run-agent-turn sess configs active-agent)
              (show-status)
              (loop)])])))
    term-restore!))

(define (run-piped-repl sess configs active-agent resumed?)
  (define cfg (hash-ref configs active-agent))
  (define model (agent-config-model cfg))
  (define budget (context-window-tokens))
  (define (show-status)
    (print-status-line (path->string (current-directory))
                       active-agent
                       model
                       (session-last-usage sess active-agent)
                       budget))
  (show-status)
  (when resumed?
    (replay-session-transcript sess))
  (let loop ()
    (define raw-line
      (with-handlers ([exn:break? (lambda (_) (exit 0))])
        (read-line (current-input-port) 'any)))
    (cond
      [(eof-object? raw-line)
       (exit 0)]
      [else
       (define trimmed (string-trim raw-line))
       (cond
         [(string=? trimmed "")
          (loop)]
         [(string-prefix? trimmed "/")
          (handle-command trimmed void)
          (loop)]
         [else
          (check-required-keys! configs)
          (session-append-user-message! sess active-agent trimmed)
          (run-agent-turn sess configs active-agent)
          (show-status)
          (loop)])])))

(define (main)
  (define-values (help? agent-flag resume-flag prompt-flag debug-prompt-flag)
    (parse-args (current-command-line-arguments)))
  (when help?
    (print-help)
    (exit 0))
  (when (and agent-flag (not (member agent-flag VALID-AGENTS)))
    (eprintf "error: unknown agent ~s (expected coder, planner, or explorer)\n" agent-flag)
    (exit 2))
  ;; Validate providers for all agents at startup
  (define configs (resolve-all-configs))
  (when debug-prompt-flag
    (run-debug-prompt configs debug-prompt-flag))
  ;; Build or resume session
  (define-values (sess active-agent resumed?)
    (cond
      [resume-flag
       (define spath (find-session-path resume-flag))
       (unless spath
         (eprintf "error: session not found: ~a\n" resume-flag)
         (exit 2))
       (define s (open-session spath))
       (define orig-agent (session-agent s))
       (when (and agent-flag (not (string=? agent-flag orig-agent)))
         (eprintf "error: session ~a uses agent ~a, cannot resume with --agent ~a\n"
                  (session-id s) orig-agent agent-flag)
         (exit 2))
       (define target-cwd (session-cwd s))
       (if (and target-cwd (directory-exists? target-cwd))
           (current-directory target-cwd)
           (eprintf "warning: session directory no longer exists: ~a\n" target-cwd))
       (values s orig-agent #t)]
      [else
       (define ag (or agent-flag "coder"))
       (define cfg (hash-ref configs ag))
       (define cwd-str (path->string (current-directory)))
       (define s (new-session #:agent ag
                              #:model (agent-config-model cfg)
                              #:cwd cwd-str
                              #:git-branch (detect-git-branch)))
       (values s ag #f)]))
  (cond
    [prompt-flag
     (run-headless-prompt sess configs active-agent prompt-flag)]
    [(and (stdin-tty?) (stdout-tty?))
     (run-tty-repl sess configs active-agent resumed?)]
    [else
     (run-piped-repl sess configs active-agent resumed?)]))

(module+ main
  (main))
