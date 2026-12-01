# frozen_string_literal: true

module TinyAgent
  module Tasks
    STATUS_MARKS = {
      "done" => "x",
      "in_progress" => "~",
      "skipped" => "-",
      "pending" => " "
    }.freeze

    VALID_STATUSES = STATUS_MARKS.keys.freeze

    module_function

    def session_dir(session)
      session.path.sub(/\.jsonl\z/, "")
    end

    def active_path(session)
      dir = session_dir(session)
      return nil unless Dir.exist?(dir)

      Dir.glob(File.join(dir, "tasks-*.json")).sort.last
    end

    def create(session, title, items)
      session.ensure_persisted!
      dir = session_dir(session)
      FileUtils.mkdir_p(dir)
      File.chmod(0o700, dir)

      prior = active_path(session)
      if prior
        archive_dir = File.join(dir, "archive")
        FileUtils.mkdir_p(archive_dir)
        FileUtils.mv(prior, File.join(archive_dir, File.basename(prior)))
      end

      now = Util.now_iso
      id = Util.uuid
      item_list = Array(items).each_with_index.map do |it, idx|
        text = it.is_a?(Hash) ? (it["text"] || it[:text]).to_s : it.to_s
        status = it.is_a?(Hash) && VALID_STATUSES.include?(it["status"]) ? it["status"] : "pending"
        { "id" => "t#{idx + 1}", "status" => status, "text" => text }
      end

      doc = {
        "id" => id,
        "session_id" => session.id,
        "created_at" => now,
        "updated_at" => now,
        "title" => title.to_s,
        "items" => item_list
      }

      path = File.join(dir, "tasks-#{id}.json")
      File.write(path, JSON.pretty_generate(doc) + "\n")
      File.chmod(0o600, path)
      format_markdown(doc)
    end

    def update(session, item_id, status: nil, text: nil)
      path = active_path(session)
      return [nil, "no active task list"] unless path

      doc = JSON.parse(File.read(path, encoding: "UTF-8"))
      item = doc["items"].find { |i| i["id"] == item_id.to_s }
      return [nil, "unknown task item: #{item_id}"] unless item

      if status
        unless VALID_STATUSES.include?(status.to_s)
          return [nil, "invalid status: #{status} (expected: #{VALID_STATUSES.join(', ')})"]
        end
        item["status"] = status.to_s
      end
      item["text"] = text.to_s if text

      doc["updated_at"] = Util.now_iso
      File.write(path, JSON.pretty_generate(doc) + "\n")
      [format_markdown(doc), nil]
    end

    def list_markdown(session)
      path = active_path(session)
      return "no active task list" unless path

      doc = JSON.parse(File.read(path, encoding: "UTF-8"))
      format_markdown(doc)
    end

    def get_active_json(session)
      path = active_path(session)
      return "null" unless path

      File.read(path, encoding: "UTF-8").strip
    end

    def format_markdown(doc)
      items = doc["items"] || []
      return "no active task list" if items.empty?

      items.map do |it|
        mark = STATUS_MARKS.fetch(it["status"], " ")
        "- [#{mark}] #{it['id']} #{it['text']}"
      end.join("\n")
    end
  end
end
