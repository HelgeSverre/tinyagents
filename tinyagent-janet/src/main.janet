# tinyagent-janet entrypoint: CLI parser, env config, lazy key validation, REPL

(defn- print-help []
  (out-str (string
    "tinyagent-janet — minimal AI coding agent (Janet track)\n\n"
    "Usage:\n  tinyagent-janet [options]\n\n"
    "Options:\n"
    "  --agent <coder|planner|explorer>  Select session agent (default: coder)\n"
    "  --resume <id|last>                Resume an existing session\n"
    "  --prompt <text>                   Run one headless turn and exit\n"
    "  --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr\n"
    "  -h, --help                        Show this help message\n")))

(defn- parse-cli [args]
  (def opts @{"agent" "coder" "agent_explicit" false "resume" nil "prompt" nil "debug_prompt" nil "help" false})
  (var i 0) (def n (length args))
  (while (< i n)
    (def a (get args i))
    (cond
      (or (= a "-h") (= a "--help")) (do (put opts "help" true) (++ i))
      (= a "--agent")
      (if (>= (+ i 1) n)
        (do (err-str "error: missing value for --agent\n") (ta/exit 2))
        (let [v (get args (+ i 1))]
          (if (or (= v "coder") (= v "planner") (= v "explorer"))
            (do (put opts "agent" v) (put opts "agent_explicit" true) (+= i 2))
            (do (err-str (string "error: unknown agent: " v "\n")) (ta/exit 2)))))
      (= a "--resume")
      (if (>= (+ i 1) n)
        (do (err-str "error: missing value for --resume\n") (ta/exit 2))
        (do (put opts "resume" (get args (+ i 1))) (+= i 2)))
      (= a "--prompt")
      (if (>= (+ i 1) n)
        (do (err-str "error: missing value for --prompt\n") (ta/exit 2))
        (do (put opts "prompt" (get args (+ i 1))) (+= i 2)))
      (= a "--debug-prompt")
      (if (>= (+ i 1) n)
        (do (err-str "error: missing value for --debug-prompt\n") (ta/exit 2))
        (do (put opts "debug_prompt" (get args (+ i 1))) (+= i 2)))
      (do (err-str (string "error: unknown flag: " a "\n")) (ta/exit 2))))
  opts)

(defn- valid-provider? [p] (or (= p "openai") (= p "anthropic")))

(defn- default-model [prov agent]
  (if (= prov "anthropic")
    (if (= agent "explorer") "claude-haiku-5-5" "claude-opus-5-5")
    "gpt-6-luna"))

(defn- load-config []
  (def gp (or (env-non-empty "TINYAGENT_PROVIDER") "openai"))
  (when (not (valid-provider? gp))
    (err-str (string "error: unknown provider in TINYAGENT_PROVIDER: " gp "\n"))
    (ta/exit 2))
  (def gm (env-non-empty "TINYAGENT_MODEL"))
  (def agents @{})
  (each ag ["coder" "planner" "explorer"]
    (def up (string/ascii-upper ag))
    (def pk (string "TINYAGENT_" up "_PROVIDER"))
    (def p (or (env-non-empty pk) gp))
    (when (not (valid-provider? p))
      (err-str (string "error: unknown provider in " pk ": " p "\n"))
      (ta/exit 2))
    (def mk (string "TINYAGENT_" up "_MODEL"))
    (def m (or (env-non-empty mk) gm (default-model p ag)))
    (put agents ag @{"provider" p "model" m}))
  (def re (os/getenv "OPENAI_REASONING_EFFORT"))
  @{
    "agents" agents
    "openai_key" (or (env-non-empty "OPENAI_API_KEY") "")
    "anthropic_key" (or (env-non-empty "ANTHROPIC_API_KEY") "")
    "openai_base" (strip-trailing-slash (or (env-non-empty "OPENAI_BASE_URL") "https://api.openai.com/v1"))
    "anthropic_base" (strip-trailing-slash (or (env-non-empty "ANTHROPIC_BASE_URL") "https://api.anthropic.com"))
    "reasoning_effort" (if (nil? re) "none" re)
    "ctx_window" (env-int "TINYAGENT_CONTEXT_WINDOW" 1000000)
    "idle_timeout_s" (env-int "TINYAGENT_IDLE_TIMEOUT_S" 60)
  })

(defn- validate-keys [cfg]
  (var need-o false) (var need-a false)
  (eachp [_ ac] (get cfg "agents")
    (if (= (get ac "provider") "anthropic") (set need-a true) (set need-o true)))
  (when (and need-o (= (length (get cfg "openai_key")) 0))
    (err-str "error: OPENAI_API_KEY is not set\n") (ta/exit 2))
  (when (and need-a (= (length (get cfg "anthropic_key")) 0))
    (err-str "error: ANTHROPIC_API_KEY is not set\n") (ta/exit 2)))

(defn- run-main []
  (term-init)
  (ta/install-signals)
  (def opts (parse-cli cli-args))
  (when (get opts "help") (print-help) (ta/exit 0))
  (def cfg (load-config))
  (def cwd (strip-trailing-slash (os/cwd)))

  # --debug-prompt mode
  (when (get opts "debug_prompt")
    (validate-keys cfg)
    (set sess-cwd cwd)
    (set sess-branch (detect-git-branch))
    (def sys-prompt (prepare-system-prompt cfg "coder" ""))
    (let [[raw err] (provider-debug-prompt cfg "coder" sys-prompt (get opts "debug_prompt"))]
      (if err
        (do (err-str (string "error: " err "\n")) (ta/exit 1))
        (do (err-str raw) (when (not (string/has-suffix? "\n" raw)) (err-str "\n")) (ta/exit 0)))))

  # Session init or --resume
  (var active-agent (get opts "agent"))
  (if (get opts "resume")
    (do
      (when (not (session-load (get opts "resume")))
        (err-str (string "error: session not found: " (get opts "resume") "\n")) (ta/exit 2))
      (when (and (get opts "agent_explicit") (not= (get opts "agent") sess-agent))
        (err-str (string "error: --agent " (get opts "agent") " conflicts with resumed session agent " sess-agent "\n"))
        (ta/exit 2))
      (set active-agent sess-agent)
      (when (> (length sess-cwd) 0)
        (if (ta/dir-exists sess-cwd)
          (os/cd sess-cwd)
          (err-str (string "warning: session directory no longer exists: " sess-cwd "\n")))))
    (session-init-new cwd (detect-git-branch) active-agent (get (get (get cfg "agents") active-agent) "model")))

  # --prompt headless mode
  (when (get opts "prompt")
    (validate-keys cfg)
    (session-append @{"type" "message" "role" "user" "agent" active-agent
                      "content" @[@{"type" "text" "text" (get opts "prompt")}]})
    (ta/sigint-clear)
    (def res (run-agent-loop cfg active-agent false))
    (err-str (string "session: " sess-path "\n"))
    (ta/exit (if (= (get res "status") :ok) 0 1)))

  # Interactive REPL mode
  (when (get opts "resume") (session-replay-transcript))
  (var used (session-last-used-tokens active-agent))
  (def model (get (get (get cfg "agents") active-agent) "model"))
  (var status-line (format-status-line sess-cwd active-agent model used (get cfg "ctx_window")))
  (print-status-line status-line)
  (var keys-ok false)

  (while true
    (def line (prompt-read-line status-line))
    (when (nil? line) (ta/exit 0))
    (def trimmed (trim-spaces line))
    (when (> (length trimmed) 0)
      (if (string/has-prefix? "/" trimmed)
        (case trimmed
          "/help" (out-str "/help\n/exit\n/quit\n")
          "/exit" (ta/exit 0)
          "/quit" (ta/exit 0)
          (out-str (string "unknown command: " trimmed "  (try /help)\n")))
        (do
          (hist-add trimmed)
          (when (not keys-ok) (validate-keys cfg) (set keys-ok true))
          (ta/term-cooked-turn)
          (ta/sigint-clear)
          (session-append @{"type" "message" "role" "user" "agent" active-agent
                            "content" @[@{"type" "text" "text" trimmed}]})
          (def res (run-agent-loop cfg active-agent false))
          (ta/term-restore)
          (when (not= (get res "status") :cancelled)
            (set used (session-last-used-tokens active-agent)))
          (set status-line (format-status-line sess-cwd active-agent model used (get cfg "ctx_window")))
          (print-status-line status-line))))))

(run-main)
