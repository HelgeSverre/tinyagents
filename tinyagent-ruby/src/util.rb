# frozen_string_literal: true

require "json"
require "securerandom"
require "fileutils"
require "time"

module TinyAgent
  class UsageError < StandardError; end
  class ProviderError < StandardError; end
  class CancelledError < StandardError; end

  module Util
    CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

    module_function

    def ulid
      now = Time.now.utc
      ms = now.to_i * 1000 + (now.nsec / 1_000_000)
      rand_int = SecureRandom.random_bytes(10).bytes.reduce(0) { |acc, b| (acc << 8) | b }
      val = (ms << 80) | rand_int
      out = String.new(capacity: 26)
      25.downto(0) do |i|
        out << CROCKFORD[(val >> (i * 5)) & 31]
      end
      out
    end

    def uuid
      SecureRandom.uuid
    end

    def now_iso
      Time.now.utc.strftime("%Y-%m-%dT%H:%M:%S.%3NZ")
    end

    def format_tokens(n)
      n = n.to_i
      return n.to_s if n < 1000

      if n < 1_000_000
        tenths = (n + 50) / 100
        return "1M" if tenths >= 10_000

        whole, frac = tenths.divmod(10)
        frac.zero? ? "#{whole}k" : "#{whole}.#{frac}k"
      else
        tenths = (n + 50_000) / 100_000
        whole, frac = tenths.divmod(10)
        frac.zero? ? "#{whole}M" : "#{whole}.#{frac}M"
      end
    end

    def shorten_home(path, home = nil)
      home ||= (ENV["HOME"] && !ENV["HOME"].empty?) ? ENV["HOME"] : Dir.home
      return "~" if path == home
      return "~#{path[home.length..]}" if path.start_with?("#{home}/")

      path
    end

    def git_branch(cwd)
      out = IO.popen(["git", "-C", cwd, "rev-parse", "--abbrev-ref", "HEAD"], in: File::NULL, err: File::NULL, &:read)
      return nil unless $?.success?

      branch = out.strip
      branch.empty? ? nil : branch
    rescue StandardError
      nil
    end

    def count_lines(str)
      return 0 if str.nil? || str.empty?

      n = str.count("\n")
      str.end_with?("\n") ? n : n + 1
    end

    def truncate_summary(str, max_len = 80)
      s = str.to_s.gsub(/\r\n|\r|\n/, " ")
      return s if s.length <= max_len

      "#{s[0, max_len - 1]}…"
    end

    def first_line_truncated(str, max_len = 80)
      first = str.to_s.split(/\r?\n/, 2).first.to_s
      return first if first.length <= max_len

      "#{first[0, max_len - 1]}…"
    end

    def char_width(cp)
      return 0 if (cp >= 0x0300 && cp <= 0x036F) ||
                  (cp >= 0x200B && cp <= 0x200F) ||
                  (cp >= 0xFE00 && cp <= 0xFE0F)

      if (cp >= 0x1100 && cp <= 0x115F) ||
         (cp >= 0x2E80 && cp <= 0x303E) ||
         (cp >= 0x3041 && cp <= 0x33FF) ||
         (cp >= 0x3400 && cp <= 0x4DBF) ||
         (cp >= 0x4E00 && cp <= 0x9FFF) ||
         (cp >= 0xA000 && cp <= 0xA4CF) ||
         (cp >= 0xAC00 && cp <= 0xD7A3) ||
         (cp >= 0xF900 && cp <= 0xFAFF) ||
         (cp >= 0xFE30 && cp <= 0xFE4F) ||
         (cp >= 0xFF00 && cp <= 0xFF60) ||
         (cp >= 0xFFE0 && cp <= 0xFFE6) ||
         (cp >= 0x1F300 && cp <= 0x1F64F) ||
         (cp >= 0x1F900 && cp <= 0x1F9FF) ||
         (cp >= 0x20000 && cp <= 0x3FFFD)
        return 2
      end

      1
    end

    def slice_width(chars, from_idx, to_idx)
      w = 0
      i = from_idx
      while i < to_idx
        w += char_width(chars[i].ord)
        i += 1
      end
      w
    end
  end
end
