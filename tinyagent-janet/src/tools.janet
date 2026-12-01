# Declarative tool registry, subprocess runner, all tools, and transcript replay

(def tool-catalog @[
  @{"name" "bash"
    "desc" "Run a bash command and return merged stdout/stderr and exit code."
    "params" @{"type" "object" "properties" @{"command" @{"type" "string"} "timeout_s" @{"type" "integer"}} "required" @["command"]}}
  @{"name" "grep"
    "desc" "Search files for a regex pattern using ripgrep (or grep -R fallback)."
    "params" @{"type" "object" "properties" @{"pattern" @{"type" "string"} "path" @{"type" "string"} "glob" @{"type" "string"} "case_insensitive" @{"type" "boolean"}} "required" @["pattern"]}}
  @{"name" "read"
    "desc" "Read a UTF-8 text file, optionally slicing by 1-based offset and limit."
    "params" @{"type" "object" "properties" @{"path" @{"type" "string"} "offset" @{"type" "integer"} "limit" @{"type" "integer"}} "required" @["path"]}}
  @{"name" "write"
    "desc" "Create or overwrite a file with UTF-8 content, creating parent directories."
    "params" @{"type" "object" "properties" @{"path" @{"type" "string"} "content" @{"type" "string"}} "required" @["path" "content"]}}
  @{"name" "read_history"
    "desc" "Inspect earlier session history entries omitted from the active context window."
    "params" @{"type" "object" "properties" @{"offset" @{"type" "integer"} "limit" @{"type" "integer"} "role" @{"type" "string"} "tool" @{"type" "string"} "expand_index" @{"type" "integer"}}}}
  @{"name" "task_create"
    "desc" "Create a new task list with a title and items."
    "params" @{"type" "object" "properties" @{"title" @{"type" "string"} "items" @{"type" "array" "items" @{"type" "string"}}} "required" @["title" "items"]}}
  @{"name" "task_list"
    "desc" "List tasks in the active task list."
    "params" @{"type" "object" "properties" @{"status" @{"type" "string" "enum" @["pending" "in_progress" "done"]}}}}
  @{"name" "task_update"
    "desc" "Update a task item's status or text."
    "params" @{"type" "object" "properties" @{"id" @{"type" "string"} "status" @{"type" "string" "enum" @["pending" "in_progress" "done"]} "text" @{"type" "string"}} "required" @["id"]}}
  @{"name" "delegate"
    "desc" "Delegate a focused subtask to another agent (explorer or planner)."
    "params" @{"type" "object" "properties" @{"agent" @{"type" "string" "enum" @["explorer" "planner" "coder"]} "brief" @{"type" "string"}} "required" @["agent" "brief"]}}
])

(def agent-allowed-tools @{
  "coder"    @{"bash" true "grep" true "read" true "write" true "read_history" true "task_create" true "task_list" true "task_update" true "delegate" true}
  "planner"  @{"grep" true "read" true "read_history" true "task_create" true "task_list" true "task_update" true "delegate" true}
  "explorer" @{"grep" true "read" true "read_history" true}
})

(defn tool-allowed? [agent name]
  (truthy? (get (or (get agent-allowed-tools agent) @{}) name)))

(defn tools-for-agent [agent]
  (filter |(tool-allowed? agent (get $ "name")) tool-catalog))

(defn format-tools-markdown [agent]
  (def buf @"")
  (each t (tools-for-agent agent)
    (buffer/push-string buf (string "- `" (get t "name") "`: " (get t "desc") "\n")))
  (string buf))

(defn openai-tools-for-agent [agent]
  (map |@{"type" "function" "function" @{"name" (get $ "name") "description" (get $ "desc") "parameters" (get $ "params")}}
       (tools-for-agent agent)))

(defn anthropic-tools-for-agent [agent]
  (map |@{"name" (get $ "name") "description" (get $ "desc") "input_schema" (get $ "params")}
       (tools-for-agent agent)))

# ── Subprocess Runner (process group + timeout + SIGINT) ─────────────────────
(defn run-bash-cmd [cmd timeout-s]
  (def sp (ta/spawn-bash cmd))
  (when (nil? sp) (break @{"out" "failed to spawn bash" "exit" 127 "timed_out" false "cancelled" false}))
  (let [[pid fd] sp]
    (ta/set-active-child pid)
    (def deadline (+ (ta/now-ms) (* timeout-s 1000)))
    (def out @"")
    (var timed-out false)
    (var cancelled false)
    (while true
      (when (ta/sigint-flag)
        (set cancelled true)
        (ta/kill-pgrp pid 500)
        (break))
      (when (and (> timeout-s 0) (>= (ta/now-ms) deadline))
        (set timed-out true)
        (ta/kill-pgrp pid 2000)
        (break))
      (def chunk (ta/poll-read fd 50))
      (cond
        (= chunk :eintr) nil
        (= chunk :timeout) nil
        (= chunk :eof) (break)
        (buffer/push-string out chunk)))
    (ta/set-active-child 0)
    (ta/close-fd fd)
    (def code (if (or timed-out cancelled) 0 (ta/waitpid pid)))
    @{"out" (string out) "exit" code "timed_out" timed-out "cancelled" cancelled}))

(defn detect-git-branch []
  (def r (run-bash-cmd "git rev-parse --abbrev-ref HEAD 2>/dev/null" 5))
  (if (and (not (get r "timed_out")) (not (get r "cancelled")) (= (get r "exit") 0))
    (let [tr (string/trim (get r "out"))]
      (if (> (length tr) 0) tr nil))
    nil))

(defn truncate-output [s]
  (def orig (length s))
  (var trunc false)
  (var s1 s)
  (when (> orig 102400)
    (set s1 (string/slice s 0 102400))
    (set trunc true))
  (var lines 0)
  (var cut (length s1))
  (for i 0 (length s1)
    (when (= (get s1 i) 10)
      (++ lines)
      (when (= lines 2000)
        (set cut (+ i 1))
        (when (< cut (length s1)) (set trunc true))
        (break))))
  (def body (string/slice s1 0 cut))
  [(if trunc (string body "\n[output truncated: " orig " bytes total]") body) trunc orig])

(defn sh-quote [s]
  (string "'" (string/replace-all "'" "'\\''" s) "'"))

# ── Task Store (active list + archive to <session-dir>/archive/tasks-<ulid>.json) ──
(var active-tasks nil)

(defn render-task-md [filter-st]
  (if (nil? active-tasks) ""
    (let [buf @""]
      (buffer/push-string buf (string "# " (get active-tasks "title") "\n"))
      (each it (get active-tasks "items")
        (def st (get it "status"))
        (when (or (nil? filter-st) (= st filter-st))
          (def box (case st "in_progress" "[~]" "done" "[x]" "[ ]"))
          (buffer/push-string buf (string "- " box " " (get it "id") " " (get it "text") "\n"))))
      (string buf))))

(defn get-active-task-md [] (render-task-md nil))

(defn archive-current-tasks []
  (when active-tasks
    (def sdir (string/slice sess-path 0 (- (length sess-path) 6)))
    (def apath (string sdir "/archive/tasks-" (generate-ulid) ".json"))
    (ensure-parent-dir apath)
    (ta/write-file-mode apath (json-encode active-tasks) 8r600)))

# ── Arg & Result Summary Formatters ──────────────────────────────────────────
(defn format-tool-arg-summary [name input]
  (def d (if (dictionary? input) input @{}))
  (def raw
    (case name
      "bash" (string (or (get d "command") ""))
      "read" (string (or (get d "path") ""))
      "write" (string (or (get d "path") ""))
      "grep" (let [pat (string (or (get d "pattern") "")) p (get d "path")]
               (if (and (string? p) (> (length p) 0)) (string pat " in " p) pat))
      "read_history" (if (number? (get d "expand_index"))
                       (string "expand " (get d "expand_index"))
                       (string (or (get d "offset") 0) "+" (or (get d "limit") 20)))
      "task_create" (string (or (get d "title") ""))
      "task_update" (string (or (get d "id") "") " " (or (get d "status") "text"))
      ""))
  (truncate-chars raw 80 true))

(defn format-tool-result-summary [name content is-err &opt hint]
  (cond
    (= content "[cancelled by user]") ["cancelled" false]
    (and hint (> (length hint) 0)) [hint false]
    is-err [(string "error: " (first-line-trunc content 80)) true]
    (= name "bash")
    (cond
      (string/has-prefix? "killed after " content) [(first-line-trunc content 80) false]
      (string/has-prefix? "exit=" content) [(string (string/trim content) " · 0 lines") false]
      (let [parts (string/split "\nexit=" content)]
        (if (> (length parts) 1)
          (let [ex (string "exit=" (string/trim (array/peek parts)))
                body (string (string/join (array/slice parts 0 (- (length parts) 1)) "\nexit=") "\n")]
            [(string ex " · " (count-lines-spec body) " lines") false])
          [(string "exit=0 · " (count-lines-spec content) " lines") false])))
    (= name "read") [(string (count-lines-spec content) " lines") false]
    (= name "write")
    (let [wd (json-decode content)
          nb (if (and (dictionary? wd) (number? (get wd "bytes_written"))) (get wd "bytes_written") (length content))]
      [(string nb " bytes") false])
    (= name "grep")
    (if (= (length (string/trim content)) 0) ["no matches" false]
      [(string (count-lines-spec content) " matches") false])
    (= name "read_history")
    (if (string/has-prefix? "{" (string/trim content)) ["1 entries" false]
      [(string (count-lines-spec content) " entries") false])
    ["ok" false]))

# ── Tool Dispatch ────────────────────────────────────────────────────────────
(defn dispatch-tool [agent name input]
  (when (not (tool-allowed? agent name))
    (break @{"content" (string "unknown or disallowed tool: " name) "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}))
  (def d (if (dictionary? input) input @{}))
  (case name
    "bash"
    (let [cmd (get d "command")]
      (if (not (and (string? cmd) (> (length cmd) 0)))
        @{"content" "missing required parameter: command" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
        (let [tos (if (and (number? (get d "timeout_s")) (> (get d "timeout_s") 0)) (get d "timeout_s") 120)
              r (run-bash-cmd cmd tos)]
          (cond
            (get r "cancelled")
            @{"content" "[cancelled by user]" "is_error" true "truncated" false "original_bytes" 19 "hint" "cancelled" "cancelled" true}
            (get r "timed_out")
            (let [m (string "killed after " tos "s timeout")]
              @{"content" m "is_error" true "truncated" false "original_bytes" 0 "hint" m "cancelled" false})
            (let [raw (get r "out")
                  lines (count-lines-spec raw)
                  [body trunc orig] (truncate-output raw)
                  code (get r "exit")
                  content (cond
                            (= (length body) 0) (string "exit=" code)
                            (string/has-suffix? "\n" body) (string body "exit=" code)
                            (string body "\nexit=" code))]
              @{"content" content "is_error" false "truncated" trunc "original_bytes" orig
                "hint" (string "exit=" code " · " lines " lines") "cancelled" false})))))

    "grep"
    (let [pat (get d "pattern")]
      (if (not (and (string? pat) (> (length pat) 0)))
        @{"content" "missing required parameter: pattern" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
        (let [path (get d "path") glob (get d "glob") ci (truthy? (get d "case_insensitive"))
              has-path (and (string? path) (> (length path) 0))
              has-glob (and (string? glob) (> (length glob) 0))
              cmd (string "if command -v rg >/dev/null 2>&1; then rg --line-number --no-heading --color=never"
                          (if ci " -i" "")
                          (if has-glob (string " -g " (sh-quote glob)) "")
                          " -- " (sh-quote pat)
                          (if has-path (string " " (sh-quote path)) "")
                          "; else grep -Rn --color=never"
                          (if ci " -i" "")
                          (if has-glob (string " --include=" (sh-quote glob)) "")
                          " -e " (sh-quote pat) " "
                          (if has-path (sh-quote path) ".")
                          "; fi")
              r (run-bash-cmd cmd 60)]
          (cond
            (get r "cancelled")
            @{"content" "[cancelled by user]" "is_error" true "truncated" false "original_bytes" 19 "hint" "cancelled" "cancelled" true}
            (get r "timed_out")
            @{"content" "grep timed out" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
            (>= (get r "exit") 2)
            @{"content" (let [tr (string/trim (get r "out"))] (if (> (length tr) 0) tr "grep failed"))
              "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
            (let [[body trunc orig] (truncate-output (get r "out"))]
              @{"content" body "is_error" false "truncated" trunc "original_bytes" orig "hint" "" "cancelled" false})))))

    "read"
    (let [path (get d "path")]
      (if (not (and (string? path) (> (length path) 0)))
        @{"content" "missing required parameter: path" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
        (let [raw (ta/read-file-all path)]
          (if (nil? raw)
            @{"content" (string "cannot read file: " path) "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
            (do
              (var is-bin false)
              (for i 0 (min (length raw) 8192)
                (when (= (get raw i) 0) (set is-bin true) (break)))
              (if is-bin
                @{"content" "binary file" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
                (let [off1 (max 1 (if (number? (get d "offset")) (get d "offset") 1))
                      lim (if (and (number? (get d "limit")) (> (get d "limit") 0)) (get d "limit") 0)
                      buf @""]
                  (var curline 1) (var emitted 0) (var pos 0) (def n (length raw))
                  (while (< pos n)
                    (def nl (string/find "\n" raw pos))
                    (def endpos (if nl (+ nl 1) n))
                    (when (>= curline off1)
                      (when (and (> lim 0) (>= emitted lim)) (break))
                      (buffer/push-string buf (string/slice raw pos endpos))
                      (++ emitted))
                    (set pos endpos)
                    (++ curline))
                  (let [[body trunc orig] (truncate-output (string buf))]
                    @{"content" body "is_error" false "truncated" trunc "original_bytes" orig "hint" "" "cancelled" false}))))))))

    "write"
    (let [path (get d "path") content (get d "content")]
      (cond
        (not (and (string? path) (> (length path) 0)))
        @{"content" "missing required parameter: path" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
        (not (string? content))
        @{"content" "missing required parameter: content" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
        (do
          (ensure-parent-dir path)
          (if (ta/write-file-mode path content 8r644)
            @{"content" (json-encode @{"path" path "bytes_written" (length content)})
              "is_error" false "truncated" false "original_bytes" (length content) "hint" "" "cancelled" false}
            @{"content" (string "failed to write file: " path) "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}))))

    "read_history"
    (if (number? (get d "expand_index"))
      (let [ei (get d "expand_index")]
        (if (or (< ei 0) (>= ei (length sess-entries)))
          @{"content" "index out of range" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
          (let [s (json-encode (get sess-entries ei))]
            @{"content" s "is_error" false "truncated" false "original_bytes" (length s) "hint" "" "cancelled" false})))
      (let [off (max 0 (if (number? (get d "offset")) (get d "offset") 0))
            lim (if (and (number? (get d "limit")) (> (get d "limit") 0)) (get d "limit") 20)
            frole (get d "role") ftool (get d "tool")
            lines @[]]
        (var matched 0)
        (for i 0 (length sess-entries)
          (def e (get sess-entries i))
          (when (and (or (nil? frole) (= frole "") (= (get e "role") frole))
                     (or (nil? ftool) (= ftool "") (= (get e "name") ftool)))
            (when (and (>= matched off) (< (length lines) lim))
              (array/push lines
                (string "[" i "] " (or (get e "type") "")
                        (if (get e "role") (string "/" (get e "role")) "")
                        (if (get e "name") (string "(" (get e "name") ")") "")
                        ": " (truncate-chars (json-encode e) 120 true))))
            (++ matched)))
        (def res (string/join lines "\n"))
        @{"content" res "is_error" false "truncated" false "original_bytes" (length res) "hint" "" "cancelled" false}))

    "task_create"
    (let [title (get d "title") items (get d "items")]
      (if (or (not (and (string? title) (> (length title) 0))) (not (indexed? items)))
        @{"content" "missing required parameters: title, items" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
        (do
          (archive-current-tasks)
          (def list @[])
          (for i 0 (length items)
            (array/push list @{"id" (string "t" (+ i 1)) "status" "pending" "text" (string (get items i))}))
          (set active-tasks @{"title" title "items" list})
          (def md (render-task-md nil))
          @{"content" md "is_error" false "truncated" false "original_bytes" (length md) "hint" "" "cancelled" false})))

    "task_list"
    (if (nil? active-tasks)
      @{"content" "no active task list" "is_error" false "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
      (let [fst (get d "status")
            md (render-task-md (if (and (string? fst) (> (length fst) 0)) fst nil))]
        @{"content" md "is_error" false "truncated" false "original_bytes" (length md) "hint" "" "cancelled" false}))

    "task_update"
    (let [id (get d "id") st (get d "status") txt (get d "text")]
      (cond
        (nil? active-tasks)
        @{"content" "no active task list" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
        (not (and (string? id) (> (length id) 0)))
        @{"content" "missing required parameter: id" "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
        (do
          (var found nil)
          (each it (get active-tasks "items")
            (when (= (get it "id") id) (set found it) (break)))
          (if (nil? found)
            @{"content" (string "unknown task id: " id) "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}
            (do
              (when (and (string? st) (> (length st) 0)) (put found "status" st))
              (when (and (string? txt) (> (length txt) 0)) (put found "text" txt))
              (def md (render-task-md nil))
              @{"content" md "is_error" false "truncated" false "original_bytes" (length md) "hint" "" "cancelled" false})))))

    @{"content" (string "unknown tool: " name) "is_error" true "truncated" false "original_bytes" 0 "hint" "" "cancelled" false}))

# ── Transcript Replay on --resume ────────────────────────────────────────────
(defn session-replay-transcript []
  (def tnames @{})
  (each e sess-entries
    (case (get e "type")
      "message"
      (let [role (get e "role") ag (get e "agent") blocks (or (get e "content") @[])]
        (cond
          (and (= role "user") (= ag sess-agent))
          (let [txts (map |(get $ "text") (filter |(= (get $ "type") "text") blocks))]
            (out-str (string (if use-color "\x1b[1m>\x1b[0m " "> ") (string/join txts "") "\n")))
          (= role "assistant")
          (let [txts (filter |(and (= (get $ "type") "text") (> (length (or (get $ "text") "")) 0)) blocks)]
            (when (> (length txts) 0)
              (print-agent-prefix (or ag sess-agent))
              (each b txts (out-str (get b "text")))
              (out-str "\n")))))
      "tool_use"
      (do
        (put tnames (get e "call_id") (get e "name"))
        (when (not= (get e "name") "delegate")
          (print-tool-call (get e "name") (format-tool-arg-summary (get e "name") (get e "input")))))
      "tool_result"
      (let [nm (or (get tnames (get e "call_id")) "")]
        (when (not= nm "delegate")
          (let [[sum errs] (format-tool-result-summary nm (or (get e "content") "") (truthy? (get e "is_error")))]
            (print-tool-result sum errs)))))))
