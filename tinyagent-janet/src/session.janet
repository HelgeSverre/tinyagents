# Append-only JSONL session store, --resume, safe buffer, Rules 0-4 repair

(var sess-id "")
(var sess-path "")
(var sess-cwd "")
(var sess-branch nil)
(var sess-agent "coder")
(var sess-model "gpt-6-luna")
(var sess-created false)
(var sess-entries @[])

(defn sessions-dir []
  (string (get-home-dir) "/.tinyagent/sessions"))

(defn session-init-new [cwd branch agent model]
  (set sess-id (generate-ulid))
  (set sess-path (string (sessions-dir) "/" sess-id ".jsonl"))
  (set sess-cwd cwd)
  (set sess-branch branch)
  (set sess-agent agent)
  (set sess-model model)
  (set sess-created false)
  (set sess-entries @[]))

(defn- write-session-start []
  (def entry @{
    "type" "session_start"
    "id" (generate-ulid)
    "ts" (ta/now-rfc3339)
    "cwd" sess-cwd
    "git_branch" (or sess-branch :null)
    "agent" sess-agent
    "model" sess-model
  })
  (def line (json-encode entry))
  (ensure-parent-dir sess-path)
  (ta/append-file-0600 sess-path (string line "\n"))
  (array/push sess-entries entry)
  (set sess-created true))

(defn session-append [entry]
  (when (not sess-created) (write-session-start))
  (put entry "id" (generate-ulid))
  (put entry "ts" (ta/now-rfc3339))
  (def line (json-encode entry))
  (ta/append-file-0600 sess-path (string line "\n"))
  (array/push sess-entries entry)
  entry)

(defn session-load [spec]
  (def dir (sessions-dir))
  (def files (ta/list-jsonl-desc dir))
  (var found nil)
  (each f files
    (def stem (string/slice f 0 (- (length f) 6)))
    (when (or (= spec "last") (= stem spec) (string/has-prefix? spec stem))
      (set found (string dir "/" f))
      (set sess-id stem)
      (break)))
  (when (nil? found) (break false))
  (def raw (ta/read-file-all found))
  (when (nil? raw) (break false))
  (set sess-path found)
  (set sess-cwd "")
  (set sess-branch nil)
  (set sess-agent "coder")
  (set sess-model "gpt-6-luna")
  (set sess-entries @[])
  (each line (string/split "\n" raw)
    (def tr (string/trim line))
    (when (> (length tr) 0)
      (def d (json-decode tr))
      (when (dictionary? d)
        (array/push sess-entries d)
        (when (= (get d "type") "session_start")
          (when (string? (get d "cwd")) (set sess-cwd (get d "cwd")))
          (when (string? (get d "git_branch")) (set sess-branch (get d "git_branch")))
          (when (string? (get d "agent")) (set sess-agent (get d "agent")))
          (when (string? (get d "model")) (set sess-model (get d "model")))))))
  (set sess-created true)
  true)

(defn session-last-used-tokens [agent]
  (var res 0)
  (var i (- (length sess-entries) 1))
  (while (>= i 0)
    (def e (get sess-entries i))
    (when (and (= (get e "type") "message")
               (= (get e "role") "assistant")
               (= (get e "agent") agent)
               (dictionary? (get e "usage")))
      (def u (get e "usage"))
      (set res (+ (or (get u "in") 0) (or (get u "out") 0) (or (get u "cache_read") 0)))
      (break))
    (-- i))
  res)

(defn- msg-has-tool-result? [m]
  (some |(= (get $ "type") "tool_result") (get m "content")))

(defn- msg-has-tool-use? [m]
  (some |(= (get $ "type") "tool_use") (get m "content")))

(defn- tool-use-ids [m]
  (def s @{})
  (each b (get m "content")
    (when (= (get b "type") "tool_use") (put s (get b "id") true)))
  s)

(defn- tool-result-ids [m]
  (def s @{})
  (each b (get m "content")
    (when (= (get b "type") "tool_result") (put s (get b "tool_use_id") true)))
  s)

# Returns [canonical-messages history-manifest-str]
(defn session-build-request [agent ctx-window]
  (def raw-msgs @[])
  (for idx 0 (length sess-entries)
    (def e (get sess-entries idx))
    (when (= (get e "agent") agent)
      (case (get e "type")
        "message"
        (let [blocks (filter |(or (not= (get $ "type") "text")
                                  (and (string? (get $ "text")) (> (length (get $ "text")) 0)))
                             (or (get e "content") @[]))]
          (when (> (length blocks) 0)
            (array/push raw-msgs @{"role" (get e "role") "content" blocks "eidx" idx})))
        "tool_result"
        (array/push raw-msgs @{
          "role" "user"
          "content" @[@{
            "type" "tool_result"
            "tool_use_id" (or (get e "call_id") "")
            "content" (or (get e "content") "")
            "is_error" (if (get e "is_error") true false)
          }]
          "eidx" idx
        }))))

  # Safe buffer (30% of context window)
  (def budget (math/floor (* ctx-window 0.30)))
  (var used 0)
  (var keep-from (length raw-msgs))
  (var i (- (length raw-msgs) 1))
  (while (>= i 0)
    (def est (+ (math/floor (/ (length (json-encode (get raw-msgs i))) 4)) 16))
    (if (or (= i (- (length raw-msgs) 1)) (<= (+ used est) budget))
      (do (+= used est) (set keep-from i))
      (break))
    (-- i))

  # Rule 1: start with user message
  (while (and (< keep-from (length raw-msgs))
              (not= (get (get raw-msgs keep-from) "role") "user"))
    (++ keep-from))

  (def hist-manifest
    (if (> keep-from 0)
      (string "Earlier turns in this session were omitted from the active window. Use `read_history` to inspect them (indices 0.."
              (get (get raw-msgs (- keep-from 1)) "eidx") ").")
      ""))

  # Merge consecutive user tool_result messages
  (def merged @[])
  (for j keep-from (length raw-msgs)
    (def m (get raw-msgs j))
    (def mcopy @{"role" (get m "role") "content" (array/slice (get m "content"))})
    (if (and (> (length merged) 0)
             (= (get mcopy "role") "user")
             (= (get (array/peek merged) "role") "user")
             (msg-has-tool-result? mcopy)
             (msg-has-tool-result? (array/peek merged)))
      (array/concat (get (array/peek merged) "content") (get mcopy "content"))
      (array/push merged mcopy)))

  # Rule 2: drop orphan tool_result blocks
  (def after-r2 @[])
  (for j 0 (length merged)
    (def m (get merged j))
    (if (and (= (get m "role") "user") (msg-has-tool-result? m))
      (let [prev (if (> (length after-r2) 0) (array/peek after-r2) nil)
            valid (if (and prev (= (get prev "role") "assistant")) (tool-use-ids prev) @{})
            kept (filter |(or (not= (get $ "type") "tool_result") (get valid (get $ "tool_use_id")))
                         (get m "content"))]
        (when (> (length kept) 0)
          (put m "content" kept)
          (array/push after-r2 m)))
      (array/push after-r2 m)))

  # Rule 3: drop unanswered tool_use blocks
  (def after-r3 @[])
  (for j 0 (length after-r2)
    (def m (get after-r2 j))
    (if (and (= (get m "role") "assistant") (msg-has-tool-use? m))
      (let [nxt (if (< (+ j 1) (length after-r2)) (get after-r2 (+ j 1)) nil)
            answered (if (and nxt (= (get nxt "role") "user")) (tool-result-ids nxt) @{})
            kept (filter |(or (not= (get $ "type") "tool_use") (get answered (get $ "id")))
                         (get m "content"))]
        (when (> (length kept) 0)
          (put m "content" kept)
          (array/push after-r3 m)))
      (array/push after-r3 m)))

  # Final Rule 1 check
  (var start 0)
  (while (and (< start (length after-r3)) (not= (get (get after-r3 start) "role") "user"))
    (++ start))
  [(array/slice after-r3 start) hist-manifest])
