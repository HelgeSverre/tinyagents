# frozen_string_literal: true

module TinyAgent
  class AgentRunner
    MAX_ROUNDS = 50

    def initialize(config:, session:, cwd:)
      @config = config
      @session = session
      @cwd = cwd
      @at_line_start = true
    end

    def run_turn(agent:, user_text:)
      @at_line_start = true
      @session.append({
        "type" => "message",
        "role" => "user",
        "agent" => agent,
        "content" => [{ "type" => "text", "text" => user_text }]
      })
      res = run_loop(agent: agent, delegated: false)
      ensure_fresh_line!
      res
    end

    private

    def ensure_fresh_line!
      return if @at_line_start

      $stdout.write("\n")
      $stdout.flush
      @at_line_start = true
    end

    def print_line(str)
      ensure_fresh_line!
      $stdout.puts(str)
      $stdout.flush
      @at_line_start = true
    end

    def run_loop(agent:, delegated:)
      tools = Tools.for_agent(agent)
      tool_map = tools.each_with_object({}) { |t, h| h[t.name] = t }
      last_text = ""

      MAX_ROUNDS.times do
        kept_entries, manifest = @session.build_request(agent, @config.context_window, @config.safe_buffer_ratio)
        task_md = Tasks.list_markdown(@session)
        task_md = "none" if task_md == "no active task list"
        system_prompt = Prompts.render(
          agent,
          tools: tools,
          pwd: @cwd,
          git_branch: @session.git_branch,
          model: @config.model_for(agent),
          task_md: task_md,
          history_manifest: manifest
        )

        text_buf = +""
        prefix_printed = false
        tool_calls = [] # array of { id:, name:, args_json: +"" }
        tool_by_id = {}
        stop_reason = "end_turn"
        usage = nil

        begin
          Provider.stream(
            config: @config,
            agent: agent,
            system_prompt: system_prompt,
            entries: kept_entries,
            tools: tools
          ) do |ev|
            case ev[0]
            when :text
              chunk = ev[1]
              next if chunk.nil? || chunk.empty?

              unless prefix_printed
                ensure_fresh_line!
                $stdout.write(Style.agent_prefix(agent))
                prefix_printed = true
                @at_line_start = false
              end
              $stdout.write(chunk)
              $stdout.flush
              @at_line_start = chunk.end_with?("\n")
              text_buf << chunk

            when :tool_start
              _, cid, name = ev
              tc = { id: cid, name: name, args_json: +"" }
              tool_calls << tc
              tool_by_id[cid] = tc

            when :tool_delta
              _, cid, chunk = ev
              tc = tool_by_id[cid]
              tc[:args_json] << chunk if tc

            when :stop
              _, sr, u = ev
              stop_reason = sr if sr
              usage = u if u
            end
          end
        rescue Interrupt
          unless text_buf.empty?
            @session.append({
              "type" => "message",
              "role" => "assistant",
              "agent" => agent,
              "content" => [{ "type" => "text", "text" => text_buf }],
              "stop_reason" => "cancelled"
            })
          end
          print_line(Style.cancelled_line) unless delegated
          return { stop_reason: "cancelled", final_text: text_buf, cancelled: true }
        rescue ProviderError => e
          print_line(Style.error_line(e.message)) unless delegated
          return { stop_reason: "error", final_text: "", error: e.message }
        end

        ensure_fresh_line!

        # Build content blocks for assistant message
        content_blocks = []
        content_blocks << { "type" => "text", "text" => text_buf } unless text_buf.empty?
        parsed_calls = tool_calls.map do |tc|
          parsed_input = parse_tool_args(tc[:args_json])
          content_blocks << {
            "type" => "tool_use",
            "id" => tc[:id],
            "name" => tc[:name],
            "input" => parsed_input
          }
          { id: tc[:id], name: tc[:name], input: parsed_input }
        end

        unless content_blocks.empty?
          msg = {
            "type" => "message",
            "role" => "assistant",
            "agent" => agent,
            "content" => content_blocks,
            "stop_reason" => stop_reason
          }
          msg["usage"] = usage if usage
          @session.append(msg)
        end

        last_text = text_buf unless text_buf.empty?

        # If no tool calls, return control
        if parsed_calls.empty?
          return { stop_reason: stop_reason, final_text: last_text }
        end

        # Execute tool calls sequentially in order
        parsed_calls.each do |call|
          cid = call[:id]
          name = call[:name]
          input = call[:input]

          if name == "delegate"
            abort_res = handle_delegate(agent: agent, call_id: cid, input: input)
            return abort_res if abort_res

            next
          end

          @session.append({
            "type" => "tool_use",
            "agent" => agent,
            "call_id" => cid,
            "name" => name,
            "input" => input
          })

          arg_sum = Tools.format_arg_summary(name, input)
          print_line(Style.tool_call(name, arg_sum))

          tool_def = tool_map[name]
          res = if tool_def.nil? || tool_def.handler.nil?
                  msg = "unknown or unavailable tool: #{name}"
                  ToolResult.new(content: msg, is_error: true, truncated: false, original_bytes: msg.bytesize)
                else
                  begin
                    tool_def.handler.call(input, cwd: @cwd, session: @session)
                  rescue Interrupt
                    ToolResult.new(content: "[cancelled by user]", is_error: true, truncated: false,
                                   original_bytes: 19, cancelled: true)
                  end
                end

          sum_text, is_err_style = Tools.format_result_summary(name, res)
          print_line(Style.tool_result(sum_text, is_err_style))

          @session.append({
            "type" => "tool_result",
            "agent" => agent,
            "call_id" => cid,
            "is_error" => !!res.is_error,
            "content" => res.content.to_s,
            "truncated" => !!res.truncated,
            "original_bytes" => res.original_bytes.to_i
          })

          if res.cancelled
            print_line(Style.cancelled_line) unless delegated
            return { stop_reason: "cancelled", final_text: "", cancelled: true }
          end
        end
      end

      print_line(Style.error_line("stopped after #{MAX_ROUNDS} model round-trips")) unless delegated
      { stop_reason: "loop_cap", final_text: last_text }
    end

    def handle_delegate(agent:, call_id:, input:)
      target = input["agent"].to_s
      brief = input["brief"].to_s

      @session.append({
        "type" => "tool_use",
        "agent" => agent,
        "call_id" => call_id,
        "name" => "delegate",
        "input" => input
      })

      print_line(Style.delegate_start(target, brief))

      if target == agent || !%w[explorer planner].include?(target)
        err_msg = (target == agent) ? "cannot delegate to self (#{agent})" : "unknown delegate agent: #{target}"
        print_line(Style.tool_result("error: #{err_msg}", true))
        @session.append({
          "type" => "tool_result",
          "agent" => agent,
          "call_id" => call_id,
          "is_error" => true,
          "content" => err_msg,
          "truncated" => false,
          "original_bytes" => err_msg.bytesize
        })
        return nil
      end

      @session.append({
        "type" => "delegate_start",
        "from" => agent,
        "to" => target,
        "parent_call_id" => call_id,
        "brief" => brief
      })
      @session.append({
        "type" => "message",
        "role" => "user",
        "agent" => target,
        "content" => [{ "type" => "text", "text" => brief }]
      })

      sub = run_loop(agent: target, delegated: true)
      ensure_fresh_line!

      if sub[:cancelled]
        print_line(Style.delegate_end("cancelled"))
        @session.append({
          "type" => "delegate_end",
          "from" => agent,
          "to" => target,
          "parent_call_id" => call_id,
          "summary" => ""
        })
        @session.append({
          "type" => "tool_result",
          "agent" => agent,
          "call_id" => call_id,
          "is_error" => true,
          "content" => "[cancelled by user]",
          "truncated" => false,
          "original_bytes" => 19
        })
        return { stop_reason: "cancelled", final_text: "", cancelled: true }
      end

      if sub[:error]
        print_line(Style.delegate_end("error: #{sub[:error]}"))
        @session.append({
          "type" => "delegate_end",
          "from" => agent,
          "to" => target,
          "parent_call_id" => call_id,
          "summary" => ""
        })
        @session.append({
          "type" => "tool_result",
          "agent" => agent,
          "call_id" => call_id,
          "is_error" => true,
          "content" => sub[:error],
          "truncated" => false,
          "original_bytes" => sub[:error].bytesize
        })
        return { stop_reason: "error", final_text: "", error: sub[:error] }
      end

      if sub[:stop_reason] == "loop_cap"
        msg = "sub-agent #{target} stopped after #{MAX_ROUNDS} model round-trips"
        print_line(Style.delegate_end("error: #{msg}"))
        @session.append({
          "type" => "delegate_end",
          "from" => agent,
          "to" => target,
          "parent_call_id" => call_id,
          "summary" => msg
        })
        @session.append({
          "type" => "tool_result",
          "agent" => agent,
          "call_id" => call_id,
          "is_error" => true,
          "content" => msg,
          "truncated" => false,
          "original_bytes" => msg.bytesize
        })
        return nil
      end

      summary = sub[:final_text].to_s
      @session.append({
        "type" => "delegate_end",
        "from" => agent,
        "to" => target,
        "parent_call_id" => call_id,
        "summary" => summary
      })
      print_line(Style.delegate_end("#{summary.length} chars"))
      @session.append({
        "type" => "tool_result",
        "agent" => agent,
        "call_id" => call_id,
        "is_error" => false,
        "content" => summary,
        "truncated" => false,
        "original_bytes" => summary.bytesize
      })
      nil
    end

    def parse_tool_args(raw)
      return {} if raw.nil? || raw.strip.empty?

      parsed = JSON.parse(raw)
      parsed.is_a?(Hash) ? parsed : {}
    rescue JSON::ParserError
      {}
    end
  end
end
