# frozen_string_literal: true

module SmarterCSV
  # Reads the lines of the input, and can read some lines ahead without losing them.
  #
  # When a line ends with a doubled quote inside a quoted field, e.g. `1,"say ""hi""`, there are two possibilities:
  #   - valid CSV: the doubled quote is a quote character, and the field continues on the next line.
  #   - malformed CSV: the last quote was meant to close the field.
  # The parsers report such a line. #field_continues? then checks if the following lines complete the row as valid CSV.
  # With headers: { only: }, the same check is used for a quoted field that is still open after the last wanted column.
  # Lines which were read ahead are returned by #gets afterwards.
  class LineLookahead
    MAX_LINES = 1_000

    # end_offset: number of bytes read ahead so far, including this line
    # states:     result of #state_after for each interpretation of backslashes
    PendingLine = Struct.new(:line, :end_offset, :states)

    def initialize(io, options)
      @io = io
      @row_sep = options[:row_sep]
      @quote_char = options[:quote_char].b
      @quote_byte = @quote_char.getbyte(0)
      @col_sep = options[:col_sep].b
      @field_size_limit = options[:field_size_limit]
      @strip_whitespace = options[:strip_whitespace]
      # :auto accepts both interpretations of a backslash before a quote, see Parser#parse_with_auto_fallback
      @backslash_modes = { backslash: [true], double_quotes: [false] }.fetch(options[:quote_escaping], [true, false])
      @pending = []
      @open_lines = { true => 0, false => 0 } # number of pending lines which are known to leave the field open
      @end_offset = 0
      @start_offset = 0
    end

    def gets(row_sep = @row_sep)
      return @io.gets(row_sep) if @pending.empty?

      pending_line = @pending.shift
      @start_offset = pending_line.end_offset
      @open_lines.transform_values! { |count| count > 0 ? count - 1 : 0 }
      pending_line.line
    end

    def eof?
      @pending.empty? && @io.eof?
    end

    # line: the row so far, which may end inside a quoted field
    def field_continues?(line)
      @backslash_modes.any? { |backslash_escapes| closed_ahead?(line.bytesize, backslash_escapes) }
    end

    private

    def closed_ahead?(bytes_so_far, backslash_escapes)
      # Pending lines which are known to leave the field open are not checked again.
      index = @open_lines[backslash_escapes]
      while index < MAX_LINES
        return false if index == @pending.size && !read_ahead

        pending_line = @pending[index]
        return false if @field_size_limit && bytes_so_far + pending_line.end_offset - @start_offset > @field_size_limit

        state = (pending_line.states[backslash_escapes] ||= state_after(pending_line.line, backslash_escapes))
        return state == :closed unless state == :open

        index += 1
        @open_lines[backslash_escapes] = index
      end
      false
    end

    def read_ahead
      line = @io.gets(@row_sep)
      return false if line.nil?

      @end_offset += line.bytesize
      @pending << PendingLine.new(line, @end_offset, {})
      true
    end

    # Checks a line that starts inside a quoted field, up to the end of the line:
    #   :closed    - all quoted fields are closed, the row ends here
    #   :open      - the line ends inside a quoted field
    #   :misplaced - there is a quote which is not allowed in valid CSV
    def state_after(line, backslash_escapes)
      bytes = line.chomp(@row_sep).b # binary copy: only for comparing bytes, the line itself is not changed
      position = 0
      loop do
        closing_quote = find_closing_quote(bytes, position, backslash_escapes)
        return :open if closing_quote.nil?

        rest = closing_quote + 1
        return :closed if rest == bytes.bytesize
        return :misplaced unless bytes.byteslice(rest, @col_sep.bytesize) == @col_sep

        opening_quote = bytes.index(@quote_char, rest)
        return :closed if opening_quote.nil?
        return :misplaced unless field_start?(bytes, opening_quote)

        position = opening_quote + 1
      end
    end

    # Finds the first quote which is neither doubled nor escaped.
    def find_closing_quote(bytes, position, backslash_escapes)
      while (position = bytes.index(@quote_char, position))
        if backslash_escapes && escaped?(bytes, position)
          position += 1
        elsif bytes.getbyte(position + 1) == @quote_byte
          position += 2
        else
          return position
        end
      end
    end

    # true if there is a column separator before the position; with strip_whitespace, spaces and tabs in between are allowed
    def field_start?(bytes, position)
      loop do
        return true if bytes.byteslice(position - @col_sep.bytesize, @col_sep.bytesize) == @col_sep
        return false unless @strip_whitespace && [0x20, 0x09].include?(bytes.getbyte(position - 1))

        position -= 1
      end
    end

    def escaped?(bytes, position)
      first = position
      first -= 1 while first > 0 && bytes.getbyte(first - 1) == 0x5C # '\\'
      (position - first).odd?
    end
  end
end
