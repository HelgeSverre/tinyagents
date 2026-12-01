# frozen_string_literal: true

module TinyAgent
  module CLI
    USAGE = <<~TEXT
      Usage: tinyagent-ruby [options]

      Options:
        --agent <explorer|planner|coder>  Select agent (default: coder)
        --resume <id|last>                Resume an existing session
        --prompt <text>                   Run one headless turn and exit
        --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr
        -h, --help                        Show this help
    TEXT

    module_function

    def run(argv)
      $stdout.sync = true
      opts = parse_args(argv)

      if opts[:help]
        $stdout.print(USAGE)
        exit 0
      end

      config = Config.new

      if opts[:debug_prompt]
        run_debug_prompt(config, opts[:debug_prompt])
        return
      end

      session = nil
      agent = nil
      cwd = Dir.pwd

      if opts[:resume]
        session = Session.load(config, opts[:resume])
        if opts[:agent] && opts[:agent] != session.agent
          raise UsageError, "cannot change agent on --resume (session is #{session.agent}, got #{opts[:agent]})"
        end
        agent = session.agent
        if session.cwd && Dir.exist?(session.cwd)
          Dir.chdir(session.cwd)
          cwd = session.cwd
        else
          $stderr.puts("warning: session cwd does not exist: #{session.cwd}; staying in #{cwd}")
        end
      else
        agent = opts[:agent] || config.default_agent
        unless Config::VALID_AGENTS.include?(agent)
          raise UsageError, "unknown agent: #{agent.inspect} (expected: #{Config::VALID_AGENTS.join(', ')})"
        end
        session = Session.create(config, agent: agent, model: config.model_for(agent), cwd: cwd)
      end

      if opts[:prompt]
        run_headless(config: config, session: session, agent: agent, cwd: cwd, prompt: opts[:prompt])
      else
        run_repl(config: config, session: session, agent: agent, cwd: cwd, resumed: !!opts[:resume])
      end
    rescue UsageError => e
      $stderr.puts("error: #{e.message}")
      exit 2
    rescue ProviderError => e
      $stderr.puts("error: #{e.message}")
      exit 1
    end

    def parse_args(argv)
      opts = {}
      i = 0
      while i < argv.length
        arg = argv[i]
        case arg
        when "-h", "--help"
          opts[:help] = true
          i += 1
        when "--agent"
          val = argv[i + 1]
          raise UsageError, "--agent requires a value" if val.nil?
          unless Config::VALID_AGENTS.include?(val)
            raise UsageError, "unknown agent: #{val.inspect}"
          end
          opts[:agent] = val
          i += 2
        when "--resume"
          val = argv[i + 1]
          raise UsageError, "--resume requires a value" if val.nil?
          opts[:resume] = val
          i += 2
        when "--prompt"
          val = argv[i + 1]
          raise UsageError, "--prompt requires a value" if val.nil?
          opts[:prompt] = val
          i += 2
        when "--debug-prompt"
          val = argv[i + 1]
          raise UsageError, "--debug-prompt requires a value" if val.nil?
          opts[:debug_prompt] = val
          i += 2
        else
          raise UsageError, "unknown argument: #{arg}"
        end
      end
      opts
    end

    def run_debug_prompt(config, text)
      config.check_keys!
      agent = "coder"
      tools = Tools.for_agent(agent)
      cwd = Dir.pwd
      sys = Prompts.render(
        agent,
        tools: tools,
        pwd: cwd,
        git_branch: Util.git_branch(cwd),
        model: config.model_for(agent),
        task_md: "none",
        history_manifest: nil
      )
      raw = Provider.debug_prompt(
        config: config,
        agent: agent,
        system_prompt: sys,
        user_text: text,
        tools: tools
      )
      $stderr.puts(raw)
      exit 0
    end

    def run_headless(config:, session:, agent:, cwd:, prompt:)
      config.check_keys!
      Signal.trap("INT") { raise Interrupt }
      runner = AgentRunner.new(config: config, session: session, cwd: cwd)
      res = runner.run_turn(agent: agent, user_text: prompt)
      $stderr.puts("session: #{session.path}") if session.persisted?
      exit(res[:stop_reason] == "end_turn" ? 0 : 1)
    rescue Interrupt
      $stderr.puts("session: #{session.path}") if session.persisted?
      exit 1
    end

    def run_repl(config:, session:, agent:, cwd:, resumed:)
      term = Term.new

      if term.interactive
        prev_int = Signal.trap("INT", "DEFAULT")
        if prev_int == "IGNORE"
          $stderr.puts("warning: SIGINT is ignored; Ctrl-C during a turn may not cancel")
        end
      end

      at_exit { term.restore! }
      %w[TERM HUP].each do |sig|
        Signal.trap(sig) do
          term.restore!
          exit 0
        end
      end

      status_line = lambda do
        Style.status_line(
          cwd: cwd,
          agent: agent,
          model: config.model_for(agent),
          used: session.last_usage_for(agent),
          budget: config.context_window
        )
      end

      $stdout.puts(status_line.call)
      replay_session(session) if resumed

      runner = AgentRunner.new(config: config, session: session, cwd: cwd)
      keys_checked = false

      if term.interactive
        editor = LineEditor.new(term, &status_line)
        loop do
          line = editor.readline
          break if line.nil?
          next if line.empty?

          if line.start_with?("/")
            break if handle_command(line)
            next
          end

          unless keys_checked
            term.restore!
            config.check_keys!
            keys_checked = true
          end

          term.enter_cooked_for_turn!
          Signal.trap("INT") { raise Interrupt }
          begin
            runner.run_turn(agent: agent, user_text: line)
          ensure
            Signal.trap("INT", "DEFAULT")
          end
          $stdout.puts(status_line.call)
        end
      else
        Signal.trap("INT") { exit 0 }
        loop do
          raw = $stdin.gets
          break if raw.nil?

          line = raw.chomp.gsub(/\A +| +\z/, "")
          next if line.empty?

          if line.start_with?("/")
            break if handle_command(line)
            next
          end

          unless keys_checked
            config.check_keys!
            keys_checked = true
          end

          Signal.trap("INT") { raise Interrupt }
          begin
            runner.run_turn(agent: agent, user_text: line)
          ensure
            Signal.trap("INT") { exit 0 }
          end
          $stdout.puts(status_line.call)
        end
      end

      term.restore!
      exit 0
    end

    # Returns true if REPL should exit
    def handle_command(line)
      case line
      when "/help"
        $stdout.puts("/help")
        $stdout.puts("/exit")
        $stdout.puts("/quit")
        false
      when "/exit", "/quit"
        true
      else
        $stdout.puts("unknown command: #{line}  (try /help)")
        false
      end
    end

    def replay_session(session)
      tool_names = {}
      session.entries.each do |e|
        case e["type"]
        when "message"
          if e["role"] == "user" && e["agent"] == session.agent
            text = Array(e["content"]).select { |b| b["type"] == "text" }.map { |b| b["text"] }.join
            $stdout.puts("#{Style.prompt_str}#{text}")
          elsif e["role"] == "assistant"
            text = Array(e["content"]).select { |b| b["type"] == "text" }.map { |b| b["text"] }.join
            $stdout.puts("#{Style.agent_prefix(e['agent'])}#{text}") unless text.empty?
          end
        when "tool_use"
          tool_names[e["call_id"]] = e["name"]
          next if e["name"] == "delegate"

          sum = Tools.format_arg_summary(e["name"], e["input"])
          $stdout.puts(Style.tool_call(e["name"], sum))
        when "tool_result"
          name = tool_names[e["call_id"]]
          next if name == "delegate"

          content = e["content"].to_s
          summary = if e["is_error"]
                      "error: #{Util.first_line_truncated(content, 80)}"
                    elsif name == "read"
                      "#{Util.count_lines(content)} lines"
                    elsif name == "write"
                      bytes = begin
                        JSON.parse(content)["bytes_written"]
                      rescue StandardError
                        content.bytesize
                      end
                      "#{bytes} bytes"
                    else
                      "ok"
                    end
          $stdout.puts(Style.tool_result(summary, !!e["is_error"]))
        when "delegate_start"
          $stdout.puts(Style.delegate_start(e["to"], e["brief"]))
        when "delegate_end"
          $stdout.puts(Style.delegate_end("#{e['summary'].to_s.length} chars"))
        end
      end
    end
  end
end
