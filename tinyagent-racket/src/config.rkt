#lang racket/base

(require racket/string)

(provide VALID-AGENTS
         VALID-PROVIDERS
         (struct-out agent-config)
         env-nonempty
         resolve-agent-config
         resolve-all-configs
         provider-base-url
         provider-api-key
         openai-reasoning-effort
         context-window-tokens
         idle-timeout-seconds
         check-required-keys!)

(define VALID-AGENTS '("coder" "planner" "explorer"))
(define VALID-PROVIDERS '("openai" "anthropic"))

(struct agent-config (kind provider model) #:transparent)

(define (env-nonempty name)
  (define v (getenv name))
  (if (and v (not (string=? v ""))) v #f))

(define (default-model provider agent-kind)
  (cond
    [(string=? provider "openai") "gpt-6-luna"]
    [(string=? provider "anthropic")
     (if (string=? agent-kind "explorer")
         "claude-haiku-5-5"
         "claude-opus-5-5")]
    [else (error 'default-model "unknown provider: ~a" provider)]))

(define (resolve-agent-config agent-kind)
  (define upper (string-upcase agent-kind))
  (define agent-prov-var (format "TINYAGENT_~a_PROVIDER" upper))
  (define agent-prov (env-nonempty agent-prov-var))
  (define global-prov (env-nonempty "TINYAGENT_PROVIDER"))
  (define-values (provider prov-source)
    (cond
      [agent-prov  (values agent-prov agent-prov-var)]
      [global-prov (values global-prov "TINYAGENT_PROVIDER")]
      [else        (values "openai" "default")]))
  (unless (member provider VALID-PROVIDERS)
    (eprintf "error: unknown provider ~s in ~a (expected openai or anthropic)\n"
             provider prov-source)
    (exit 2))
  (define agent-model-var (format "TINYAGENT_~a_MODEL" upper))
  (define model
    (or (env-nonempty agent-model-var)
        (env-nonempty "TINYAGENT_MODEL")
        (default-model provider agent-kind)))
  (agent-config agent-kind provider model))

(define (resolve-all-configs)
  (for/hash ([kind (in-list VALID-AGENTS)])
    (values kind (resolve-agent-config kind))))

(define (strip-one-trailing-slash s)
  (if (and (> (string-length s) 0)
           (char=? (string-ref s (sub1 (string-length s))) #\/))
      (substring s 0 (sub1 (string-length s)))
      s))

(define (provider-base-url provider)
  (define raw
    (cond
      [(string=? provider "openai")
       (or (env-nonempty "OPENAI_BASE_URL") "https://api.openai.com/v1")]
      [(string=? provider "anthropic")
       (or (env-nonempty "ANTHROPIC_BASE_URL") "https://api.anthropic.com")]
      [else (error 'provider-base-url "unknown provider: ~a" provider)]))
  (strip-one-trailing-slash raw))

(define (provider-api-key-var provider)
  (cond
    [(string=? provider "openai") "OPENAI_API_KEY"]
    [(string=? provider "anthropic") "ANTHROPIC_API_KEY"]
    [else (error 'provider-api-key-var "unknown provider: ~a" provider)]))

(define (provider-api-key provider)
  (env-nonempty (provider-api-key-var provider)))

;; Returns string (default "none"), or #f when OPENAI_REASONING_EFFORT="" (omit field).
(define (openai-reasoning-effort)
  (define v (getenv "OPENAI_REASONING_EFFORT"))
  (cond
    [(not v) "none"]
    [(string=? v "") #f]
    [else v]))

(define (context-window-tokens)
  (define v (env-nonempty "TINYAGENT_CONTEXT_WINDOW"))
  (define n (and v (string->number v)))
  (if (and (exact-integer? n) (positive? n)) n 1000000))

(define (idle-timeout-seconds)
  (define v (env-nonempty "TINYAGENT_IDLE_TIMEOUT"))
  (define n (and v (string->number v)))
  (if (and (real? n) (positive? n)) n 120))

(define (check-required-keys! configs [on-fail #f])
  (define needed (make-hash))
  (for ([(k cfg) (in-hash configs)])
    (hash-set! needed (agent-config-provider cfg) #t))
  (for ([prov (in-list VALID-PROVIDERS)])
    (when (hash-ref needed prov #f)
      (unless (provider-api-key prov)
        (when on-fail (on-fail))
        (eprintf "error: ~a is not set\n" (provider-api-key-var prov))
        (exit 2)))))
