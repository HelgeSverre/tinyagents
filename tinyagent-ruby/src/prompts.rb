# frozen_string_literal: true

module TinyAgent
  module Prompts
    module_function

    def template_for(agent)
      if defined?(TinyAgent::EMBEDDED_PROMPTS) && TinyAgent::EMBEDDED_PROMPTS.key?(agent)
        TinyAgent::EMBEDDED_PROMPTS.fetch(agent)
      else
        path = File.expand_path("../prompts/#{agent}.md", __dir__)
        File.read(path, encoding: "UTF-8")
      end
    end

    def render(agent, tools:, pwd:, git_branch:, model:, task_md:, history_manifest:)
      tpl = template_for(agent)
      tools_str = tools.map { |t| "- `#{t.name}`: #{t.description}" }.join("\n")
      branch_str = git_branch || "no git branch"
      task_str = (task_md && !task_md.empty?) ? task_md : "none"
      date_str = Time.now.utc.strftime("%Y-%m-%d")

      rendered = tpl
                 .gsub("{{pwd}}", pwd.to_s)
                 .gsub("{{git_branch}}", branch_str)
                 .gsub("{{date}}", date_str)
                 .gsub("{{model}}", model.to_s)
                 .gsub("{{tools}}", tools_str)
                 .gsub("{{task}}", task_str)
                 .gsub("{{observations}}", "")

      if history_manifest && !history_manifest.empty?
        "#{rendered}\n\n#{history_manifest}"
      else
        rendered
      end
    end
  end
end
