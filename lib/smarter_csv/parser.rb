# frozen_string_literal: true

module SmarterCSV
  module Parser
    EMPTY_STRING = '' # already frozen
    # Optimization #13: byteindex (byte-position search) was added in Ruby 3.2.
    # When available, it lets Opt #10/#12 skip-ahead use byte offsets directly —
    # no conversion from byte position to character position needed.
    #
    # Restricted to MRI Ruby (RUBY_ENGINE == 'ruby'): JRuby and TruffleRuby implement
    # byteindex but require the offset to land on a character boundary. Our byte-level
    # loop advances i one byte at a time, so i can point to a UTF-8 continuation byte
    # (0x80–0xBF) when Opt #10/#12 fires — which raises IndexError on those runtimes.
    # The inline getbyte fallback below is correct for all Ruby implementations.
    BYTEINDEX_AVAILABLE = RUBY_ENGINE == 'ruby' && String.method_defined?(:byteindex)

    protected

    ###
    ### Thin wrapper around C-extension
    ###
    ### NOTE: we are no longer passing-in header_size
    ###
    def parse(line, options, header_size = nil)
      # puts "SmarterCSV.parse OPTIONS: #{options[:acceleration]}" if options[:verbose]
      if options[:quote_escaping] == :auto
        parse_with_auto_fallback(line, options, header_size)
      else
        has_quotes = line.include?(options[:quote_char])

        if options[:acceleration] && has_acceleration
          # :nocov:
          parse_csv_line_c(line, options[:col_sep], options[:quote_char], header_size, has_quotes, options[:strip_whitespace], options[:quote_escaping] == :backslash, options[:quote_boundary] == :standard, options[:row_sep])
          # :nocov:
        else
          # puts "WARNING: SmarterCSV is using un-accelerated parsing of lines. Check options[:acceleration]"
          parse_csv_line_ruby(line, options, header_size, has_quotes)
        end
      end
    end

    def parse_with_auto_fallback(line, options, header_size = nil)
      # Optimization #4: cache merged options hashes for :auto mode
      @quote_escaping_backslash ||= options.merge(quote_escaping: :backslash)
      @quote_escaping_double    ||= options.merge(quote_escaping: :double_quotes)

      # Optimization #5: if the line contains no backslash, backslash escaping cannot
      # affect parsing (a backslash only matters immediately before a quote char).
      # RFC 4180 and backslash modes give identical results — skip the try-backslash
      # dance and call directly with RFC options (tighter C inner loop + memchr).
      has_quotes = line.include?(options[:quote_char])
      unless line.include?('\\')
        if options[:acceleration] && has_acceleration
          # :nocov:
          return parse_csv_line_c(line, options[:col_sep], options[:quote_char], header_size, has_quotes, options[:strip_whitespace], false, options[:quote_boundary] == :standard, options[:row_sep])
          # :nocov:
        else
          return parse_csv_line_ruby(line, @quote_escaping_double, header_size, has_quotes)
        end
      end

      # Line has a backslash — try backslash-escape interpretation first.

      result = begin
        # Try backslash-escape interpretation first
        if options[:acceleration] && has_acceleration
          # :nocov:
          parse_csv_line_c(line, options[:col_sep], options[:quote_char], header_size, has_quotes, options[:strip_whitespace], true, options[:quote_boundary] == :standard, options[:row_sep])
          # :nocov:
        else
          parse_csv_line_ruby(line, @quote_escaping_backslash, header_size, has_quotes)
        end
      rescue MalformedCSV
        # Backslash raised a hard error — fall back to RFC 4180 immediately
        if options[:acceleration] && has_acceleration
          # :nocov:
          return parse_csv_line_c(line, options[:col_sep], options[:quote_char], header_size, has_quotes, options[:strip_whitespace], false, options[:quote_boundary] == :standard, options[:row_sep])
          # :nocov:
        else
          return parse_csv_line_ruby(line, @quote_escaping_double, header_size, has_quotes)
        end
      end

      # Backslash sees unclosed quote (-1): RFC may still close it (e.g. header "val\")
      if result[1] == -1
        rfc_result = if options[:acceleration] && has_acceleration
                       # :nocov:
                       parse_csv_line_c(line, options[:col_sep], options[:quote_char], header_size, has_quotes, options[:strip_whitespace], false, options[:quote_boundary] == :standard, options[:row_sep])
                       # :nocov:
                     else
                       parse_csv_line_ruby(line, @quote_escaping_double, header_size, has_quotes)
                     end
        return rfc_result unless rfc_result[1] == -1
        # Both agree line is incomplete → propagate -1
      end

      result
    end

    # Parse a CSV line directly into a hash, with support for extra columns.
    # Returns [hash_or_nil, data_size] where hash is nil if all values are blank.
    def parse_line_to_hash(line, headers, options)
      if options[:quote_escaping] == :auto
        parse_line_to_hash_auto(line, headers, options)
      else
        if options[:acceleration] && has_acceleration
          # :nocov:
          parse_line_to_hash_c(line, headers, options)
          # :nocov:
        else
          has_quotes = line.include?(options[:quote_char])
          parse_line_to_hash_ruby(line, headers, options, has_quotes)
        end
      end
    end

    def parse_line_to_hash_auto(line, headers, options)
      # Optimization #4: cache merged options hashes for :auto mode
      @quote_escaping_backslash ||= options.merge(quote_escaping: :backslash)
      @quote_escaping_double    ||= options.merge(quote_escaping: :double_quotes)

      if options[:acceleration] && has_acceleration
        # C path: zero Ruby string scanning on the hot path.
        # C handles Opt #5 internally — if backslash mode is requested but the line
        # contains no backslash, C automatically downgrades to RFC mode in Section 5
        # (enabling the memchr-inside-quotes optimisation). For unquoted lines, Section 4
        # fast path is taken and allow_escaped_quotes is irrelevant anyway.
        # :nocov:
        result = parse_line_to_hash_c(line, headers, @quote_escaping_backslash)
        if result[1] == -1 && line.include?('\\')
          # Backslash mode sees unclosed quote on a line that contains a backslash.
          # RFC 4180 may close it differently (e.g. "val\" is open in backslash
          # mode but closed in RFC mode). Only try RFC when a backslash is present —
          # if there is no backslash, both modes give identical results and the extra
          # call is wasted work (common case: embedded-newline partial stitching lines).
          rfc_result = parse_line_to_hash_c(line, headers, @quote_escaping_double)
          return rfc_result unless rfc_result[1] == -1
          # Both agree line is incomplete → propagate [nil, -1]
        end
        # :nocov:
        return result
      end

      # Ruby fallback path: explicit backslash/quote checks still needed
      has_quotes = line.include?(options[:quote_char])
      unless line.include?('\\')
        return parse_line_to_hash_ruby(line, headers, @quote_escaping_double, has_quotes)
      end

      result = begin
        parse_line_to_hash_ruby(line, headers, @quote_escaping_backslash, has_quotes)
      rescue MalformedCSV
        return parse_line_to_hash_ruby(line, headers, @quote_escaping_double, has_quotes)
      end

      # Backslash path sees an unclosed quote ([nil, -1]): RFC 4180 may still close
      # the field — e.g. a field ending with \" is open in backslash mode but closed
      # in RFC mode. Try RFC; if it also returns -1 both agree the line is incomplete.
      if result[1] == -1
        rfc_result = parse_line_to_hash_ruby(line, headers, @quote_escaping_double, has_quotes)
        return rfc_result unless rfc_result[1] == -1
        # Both interpretations agree the line is incomplete → propagate [nil, -1]
      end

      result
    end

    # Ruby implementation of parse_line_to_hash
    def parse_line_to_hash_ruby(line, headers, options, has_quotes = false)
      return [nil, 0] if line.nil?

      # A line with invalid bytes for its encoding (typically Latin-1 data mislabeled as
      # UTF-8) would make the encoding-aware operations below (split, strip!, ...) raise
      # ArgumentError. Like the C path, we parse leniently and preserve the field's raw
      # bytes: process the line as BINARY, then re-tag each field with the original
      # encoding. Only relabels — never transcodes. Every byte sequence is valid BINARY,
      # so the recursive call cannot take this branch again.
      unless line.valid_encoding?
        original_encoding = line.encoding
        binary_options = options.dup
        %i[col_sep quote_char row_sep].each do |opt|
          binary_options[opt] = options[opt].dup.force_encoding(Encoding::BINARY) if options[opt].is_a?(String)
        end
        hash, data_size, may_continue = parse_line_to_hash_ruby(line.dup.force_encoding(Encoding::BINARY), headers, binary_options, has_quotes)
        # skip empty strings: relabeling "" is a no-op, and the shared EMPTY_STRING is frozen
        hash&.transform_values! { |v| v.is_a?(String) && !v.empty? ? v.force_encoding(original_encoding) : v }
        return may_continue ? [hash, data_size, true] : [hash, data_size]
      end

      # Chomp trailing row separator
      line = line.chomp(options[:row_sep]) if options[:row_sep]

      col_sep = options[:col_sep]
      strip   = options[:strip_whitespace]
      prefix  = options[:missing_header_prefix]

      # headers: { only: } SHORT-CUT (mirrors the C path's early exit): stop parsing right
      # after the last wanted column and ignore everything behind it — extra columns are
      # not discovered (no :column_N growth) and even an unclosed quote in an unwanted
      # trailing column is ignored. _early_exit_after is the 0-based index of the last
      # wanted column (set by the reader for only: without missing_headers: :raise).
      early_exit = options[:_early_exit_after]
      max_fields = early_exit && early_exit >= 0 ? early_exit + 1 : nil

      # Optimization #11: for unquoted lines, build the hash in one pass directly
      # from String#split — no intermediate array returned from parse_csv_line_ruby
      # and no second iteration to convert array → hash. Saves one Array allocation
      # + one full-row iteration per row (most impactful on wide-column files).
      #
      # Optimization #14: when remove_empty_values is set (default: true), skip
      # empty fields inline during hash building instead of inserting them and
      # deleting later in hash_transformations. With strip_whitespace: true
      # (default), v.empty? after strip catches both empty and whitespace-only
      # fields without a regex. Most impactful on sparse files (many empty fields).
      unless has_quotes || col_sep == ' '
        if max_fields
          # limited split: at most max_fields + 1 elements, the last being the unparsed
          # remainder of the line — drop it, it is behind the last wanted column
          fields = line.split(col_sep, max_fields + 1)
          fields.pop if fields.size == max_fields + 1
        else
          fields = line.split(col_sep, -1)
        end
        n = fields.size

        if options[:remove_empty_hashes]
          all_blank = fields.empty? || fields.all? { |v| v.strip.empty? }
          return [nil, n] if all_blank
        end

        # In-place strip! — allocation-free when there's no surrounding whitespace
        # (matches the sister site in parse_csv_line_ruby; completes the
        # "strip -> strip!" sweep documented in the 1.17.0 commit notes).
        fields.each(&:strip!) if strip

        remove_empty = options[:remove_empty_values]
        hash = {}
        fields.each_with_index do |v, i| # C-level iteration, faster than Ruby while counter loop
          next if remove_empty && v.empty?

          # Empty values become the ONE shared frozen empty string (same design as the
          # C path): the fresh "" from split dies in the next minor GC instead of being
          # retained per empty field in the results.
          hash[i < headers.size ? headers[i] : :"#{prefix}#{i + 1}"] = v.empty? ? EMPTY_STRING : v
        end

        unless remove_empty
          (n...headers.size).each { |i| hash[headers[i]] = nil }
        end

        return [hash, n]
      end

      # Quoted/complex path: parse into elements array, then build hash.
      # max_fields makes parse_csv_line_ruby stop scanning after the last wanted column
      # (same short-cut as the C path's early exit).
      elements, data_size, may_continue = parse_csv_line_ruby(line, options, max_fields, has_quotes)
      return [nil, -1] if data_size == -1 # unclosed quote at EOL → caller stitches next line

      # Optimization #6: elements are always String or nil from parse_csv_line_ruby,
      # so .to_s is unnecessary. If strip_whitespace is on, fields are already
      # stripped, so .strip is also redundant — just check .empty?.
      if options[:remove_empty_hashes]
        all_blank = if strip
                      elements.empty? || elements.all? { |v| v.nil? || v.empty? }
                    else
                      elements.empty? || elements.all? { |v| v.nil? || v.strip.empty? }
                    end
        return may_continue ? [nil, data_size, true] : [nil, data_size] if all_blank
      end

      # Build the hash — integer-index while loop avoids enumerator overhead vs each_with_index
      n = elements.size
      hash = {}
      i = 0
      while i < n
        v = elements[i]
        # Empty values become the ONE shared frozen empty string (same design as the C path)
        v = EMPTY_STRING if v.is_a?(String) && v.empty?
        hash[i < headers.size ? headers[i] : :"#{prefix}#{i + 1}"] = v
        i += 1
      end

      # Add nil for missing columns only when remove_empty_values is false
      # (when true, nils would be removed anyway by hash_transformations)
      unless options[:remove_empty_values]
        while i < headers.size
          hash[headers[i]] = nil
          i += 1
        end
      end

      may_continue ? [hash, data_size, true] : [hash, data_size]
    end

    # ------------------------------------------------------------------
    # Ruby equivalent of the C-extension for parse_line
    #
    # parses a single line: either a CSV header and body line
    # - quoting rules compared to RFC-4180 are somewhat relaxed
    # - we are not assuming that quotes inside a fields need to be doubled
    # - we are not assuming that all fields need to be quoted (0 is even)
    # - works with multi-char col_sep
    #
    # NOTE: we are no longer passing-in header_size
    #
    # - if header_size was given, only up to header_size fields are parsed
    #
    #     We used header_size for parsing the body lines to make sure we always match the number of headers
    #     in case there are trailing col_sep characters in line
    #
    #     the purpose of the max_size parameter was to handle a corner case where
    #     CSV lines contain more fields than the header. In which case the remaining fields in the line were ignored
    #
    # Our convention is that empty fields are returned as empty strings, not as nil.

    def parse_csv_line_ruby(line, options, header_size = nil, has_quotes = false)
      return [[], 0] if line.nil?

      col_sep = options[:col_sep]
      strip = options[:strip_whitespace]
      quote = @quote_char

      # Ensure has_quotes is set correctly (callers via parse/parse_line_to_hash
      # always pass this, but direct callers may not)
      # rubocop:disable Style/OrAssignment
      has_quotes = line.include?(quote) unless has_quotes
      # rubocop:enable Style/OrAssignment

      # Optimization #7: when line has no quotes, use String#split (C-implemented)
      # to bypass the entire character-by-character loop.
      # Note: String#split(" ") has special whitespace-collapsing behavior in Ruby,
      # so we must use a literal string pattern only for non-space separators,
      # or fall through to the character loop for space separators.
      unless has_quotes || col_sep == ' '
        if header_size && header_size <= 0
          return [[], 0]
        end

        elements = line.split(col_sep, -1) # -1 preserves trailing empty fields
        elements = elements[0, header_size] if header_size
        # split returns fresh, mutable strings — strip them in place (strip! allocates
        # nothing when there's no leading/trailing whitespace, which is the common case)
        elements.each(&:strip!) if strip
        return [elements, elements.size]
      end

      # Quoted-line path: character-by-character parsing required
      line_size = line.size
      col_sep_size = col_sep.size
      doubled_quotes = @doubled_quote_chars
      elements = []
      start = 0
      i = 0

      backslash_count = 0
      in_quotes = false
      allow_escaped_quotes = options[:quote_escaping] == :backslash
      quote_boundary_standard = options[:quote_boundary] == :standard
      field_started = false # for boundary tracking (standard mode only)
      row_sep = options[:row_sep]
      row_sep_size = row_sep.is_a?(String) ? row_sep.size : 0

      # Optimization #1: for the common single-BYTE separator, use direct
      # byte comparison instead of allocating a substring via line[i...i+n].
      # The gate must be on bytesize, not size: a one-character multi-byte separator
      # (e.g. 'é') would be scanned by its first byte only, which also occurs as the
      # lead byte of other characters — the character-level path below handles it.
      if col_sep.bytesize == 1
        # Optimization #13: byte-level indexing for single-byte separator.
        # quote_char is validated to be single-byte at option parsing time.
        # UTF-8 multi-byte continuation bytes (0x80–0xBF) never
        # alias ASCII delimiter bytes (0x00–0x7F), so byte scanning is safe for
        # UTF-8 strings with ASCII delimiters — no String allocation per character.
        col_sep_byte     = col_sep.getbyte(0)
        quote_byte       = quote.getbyte(0)
        bytesize         = line.bytesize
        row_sep_bytesize = row_sep.is_a?(String) ? row_sep.bytesize : 0

        while i < bytesize
          # Optimization #10: inside a quoted field with no backslash escaping, jump
          # directly to the next quote character using byteindex (C-level scan).
          # Avoids per-character Ruby iteration through long field content.
          if in_quotes && !allow_escaped_quotes
            next_q = if BYTEINDEX_AVAILABLE
                       line.byteindex(quote, i)
                     else
                       j = i
                       j += 1 while j < bytesize && line.getbyte(j) != quote_byte
                       j < bytesize ? j : nil
                     end
            if next_q.nil?
              i = bytesize # no closing quote — exit loop, return [[], -1] below
              break
            end
            i = next_q # land on the quote; fall through to normal quote-handling below
            b = quote_byte

          # Optimization #12: in :standard mode, once we know the current field is
          # unquoted (field_started && !in_quotes), remaining quotes are literal and
          # cannot affect parser state — jump directly to the next col_sep.
          # Mirrors Opt #10 for the unquoted side of the same trade-off.
          # byteindex requires the byte offset to be on a character boundary — after
          # stepping over the first byte of a multi-byte character, i is mid-character
          # (a UTF-8 continuation byte, 0b10xxxxxx), so fall back to the byte loop there.
          # (The Opt #10 quote jump can't be mid-character: i is always at quote_byte + 1.)
          elsif quote_boundary_standard && field_started && !in_quotes
            next_sep = if BYTEINDEX_AVAILABLE && (line.getbyte(i) & 0xC0) != 0x80
                         line.byteindex(col_sep, i)
                       else
                         j = i
                         j += 1 while j < bytesize && line.getbyte(j) != col_sep_byte
                         j < bytesize ? j : nil
                       end
            if next_sep.nil?
              break
            end

            i = next_sep
            b = col_sep_byte

          else
            b = line.getbyte(i)
          end

          if b == col_sep_byte && !in_quotes
            break if !header_size.nil? && elements.size >= header_size

            # Optimization #15: for quoted fields, extract content directly without
            # surrounding quotes to avoid the double allocation of byteslice + field[1..-2]
            # inside cleanup_quotes. Safe because the line is pre-chomped and the state
            # machine has already found and validated the closing quote.
            field_len = i - start
            if field_len >= 2 && line.getbyte(start) == quote_byte && line.getbyte(i - 1) == quote_byte
              field = line.byteslice(start + 1, field_len - 2)
              # Tighter guard: only walk the field with gsub! when a doubled quote pair
              # actually exists. include?(doubled_quotes) is a single memmem scan; cheaper
              # than gsub!'s full walk when no doubled pair is present.
              field.gsub!(doubled_quotes, quote) if field.include?(doubled_quotes)
              field.strip! if strip # in-place: no extra allocation; safe on fresh byteslice
            else
              field = line.byteslice(start, field_len)
              field = cleanup_quotes(field, quote)
              # cleanup_quotes may return the frozen EMPTY_STRING; all non-empty returns are
              # fresh mutable byteslices/substrings. So strip! in place (no allocation), guarded
              # by !field.empty? to skip the frozen-empty case (which needs no stripping anyway).
              field.strip! if strip && !field.empty?
            end
            elements << field
            i += 1
            if header_size && elements.size >= header_size
              may_continue = rest_may_continue?(line.byteslice(i, bytesize - i), options)
              break
            end
            start = i
            backslash_count = 0
            field_started = false # reset for next field
          else
            if allow_escaped_quotes && b == 92 # backslash '\\'
              backslash_count += 1
              field_started = true if quote_boundary_standard && !in_quotes
            else
              if b == quote_byte
                if !allow_escaped_quotes || backslash_count % 2 == 0
                  if quote_boundary_standard
                    if in_quotes
                      next_i = i + 1
                      if next_i + 1 < bytesize && line.getbyte(next_i) == quote_byte
                        # RFC doubled quote inside a quoted field ("" → ").
                        # Give this precedence over the closing-quote check, but only
                        # when another byte follows the doubled pair.
                        #
                        # Compatibility note: we intentionally do NOT force terminal
                        # "" to be consumed here. SmarterCSV has a long-standing lenient
                        # behavior for malformed tails like ...\"" in :double_quotes mode:
                        # the final quote may still close the field instead of turning the
                        # row into an unclosed-quote error. Issue #334 needs doubled-quote
                        # precedence for ..."",... (more content follows), but we keep the
                        # historical leniency for terminal ..."".
                        i = next_i
                      elsif next_i + 1 == bytesize && line.getbyte(next_i) == quote_byte
                        may_continue = true # the next quote closes the field
                      # closing quote: only valid if followed by col_sep, row_sep, or end of line
                      elsif next_i >= bytesize ||
                            line.getbyte(next_i) == col_sep_byte ||
                            (row_sep_bytesize > 0 && line.byteslice(next_i, row_sep_bytesize) == row_sep)
                        in_quotes = false
                        field_started = true
                      end
                      # else: quote inside quoted field → literal
                    elsif !field_started # at field boundary: open quoted field
                      in_quotes = true
                      field_started = true
                    end
                    # else: mid-field quote → literal, no state change
                  else
                    in_quotes = !in_quotes
                  end
                end
              elsif quote_boundary_standard && !in_quotes && !field_started
                # Non-quote, non-separator: mark field as started (only needs to fire once
                # per field — Opt #12 skips the rest once this is set).
                # rubocop:disable Style/MultipleComparison -- two direct == comparisons are faster than Array#include? in this hot loop
                if strip && (b == 32 || b == 9) # ' ' == 32, '\t' == 9
                  start = i + 1 # advance past leading whitespace so the quote check at extraction sees the quote
                else
                  field_started = true
                end
                # rubocop:enable Style/MultipleComparison
              end
              backslash_count = 0
            end
            i += 1
          end
        end

        # Unclosed quote at end of line: signal "needs more data" to the caller.
        # The read loop will stitch the next physical line and re-parse rather than raising.
        return [[], -1] if in_quotes

        # Process the remaining field
        if header_size.nil? || elements.size < header_size
          # Optimization #15 (final field): same direct extraction; safe because line is pre-chomped.
          field_len = bytesize - start
          if field_len >= 2 && line.getbyte(start) == quote_byte && line.getbyte(bytesize - 1) == quote_byte
            field = line.byteslice(start + 1, field_len - 2)
            field.gsub!(doubled_quotes, quote) if field.include?(doubled_quotes)
            field.strip! if strip
          else
            field = line.byteslice(start, field_len)
            field = cleanup_quotes(field, quote)
            # cleanup_quotes may return the frozen EMPTY_STRING; non-empty returns are fresh
            # mutable byteslices — strip! in place, guarded by !field.empty? for the frozen case.
            field.strip! if strip && !field.empty?
          end
          elements << field
        end
      else
        # Multi-char col_sep: use substring comparison (original path)
        while i < line_size
          # Optimization #10 (multi-char path): same skip-ahead as single-char path above.
          if in_quotes && !allow_escaped_quotes
            next_q = line.index(quote, i)
            if next_q.nil?
              i = line_size
              break
            end
            i = next_q
          end

          # Optimization #12 (multi-char path): mirror of single-char path above.
          if quote_boundary_standard && field_started && !in_quotes
            next_sep = line.index(col_sep, i)
            if next_sep.nil?
              break
            end

            i = next_sep
          end

          if line[i...i+col_sep_size] == col_sep && !in_quotes
            break if !header_size.nil? && elements.size >= header_size

            # Optimization #15 (multi-char path): same direct extraction using character indexing.
            field_len = i - start
            if field_len >= 2 && line[start] == quote && line[i - 1] == quote
              field = line[start + 1...i - 1]
              field.gsub!(doubled_quotes, quote) if field.include?(doubled_quotes)
              field.strip! if strip
            else
              field = line[start...i]
              field = cleanup_quotes(field, quote)
              # cleanup_quotes may return the frozen EMPTY_STRING; non-empty returns are fresh
              # mutable substrings — strip! in place, guarded by !field.empty? for the frozen case.
              field.strip! if strip && !field.empty?
            end
            elements << field
            i += col_sep_size
            if header_size && elements.size >= header_size
              may_continue = rest_may_continue?(line[i..-1], options)
              break
            end
            start = i
            backslash_count = 0
            field_started = false # reset for next field
          else
            if allow_escaped_quotes && line[i] == '\\'
              backslash_count += 1
              field_started = true if quote_boundary_standard && !in_quotes
            else
              if line[i] == quote
                if !allow_escaped_quotes || backslash_count % 2 == 0
                  if quote_boundary_standard
                    if in_quotes
                      next_i = i + 1
                      if next_i + 1 < line_size && line[next_i] == quote
                        # RFC doubled quote inside a quoted field ("" → ").
                        # Give this precedence over the closing-quote check, but only
                        # when another character follows the doubled pair.
                        #
                        # Compatibility note: we intentionally do NOT force terminal
                        # "" to be consumed here. SmarterCSV has a long-standing lenient
                        # behavior for malformed tails like ...\"" in :double_quotes mode:
                        # the final quote may still close the field instead of turning the
                        # row into an unclosed-quote error. Issue #334 needs doubled-quote
                        # precedence for ..."",... (more content follows), but we keep the
                        # historical leniency for terminal ..."".
                        i = next_i
                      elsif next_i + 1 == line_size && line[next_i] == quote
                        may_continue = true # the next quote closes the field
                      # closing quote: only valid if followed by col_sep, row_sep, or end of line
                      elsif next_i >= line_size ||
                            line[next_i...next_i + col_sep_size] == col_sep ||
                            (row_sep_size > 0 && line[next_i...next_i + row_sep_size] == row_sep)
                        in_quotes = false
                        field_started = true
                      end
                      # else: quote inside quoted field → literal
                    elsif !field_started # at field boundary: open quoted field
                      in_quotes = true
                      field_started = true
                    end
                    # else: mid-field quote → literal, no state change
                  else
                    in_quotes = !in_quotes
                  end
                end
              elsif quote_boundary_standard && !in_quotes && !field_started
                # rubocop:disable Style/MultipleComparison -- two direct == comparisons are faster than Array#include? in this hot loop
                if strip && (line[i] == ' ' || line[i] == "\t")
                  start = i + 1 # advance past leading whitespace so the quote check at extraction sees the quote
                else
                  field_started = true
                end
                # rubocop:enable Style/MultipleComparison
              end
              backslash_count = 0
            end
            i += 1
          end
        end

        # Unclosed quote at end of line: signal "needs more data" to the caller.
        # The read loop will stitch the next physical line and re-parse rather than raising.
        return [[], -1] if in_quotes

        # Process the remaining field
        if header_size.nil? || elements.size < header_size
          # Optimization #15 (multi-char final field): same direct extraction; line is pre-chomped.
          field_len = line_size - start
          if field_len >= 2 && line[start] == quote && line[line_size - 1] == quote
            field = line[start + 1..line_size - 2]
            field.gsub!(doubled_quotes, quote) if field.include?(doubled_quotes)
            field.strip! if strip
          else
            field = line[start..-1]
            field = cleanup_quotes(field, quote)
            # cleanup_quotes may return the frozen EMPTY_STRING; non-empty returns are fresh
            # mutable substrings — strip! in place, guarded by !field.empty? for the frozen case.
            field.strip! if strip && !field.empty?
          end
          elements << field
        end
      end

      may_continue ? [elements, elements.size, true] : [elements, elements.size]
    end

    # Used when parsing stops after the last wanted column (headers: { only: }).
    # rest starts with the next field. Returns true when the line ends inside a quoted field,
    # by the same quoting rules as parse_csv_line_ruby, or with a doubled quote in it.
    # Ruby counterpart of rest_may_continue in the C extension.
    def rest_may_continue?(rest, options)
      quote = @quote_char
      return false unless rest.include?(quote)

      rest = rest.b # binary copy: only for comparing bytes
      quote = quote.b
      quote_byte = quote.getbyte(0)
      col_sep = options[:col_sep].b
      row_sep = options[:row_sep].is_a?(String) ? options[:row_sep].b : nil
      allow_escaped_quotes = options[:quote_escaping] == :backslash && rest.include?('\\')

      if options[:quote_boundary] != :standard
        rest = rest.gsub(/\\./mn, '') if allow_escaped_quotes
        return rest.count(quote).odd?
      end

      unless allow_escaped_quotes
        open = ends_in_quoted_field?(rest, quote_byte, col_sep, row_sep, options[:strip_whitespace])
        return open unless open.nil? # nil: not decided, look at each field
      end

      size = rest.bytesize
      i = 0
      while i < size
        i += 1 while options[:strip_whitespace] && [32, 9].include?(rest.getbyte(i)) && rest.getbyte(i) != col_sep.getbyte(0)

        if rest.getbyte(i) == quote_byte
          i += 1
          loop do
            i = allow_escaped_quotes ? rest.index(/[\\#{Regexp.escape(quote)}]/n, i) : rest.index(quote, i)
            return true if i.nil?

            following = i + 1
            if rest.getbyte(i) != quote_byte || rest.getbyte(following) == quote_byte
              i += 2 # escaped character, or doubled quote
            elsif following == size || rest.byteslice(following, col_sep.bytesize) == col_sep || (row_sep && rest.byteslice(following, row_sep.bytesize) == row_sep)
              i = following
              break
            else
              i = following # quote inside a quoted field: literal
            end
          end
        end

        next_col_sep = rest.index(col_sep, i)
        return false if next_col_sep.nil?

        i = next_col_sep + col_sep.bytesize
      end
      false
    end

    # Looks at the quotes from the end of the line, because the last ones usually decide.
    # Returns nil when this can't be decided because column separators overlap, e.g. ::: with col_sep: '::'
    # Ruby counterpart of ends_in_quoted_field in the C extension, which has the detailed description.
    def ends_in_quoted_field?(rest, quote_byte, col_sep, row_sep, strip)
      quote = quote_byte.chr
      sep_byte = col_sep.getbyte(0)
      size = rest.bytesize
      opposite = false
      last = size

      while last > 0 && (last = rest.rindex(quote, last - 1))
        first = last
        first -= 1 while first > 0 && rest.getbyte(first - 1) == quote_byte
        odd = (last - first).even?
        following = last + 1
        closing = following == size || rest.byteslice(following, col_sep.bytesize) == col_sep || (row_sep && rest.byteslice(following, row_sep.bytesize) == row_sep)

        if odd || !closing
          before = first
          until (opening = before == 0 || col_sep_before?(rest, before, col_sep))
            break unless strip && [32, 9].include?(rest.getbyte(before - 1)) && rest.getbyte(before - 1) != sep_byte

            before -= 1
          end
          return nil if opening && before > 0 && overlapping_col_sep?(rest, before, col_sep)

          return opposite if closing && !opening
          return !opposite if !closing && opening

          opposite = !opposite if closing
        end
        last = first
      end
      opposite
    end

    def col_sep_before?(bytes, position, col_sep)
      start = position - col_sep.bytesize
      start >= 0 && bytes.byteslice(start, col_sep.bytesize) == col_sep
    end

    def overlapping_col_sep?(bytes, position, col_sep)
      (1...col_sep.bytesize).any? { |i| col_sep_before?(bytes, position - i, col_sep) }
    end

    def cleanup_quotes(field, quote)
      return nil if field.nil?
      return EMPTY_STRING if field.empty?

      doubled_quotes = @doubled_quote_chars

      # Remove surrounding quotes if present
      if field.start_with?(quote) && field.end_with?(quote)
        field = field[1..-2]
      end

      # Replace double quotes with a single quote (skip the gsub walk when no doubled pair exists)
      field.gsub!(doubled_quotes, quote) if field.include?(doubled_quotes)

      field
    end
  end
end
