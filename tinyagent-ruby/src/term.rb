# frozen_string_literal: true

require "io/console"
require "io/wait"

module TinyAgent
  module Style
    AGENT_SGR = {
      "coder" => "1;36",
      "planner" => "1;33",
      "explorer" => "1;35"
    }.freeze

    module_function

    def color?
      $stdout.tty? && (ENV["NO_COLOR"].nil? || ENV["NO_COLOR"].empty?)
    end

    def wrap(sgr, text)
      color? ? "\e[#{sgr}m#{text}\e[0m" : text
    end

    def status_line(cwd:, agent:, model:, used:, budget:)
      line = "#{Util.shorten_home(cwd)} · #{agent} · #{model} · #{Util.format_tokens(used)}/#{Util.format_tokens(budget)}"
      wrap("90", line)
    end

    def prompt_str
      wrap("1", "> ")
    end

    def agent_prefix(agent)
      sgr = AGENT_SGR.fetch(agent, "1;36")
      "#{wrap(sgr, "[#{agent}]")} "
    end

    def tool_call(name, arg_summary)
      "  #{wrap('33', "⊙ #{name}(#{arg_summary})")}"
    end

    def tool_result(summary, is_err = false)
      sgr = (is_err && summary.start_with?("error: ")) ? "31" : "90"
      "    #{wrap(sgr, "→ #{summary}")}"
    end

    def delegate_start(target_agent, brief)
      short = Util.truncate_summary(brief, 60)
      "  #{wrap('35', "∘ delegate(#{target_agent}, \"#{short}\")")}"
    end

    def delegate_end(text)
      "  #{wrap('35', "∘ delegate → #{text}")}"
    end

    def error_line(msg)
      wrap("31", "error: #{msg}")
    end

    def cancelled_line
      wrap("33", "[cancelled]")
    end
  end

  class Term
    attr_reader :interactive

    def initialize
      @interactive = $stdin.tty? && $stdout.tty?
      @saved_stty = nil
      @in_raw = false
      if @interactive
        @saved_stty = IO.popen(["stty", "-g"], in: $stdin, err: File::NULL, &:read).strip
        @saved_stty = nil if @saved_stty.empty?
      end
    end

    def enter_raw!
      return unless @interactive
      return if @in_raw

      system("stty", "-icanon", "-echo", "-isig", "-iexten", "-ixon", "-icrnl", "-brkint",
             "opost", "min", "1", "time", "0", in: $stdin, out: File::NULL, err: File::NULL)
      $stdout.write("\e[?2004h")
      $stdout.flush
      @in_raw = true
    end

    def enter_cooked_for_turn!
      return unless @interactive

      $stdout.write("\e[?2004l")
      $stdout.flush
      if @saved_stty
        system("stty", @saved_stty, "-echoctl", in: $stdin, out: File::NULL, err: File::NULL)
      else
        system("stty", "sane", "-echoctl", in: $stdin, out: File::NULL, err: File::NULL)
      end
      @in_raw = false
    end

    def restore!
      return unless @interactive

      $stdout.write("\e[?2004l") if @in_raw
      $stdout.flush
      if @saved_stty
        system("stty", @saved_stty, in: $stdin, out: File::NULL, err: File::NULL)
      end
      @in_raw = false
    end

    def cols
      if $stdout.tty?
        _, c = $stdout.winsize
        return c if c && c > 0
      elsif $stdin.tty?
        _, c = $stdin.winsize
        return c if c && c > 0
      end
      80
    rescue StandardError
      80
    end
  end

  class LineEditor
    def initialize(term, &status_line_proc)
      @term = term
      @status_line_proc = status_line_proc
      @history = []
    end

    def add_history(line)
      return if line.empty?
      return if @history.last == line

      @history << line
    end

    # Returns String line, or nil on EOF (Ctrl-D on empty buffer)
    def readline
      @term.enter_raw!
      @buf = []
      @pos = 0
      @hist_idx = nil
      @draft = nil

      redraw

      loop do
        b = read_byte
        return nil if b.nil?

        case b
        when 0x0D, 0x0A # Enter
          full = @buf.join
          $stdout.write("\r#{Style.prompt_str}#{full}\e[0K\r\n")
          $stdout.flush
          trimmed = full.gsub(/\A +| +\z/, "")
          add_history(trimmed) unless trimmed.empty?
          return trimmed

        when 0x03 # Ctrl-C
          full = @buf.join
          $stdout.write("\r#{Style.prompt_str}#{full}^C\e[0K\r\n")
          $stdout.flush
          @buf = []
          @pos = 0
          @hist_idx = nil
          @draft = nil
          redraw

        when 0x04 # Ctrl-D
          if @buf.empty?
            $stdout.write("\r\n")
            $stdout.flush
            return nil
          else
            @buf.delete_at(@pos) if @pos < @buf.length
            redraw
          end

        when 0x7F, 0x08 # Backspace / Ctrl-H
          if @pos > 0
            @pos -= 1
            @buf.delete_at(@pos)
            redraw
          end

        when 0x01 # Ctrl-A
          @pos = 0
          redraw

        when 0x05 # Ctrl-E
          @pos = @buf.length
          redraw

        when 0x02 # Ctrl-B
          @pos -= 1 if @pos > 0
          redraw

        when 0x06 # Ctrl-F
          @pos += 1 if @pos < @buf.length
          redraw

        when 0x0B # Ctrl-K
          @buf = @buf[0...@pos]
          redraw

        when 0x15 # Ctrl-U
          @buf = @buf[@pos..] || []
          @pos = 0
          redraw

        when 0x17 # Ctrl-W
          delete_prev_word
          redraw

        when 0x10 # Ctrl-P
          history_prev
          redraw

        when 0x0E # Ctrl-N
          history_next
          redraw

        when 0x0C # Ctrl-L
          $stdout.write("\e[H\e[2J")
          $stdout.puts(@status_line_proc.call) if @status_line_proc
          redraw

        when 0x09 # Tab -> ignored
          next

        when 0x1B # ESC
          handle_escape

        else
          if b >= 0x20 && b < 0x7F
            @buf.insert(@pos, b.chr(Encoding::UTF_8))
            @pos += 1
            redraw
          elsif b >= 0xC0
            ch = read_utf8_char(b)
            if ch
              @buf.insert(@pos, ch)
              @pos += 1
              redraw
            end
          end
        end
      end
    end

    private

    def read_byte
      $stdin.getbyte
    rescue IOError, Errno::EIO
      nil
    end

    def read_utf8_char(first_byte)
      len = if (first_byte & 0xE0) == 0xC0
              2
            elsif (first_byte & 0xF0) == 0xE0
              3
            elsif (first_byte & 0xF8) == 0xF0
              4
            else
              return nil
            end

      bytes = [first_byte]
      (len - 1).times do
        nb = read_byte
        return nil if nb.nil?

        bytes << nb
      end
      str = bytes.pack("C*").force_encoding(Encoding::UTF_8)
      return nil unless str.valid_encoding?

      cp = str.ord
      return nil if cp < 0x20 || cp == 0x7F

      str
    end

    def handle_escape
      return unless $stdin.wait_readable(0.05)

      b2 = read_byte
      return if b2.nil?

      case b2
      when 0x5B # '[' CSI
        seq = +""
        loop do
          nb = read_byte
          return if nb.nil?

          seq << nb.chr
          break if nb >= 0x40 && nb <= 0x7E
          break if seq.length > 32
        end
        handle_csi(seq)
      when 0x4F # 'O' SS3
        b3 = read_byte
        return if b3.nil?

        case b3.chr
        when "D" then (@pos -= 1 if @pos > 0); redraw
        when "C" then (@pos += 1 if @pos < @buf.length); redraw
        when "A" then history_prev; redraw
        when "B" then history_next; redraw
        when "H" then @pos = 0; redraw
        when "F" then @pos = @buf.length; redraw
        end
      when 0x62 # 'b'
        move_prev_word
        redraw
      when 0x66 # 'f'
        move_next_word
        redraw
      end
    end

    def handle_csi(seq)
      case seq
      when "D" then (@pos -= 1 if @pos > 0); redraw
      when "C" then (@pos += 1 if @pos < @buf.length); redraw
      when "A" then history_prev; redraw
      when "B" then history_next; redraw
      when "H", "1~", "7~" then @pos = 0; redraw
      when "F", "4~", "8~" then @pos = @buf.length; redraw
      when "3~"
        @buf.delete_at(@pos) if @pos < @buf.length
        redraw
      when "1;5D"
        move_prev_word
        redraw
      when "1;5C"
        move_next_word
        redraw
      when "200~"
        read_bracketed_paste
        redraw
      end
    end

    def read_bracketed_paste
      raw = +"".b
      end_seq = "\e[201~".b
      loop do
        b = read_byte
        break if b.nil?

        raw << b.chr
        if raw.end_with?(end_seq)
          raw = raw.byteslice(0, raw.bytesize - end_seq.bytesize)
          break
        end
      end
      text = raw.force_encoding(Encoding::UTF_8).scrub
      text.each_char do |ch|
        cp = ch.ord
        if ch == "\r" || ch == "\n" || ch == "\t"
          @buf.insert(@pos, " ")
          @pos += 1
        elsif cp >= 0x20 && cp != 0x7F
          @buf.insert(@pos, ch)
          @pos += 1
        end
      end
    end

    def move_prev_word
      @pos -= 1 while @pos > 0 && @buf[@pos - 1] == " "
      @pos -= 1 while @pos > 0 && @buf[@pos - 1] != " "
    end

    def move_next_word
      @pos += 1 while @pos < @buf.length && @buf[@pos] == " "
      @pos += 1 while @pos < @buf.length && @buf[@pos] != " "
    end

    def delete_prev_word
      old = @pos
      @pos -= 1 while @pos > 0 && @buf[@pos - 1] == " "
      @pos -= 1 while @pos > 0 && @buf[@pos - 1] != " "
      @buf.slice!(@pos, old - @pos) if old > @pos
    end

    def history_prev
      return if @history.empty?

      if @hist_idx.nil?
        @draft = @buf.dup
        @hist_idx = @history.length - 1
      elsif @hist_idx > 0
        @hist_idx -= 1
      else
        return
      end
      @buf = @history[@hist_idx].chars
      @pos = @buf.length
    end

    def history_next
      return if @hist_idx.nil?

      if @hist_idx < @history.length - 1
        @hist_idx += 1
        @buf = @history[@hist_idx].chars
      else
        @hist_idx = nil
        @buf = (@draft || []).dup
        @draft = nil
      end
      @pos = @buf.length
    end

    def redraw
      cols = @term.cols
      p_width = 2
      start = 0
      start += 1 while start < @pos && p_width + Util.slice_width(@buf, start, @pos) >= cols
      end_i = @buf.length
      end_i -= 1 while end_i > start && p_width + Util.slice_width(@buf, start, end_i) > cols
      visible = @buf[start...end_i].join
      cursor_col = p_width + Util.slice_width(@buf, start, @pos)
      $stdout.write("\r#{Style.prompt_str}#{visible}\e[0K\e[#{cursor_col + 1}G")
      $stdout.flush
    end
  end
end
