# frozen_string_literal: true

module TinyAgent
  ToolDef = Struct.new(:name, :description, :input_schema, :handler, keyword_init: true)
  ToolResult = Struct.new(
    :content, :is_error, :truncated, :original_bytes,
    :exit_code, :timed_out, :timeout_s, :cancelled, :line_count, :bytes_written, :entry_count,
    keyword_init: true
  )

  module Tools
    MAX_BYTES = 102_400
    MAX_LINES = 2000

    AGENT_TOOLS = {
      "explorer" => %w[bash grep read read_history],
      "planner" => %w[grep read read_history task_create task_update task_list task_get_active delegate],
      "coder" => %w[bash grep read write read_history task_create task_update task_list task_get_active delegate]
    }.freeze

    module_function

    def registry
      @registry ||= build_registry
    end

    def for_agent(agent)
      names = AGENT_TOOLS.fetch(agent)
      reg = registry
      names.map { |n| reg.fetch(n) }
    end

    def build_registry
      list = [
        ToolDef.new(
          name: "bash",
          description: "Run a shell command with bash -c. Returns stdout+stderr and exit code.",
          input_schema: {
            "type" => "object",
            "properties" => {
              "command" => { "type" => "string", "description" => "Shell command to execute" },
              "timeout_s" => { "type" => "integer", "description" => "Timeout in seconds (default 120)" }
            },
            "required" => ["command"]
          },
          handler: method(:run_bash)
        ),
        ToolDef.new(
          name: "grep",
          description: "Search files for a regex pattern using rg (or grep -R fallback).",
          input_schema: {
            "type" => "object",
            "properties" => {
              "pattern" => { "type" => "string", "description" => "Regex pattern to search for" },
              "path" => { "type" => "string", "description" => "File or directory to search" },
              "glob" => { "type" => "string", "description" => "File glob filter" },
              "case_insensitive" => { "type" => "boolean", "description" => "Case-insensitive search" }
            },
            "required" => ["pattern"]
          },
          handler: method(:run_grep)
        ),
        ToolDef.new(
          name: "read",
          description: "Read lines from a text file. Rejects binary files.",
          input_schema: {
            "type" => "object",
            "properties" => {
              "path" => { "type" => "string", "description" => "Path to file" },
              "offset" => { "type" => "integer", "description" => "0-based line offset (default 0)" },
              "limit" => { "type" => "integer", "description" => "Maximum lines to read (default 2000)" }
            },
            "required" => ["path"]
          },
          handler: method(:run_read)
        ),
        ToolDef.new(
          name: "write",
          description: "Write content to a file, creating parent directories and overwriting if present.",
          input_schema: {
            "type" => "object",
            "properties" => {
              "path" => { "type" => "string", "description" => "Path to file" },
              "content" => { "type" => "string", "description" => "File content" }
            },
            "required" => %w[path content]
          },
          handler: method(:run_write)
        ),
        ToolDef.new(
          name: "read_history",
          description: "Read summaries of session history entries, or expand a single entry by index.",
          input_schema: {
            "type" => "object",
            "properties" => {
              "offset" => { "type" => "integer", "description" => "0-based entry index to start from (default 0)" },
              "limit" => { "type" => "integer", "description" => "Max entries to return (default 20)" },
              "types" => { "type" => "array", "items" => { "type" => "string" }, "description" => "Filter by entry types" },
              "role" => { "type" => "string", "description" => "Filter by message role" },
              "query" => { "type" => "string", "description" => "Case-insensitive substring filter" },
              "expand_index" => { "type" => "integer", "description" => "Return full JSON of a single entry index" }
            }
          },
          handler: method(:run_read_history)
        ),
        ToolDef.new(
          name: "task_create",
          description: "Create a new active task list for the session (archives any previous list).",
          input_schema: {
            "type" => "object",
            "properties" => {
              "title" => { "type" => "string", "description" => "Task list title" },
              "items" => {
                "type" => "array",
                "items" => { "type" => "string" },
                "description" => "Task item descriptions"
              }
            },
            "required" => %w[title items]
          },
          handler: method(:run_task_create)
        ),
        ToolDef.new(
          name: "task_update",
          description: "Update a task item's status (pending/in_progress/done/skipped) or text.",
          input_schema: {
            "type" => "object",
            "properties" => {
              "id" => { "type" => "string", "description" => "Task item id (e.g. t1)" },
              "status" => { "type" => "string", "enum" => %w[pending in_progress done skipped] },
              "text" => { "type" => "string", "description" => "Updated item text" }
            },
            "required" => ["id"]
          },
          handler: method(:run_task_update)
        ),
        ToolDef.new(
          name: "task_list",
          description: "Return the active task list as markdown.",
          input_schema: { "type" => "object", "properties" => {} },
          handler: method(:run_task_list)
        ),
        ToolDef.new(
          name: "task_get_active",
          description: "Return the active task file JSON verbatim, or null.",
          input_schema: { "type" => "object", "properties" => {} },
          handler: method(:run_task_get_active)
        ),
        ToolDef.new(
          name: "delegate",
          description: "Delegate a task to a specialist sub-agent (explorer or planner).",
          input_schema: {
            "type" => "object",
            "properties" => {
              "agent" => { "type" => "string", "enum" => %w[explorer planner] },
              "brief" => { "type" => "string", "description" => "Clear instructions for the sub-agent" }
            },
            "required" => %w[agent brief]
          },
          handler: nil
        )
      ]
      list.each_with_object({}) { |t, h| h[t.name] = t }
    end

    def kill_pgroup(pid)
      begin
        Process.kill("-TERM", pid)
      rescue Errno::ESRCH, Errno::EPERM
        return
      end

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
      loop do
        res = begin
          Process.waitpid(pid, Process::WNOHANG)
        rescue Errno::ECHILD
          return
        end
        return if res

        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(0.05)
      end

      begin
        Process.kill("-KILL", pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
      begin
        Process.waitpid(pid)
      rescue Errno::ECHILD
        nil
      end
    end

    def run_process_captured(argv, cwd:, timeout_s:)
      r, w = IO.pipe
      r.binmode
      w.binmode
      pid = Process.spawn(*argv, chdir: cwd, in: File::NULL, out: w, err: w, pgroup: true)
      w.close

      buf = +"".b
      original_bytes = 0
      line_count = 0
      truncated = false
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_s

      loop do
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if remaining <= 0
          kill_pgroup(pid)
          r.close unless r.closed?
          text = buf.force_encoding("UTF-8").scrub
          return { output: text, original_bytes: original_bytes, truncated: truncated,
                   timed_out: true, cancelled: false, exit_code: nil }
        end

        ready = IO.select([r], nil, nil, [remaining, 0.2].min)
        next unless ready

        chunk = r.read_nonblock(16_384, exception: false)
        case chunk
        when :wait_readable
          next
        when nil
          break
        else
          original_bytes += chunk.bytesize
          unless truncated
            chunk.each_line do |ln|
              if buf.bytesize + ln.bytesize > MAX_BYTES || line_count >= MAX_LINES
                remain_bytes = MAX_BYTES - buf.bytesize
                buf << ln.byteslice(0, remain_bytes) if remain_bytes > 0 && line_count < MAX_LINES
                truncated = true
                break
              end
              buf << ln
              line_count += 1 if ln.end_with?("\n")
            end
          end
        end
      end

      r.close unless r.closed?
      _, status = Process.waitpid2(pid)
      exit_code = status.exitstatus || (128 + (status.termsig || 0))
      text = buf.force_encoding("UTF-8").scrub
      { output: text, original_bytes: original_bytes, truncated: truncated,
        timed_out: false, cancelled: false, exit_code: exit_code }
    rescue Interrupt
      kill_pgroup(pid) if pid
      r.close if r && !r.closed?
      { output: "[cancelled by user]", original_bytes: original_bytes, truncated: false,
        timed_out: false, cancelled: true, exit_code: nil }
    ensure
      w.close if w && !w.closed?
      r.close if r && !r.closed?
    end

    def run_bash(input, cwd:, session:)
      command = input["command"].to_s
      return ToolResult.new(content: "missing command", is_error: true, truncated: false, original_bytes: 15) if command.empty?

      timeout_s = (input["timeout_s"] || 120).to_i
      timeout_s = 120 if timeout_s <= 0

      res = run_process_captured(["bash", "-c", command], cwd: cwd, timeout_s: timeout_s)
      if res[:cancelled]
        return ToolResult.new(
          content: "[cancelled by user]", is_error: true, truncated: false,
          original_bytes: 19, cancelled: true
        )
      end

      if res[:timed_out]
        msg = res[:output].empty? ? "killed after #{timeout_s}s timeout" : "#{res[:output]}\nkilled after #{timeout_s}s timeout"
        return ToolResult.new(
          content: msg, is_error: true, truncated: res[:truncated],
          original_bytes: res[:original_bytes], timed_out: true, timeout_s: timeout_s
        )
      end

      raw_lines = Util.count_lines(res[:output])
      out = res[:output]
      content = if out.empty?
                  "exit=#{res[:exit_code]}"
                elsif out.end_with?("\n")
                  "#{out}exit=#{res[:exit_code]}"
                else
                  "#{out}\nexit=#{res[:exit_code]}"
                end
      ToolResult.new(
        content: content, is_error: false, truncated: res[:truncated],
        original_bytes: res[:original_bytes], exit_code: res[:exit_code], line_count: raw_lines
      )
    rescue StandardError => e
      msg = "failed to spawn bash: #{e.message}"
      ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
    end

    def run_grep(input, cwd:, session:)
      pattern = input["pattern"].to_s
      return ToolResult.new(content: "missing pattern", is_error: true, truncated: false, original_bytes: 15) if pattern.empty?

      target = input["path"] && !input["path"].to_s.empty? ? input["path"].to_s : "."
      glob_pat = input["glob"]
      ci = !!input["case_insensitive"]

      has_rg = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? { |d| File.executable?(File.join(d, "rg")) }
      argv = if has_rg
               cmd = ["rg", "--no-heading", "--line-number", "--color=never"]
               cmd << "-i" if ci
               cmd.push("--glob", glob_pat.to_s) if glob_pat && !glob_pat.to_s.empty?
               cmd.push("--", pattern, target)
               cmd
             else
               cmd = ["grep", "-R", "-n"]
               cmd << "-i" if ci
               cmd.push("--include", glob_pat.to_s) if glob_pat && !glob_pat.to_s.empty?
               cmd.push("--", pattern, target)
               cmd
             end

      res = run_process_captured(argv, cwd: cwd, timeout_s: 30)
      if res[:cancelled]
        return ToolResult.new(content: "[cancelled by user]", is_error: true, truncated: false, original_bytes: 19, cancelled: true)
      end
      if res[:timed_out]
        msg = "grep timed out"
        return ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
      end

      if res[:exit_code] == 1
        return ToolResult.new(content: "", is_error: false, truncated: false, original_bytes: 0, line_count: 0)
      elsif res[:exit_code] && res[:exit_code] > 1
        msg = res[:output].empty? ? "grep failed with exit=#{res[:exit_code]}" : res[:output]
        return ToolResult.new(content: msg, is_error: true, truncated: res[:truncated], original_bytes: res[:original_bytes])
      end

      matches = Util.count_lines(res[:output])
      ToolResult.new(
        content: res[:output], is_error: false, truncated: res[:truncated],
        original_bytes: res[:original_bytes], line_count: matches
      )
    rescue StandardError => e
      msg = "grep error: #{e.message}"
      ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
    end

    def run_read(input, cwd:, session:)
      rel = input["path"].to_s
      return ToolResult.new(content: "missing path", is_error: true, truncated: false, original_bytes: 12) if rel.empty?

      full = File.expand_path(rel, cwd)
      unless File.exist?(full)
        msg = "file not found: #{rel}"
        return ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
      end
      if File.directory?(full)
        msg = "path is a directory: #{rel}"
        return ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
      end

      raw = File.binread(full)
      sample = raw.byteslice(0, 8192) || "".b
      if sample.include?("\x00".b)
        msg = "binary file rejected: #{rel}"
        return ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
      end

      text = raw.force_encoding("UTF-8").scrub
      lines = text.lines
      offset = (input["offset"] || 0).to_i
      offset = 0 if offset < 0
      limit = (input["limit"] || 2000).to_i
      limit = 2000 if limit <= 0

      sliced = lines[offset, limit] || []
      content = sliced.join
      truncated = (offset + limit) < lines.length
      ToolResult.new(
        content: content, is_error: false, truncated: truncated,
        original_bytes: raw.bytesize, line_count: Util.count_lines(content)
      )
    rescue StandardError => e
      msg = "read error: #{e.message}"
      ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
    end

    def run_write(input, cwd:, session:)
      rel = input["path"].to_s
      return ToolResult.new(content: "missing path", is_error: true, truncated: false, original_bytes: 12) if rel.empty?

      content = input["content"].to_s
      full = File.expand_path(rel, cwd)
      FileUtils.mkdir_p(File.dirname(full))
      bytes = File.binwrite(full, content)
      out = JSON.generate({ "bytes_written" => bytes })
      ToolResult.new(
        content: out, is_error: false, truncated: false,
        original_bytes: out.bytesize, bytes_written: bytes
      )
    rescue StandardError => e
      msg = "write error: #{e.message}"
      ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
    end

    def run_read_history(input, cwd:, session:)
      entries = session.entries
      unless input["expand_index"].nil?
        idx = input["expand_index"].to_i
        if idx < 0 || idx >= entries.length
          msg = "index out of range: #{idx} (0..#{entries.length - 1})"
          return ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
        end
        out = JSON.generate(entries[idx])
        return ToolResult.new(content: out, is_error: false, truncated: false, original_bytes: out.bytesize, entry_count: 1)
      end

      offset = (input["offset"] || 0).to_i
      offset = 0 if offset < 0
      limit = (input["limit"] || 20).to_i
      limit = 20 if limit <= 0
      types = input["types"].is_a?(Array) && !input["types"].empty? ? input["types"].map(&:to_s) : nil
      role = input["role"] && !input["role"].to_s.empty? ? input["role"].to_s : nil
      query = input["query"] && !input["query"].to_s.empty? ? input["query"].to_s.downcase : nil

      out_lines = []
      (offset...entries.length).each do |idx|
        break if out_lines.length >= limit

        e = entries[idx]
        next if types && !types.include?(e["type"])
        next if role && e["role"] != role

        rendered = render_history_line(idx, e, session)
        next if query && !rendered.downcase.include?(query)

        out_lines << rendered
      end

      content = out_lines.join("\n")
      ToolResult.new(
        content: content, is_error: false, truncated: false,
        original_bytes: content.bytesize, entry_count: out_lines.length
      )
    end

    def render_history_line(idx, e, session)
      type = e["type"].to_s
      ts = e["ts"].to_s
      who = case type
            when "message" then "#{e['agent']}/#{e['role']}"
            when "tool_use" then "#{e['agent']}/#{e['name']}"
            when "tool_result" then "#{e['agent']}/#{session.tool_name_for_call_id(e['call_id']) || 'tool'}"
            when "delegate_start", "delegate_end" then "#{e['from']}→#{e['to']}"
            else "-"
            end

      preview_src = case type
                    when "session_start"
                      "cwd=#{e['cwd']} agent=#{e['agent']} model=#{e['model']}"
                    when "message"
                      c = e["content"]
                      if c.is_a?(Array)
                        c.map { |b| b["type"] == "text" ? b["text"].to_s : "[#{b['type']}:#{b['name']}]" }.join(" ")
                      else
                        c.to_s
                      end
                    when "tool_use"
                      JSON.generate(e["input"] || {})
                    when "tool_result"
                      e["content"].to_s
                    when "delegate_start"
                      e["brief"].to_s
                    when "delegate_end"
                      e["summary"].to_s
                    else
                      JSON.generate(e)
                    end

      preview = Util.truncate_summary(preview_src, 200)
      "[#{idx}] #{ts} #{type} #{who}: #{preview}"
    end

    def run_task_create(input, cwd:, session:)
      title = input["title"].to_s
      items = input["items"]
      if title.empty? || !items.is_a?(Array)
        msg = "task_create requires title and items[]"
        return ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
      end
      out = Tasks.create(session, title, items)
      ToolResult.new(content: out, is_error: false, truncated: false, original_bytes: out.bytesize)
    end

    def run_task_update(input, cwd:, session:)
      id = input["id"].to_s
      out, err = Tasks.update(session, id, status: input["status"], text: input["text"])
      if err
        ToolResult.new(content: err, is_error: true, truncated: false, original_bytes: err.bytesize)
      else
        ToolResult.new(content: out, is_error: false, truncated: false, original_bytes: out.bytesize)
      end
    end

    def run_task_list(_input, cwd:, session:)
      out = Tasks.list_markdown(session)
      ToolResult.new(content: out, is_error: false, truncated: false, original_bytes: out.bytesize)
    end

    def run_task_get_active(_input, cwd:, session:)
      out = Tasks.get_active_json(session)
      ToolResult.new(content: out, is_error: false, truncated: false, original_bytes: out.bytesize)
    end

    def format_arg_summary(name, input)
      input = {} unless input.is_a?(Hash)
      raw = case name
            when "bash" then input["command"].to_s
            when "read", "write" then input["path"].to_s
            when "grep"
              p = input["pattern"].to_s
              path = input["path"].to_s
              path.empty? ? p : "#{p} in #{path}"
            when "read_history"
              if !input["expand_index"].nil?
                "expand #{input['expand_index']}"
              else
                off = input["offset"].nil? ? 0 : input["offset"].to_i
                lim = input["limit"].nil? ? 20 : input["limit"].to_i
                "#{off}+#{lim}"
              end
            when "task_create" then input["title"].to_s
            when "task_update"
              id = input["id"].to_s
              what = input["status"] ? input["status"].to_s : "text"
              "#{id} #{what}"
            when "task_list", "task_get_active" then ""
            else ""
            end
      Util.truncate_summary(raw, 80)
    end

    def format_result_summary(name, res)
      return ["cancelled", false] if res.cancelled

      if name == "bash"
        return ["killed after #{res.timeout_s}s timeout", true] if res.timed_out
        if !res.exit_code.nil?
          return ["exit=#{res.exit_code} · #{res.line_count.to_i} lines", false]
        end
      end

      if res.is_error
        return ["error: #{Util.first_line_truncated(res.content, 80)}", true]
      end

      case name
      when "read"
        ["#{res.line_count.to_i} lines", false]
      when "write"
        ["#{res.bytes_written.to_i} bytes", false]
      when "grep"
        k = res.line_count.to_i
        [k.zero? ? "no matches" : "#{k} matches", false]
      when "read_history"
        ["#{res.entry_count.to_i} entries", false]
      when "task_create", "task_update", "task_list", "task_get_active"
        ["ok", false]
      else
        ["ok", false]
      end
    end
  end
end
