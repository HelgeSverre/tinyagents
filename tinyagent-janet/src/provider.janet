# OpenAI Chat Completions & Anthropic Messages streaming SSE provider via curl -K -

(defn- curl-quote [s]
  (string "\"" (string/replace-all "\"" "\\\"" (string/replace-all "\\" "\\\\" s)) "\""))

(defn- build-curl-config [cfg prov body-path]
  (def is-anth (= prov "anthropic"))
  (def url (if is-anth
             (string (strip-trailing-slash (get cfg "anthropic_base")) "/v1/messages")
             (string (strip-trailing-slash (get cfg "openai_base")) "/chat/completions")))
  (def auth (if is-anth
              (string "x-api-key: " (get cfg "anthropic_key"))
              (string "Authorization: Bearer " (get cfg "openai_key"))))
  (string "url = " (curl-quote url) "\n"
          "header = \"Content-Type: application/json\"\n"
          "header = \"Expect:\"\n"
          "header = " (curl-quote auth) "\n"
          (if is-anth "header = \"anthropic-version: 2023-06-01\"\n" "")
          "data-binary = " (curl-quote (string "@" body-path)) "\n"))

(defn- build-openai-payload [cfg agent sys-prompt msgs stream max-tok]
  (def acfg (get (get cfg "agents") agent))
  (def out-msgs @[@{"role" "system" "content" sys-prompt}])
  (each m msgs
    (def role (get m "role"))
    (def blocks (get m "content"))
    (if (= role "assistant")
      (let [txts @[] tcs @[]]
        (each b blocks
          (case (get b "type")
            "text" (array/push txts (or (get b "text") ""))
            "tool_use"
            (array/push tcs @{
              "id" (get b "id")
              "type" "function"
              "function" @{"name" (get b "name") "arguments" (json-encode (or (get b "input") @{}))}
            })))
        (def txt (string/join txts ""))
        (def am @{"role" "assistant" "content" (if (> (length txt) 0) txt :null)})
        (when (> (length tcs) 0) (put am "tool_calls" tcs))
        (array/push out-msgs am))
      (let [utxts @[]]
        (each b blocks
          (case (get b "type")
            "tool_result"
            (array/push out-msgs @{
              "role" "tool"
              "tool_call_id" (get b "tool_use_id")
              "content" (or (get b "content") "")
            })
            "text" (array/push utxts (or (get b "text") ""))))
        (when (> (length utxts) 0)
          (array/push out-msgs @{"role" "user" "content" (string/join utxts "")})))))
  (def pay @{
    "model" (get acfg "model")
    "stream" stream
    "max_completion_tokens" max-tok
    "tools" (openai-tools-for-agent agent)
    "messages" out-msgs
  })
  (when stream (put pay "stream_options" @{"include_usage" true}))
  (when (> (length (get cfg "reasoning_effort")) 0)
    (put pay "reasoning_effort" (get cfg "reasoning_effort")))
  (json-encode pay))

(defn- build-anthropic-payload [cfg agent sys-prompt msgs stream max-tok]
  (def acfg (get (get cfg "agents") agent))
  # Rule 5: merge consecutive same-role messages
  (def merged @[])
  (each m msgs
    (def role (get m "role"))
    (def blocks (array/slice (get m "content")))
    (when (> (length blocks) 0)
      (if (and (> (length merged) 0) (= (get (array/peek merged) "role") role))
        (array/concat (get (array/peek merged) "content") blocks)
        (array/push merged @{"role" role "content" blocks}))))
  (json-encode @{
    "model" (get acfg "model")
    "stream" stream
    "max_tokens" max-tok
    "system" sys-prompt
    "tools" (anthropic-tools-for-agent agent)
    "messages" merged
  }))

(defn- find-header-end [s]
  (def p1 (string/find "\r\n\r\n" s))
  (def p2 (string/find "\n\n" s))
  (cond
    (and p1 p2) (if (< p1 p2) [p1 (+ p1 4)] [p2 (+ p2 2)])
    p1 [p1 (+ p1 4)]
    p2 [p2 (+ p2 2)]
    nil))

(defn- parse-http-status [hdr]
  (def nl (string/find "\n" hdr))
  (def fl (string/trim (if nl (string/slice hdr 0 nl) hdr)))
  (def parts (filter |(> (length $) 0) (string/split " " fl)))
  (if (>= (length parts) 2) (or (scan-number (get parts 1)) 0) 0))

(defn- extract-http-error [status body]
  (def tr (string/trim body))
  (if (= (length tr) 0) (string "HTTP " status)
    (let [d (json-decode tr)]
      (cond
        (and (dictionary? d) (dictionary? (get d "error")) (string? (get (get d "error") "message"))
             (> (length (get (get d "error") "message")) 0))
        (get (get d "error") "message")
        (and (dictionary? d) (string? (get d "message")) (> (length (get d "message")) 0))
        (get d "message")
        (string "HTTP " status ": " (first-line-trunc tr 200))))))

# PEG SSE line classifier
(def- sse-line-peg
  (peg/compile
    ~(+ (* -1 (constant [:blank]))
        (* "event:" (any " ") '(to -1) (constant :event))
        (* "data:" (? " ") '(to -1) (constant :data))
        (* ":" (any 1) (constant [:comment]))
        (* (any 1) (constant [:other])))))

(defn provider-stream [cfg agent sys-prompt msgs]
  (def acfg (get (get cfg "agents") agent))
  (def prov (get acfg "provider"))
  (def payload (if (= prov "anthropic")
                 (build-anthropic-payload cfg agent sys-prompt msgs true 32000)
                 (build-openai-payload cfg agent sys-prompt msgs true 32000)))
  (def tmp (ta/mktemp-0600))
  (when (nil? tmp) (break @{"status" :error "error" "failed to create temp file"}))
  (ta/write-file-mode tmp payload 8r600)
  (def curl-cfg (build-curl-config cfg prov tmp))
  (def sp (ta/spawn-curl))
  (when (nil? sp)
    (os/rm tmp)
    (break @{"status" :error "error" "failed to spawn curl"}))
  (let [[pid infd outfd errfd] sp]
    (ta/write-fd infd curl-cfg)
    (ta/close-fd infd)
    (ta/set-active-child pid)

    (var raw @"")
    (var err-body @"")
    (var in-hdr true)
    (var http-st 0)
    (var cur-ev "")
    (def data-lines @[])
    (def text-buf @"")
    (var prefix-printed false)
    (var ended-nl false)
    (var done-seen false)
    (var stream-err nil)
    (var stop-reason "end_turn")
    (var usage nil)
    (var in-tok 0) (var out-tok 0) (var cache-tok 0)
    (def calls-by-idx @{})
    (def call-order @[])
    (var timed-out false)
    (var cancelled false)
    (var last-data (ta/now-ms))
    (def idle-ms (* (get cfg "idle_timeout_s") 1000))

    (defn emit-text [t]
      (when (and (string? t) (> (length t) 0))
        (when (not prefix-printed)
          (print-agent-prefix agent)
          (set prefix-printed true))
        (out-str t)
        (buffer/push-string text-buf t)
        (set ended-nl (string/has-suffix? "\n" t))))

    (defn get-or-add-call [idx]
      (var c (get calls-by-idx idx))
      (when (nil? c)
        (set c @{"id" "" "name" "" "args" @""})
        (put calls-by-idx idx c)
        (array/push call-order c))
      c)

    (defn process-frame [ev data]
      (def tr (string/trim data))
      (when (= (length tr) 0) (break))
      (if (= prov "anthropic")
        (let [d (json-decode tr)]
          (when (dictionary? d)
            (def typ (or (get d "type") ev))
            (case typ
              "error"
              (let [ed (get d "error")]
                (set stream-err (if (and (dictionary? ed) (string? (get ed "message")))
                                  (get ed "message") "provider error")))
              "message_stop" (set done-seen true)
              "message_start"
              (let [u (and (dictionary? (get d "message")) (get (get d "message") "usage"))]
                (when (dictionary? u)
                  (set in-tok (or (get u "input_tokens") 0))
                  (set cache-tok (or (get u "cache_read_input_tokens") 0))
                  (set usage @{"in" in-tok "out" out-tok "cache_read" cache-tok})))
              "message_delta"
              (do
                (let [dl (get d "delta")]
                  (when (and (dictionary? dl) (string? (get dl "stop_reason")))
                    (set stop-reason (get dl "stop_reason"))))
                (let [u (get d "usage")]
                  (when (dictionary? u)
                    (set out-tok (or (get u "output_tokens") 0))
                    (set usage @{"in" in-tok "out" out-tok "cache_read" cache-tok}))))
              "content_block_start"
              (let [cb (get d "content_block") idx (or (get d "index") 0)]
                (when (and (dictionary? cb) (= (get cb "type") "tool_use"))
                  (def c (get-or-add-call idx))
                  (put c "id" (or (get cb "id") ""))
                  (put c "name" (or (get cb "name") ""))))
              "content_block_delta"
              (let [dl (get d "delta") idx (or (get d "index") 0)]
                (when (dictionary? dl)
                  (case (get dl "type")
                    "text_delta" (emit-text (get dl "text"))
                    "input_json_delta"
                    (let [c (get calls-by-idx idx)]
                      (when (and c (string? (get dl "partial_json")))
                        (buffer/push-string (get c "args") (get dl "partial_json"))))))))))
        (if (= tr "[DONE]")
          (set done-seen true)
          (let [d (json-decode tr)]
            (when (dictionary? d)
              (when (dictionary? (get d "error"))
                (set stream-err (or (get (get d "error") "message") "provider error")))
              (when (dictionary? (get d "usage"))
                (def u (get d "usage"))
                (def ptd (get u "prompt_tokens_details"))
                (set usage @{
                  "in" (or (get u "prompt_tokens") 0)
                  "out" (or (get u "completion_tokens") 0)
                  "cache_read" (if (dictionary? ptd) (or (get ptd "cached_tokens") 0) 0)
                }))
              (def chs (get d "choices"))
              (when (and (indexed? chs) (> (length chs) 0))
                (def ch (get chs 0))
                (def fr (get ch "finish_reason"))
                (when (string? fr)
                  (set stop-reason (case fr "stop" "end_turn" "tool_calls" "tool_use" "length" "max_tokens" fr)))
                (def dl (get ch "delta"))
                (when (dictionary? dl)
                  (when (string? (get dl "content")) (emit-text (get dl "content")))
                  (when (indexed? (get dl "tool_calls"))
                    (each tc (get dl "tool_calls")
                      (def c (get-or-add-call (or (get tc "index") 0)))
                      (when (and (string? (get tc "id")) (> (length (get tc "id")) 0)) (put c "id" (get tc "id")))
                      (def fn (get tc "function"))
                      (when (dictionary? fn)
                        (when (and (string? (get fn "name")) (> (length (get fn "name")) 0)) (put c "name" (get fn "name")))
                        (when (string? (get fn "arguments")) (buffer/push-string (get c "args") (get fn "arguments")))))))))))))

    (defn handle-line [line]
      (def clean (if (string/has-suffix? "\r" line) (string/slice line 0 (- (length line) 1)) line))
      (def m (peg/match sse-line-peg clean))
      (cond
        (= (length clean) 0)
        (do
          (when (> (length data-lines) 0)
            (process-frame cur-ev (string/join data-lines "\n"))
            (array/clear data-lines))
          (set cur-ev ""))
        (and m (= (get m 1) :event)) (set cur-ev (string/trim (get m 0)))
        (and m (= (get m 1) :data)) (array/push data-lines (get m 0))))

    (while (and (nil? stream-err) (not done-seen))
      (when (ta/sigint-flag)
        (set cancelled true)
        (ta/kill-pgrp pid 500)
        (break))
      (def chunk (ta/poll-read outfd 100))
      (cond
        (= chunk :eintr) nil
        (= chunk :timeout)
        (when (>= (- (ta/now-ms) last-data) idle-ms)
          (set timed-out true)
          (ta/kill-pgrp pid 500)
          (break))
        (= chunk :eof) (break)
        (do
          (set last-data (ta/now-ms))
          (buffer/push-string raw chunk)
          (while in-hdr
            (def he (find-header-end (string raw)))
            (if he
              (let [[hlen boff] he]
                (set http-st (parse-http-status (string/slice raw 0 hlen)))
                (set raw (buffer (string/slice raw boff)))
                (when (not (and (>= http-st 100) (< http-st 200))) (set in-hdr false)))
              (break)))
          (when (not in-hdr)
            (if (or (< http-st 200) (>= http-st 300))
              (do (buffer/push-string err-body raw) (buffer/clear raw))
              (while true
                (def nl (string/find "\n" raw))
                (when (nil? nl) (break))
                (def line (string/slice raw 0 nl))
                (set raw (buffer (string/slice raw (+ nl 1))))
                (handle-line line)
                (when (or stream-err done-seen) (break))))))))

    # Flush trailing frame on clean EOF
    (when (and (not cancelled) (not timed-out) (not in-hdr) (>= http-st 200) (< http-st 300)
               (nil? stream-err) (not done-seen))
      (when (> (length raw) 0) (handle-line (string raw)))
      (when (> (length data-lines) 0) (process-frame cur-ev (string/join data-lines "\n"))))

    (ta/set-active-child 0)
    (when (and prefix-printed (not ended-nl)) (out-str "\n"))

    (def cerr @"")
    (while true
      (def c (ta/poll-read errfd 50))
      (if (string? c) (buffer/push-string cerr c) (break)))
    (ta/close-fd outfd)
    (ta/close-fd errfd)
    (try (os/rm tmp) ([_] nil))

    (cond
      cancelled
      @{"status" :cancelled "text" (string text-buf) "stop_reason" "cancelled"}
      timed-out
      @{"status" :error "error" (string "no data from " prov " for " (get cfg "idle_timeout_s") "s")}
      stream-err
      (do (ta/kill-pgrp pid 200) @{"status" :error "error" stream-err})
      in-hdr
      (let [ec (ta/waitpid pid) tr (string/trim (string cerr))]
        @{"status" :error "error" (if (> (length tr) 0) tr (string "transport error (curl exit " ec ")"))})
      (or (< http-st 200) (>= http-st 300))
      (do (ta/waitpid pid)
          @{"status" :error "error" (extract-http-error http-st (string err-body))})
      (let [ec (ta/waitpid pid)]
        (if (and (not= ec 0) (not done-seen))
          (let [tr (string/trim (string cerr))]
            @{"status" :error "error" (if (> (length tr) 0) tr (string "transport error (curl exit " ec ")"))})
          (let [calls (map |(let [id (if (> (length (get $ "id")) 0) (get $ "id") (generate-uuid))
                                  astr (string/trim (string (get $ "args")))
                                  inp (let [p (json-decode astr)] (if (dictionary? p) p @{}))]
                              @{"id" id "name" (get $ "name") "input" inp})
                           call-order)]
            @{"status" :ok
              "text" (string text-buf)
              "tool_calls" calls
              "usage" usage
              "stop_reason" (if (> (length calls) 0) "tool_use" stop-reason)}))))))

(defn provider-debug-prompt [cfg agent sys-prompt user-text]
  (def acfg (get (get cfg "agents") agent))
  (def prov (get acfg "provider"))
  (def msgs @[@{"role" "user" "content" @[@{"type" "text" "text" user-text}]}])
  (def payload (if (= prov "anthropic")
                 (build-anthropic-payload cfg agent sys-prompt msgs false 1024)
                 (build-openai-payload cfg agent sys-prompt msgs false 1024)))
  (def tmp (ta/mktemp-0600))
  (when (nil? tmp) (break [nil "failed to create temp file"]))
  (ta/write-file-mode tmp payload 8r600)
  (def curl-cfg (build-curl-config cfg prov tmp))
  (def sp (ta/spawn-curl))
  (when (nil? sp) (try (os/rm tmp) ([_] nil)) (break [nil "failed to spawn curl"]))
  (let [[pid infd outfd errfd] sp]
    (ta/write-fd infd curl-cfg)
    (ta/close-fd infd)
    (def raw @"") (def cerr @"")
    (while true (def c (ta/poll-read outfd 60000)) (if (string? c) (buffer/push-string raw c) (break)))
    (while true (def c (ta/poll-read errfd 50)) (if (string? c) (buffer/push-string cerr c) (break)))
    (ta/close-fd outfd) (ta/close-fd errfd)
    (def ec (ta/waitpid pid))
    (try (os/rm tmp) ([_] nil))
    (when (not= ec 0)
      (def tr (string/trim (string cerr)))
      (break [nil (if (> (length tr) 0) tr (string "curl failed (exit " ec ")"))]))
    (var s (string raw))
    (var http-st 0)
    (while true
      (def he (find-header-end s))
      (if he
        (let [[hlen boff] he]
          (set http-st (parse-http-status (string/slice s 0 hlen)))
          (set s (string/slice s boff))
          (when (not (and (>= http-st 100) (< http-st 200))) (break)))
        (break)))
    (if (and (>= http-st 200) (< http-st 300))
      [s nil]
      [nil (extract-http-error http-st s)])))
