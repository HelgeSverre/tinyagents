# frozen_string_literal: true

module TinyAgent
  class Config
    VALID_AGENTS = %w[explorer planner coder].freeze
    VALID_PROVIDERS = %w[openai anthropic].freeze

    DEFAULT_MODELS = {
      "openai" => {
        "explorer" => "gpt-6-luna",
        "planner" => "gpt-6-luna",
        "coder" => "gpt-6-luna"
      },
      "anthropic" => {
        "explorer" => "claude-haiku-5-5",
        "planner" => "claude-opus-5-5",
        "coder" => "claude-opus-5-5"
      }
    }.freeze

    attr_reader :home_dir, :state_dir, :sessions_dir, :default_agent,
                :context_window, :safe_buffer_ratio, :idle_timeout,
                :openai_base_url, :anthropic_base_url, :reasoning_effort,
                :providers, :models

    def initialize
      @home_dir = env_nonempty("HOME") || Dir.home
      @state_dir = File.join(@home_dir, ".tinyagent")
      @sessions_dir = File.join(@state_dir, "sessions")

      toml = load_toml(File.join(@state_dir, "config.toml"))

      @default_agent = toml["default_agent"] || "coder"
      @context_window = (env_nonempty("TINYAGENT_CONTEXT_WINDOW") || toml["context_window"] || 1_000_000).to_i
      @context_window = 1_000_000 if @context_window <= 0
      @safe_buffer_ratio = (toml["safe_buffer_ratio"] || 0.30).to_f
      @idle_timeout = (env_nonempty("TINYAGENT_IDLE_TIMEOUT") || toml["idle_timeout"] || 120).to_i
      @idle_timeout = 120 if @idle_timeout <= 0

      @openai_base_url = strip_one_slash(env_nonempty("OPENAI_BASE_URL") || "https://api.openai.com/v1")
      @anthropic_base_url = strip_one_slash(env_nonempty("ANTHROPIC_BASE_URL") || "https://api.anthropic.com")

      @reasoning_effort = if ENV.key?("OPENAI_REASONING_EFFORT")
                            ENV["OPENAI_REASONING_EFFORT"].empty? ? nil : ENV["OPENAI_REASONING_EFFORT"]
                          else
                            "none"
                          end

      @providers = {}
      @models = {}
      resolve_agents!(toml)
    end

    def provider_for(agent)
      @providers.fetch(agent)
    end

    def model_for(agent)
      @models.fetch(agent)
    end

    def api_key_for(provider)
      case provider
      when "openai" then env_nonempty("OPENAI_API_KEY")
      when "anthropic" then env_nonempty("ANTHROPIC_API_KEY")
      end
    end

    def key_var_for(provider)
      case provider
      when "openai" then "OPENAI_API_KEY"
      when "anthropic" then "ANTHROPIC_API_KEY"
      end
    end

    def base_url_for(provider)
      case provider
      when "openai" then @openai_base_url
      when "anthropic" then @anthropic_base_url
      end
    end

    def check_keys!
      needed = @providers.values.uniq
      needed.each do |prov|
        key = api_key_for(prov)
        if key.nil?
          var = key_var_for(prov)
          raise UsageError, "missing API key: set #{var}"
        end
      end
    end

    def ensure_dirs!
      unless Dir.exist?(@state_dir)
        FileUtils.mkdir_p(@state_dir)
        File.chmod(0o700, @state_dir)
      end
      unless Dir.exist?(@sessions_dir)
        FileUtils.mkdir_p(@sessions_dir)
        File.chmod(0o700, @sessions_dir)
      end
    end

    private

    def env_nonempty(name)
      v = ENV[name]
      (v && !v.empty?) ? v : nil
    end

    def strip_one_slash(url)
      url.end_with?("/") ? url[0...-1] : url
    end

    def resolve_agents!(toml)
      global_prov = env_nonempty("TINYAGENT_PROVIDER")
      if global_prov && !VALID_PROVIDERS.include?(global_prov)
        raise UsageError, "unknown provider in TINYAGENT_PROVIDER: #{global_prov.inspect}"
      end

      global_model = env_nonempty("TINYAGENT_MODEL")

      VALID_AGENTS.each do |agent|
        up = agent.upcase
        var_prov = "TINYAGENT_#{up}_PROVIDER"
        agent_prov = env_nonempty(var_prov)
        if agent_prov && !VALID_PROVIDERS.include?(agent_prov)
          raise UsageError, "unknown provider in #{var_prov}: #{agent_prov.inspect}"
        end

        prov = agent_prov || global_prov || toml["#{agent}_provider"] || toml["provider"] || "openai"
        unless VALID_PROVIDERS.include?(prov)
          raise UsageError, "unknown provider for #{agent}: #{prov.inspect}"
        end

        model = env_nonempty("TINYAGENT_#{up}_MODEL") ||
                global_model ||
                toml["#{agent}_model"] ||
                toml["model"] ||
                DEFAULT_MODELS.fetch(prov).fetch(agent)

        @providers[agent] = prov
        @models[agent] = model
      end
    end

    def load_toml(path)
      return {} unless File.file?(path)

      data = {}
      File.readlines(path, encoding: "UTF-8").each do |line|
        line = line.sub(/#.*\z/, "").strip
        next if line.empty? || line.start_with?("[")

        k, v = line.split("=", 2)
        next unless k && v

        k = k.strip
        v = v.strip
        if (v.start_with?('"') && v.end_with?('"')) || (v.start_with?("'") && v.end_with?("'"))
          v = v[1...-1]
        end
        data[k] = v unless v.empty?
      end
      data
    rescue StandardError
      {}
    end
  end
end
