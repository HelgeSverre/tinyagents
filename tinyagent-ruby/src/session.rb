# frozen_string_literal: true

module TinyAgent
  class Session
    attr_reader :id, :path, :entries, :cwd, :git_branch, :agent, :model

    def self.create(config, agent:, model:, cwd:)
      id = Util.ulid
      path = File.join(config.sessions_dir, "#{id}.jsonl")
      branch = Util.git_branch(cwd)
      start_entry = {
        "type" => "session_start",
        "id" => Util.ulid,
        "ts" => Util.now_iso,
        "cwd" => cwd,
        "git_branch" => branch,
        "agent" => agent,
        "model" => model
      }
      new(config: config, id: id, path: path, entries: [start_entry], persisted: false,
          cwd: cwd, git_branch: branch, agent: agent, model: model)
    end

    def self.load(config, id_or_last)
      path = resolve_session_path(config, id_or_last)
      raise UsageError, "session not found: #{id_or_last}" unless path && File.file?(path)

      entries = []
      File.foreach(path, encoding: "UTF-8") do |line|
        line = line.strip
        next if line.empty?

        entries << JSON.parse(line)
      end
      raise UsageError, "empty session file: #{path}" if entries.empty?

      first = entries[0]
      id = File.basename(path, ".jsonl")
      new(config: config, id: id, path: path, entries: entries, persisted: true,
          cwd: first["cwd"] || Dir.pwd, git_branch: first["git_branch"],
          agent: first["agent"] || "coder", model: first["model"])
    end

    def self.resolve_session_path(config, id_or_last)
      if id_or_last == "last"
        files = Dir.glob(File.join(config.sessions_dir, "*.jsonl"))
        return nil if files.empty?

        files.max_by { |f| File.mtime(f) }
      elsif File.file?(id_or_last)
        id_or_last
      else
        base = id_or_last.end_with?(".jsonl") ? id_or_last : "#{id_or_last}.jsonl"
        File.join(config.sessions_dir, base)
      end
    end

    def initialize(config:, id:, path:, entries:, persisted:, cwd:, git_branch:, agent:, model:)
      @config = config
      @id = id
      @path = path
      @entries = entries
      @persisted = persisted
      @cwd = cwd
      @git_branch = git_branch
      @agent = agent
      @model = model
    end

    def persisted?
      @persisted
    end

    def ensure_persisted!
      return if @persisted

      @config.ensure_dirs!
      File.open(@path, File::WRONLY | File::CREAT | File::APPEND, 0o600) do |f|
        @entries.each { |e| f.puts(JSON.generate(e)) }
        f.flush
      end
      @persisted = true
    end

    def append(entry)
      entry = entry.dup
      entry["id"] ||= Util.ulid
      entry["ts"] ||= Util.now_iso
      ensure_persisted!
      File.open(@path, File::WRONLY | File::CREAT | File::APPEND, 0o600) do |f|
        f.puts(JSON.generate(entry))
        f.flush
      end
      @entries << entry
      entry
    end

    def last_usage_for(agent)
      @entries.reverse_each do |e|
        next unless e["type"] == "message" && e["role"] == "assistant" && e["agent"] == agent

        u = e["usage"]
        return u["in"].to_i + u["out"].to_i if u.is_a?(Hash)
      end
      0
    end

    def tool_name_for_call_id(call_id)
      @entries.each do |e|
        return e["name"] if e["type"] == "tool_use" && e["call_id"] == call_id
      end
      nil
    end

    # Builds the repaired, safe-buffered provider-neutral request list and history manifest.
    # Returns [kept_entries, manifest_string]
    def build_request(agent, context_window, safe_buffer_ratio)
      # Step 1: Collect entries tagged with `agent`, dropping anything between
      # delegate_start and delegate_end where `from == agent`, and skipping
      # session_start / delegate_* / standalone tool_use.
      raw = []
      delegate_depth = 0
      @entries.each_with_index do |e, idx|
        case e["type"]
        when "delegate_start"
          delegate_depth += 1 if e["from"] == agent
          next
        when "delegate_end"
          delegate_depth -= 1 if e["from"] == agent && delegate_depth > 0
          next
        when "session_start", "tool_use"
          next
        when "message", "tool_result"
          next if delegate_depth > 0
          next unless e["agent"] == agent

          raw << [idx, e]
        end
      end

      # Step 2: Repair tool_use / tool_result pairing across the agent's full history:
      # - Dedupe tool_results by call_id (keep first)
      # - For every tool_use in an assistant message with no matching tool_result, insert synthetic one
      # - Drop orphaned tool_results whose call_id has no tool_use
      seen_result_ids = {}
      results_by_id = {}
      deduped = []
      raw.each do |idx, e|
        if e["type"] == "tool_result"
          cid = e["call_id"]
          next if seen_result_ids[cid]

          seen_result_ids[cid] = true
          results_by_id[cid] = e
          deduped << [idx, e]
        else
          deduped << [idx, e]
        end
      end

      # Collect all tool_use call_ids present in assistant messages
      known_tool_ids = {}
      repaired = []
      deduped.each do |idx, e|
        if e["type"] == "message" && e["role"] == "assistant"
          repaired << [idx, e]
          blocks = e["content"].is_a?(Array) ? e["content"] : []
          blocks.each do |b|
            next unless b["type"] == "tool_use"

            cid = b["id"]
            next unless cid

            known_tool_ids[cid] = true
            unless results_by_id.key?(cid)
              synth = {
                "type" => "tool_result",
                "agent" => agent,
                "call_id" => cid,
                "is_error" => true,
                "content" => "[tool call interrupted: no result recorded]"
              }
              repaired << [idx, synth]
            end
          end
        elsif e["type"] == "tool_result"
          repaired << [idx, e] if known_tool_ids[e["call_id"]]
        else
          repaired << [idx, e]
        end
      end

      # Drop leading non-user entries before budgeting
      while !repaired.empty? && !(repaired.first[1]["type"] == "message" && repaired.first[1]["role"] == "user")
        repaired.shift
      end

      total_agent_entries = repaired.length
      last_idx = @entries.length - 1

      if repaired.empty?
        manifest = "History: entries 0..#{last_idx} are all in context."
        return [[], manifest]
      end

      # Step 3: Safe buffer (30% of context_window)
      budget = (context_window * safe_buffer_ratio).to_i
      tokens = 0
      cut_at = repaired.length

      # Find newest user message index so we always keep at least from it (or the newest user turn)
      newest_user_pos = repaired.rindex { |_, e| e["type"] == "message" && e["role"] == "user" } || 0

      (repaired.length - 1).downto(0) do |i|
        est = (JSON.generate(repaired[i][1]).bytesize + 3) / 4
        if tokens + est <= budget
          tokens += est
          cut_at = i
        else
          break
        end
      end

      # Always keep at least the newest user turn (and any subsequent tool exchange in progress)
      cut_at = newest_user_pos if cut_at > newest_user_pos

      kept = repaired[cut_at..]

      # Step 0 after cut: start at a user turn
      while !kept.empty? && !(kept.first[1]["type"] == "message" && kept.first[1]["role"] == "user")
        kept.shift
      end

      # Step 3 after cut: drop any tool_result whose tool_use was dropped by the cut
      kept_tool_ids = {}
      final_kept = []
      kept.each do |idx, e|
        if e["type"] == "message" && e["role"] == "assistant"
          blocks = e["content"].is_a?(Array) ? e["content"] : []
          blocks.each { |b| kept_tool_ids[b["id"]] = true if b["type"] == "tool_use" && b["id"] }
          final_kept << [idx, e]
        elsif e["type"] == "tool_result"
          final_kept << [idx, e] if kept_tool_ids[e["call_id"]]
        else
          final_kept << [idx, e]
        end
      end

      dropped = final_kept.length < total_agent_entries
      manifest = if !dropped || final_kept.empty?
                   "History: entries 0..#{last_idx} are all in context."
                 else
                   k = final_kept.first[0] - 1
                   k = 0 if k < 0
                   "History: entries 0..#{k} are not in context; call read_history to fetch them. Entries #{k + 1}..#{last_idx} follow."
                 end

      [final_kept.map { |_, e| e }, manifest]
    end
  end
end
