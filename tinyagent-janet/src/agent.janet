# 50-round-trip streaming agent loop + serial delegate

(defn prepare-system-prompt [cfg agent hist-manifest]
  (def acfg (get (get cfg "agents") agent))
  (render-system-prompt agent @{
    "model" (get acfg "model")
    "cwd" sess-cwd
    "date" (ta/today-iso)
    "git_branch" (or sess-branch "none")
    "tools" (format-tools-markdown agent)
    "tasks" (get-active-task-md)
    "history" hist-manifest
  }))

(var run-agent-loop nil)

(defn- handle-delegate-call [cfg agent cid input]
  (session-append @{"type" "tool_use" "agent" agent "call_id" cid "name" "delegate" "input" input})
  (def target (get input "agent"))
  (def brief (get input "brief"))
  (cond
    (not (and (string? target) (or (= target "coder") (= target "planner") (= target "explorer"))))
    (do
      (session-append @{"type" "tool_result" "agent" agent "call_id" cid "content" "unknown delegate agent" "is_error" true "truncated" false "original_bytes" 22})
      (print-delegate-end "error: unknown delegate agent" true)
      false)
    (= target agent)
    (do
      (session-append @{"type" "tool_result" "agent" agent "call_id" cid "content" "cannot delegate to self" "is_error" true "truncated" false "original_bytes" 23})
      (print-delegate-end "error: cannot delegate to self" true)
      false)
    (not (and (string? brief) (> (length brief) 0)))
    (do
      (session-append @{"type" "tool_result" "agent" agent "call_id" cid "content" "missing required parameter: brief" "is_error" true "truncated" false "original_bytes" 32})
      (print-delegate-end "error: missing required parameter: brief" true)
      false)
    (do
      (print-delegate-start target brief)
      (session-append @{"type" "delegate_start" "agent" agent "target" target "parent_call_id" cid "brief" brief})
      (session-append @{"type" "message" "role" "user" "agent" target "content" @[@{"type" "text" "text" brief}]})
      (def sub (run-agent-loop cfg target true))
      (case (get sub "status")
        :cancelled
        (do
          (session-append @{"type" "delegate_end" "agent" agent "target" target "parent_call_id" cid "status" "cancelled"})
          (print-delegate-end "cancelled" false)
          (session-append @{"type" "tool_result" "agent" agent "call_id" cid "content" "[cancelled by user]" "is_error" true "truncated" false "original_bytes" 19})
          true)
        :ok
        (let [txt (or (get sub "text") "")]
          (session-append @{"type" "delegate_end" "agent" agent "target" target "parent_call_id" cid "status" "ok"})
          (print-delegate-end (string (utf8-char-count txt) " chars") false)
          (session-append @{"type" "tool_result" "agent" agent "call_id" cid "content" txt "is_error" false "truncated" false "original_bytes" (length txt)})
          false)
        (let [err (or (get sub "error") "delegate failed")]
          (session-append @{"type" "delegate_end" "agent" agent "target" target "parent_call_id" cid "status" "error"})
          (print-delegate-end (string "error: " (first-line-trunc err 80)) true)
          (session-append @{"type" "tool_result" "agent" agent "call_id" cid "content" err "is_error" true "truncated" false "original_bytes" (length err)})
          false)))))

(set run-agent-loop
  (fn [cfg agent is-sub]
    (var last-text "")
    (var result @{"status" :ok "text" ""})
    (for round 1 52
      (when (> round 50)
        (when (not is-sub) (print-error-line "stopped after 50 model round-trips"))
        (set result @{"status" :loop_cap "error" "stopped after 50 model round-trips"})
        (break))
      (let [[msgs hist-manifest] (session-build-request agent (get cfg "ctx_window"))
            sys-prompt (prepare-system-prompt cfg agent hist-manifest)
            res (provider-stream cfg agent sys-prompt msgs)]
        (case (get res "status")
          :cancelled
          (do
            (def pt (or (get res "text") ""))
            (when (> (length pt) 0)
              (session-append @{"type" "message" "role" "assistant" "agent" agent
                                "content" @[@{"type" "text" "text" pt}] "stop_reason" "cancelled"}))
            (when (not is-sub) (print-cancelled-line))
            (set result @{"status" :cancelled "text" pt})
            (break))
          :error
          (do
            (def em (or (get res "error") "provider error"))
            (when (not is-sub) (print-error-line em))
            (set result @{"status" :error "error" em})
            (break))
          :ok
          (do
            (def txt (or (get res "text") ""))
            (when (> (length txt) 0) (set last-text txt))
            (def calls (or (get res "tool_calls") @[]))
            (def blocks @[])
            (when (> (length txt) 0) (array/push blocks @{"type" "text" "text" txt}))
            (each tc calls
              (array/push blocks @{"type" "tool_use" "id" (get tc "id") "name" (get tc "name") "input" (get tc "input")}))
            (def msg @{"type" "message" "role" "assistant" "agent" agent
                       "content" blocks "stop_reason" (get res "stop_reason")})
            (when (get res "usage") (put msg "usage" (get res "usage")))
            (session-append msg)
            (if (= (length calls) 0)
              (do (set result @{"status" :ok "text" last-text}) (break))
              (do
                (var any-cancel false)
                (each tc calls
                  (when (not any-cancel)
                    (def cid (get tc "id"))
                    (def nm (get tc "name"))
                    (def inp (get tc "input"))
                    (if (= nm "delegate")
                      (set any-cancel (handle-delegate-call cfg agent cid inp))
                      (do
                        (session-append @{"type" "tool_use" "agent" agent "call_id" cid "name" nm "input" inp})
                        (print-tool-call nm (format-tool-arg-summary nm inp))
                        (def tr (dispatch-tool agent nm inp))
                        (let [[sum errs] (format-tool-result-summary nm (get tr "content") (get tr "is_error") (get tr "hint"))]
                          (print-tool-result sum errs))
                        (session-append @{
                          "type" "tool_result" "agent" agent "call_id" cid
                          "content" (get tr "content") "is_error" (get tr "is_error")
                          "truncated" (get tr "truncated") "original_bytes" (get tr "original_bytes")
                        })
                        (when (get tr "cancelled")
                          (when (not is-sub) (print-cancelled-line))
                          (set any-cancel true))))))
                (when any-cancel
                  (set result @{"status" :cancelled "text" last-text})
                  (break))))))))
    result))
