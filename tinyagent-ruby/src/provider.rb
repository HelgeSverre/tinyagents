# frozen_string_literal: true

module TinyAgent
  module Provider
    module_function

    def load_http!
      return if @http_loaded

      require "uri"
      require "net/http"
      @http_loaded = true
    end

    def debug_prompt(config:, agent:, system_prompt:, user_text:, tools:)
      load_http!
      prov = config.provider_for(agent)
      model = config.model_for(agent)
      api_key = config.api_key_for(prov)
      base_url = config.base_url_for(prov)

      entries = [{ "type" => "message", "role" => "user", "agent" => agent,
                   "content" => [{ "type" => "text", "text" => user_text }] }]

      if prov == "openai"
        url = "#{base_url}/chat/completions"
        headers = { "Authorization" => "Bearer #{api_key}", "Content-Type" => "application/json" }
        body = build_openai_body(model: model, system_prompt: system_prompt, entries: entries,
                                 tools: tools, stream: false, max_tokens: 1024,
                                 reasoning_effort: config.reasoning_effort)
      else
        url = "#{base_url}/v1/messages"
        headers = {
          "x-api-key" => api_key,
          "anthropic-version" => "2023-06-01",
          "Content-Type" => "application/json"
        }
        body = build_anthropic_body(model: model, system_prompt: system_prompt, entries: entries,
                                    tools: tools, stream: false, max_tokens: 1024)
      end

      uri = URI.parse(url)
      http = build_http(uri, config.idle_timeout)
      req = Net::HTTP::Post.new(uri.request_uri, headers)
      req.body = JSON.generate(body)

      res = http.request(req)
      unless res.is_a?(Net::HTTPSuccess)
        $stderr.puts(res.body)
        raise ProviderError, extract_error_message(res.code, res.body)
      end
      res.body
    rescue Net::ReadTimeout, Net::OpenTimeout
      raise ProviderError, "no data from #{prov} for #{config.idle_timeout}s"
    rescue SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError => e
      raise ProviderError, e.message
    end

    # Streams deltas by yielding:
    #   [:text, str]
    #   [:tool_start, call_id, name]
    #   [:tool_delta, call_id, chunk]
    #   [:stop, stop_reason, usage_hash]
    def stream(config:, agent:, system_prompt:, entries:, tools:, &block)
      load_http!
      prov = config.provider_for(agent)
      model = config.model_for(agent)
      api_key = config.api_key_for(prov)
      base_url = config.base_url_for(prov)

      if prov == "openai"
        stream_openai(base_url: base_url, api_key: api_key, model: model,
                      system_prompt: system_prompt, entries: entries, tools: tools,
                      reasoning_effort: config.reasoning_effort, idle_timeout: config.idle_timeout, &block)
      else
        stream_anthropic(base_url: base_url, api_key: api_key, model: model,
                         system_prompt: system_prompt, entries: entries, tools: tools,
                         idle_timeout: config.idle_timeout, &block)
      end
    end

    def build_http(uri, idle_timeout)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == "https")
      http.open_timeout = 30
      http.read_timeout = idle_timeout
      http
    end

    def extract_error_message(code, body)
      parsed = JSON.parse(body.to_s)
      if parsed.is_a?(Hash) && parsed["error"].is_a?(Hash) && parsed["error"]["message"]
        parsed["error"]["message"].to_s
      else
        "HTTP #{code}: #{body.to_s[0, 200]}"
      end
    rescue StandardError
      "HTTP #{code}: #{body.to_s[0, 200]}"
    end

    def build_openai_body(model:, system_prompt:, entries:, tools:, stream:, max_tokens:, reasoning_effort:)
      messages = [{ "role" => "system", "content" => system_prompt }]
      entries.each do |e|
        if e["type"] == "message"
          role = e["role"]
          blocks = e["content"].is_a?(Array) ? e["content"] : []
          if role == "user"
            text = blocks.select { |b| b["type"] == "text" }.map { |b| b["text"].to_s }.join
            messages << { "role" => "user", "content" => text }
          elsif role == "assistant"
            text = blocks.select { |b| b["type"] == "text" }.map { |b| b["text"].to_s }.join
            tcs = blocks.select { |b| b["type"] == "tool_use" }.map do |b|
              {
                "id" => b["id"],
                "type" => "function",
                "function" => {
                  "name" => b["name"],
                  "arguments" => JSON.generate(b["input"] || {})
                }
              }
            end
            msg = { "role" => "assistant", "content" => text.empty? && !tcs.empty? ? nil : text }
            msg["tool_calls"] = tcs unless tcs.empty?
            messages << msg
          end
        elsif e["type"] == "tool_result"
          content = e["content"].to_s
          content = "Error: #{content}" if e["is_error"]
          messages << {
            "role" => "tool",
            "tool_call_id" => e["call_id"],
            "content" => content
          }
        end
      end

      body = {
        "model" => model,
        "stream" => stream,
        "max_completion_tokens" => max_tokens,
        "messages" => messages
      }
      body["stream_options"] = { "include_usage" => true } if stream
      body["reasoning_effort"] = reasoning_effort unless reasoning_effort.nil?
      unless tools.empty?
        body["tools"] = tools.map do |t|
          {
            "type" => "function",
            "function" => {
              "name" => t.name,
              "description" => t.description,
              "parameters" => t.input_schema
            }
          }
        end
      end
      body
    end

    def build_anthropic_body(model:, system_prompt:, entries:, tools:, stream:, max_tokens:)
      raw_msgs = []
      entries.each do |e|
        if e["type"] == "message"
          role = e["role"]
          blocks = e["content"].is_a?(Array) ? e["content"] : []
          out_blocks = []
          blocks.each do |b|
            case b["type"]
            when "text"
              out_blocks << { "type" => "text", "text" => b["text"].to_s } unless b["text"].to_s.empty?
            when "tool_use"
              out_blocks << {
                "type" => "tool_use",
                "id" => b["id"],
                "name" => b["name"],
                "input" => b["input"] || {}
              }
            end
          end
          next if out_blocks.empty?

          raw_msgs << { "role" => role, "content" => out_blocks }
        elsif e["type"] == "tool_result"
          blk = {
            "type" => "tool_result",
            "tool_use_id" => e["call_id"],
            "content" => e["content"].to_s,
            "is_error" => !!e["is_error"]
          }
          raw_msgs << { "role" => "user", "content" => [blk] }
        end
      end

      # Merge consecutive same-role messages; tool_result blocks precede text blocks
      merged = []
      raw_msgs.each do |m|
        if !merged.empty? && merged.last["role"] == m["role"]
          combined = merged.last["content"] + m["content"]
          if m["role"] == "user"
            tr, other = combined.partition { |b| b["type"] == "tool_result" }
            merged.last["content"] = tr + other
          else
            merged.last["content"] = combined
          end
        else
          merged << m
        end
      end

      body = {
        "model" => model,
        "max_tokens" => max_tokens,
        "system" => system_prompt,
        "messages" => merged,
        "stream" => stream
      }
      unless tools.empty?
        body["tools"] = tools.map do |t|
          {
            "name" => t.name,
            "description" => t.description,
            "input_schema" => t.input_schema
          }
        end
      end
      body
    end

    def stream_openai(base_url:, api_key:, model:, system_prompt:, entries:, tools:, reasoning_effort:, idle_timeout:)
      uri = URI.parse("#{base_url}/chat/completions")
      body = build_openai_body(model: model, system_prompt: system_prompt, entries: entries,
                               tools: tools, stream: true, max_tokens: 32_000,
                               reasoning_effort: reasoning_effort)
      headers = {
        "Authorization" => "Bearer #{api_key}",
        "Content-Type" => "application/json",
        "Accept" => "text/event-stream"
      }

      http = build_http(uri, idle_timeout)
      req = Net::HTTP::Post.new(uri.request_uri, headers)
      req.body = JSON.generate(body)

      finish_reason = nil
      usage = nil
      tool_ids = {}
      done_emitted = false

      http.start do |conn|
        conn.request(req) do |res|
          unless res.is_a?(Net::HTTPSuccess)
            raise ProviderError, extract_error_message(res.code, res.body)
          end

          buf = +""
          res.read_body do |chunk|
            buf << chunk.force_encoding("UTF-8")
            while (nl = buf.index("\n"))
              line = buf.slice!(0, nl + 1).chomp
              line = line.chomp("\r")
              next if line.empty? || line.start_with?(":")
              next unless line.start_with?("data:")

              data = line[5..].lstrip
              if data == "[DONE]"
                yield [:stop, finish_reason || "end_turn", usage]
                done_emitted = true
                next
              end

              obj = begin
                JSON.parse(data)
              rescue JSON::ParserError
                next
              end

              if obj["error"].is_a?(Hash)
                raise ProviderError, (obj["error"]["message"] || obj["error"].to_s)
              end

              if obj["usage"].is_a?(Hash)
                u = obj["usage"]
                cached = u.dig("prompt_tokens_details", "cached_tokens").to_i
                usage = {
                  "in" => u["prompt_tokens"].to_i,
                  "out" => u["completion_tokens"].to_i,
                  "cache_read" => cached
                }
              end

              choice = obj["choices"].is_a?(Array) ? obj["choices"][0] : nil
              next unless choice.is_a?(Hash)

              delta = choice["delta"]
              if delta.is_a?(Hash)
                if delta["content"].is_a?(String) && !delta["content"].empty?
                  yield [:text, delta["content"]]
                end
                if delta["tool_calls"].is_a?(Array)
                  delta["tool_calls"].each do |tc|
                    idx = tc["index"].to_i
                    if tc["id"] && !tc["id"].empty?
                      tool_ids[idx] = tc["id"]
                      name = tc.dig("function", "name").to_s
                      yield [:tool_start, tc["id"], name]
                    end
                    args_chunk = tc.dig("function", "arguments")
                    if args_chunk.is_a?(String) && !args_chunk.empty?
                      cid = tool_ids[idx]
                      yield [:tool_delta, cid, args_chunk] if cid
                    end
                  end
                end
              end

              if choice["finish_reason"]
                finish_reason = case choice["finish_reason"]
                                when "stop" then "end_turn"
                                when "tool_calls" then "tool_use"
                                when "length" then "max_tokens"
                                else "end_turn"
                                end
              end
            end
          end
        end
      end

      yield [:stop, finish_reason || "end_turn", usage] unless done_emitted
    rescue Net::ReadTimeout, Net::OpenTimeout
      raise ProviderError, "no data from openai for #{idle_timeout}s"
    rescue SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError => e
      raise ProviderError, e.message
    end

    def stream_anthropic(base_url:, api_key:, model:, system_prompt:, entries:, tools:, idle_timeout:)
      uri = URI.parse("#{base_url}/v1/messages")
      body = build_anthropic_body(model: model, system_prompt: system_prompt, entries: entries,
                                  tools: tools, stream: true, max_tokens: 32_000)
      headers = {
        "x-api-key" => api_key,
        "anthropic-version" => "2023-06-01",
        "Content-Type" => "application/json",
        "Accept" => "text/event-stream"
      }

      http = build_http(uri, idle_timeout)
      req = Net::HTTP::Post.new(uri.request_uri, headers)
      req.body = JSON.generate(body)

      stop_reason = nil
      usage = { "in" => 0, "out" => 0, "cache_read" => 0 }
      has_usage = false
      block_tool_ids = {}
      done_emitted = false
      current_event = nil

      http.start do |conn|
        conn.request(req) do |res|
          unless res.is_a?(Net::HTTPSuccess)
            raise ProviderError, extract_error_message(res.code, res.body)
          end

          buf = +""
          res.read_body do |chunk|
            buf << chunk.force_encoding("UTF-8")
            while (nl = buf.index("\n"))
              line = buf.slice!(0, nl + 1).chomp
              line = line.chomp("\r")
              if line.empty?
                current_event = nil
                next
              end
              next if line.start_with?(":")

              if line.start_with?("event:")
                current_event = line[6..].strip
                next
              end
              next unless line.start_with?("data:")

              data = line[5..].lstrip
              obj = begin
                JSON.parse(data)
              rescue JSON::ParserError
                next
              end

              ev = current_event || obj["type"]
              case ev
              when "message_start"
                u = obj.dig("message", "usage")
                if u.is_a?(Hash)
                  usage["in"] = u["input_tokens"].to_i
                  usage["cache_read"] = u["cache_read_input_tokens"].to_i
                  has_usage = true
                end
              when "content_block_start"
                cb = obj["content_block"]
                if cb.is_a?(Hash) && cb["type"] == "tool_use"
                  idx = obj["index"].to_i
                  block_tool_ids[idx] = cb["id"]
                  yield [:tool_start, cb["id"], cb["name"].to_s]
                end
              when "content_block_delta"
                d = obj["delta"]
                next unless d.is_a?(Hash)

                case d["type"]
                when "text_delta"
                  yield [:text, d["text"]] if d["text"].is_a?(String) && !d["text"].empty?
                when "input_json_delta"
                  cid = block_tool_ids[obj["index"].to_i]
                  yield [:tool_delta, cid, d["partial_json"]] if cid && d["partial_json"].is_a?(String)
                end
              when "message_delta"
                d = obj["delta"]
                stop_reason = d["stop_reason"] if d.is_a?(Hash) && d["stop_reason"]
                u = obj["usage"]
                if u.is_a?(Hash) && !u["output_tokens"].nil?
                  usage["out"] = u["output_tokens"].to_i
                  has_usage = true
                end
              when "message_stop"
                yield [:stop, stop_reason || "end_turn", has_usage ? usage : nil]
                done_emitted = true
              when "error"
                msg = obj.dig("error", "message") || obj.to_s
                raise ProviderError, msg
              end
            end
          end
        end
      end

      yield [:stop, stop_reason || "end_turn", has_usage ? usage : nil] unless done_emitted
    rescue Net::ReadTimeout, Net::OpenTimeout
      raise ProviderError, "no data from anthropic for #{idle_timeout}s"
    rescue SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError => e
      raise ProviderError, e.message
    end
  end
end
