# frozen_string_literal: true

require 'set'

module SmarterCSV
  class Reader
    include Enumerable

    # Default chunk size used by each_chunk when chunk_size is not explicitly set.
    # A warning is recorded (and emitted via Rails.logger or Kernel#warn) so users
    # know to configure it explicitly.
    DEFAULT_CHUNK_SIZE = 100

    include ::SmarterCSV::Reader::Options
    include ::SmarterCSV::FileIO
    include ::SmarterCSV::AutoDetection
    include ::SmarterCSV::Headers
    include ::SmarterCSV::HeaderTransformations
    include ::SmarterCSV::HeaderValidations
    include ::SmarterCSV::HashTransformations
    include ::SmarterCSV::Parser

    attr_reader :input, :options
    attr_reader :csv_line_count, :chunk_count, :file_line_count
    attr_reader :enforce_utf8, :has_rails, :has_rails_logger, :has_acceleration
    attr_reader :errors, :warnings, :headers, :raw_header, :result

    def self.default_options
      Options::DEFAULT_OPTIONS
    end

    # rubocop:disable Naming/MethodName
    def headerA
      record_warning(type: :deprecation, code: :header_a_method) do
        "Deprecation Warning: 'headerA' will be removed in future versions. Use 'headers'"
      end
      @headerA
    end
    # rubocop:enable Naming/MethodName

    # first parameter: a path (String or Pathname) to open, or an already-open readable IO
    # (anything responding to #gets — File, StringIO, Tempfile, Zlib::GzipReader, pipes, ...)
    def initialize(input, given_options = {})
      @input = input
      @has_rails = !!defined?(Rails)
      @has_rails_logger = defined?(::Rails) && ::Rails.respond_to?(:logger) && !::Rails.logger.nil?
      @csv_line_count = 0
      @chunk_count = 0
      @errors = {}
      @file_line_count = 0
      @headerA = []
      @headers = nil
      @raw_header = nil # header as it appears in the file
      @result = []
      @warnings = []
      @warnings_by_key = {}
      @enforce_utf8 = false # only set to true if needed (after options parsing)
      @options = process_options(given_options)
      # Cache quote_char as an ivar — stable for the Reader's lifetime; avoids per-row/per-line hash lookups.
      @quote_char = @options[:quote_char]
      @doubled_quote_chars = @quote_char * 2
      # true if it is compiled with accelleration
      @has_acceleration = !!SmarterCSV::Parser.respond_to?(:parse_csv_line_c)
    end

    # Yields each successfully parsed row as a Hash.
    # Ignores chunk_size — always row-by-row, enabling standard Enumerable usage.
    # Returns an Enumerator when called without a block.
    #
    # Examples:
    #   reader.each { |hash| MyModel.upsert(hash) }
    #   reader.each_with_index { |hash, i| puts "Row #{i}: #{hash}" }
    #   reader.select { |h| h[:country] == "US" }
    #   reader.lazy.map { |h| h[:name] }.first(10)
    def each
      return enum_for(:each) unless block_given?

      # Force row-by-row mode regardless of chunk_size setting.
      # The explicit begin/ensure keeps the restore off the enum_for path above,
      # where original_chunk_size was never captured (it would restore nil).
      original_chunk_size = @options[:chunk_size]
      @options[:chunk_size] = nil
      begin
        process { |row_array, _| yield row_array.first }
      ensure
        @options[:chunk_size] = original_chunk_size
      end
    end

    # Yields each chunk as Array<Hash> plus its 0-based chunk index.
    # Uses chunk_size from options; raises ArgumentError if chunk_size < 1.
    # Returns an Enumerator when called without a block.
    #
    # Examples:
    #   reader = SmarterCSV::Reader.new("big.csv", chunk_size: 500)
    #   reader.each_chunk { |chunk, i| Sidekiq.push_bulk(chunk) }
    #   reader.each_chunk.with_index { |chunk, i| puts "Chunk #{i}: #{chunk.size} rows" }
    def each_chunk
      return enum_for(:each_chunk) unless block_given?

      chunk_size = @options[:chunk_size]
      if chunk_size.nil?
        unless @options[:verbose] == :quiet
          record_warning(type: :config, code: :chunk_size_default) do
            "chunk_size not set, defaulting to #{DEFAULT_CHUNK_SIZE}. Set chunk_size explicitly to suppress this warning."
          end
        end
        chunk_size = DEFAULT_CHUNK_SIZE
      end
      unless chunk_size.is_a?(Integer) && chunk_size >= 1
        raise ArgumentError, "chunk_size must be an Integer >= 1 (got #{chunk_size.inspect})"
      end

      # Temporarily apply chunk_size (handles nil default case) and restore after
      original_chunk_size = @options[:chunk_size]
      @options[:chunk_size] = chunk_size
      begin
        # process reuses the same chunk Array (clearing it after each yield),
        # so we dup to give callers a stable snapshot they can safely store.
        process { |chunk, index| yield chunk.dup, index }
      ensure
        @options[:chunk_size] = original_chunk_size
      end
    end

    def process(&block)
      @enforce_utf8 = options[:force_utf8] || options[:file_encoding] !~ /utf-8/i
      @verbose = options[:verbose]

      begin
        # Decide whether `input` is an already-open, readable stream or a path we must open.
        # The reader reads lines via #gets (see file_io.rb and PeekableIO), so a public #gets
        # is exactly what we need: real IOs (File, StringIO, Tempfile, Zlib::GzipReader, pipes,
        # custom non-seekable streams) expose it, while path-like inputs (String, Pathname) do
        # not — their only #gets is the private Kernel#gets. 1.17.0 narrowed this to
        # input.is_a?(String), which sent Pathname down the IO branch and then called its
        # private Kernel#gets, raising "private method 'gets' called" (issue #337).
        fh = input.respond_to?(:gets) ? input : File.open(input, "r:#{options[:file_encoding]}")

        # Rewindable inputs (File, Tempfile, StringIO, Zlib::GzipReader, ...) use
        # native rewind for auto-detection — no wrapper overhead in the hot loop.
        # Non-rewindable streams (pipes, STDIN, custom non-seekable IOs) go through
        # PeekableIO which buffers the first chunk so detection can replay without
        # seeking the underlying source.
        has_rewind = seekable?(fh)

        unless has_rewind
          # buffer_size has been validated and clamped by reader_options.rb to be in
          # [MIN_BUFFER_SIZE, MAX_BUFFER_SIZE], with a cross-validation bump if it was
          # below auto_row_sep_chars. Use it directly.
          fh = SmarterCSV::PeekableIO.new(fh, options, buffer_size: options[:buffer_size])
        end

        if (options[:force_utf8] || options[:file_encoding] =~ /utf-8/i) && (fh.respond_to?(:external_encoding) && fh.external_encoding != Encoding.find('UTF-8') || fh.respond_to?(:encoding) && fh.encoding != Encoding.find('UTF-8'))
          unless options[:verbose] == :quiet
            record_warning(type: :encoding, code: :utf8_missing_binary_mode) do
              'WARNING: you are trying to process UTF-8 input, but did not open the input with "b:utf-8" option. See README file "NOTES about File Encodings".'
            end
          end
        end

        # Auto-detection. Two orchestrations, same detection functions:
        #   has_rewind=true  → native fh.rewind between passes; BOM is stripped by
        #                      next_line_with_counts on the first real line.
        #   has_rewind=false → PeekableIO buffers the first chunk; peek strips BOM,
        #                      rewind_buffer replays, freeze_buffer! locks the buffer.
        if options[:row_sep]&.to_sym == :auto || options[:col_sep]&.to_sym == :auto
          if has_rewind
            options[:row_sep] = guess_line_ending(fh, options) if options[:row_sep]&.to_sym == :auto
            fh.rewind
            @file_line_count = 0
            @csv_line_count = 0
            # skip_lines feeds clean data lines to guess_column_separator. When col_sep is
            # explicit, it's wasted work — the bytes are consumed and rewound. Guard it.
            skip_lines(fh, options) if options[:skip_lines] && options[:col_sep]&.to_sym == :auto
            options[:col_sep] = guess_column_separator(fh, options) if options[:col_sep]&.to_sym == :auto
            fh.rewind
            @file_line_count = 0
            @csv_line_count = 0
          else
            fh.peek
            options[:row_sep] = guess_line_ending(fh, options) if options[:row_sep]&.to_sym == :auto
            rewind_buffer(fh)
            skip_lines(fh, options) if options[:skip_lines] && options[:col_sep]&.to_sym == :auto
            options[:col_sep] = guess_column_separator(fh, options) if options[:col_sep]&.to_sym == :auto
            fh.freeze_buffer!
            rewind_buffer(fh)
          end
        end

        skip_lines(fh, options) if options[:skip_lines] # skip comments

        # NOTE: we are no longer using header_size
        lines = SmarterCSV::LineLookahead.new(fh, options)
        @headers, _header_size = process_headers(lines, options)
        @headerA = @headers # @headerA is deprecated, use @headers

        $stderr.puts "Effective headers:\n#{pp(@headers)}\n" if @verbose == :debug

        header_validations(@headers, options)

        # Precompute column filter sets for only_headers / except_headers (O(1) lookup per row)
        @only_headers_set   = options[:only_headers]   ? Set.new(options[:only_headers])   : nil
        @except_headers_set = options[:except_headers] ? Set.new(options[:except_headers]) : nil

        # Precompute column-filter bitmap for the C extension.
        #
        # The bitmap is a loop invariant — headers and filter settings never change between rows.
        # We store it as a packed binary String so C can copy it with a single memcpy instead of
        # N rb_ary_entry calls per row.  early_exit_after and keep_extra_cols are pre-stored so
        # C reads them with O(1) hash lookups rather than recomputing per row.
        if @only_headers_set || @except_headers_set
          keep_flags = @headers.map { |h| @only_headers_set ? @only_headers_set.include?(h) : !@except_headers_set.include?(h) }
          options[:_keep_bitmap]       = keep_flags.map { |f| f ? 1 : 0 }.pack('C*').freeze
          options[:_keep_extra_cols]   = @only_headers_set ? false : true
          options[:_early_exit_after]  = (@only_headers_set && !options[:strict]) ? (keep_flags.rindex(true) || -1) : -1
          options[:_keep_cols]         = nil # nil signals C: "filter active, check _keep_bitmap"
        else
          options[:_keep_cols] = false # sentinel: no filtering active — C skips all bitmap paths
          # Do NOT insert _keep_bitmap/_keep_extra_cols/_early_exit_after when unused.
          # Keeping the options hash as small as possible avoids hash table resize and
          # keeps all 10 per-row rb_hash_aref lookups hitting the same cache lines.
        end

        # Precompute all hot-path strategy ivars once — eliminates per-row option lookups
        # and method-dispatch overhead in the main loop.
        #
        # @quote_escaping_backslash / @quote_escaping_double may already exist if
        # parse_with_auto_fallback ran during header parsing (lazily created there).
        # Ensure they exist and carry the now-final _keep_cols (and bitmap keys only when active).
        @stops_early = options.fetch(:_early_exit_after, -1) >= 0 # headers: { only: }
        @quote_escaping_backslash ||= options.merge(quote_escaping: :backslash)
        @quote_escaping_double    ||= options.merge(quote_escaping: :double_quotes)
        @quote_escaping_backslash[:_keep_cols] = options[:_keep_cols]
        @quote_escaping_double[:_keep_cols]    = options[:_keep_cols]
        if @only_headers_set || @except_headers_set
          %i[_keep_bitmap _keep_extra_cols _early_exit_after].each do |k|
            @quote_escaping_backslash[k] = options[k]
            @quote_escaping_double[k]    = options[k]
          end
        end

        @quote_escaping_auto = options[:quote_escaping] == :auto
        @use_acceleration    = options[:acceleration] && has_acceleration
        # The C ParseContext stores separators and the extra-column prefix in fixed-size
        # buffers (col_sep 7 bytes, row_sep 15, missing_header_prefix 63) and would
        # silently truncate anything longer — fall back to the pure-Ruby parser for such
        # exotic options; it handles any length.
        if @use_acceleration
          @use_acceleration = false if options[:col_sep].is_a?(String) && options[:col_sep].bytesize > 7
          @use_acceleration = false if options[:row_sep].is_a?(String) && options[:row_sep].bytesize > 15
          @use_acceleration = false if options[:missing_header_prefix].is_a?(String) && options[:missing_header_prefix].bytesize > 63
        end

        # The single options hash used on the hot path — for :auto we always try backslash
        # first (C downgrades to RFC internally via Opt #5 when no backslash is found).
        @hot_path_options = @quote_escaping_auto ? @quote_escaping_backslash : options

        # Build ParseContext objects once after headers are known.
        # Eliminates ~10 rb_hash_aref calls per row by pre-baking all loop-invariant
        # options into a C struct accessed via direct pointer dereference.
        if @use_acceleration
          hot_opts    = @hot_path_options
          double_opts = @quote_escaping_double
          @parse_ctx        = SmarterCSV::Parser.new_parse_context_c(@headers, hot_opts)
          @parse_ctx_double = SmarterCSV::Parser.new_parse_context_c(@headers, double_opts)
        end

        # Key-cleanup flags — computed once, checked per row via cheap ivar reads.
        # hash.delete(nil) / hash.delete('') only occur when key_mapping maps a header to nil/"".
        # hash.delete(:"") also catches empty headers produced by ,, in the CSV.
        # A nil header (key_mapping to nil, or nil in user_provided_headers) drops the column
        @delete_nil_keys   = !!options[:key_mapping] || @headers.include?(nil)
        # Empty header keys are :"" with symbol keys, '' with strings_as_keys / keep_original_headers
        @delete_empty_keys = !!options[:key_mapping] || @headers.include?(:"") || @headers.include?('')

        # Cache field_size_limit as an ivar (nil when unset → one nil-check per row, no method calls).
        @field_size_limit = options[:field_size_limit]

        # in case we use chunking.. we'll need to set it up..
        if options[:chunk_size].to_i > 0
          use_chunks = true
          chunk_size = options[:chunk_size].to_i
          @chunk_count = 0
          chunk = []
        else
          use_chunks = false
        end

        # --- INSTRUMENTATION HOOKS ---
        # on_start / on_chunk / on_complete are optional callables (nil by default).
        # Hooks only fire from `process` (library-controlled iteration). Enumerator
        # modes (each / each_chunk) do not fire hooks — the caller owns the lifecycle.
        on_start    = options[:on_start]
        on_chunk    = options[:on_chunk]
        on_complete = options[:on_complete]
        start_time  = Process.clock_gettime(Process::CLOCK_MONOTONIC) if on_start || on_complete

        if on_start
          # Same path-vs-IO distinction as the File.open above: an already-open IO responds
          # to #gets and we can't know its on-disk size, so we report its class name. A
          # path-like input (String, or a Pathname via #to_path) gets its path and file size.
          input_meta = if @input.respond_to?(:gets)
                         { input: @input.class.name, file_size: nil }
                       else
                         path = @input.respond_to?(:to_path) ? @input.to_path : @input
                         { input: path, file_size: (File.size(path) rescue nil) }
                       end
          on_start.call(input_meta.merge(col_sep: options[:col_sep], row_sep: options[:row_sep]))
        end

        # now on to processing all the rest of the lines in the CSV file:
        while (line = next_line_with_counts(lines, options))

          # replace invalid byte sequence in UTF-8 with question mark to avoid errors
          line = enforce_utf8_encoding(line, options) if @enforce_utf8

          $stderr.print "processing file line %10d, csv line %10d\r" % [@file_line_count, @csv_line_count] if @verbose == :debug

          next if options[:comment_regexp] && line =~ options[:comment_regexp] # ignore all comment lines if there are any

          # Snapshot line counters before multiline stitching so error records reflect
          # where the bad row started, not where it failed.
          bad_row_start_csv_line  = @csv_line_count
          bad_row_start_file_line = @file_line_count

          begin
            # --- PARSE (inlined — no method-wrapper overhead on the hot path) ---
            # Replaces: process_line_to_hash → parse_line_to_hash → parse_line_to_hash_auto
            # All routing decisions are pre-baked into ivars set up after header processing.
            if @use_acceleration
              hash, data_size, may_continue = parse_line_to_hash_ctx_c(line, @parse_ctx)
              # :auto only: if unclosed quote AND backslash present, RFC may close it differently
              if @quote_escaping_auto && data_size == -1 && line.include?('\\')
                hash, data_size, may_continue = parse_line_to_hash_ctx_c(line, @parse_ctx_double)
              end
            else
              has_quotes = line.include?(@quote_char)
              hash, data_size, may_continue = parse_line_to_hash_ruby(line, @headers, @hot_path_options, has_quotes)
              if @quote_escaping_auto && data_size == -1 && line.include?('\\')
                hash, data_size, may_continue = parse_line_to_hash_ruby(line, @headers, @quote_escaping_double, has_quotes)
              end
            end

            # The line may end inside a quoted field: the following lines decide if the row continues.
            data_size = -1 if may_continue && row_continues?(line, lines)

            # --- MULTILINE STITCH ---
            # data_size == -1 means the parser saw an unclosed quoted field at end-of-line.
            # Fetch the next physical line, append, and re-parse until the field closes.
            while data_size == -1
              next_line = lines.gets(options[:row_sep])
              raise MalformedCSV, "Unclosed quoted field detected in multiline data" if next_line.nil?

              next_line = enforce_utf8_encoding(next_line, options) if @enforce_utf8
              line += next_line
              @file_line_count += 1
              $stderr.print "\nline contains unclosed quoted field, including content through file line %d\n" % @file_line_count if @verbose == :debug

              # DoS guard: prevent runaway multiline accumulation (vectors: never-closing quote, huge embedded content)
              if @field_size_limit && line.bytesize > @field_size_limit
                raise SmarterCSV::FieldSizeLimitExceeded,
                      "Multiline field exceeds field_size_limit of #{@field_size_limit} bytes " \
                      "(accumulated #{line.bytesize} bytes)"
              end

              # Opt #8 (memchr guard): if the newly appended line contains no quote character,
              # it cannot close the currently open quoted field — skip the full re-parse and
              # keep accumulating physical lines.  String#include? uses memchr internally (C speed).
              next unless next_line.include?(@quote_char)

              if @use_acceleration
                # :nocov:
                hash, data_size, may_continue = parse_line_to_hash_ctx_c(line, @parse_ctx)
                if @quote_escaping_auto && data_size == -1 && line.include?('\\')
                  hash, data_size, may_continue = parse_line_to_hash_ctx_c(line, @parse_ctx_double)
                end
                # :nocov:
              else
                # Optimization #18: use detect_multiline as a cheap gate before attempting a full
                # Ruby re-parse on the growing stitched line. detect_multiline_strict now uses
                # byteindex skip-ahead (Opt #17) and is faster than parse_line_to_hash_ruby on
                # the same content. Saves N-2 wasted full parses per multiline row.
                # With headers: { only: }, open quotes after the last wanted column are handled below.
                next if !@stops_early && detect_multiline(line, options)

                has_quotes = true # we know the line has quotes — we've been stitching a quoted field
                hash, data_size, may_continue = parse_line_to_hash_ruby(line, @headers, @hot_path_options, has_quotes)
                if @quote_escaping_auto && data_size == -1 && line.include?('\\')
                  hash, data_size, may_continue = parse_line_to_hash_ruby(line, @headers, @quote_escaping_double, has_quotes)
                end
              end
              data_size = -1 if may_continue && row_continues?(line, lines)
            end

            # --- EXTRA COLUMNS ---
            if data_size > @headers.size
              raise SmarterCSV::HeaderSizeMismatch, "extra columns detected on line #{@file_line_count}" if options[:missing_headers] == :raise

              while @headers.size < data_size
                @headers << "#{options[:missing_header_prefix]}#{@headers.size + 1}".to_sym
              end
            end

            next if hash.nil?

            # --- FIELD SIZE LIMIT CHECK ---
            # Pre-filter: if the raw line fits within the limit, no individual field can exceed it
            # (a field is always a substring of its row). Only iterate over values for large rows.
            if @field_size_limit && line.bytesize > @field_size_limit
              hash.each_value do |v|
                if v.is_a?(String) && v.bytesize > @field_size_limit
                  raise SmarterCSV::FieldSizeLimitExceeded,
                        "Field exceeds field_size_limit of #{@field_size_limit} bytes (got #{v.bytesize} bytes)"
                end
              end
            end

            # --- COLUMN SELECTION ---
            hash.select! { |k, _| @only_headers_set.include?(k) }   if @only_headers_set
            hash.reject! { |k, _| @except_headers_set.include?(k) } if @except_headers_set

            # --- HASH CLEANUP & TRANSFORMATIONS ---
            if @use_acceleration
              # C already applied: remove_empty_values, convert_values_to_numeric, remove_zero_values.
              # Remove nil/"" keys left by key_mapping or empty CSV headers.
              if @delete_nil_keys
                hash.delete(nil)
                hash.delete('')
              end
              if @delete_empty_keys
                hash.delete(:"")
                hash.delete('')
              end

              if options[:nil_values_matching]
                # The C parser deferred numeric conversion and zero-removal (see
                # defer_value_transforms_to_ruby in the extension), so run the full Ruby
                # pipeline: nil-matching on the raw strings first, then zero-removal,
                # numeric conversion, and value_converters — the pure-Ruby-path order.
                hash = hash_transformations(hash, options)
              elsif options[:value_converters]
                options[:value_converters].each do |key, converter|
                  hash[key] = converter.respond_to?(:convert) ? converter.convert(hash[key]) : converter.call(hash[key]) if hash.key?(key)
                end
              end
            else
              hash = hash_transformations(hash, options)
            end

            next if options[:remove_empty_hashes] && hash.empty?

            $stderr.puts "CSV Line #{@file_line_count}: #{pp(hash)}" if @verbose == :debug
            # optional adding of csv_line_number to the hash to help debugging
            hash[:csv_line_number] = @csv_line_count if options[:with_line_numbers]
          rescue SmarterCSV::Error, EOFError => e
            raise if options[:on_bad_row] == :raise

            handle_bad_row(e, line, bad_row_start_csv_line, bad_row_start_file_line, options)
            next
          end

          # process the chunks or the resulting hash
          if use_chunks
            chunk << hash # append temp result to chunk

            if chunk.size >= chunk_size || lines.eof? # if chunk if full, or EOF reached
              on_chunk&.call({ chunk_number: @chunk_count + 1, rows_in_chunk: chunk.size, total_rows_so_far: @csv_line_count })
              # do something with the chunk
              if block_given?
                yield chunk, @chunk_count # do something with the hashes in the chunk in the block
              else
                @result << chunk.dup # Append chunk to result (use .dup to keep a copy after we do chunk.clear)
              end
              @chunk_count += 1
              chunk.clear # re-initialize for next chunk of data
            else
              # the last chunk may contain partial data, which is handled below
            end
            # while a chunk is being filled up we don't need to do anything else here

          else # no chunk handling
            if block_given?
              yield [hash], @chunk_count # do something with the hash in the block (better to use chunking here)
              @chunk_count += 1
            else
              @result << hash
            end
          end
        end

        # print new line to retain last processing line message
        $stderr.print "\n" if @verbose == :debug

        # handling of last chunk:
        if !chunk.nil? && chunk.size > 0
          on_chunk&.call({ chunk_number: @chunk_count + 1, rows_in_chunk: chunk.size, total_rows_so_far: @csv_line_count })
          # do something with the chunk
          if block_given?
            yield chunk, @chunk_count # do something with the hashes in the chunk in the block
          else
            @result << chunk.dup # Append chunk to result (use .dup to keep a copy after we do chunk.clear)
          end
          @chunk_count += 1
          # chunk = [] # initialize for next chunk of data
        end

        if on_complete
          on_complete.call({
                             total_rows: @csv_line_count,
                             total_chunks: @chunk_count,
                             duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time,
                             bad_rows: @errors[:bad_row_count] || 0,
                           })
        end
      ensure
        fh.close if fh.respond_to?(:close)
      end

      if block_given?
        @chunk_count # when we do processing through a block we only care how many chunks we processed
      else
        @result # returns either an Array of Hashes, or an Array of Arrays of Hashes (if in chunked mode)
      end
    end

    def count_quote_chars(line, quote_char, col_sep = ",", quote_escaping = :double_quotes)
      return 0 if line.nil? || quote_char.nil? || quote_char.empty?

      # Use C extension for performance if available (avoids creating a String object per character)
      if @has_acceleration && SmarterCSV::Parser.respond_to?(:count_quote_chars_c)
        return SmarterCSV::Parser.count_quote_chars_c(line, quote_char, col_sep, quote_escaping == :backslash)
      end

      # Fallback to Ruby implementation
      if quote_escaping == :backslash
        # Backslash mode: must walk character-by-character to track escape state
        count = 0
        escaped = false

        line.each_char do |char|
          if char == '\\' && !escaped
            escaped = true
          else
            if char == quote_char && !escaped
              count += 1
            end
            escaped = false
          end
        end
        count
      else
        # Optimization #3: double_quotes mode — use String#count (single C call,
        # no per-character String allocation)
        line.count(quote_char)
      end
    end

    # Returns [escaped_count, rfc_count] for :auto mode dual counting.
    # escaped_count: quote chars not preceded by odd backslashes
    # rfc_count: all quote chars (backslash has no special meaning)
    def count_quote_chars_auto(line, quote_char, col_sep = ",")
      return [0, 0] if line.nil? || quote_char.nil? || quote_char.empty?

      if @has_acceleration && SmarterCSV::Parser.respond_to?(:count_quote_chars_auto_c)
        return SmarterCSV::Parser.count_quote_chars_auto_c(line, quote_char, col_sep)
      end

      # Optimization #3: rfc_count uses String#count (single C call)
      rfc_count = line.count(quote_char)

      # Optimization #9: if no backslashes in line, escaped_count == rfc_count
      # (no escaping possible), skip the character-by-character walk entirely.
      unless line.include?('\\')
        return [rfc_count, rfc_count]
      end

      # escaped_count needs character-by-character walk for backslash tracking
      escaped_count = 0
      escaped = false

      line.each_char do |char|
        if char == quote_char
          escaped_count += 1 unless escaped
          escaped = false
        elsif char == '\\'
          escaped = !escaped
        else
          escaped = false
        end
      end

      [escaped_count, rfc_count]
    end

    private

    # Records a warning into the histogram and emits it to the warning sink.
    # `@warnings` is an Array of unique (type, code) records with a `count` field.
    # `@warnings_by_key` is a dedup map keyed by `[type, code]` — key shape must
    # stay fixed to keep both structures bounded by distinct codes, not by calls.
    # The block form avoids string allocation on dedup-hit: on a repeat call we
    # increment count and return without yielding the block.
    # `dedup: false` bypasses the dedup map (still appends a new record per call);
    # reserve for per-occurrence warnings where each call carries distinct info.
    # `severity:` controls the Rails.logger level (`:debug`/`:info`/`:warn`/`:error`/`:fatal`);
    # the non-Rails fallback is always `Kernel#warn` regardless of severity.
    # `type` is purely a semantic grouping for callers iterating reader.warnings.
    def record_warning(type:, code:, severity: :warn, dedup: true)
      key = [type, code]
      if dedup && (existing = @warnings_by_key[key])
        existing[:count] += 1
        return
      end

      message = yield
      record = { type: type, code: code, severity: severity, message: message, count: 1 }
      @warnings << record
      @warnings_by_key[key] = record if dedup

      if @has_rails_logger
        ::Rails.logger.public_send(severity, "SmarterCSV: #{message}")
      else
        warn "SmarterCSV: #{message}"
      end
    end

    # True when the IO is genuinely seekable — i.e. rewind will succeed at the kernel
    # level, not just the Ruby method table. IO.pipe readers respond to :rewind but
    # raise at the kernel layer when called; probing #pos surfaces that at decision time.
    # Rescue SystemCallError (parent of all Errno::*) because the exact subclass varies
    # by Ruby implementation: MRI raises Errno::ESPIPE, jruby raises Errno::EPIPE.
    def seekable?(io)
      return false unless io.respond_to?(:rewind)

      io.pos if io.respond_to?(:pos)
      true
    rescue SystemCallError, IOError, NotImplementedError
      false
    end

    # Determine if a line has unbalanced quotes requiring multiline stitching.
    # For :auto mode, uses dual counting to avoid false multiline detection.
    # For :standard quote_boundary mode, uses a full state machine so that
    # mid-field quotes (which are literals in standard mode) do not trigger stitching.
    # Optimization #8: skip quote counting entirely when line has no quote chars.
    def detect_multiline(line, options)
      return false unless line.include?(options[:quote_char])

      if options[:quote_boundary] == :standard
        case options[:quote_escaping]
        when :backslash
          detect_multiline_strict(line, options, true)
        when :auto
          if line.include?('\\')
            # :auto parses with backslash semantics first and retries with RFC semantics
            # (see @hot_path_options / @quote_escaping_double) — the row is only still
            # open if BOTH interpretations leave the quote open, mirroring the dual
            # counting in the non-strict branch below.
            detect_multiline_strict(line, options, true) && detect_multiline_strict(line, options, false)
          else
            detect_multiline_strict(line, options, false)
          end
        else
          detect_multiline_strict(line, options, false)
        end
      elsif options[:quote_escaping] == :auto
        escaped_count, rfc_count = count_quote_chars_auto(line, options[:quote_char], options[:col_sep])
        # If backslash-aware count is even → line is self-contained either way
        # If backslash-aware count is odd AND rfc_count is also odd → truly multiline
        # If backslash-aware count is odd AND rfc_count is even → NOT multiline
        #   (the RFC interpretation closes all fields on this line)
        escaped_count.odd? && rfc_count.odd?
      else
        count_quote_chars(line, options[:quote_char], options[:col_sep], options[:quote_escaping]).odd?
      end
    end

    # Boundary-aware multiline detection for quote_boundary: :standard mode.
    # Walks the line as a state machine tracking quote state only for boundary quotes.
    # A quote only opens/closes a quoted field if it appears at a field boundary
    # (start of field, or after leading whitespace when strip_whitespace is true).
    # Mid-field quotes are treated as literals and do not affect quote state.
    #
    # Optimization #17: single-char col_sep fast path uses byteindex skip-ahead
    # (mirrors Opt #10/#12 in parse_csv_line_ruby) so that:
    #   - inside a quoted field: jump directly to next quote char via C-level byteindex
    #   - inside an unquoted field: jump directly to next col_sep via C-level byteindex
    # This makes detect_multiline_strict competitive with parse_csv_line_ruby on the same
    # content, enabling it to serve as a cheap gate in the stitch loop (Opt #18).
    def detect_multiline_strict(line, options, allow_escaped_quotes = options[:quote_escaping] == :backslash)
      col_sep = options[:col_sep]
      quote   = options[:quote_char]
      strip   = options[:strip_whitespace]
      row_sep = options[:row_sep]

      col_sep_size  = col_sep.size
      row_sep_size  = row_sep.is_a?(String) ? row_sep.size : 0
      in_quotes     = false
      field_started = false
      # The gate must agree with the parser, or the stitch loop keeps accumulating a row
      # the parser would have closed and fabricates "Unclosed quoted field" at EOF. Two
      # parser behaviors must therefore be modeled here exactly:
      #   - a doubled quote inside a quoted field ("" → ") takes precedence over the
      #     closing-quote check when another byte follows the pair (parser.rb, issue #334);
      #   - with allow_escaped_quotes, a quote preceded by an odd number of backslashes is
      #     escaped → literal, never a closing quote (detect_multiline passes the flag per
      #     quote_escaping mode; :auto runs both interpretations).

      # Walk the same string the parser parses: parse_line_to_hash_ruby chomps the trailing
      # row separator (String#chomp — for "\n" that also removes a trailing "\r\n" or "\r")
      # before parsing. Without this, a terminal doubled quote or a CRLF line ending flips
      # the pair-precedence / close-quote decisions at end-of-line.
      line = line.chomp(row_sep) if row_sep.is_a?(String)

      if col_sep.bytesize == 1
        # Fast path: byte-level scanning with byteindex skip-ahead (Opt #17).
        # Gated on bytesize, not size: a one-character multi-byte separator (e.g. 'é')
        # must take the character-level path below — byte scanning would match its
        # first byte inside other characters sharing that lead byte.
        col_sep_byte     = col_sep.getbyte(0)
        quote_byte       = quote.getbyte(0)
        row_sep_bytesize = row_sep.is_a?(String) ? row_sep.bytesize : 0
        bytesize         = line.bytesize
        byteindex_available = SmarterCSV::Parser::BYTEINDEX_AVAILABLE
        i = 0

        while i < bytesize
          if in_quotes
            # Opt #10 mirror: jump directly to next quote using C-level byteindex (MRI Ruby ≥ 3.2).
            # Fallback for older Ruby / JRuby: manual getbyte loop — kept inline to avoid
            # method-call frame overhead in this hot loop (see BYTEINDEX_AVAILABLE in parser.rb).
            next_q = if byteindex_available
                       line.byteindex(quote, i)
                     else
                       j = i
                       j += 1 while j < bytesize && line.getbyte(j) != quote_byte
                       j < bytesize ? j : nil
                     end
            return true if next_q.nil? # no closing quote → line is incomplete

            i = next_q
            b = quote_byte
          elsif field_started
            # Opt #12 mirror: unquoted field in progress — jump to next col_sep using C-level
            # byteindex (MRI Ruby ≥ 3.2). Fallback for older Ruby / JRuby: manual getbyte loop —
            # kept inline for the same reason as the Opt #10 mirror above.
            # byteindex requires a character-boundary offset — after stepping over the first
            # byte of a multi-byte character, i is mid-character (a UTF-8 continuation byte),
            # so use the byte loop there.
            next_sep = if byteindex_available && (line.getbyte(i) & 0xC0) != 0x80
                         line.byteindex(col_sep, i)
                       else
                         j = i
                         j += 1 while j < bytesize && line.getbyte(j) != col_sep_byte
                         j < bytesize ? j : nil
                       end
            break if next_sep.nil? # no more separators → end of line, not multiline

            i = next_sep
            b = col_sep_byte
          else
            b = line.getbyte(i)
          end

          if b == col_sep_byte && !in_quotes
            field_started = false
          elsif b == quote_byte
            if in_quotes
              escaped = false
              if allow_escaped_quotes
                k = i - 1
                k -= 1 while k >= 0 && line.getbyte(k) == 0x5C # '\\'
                escaped = (i - 1 - k).odd?
              end
              unless escaped # escaped quote → literal, stays inside the quoted field
                next_i = i + 1
                if next_i + 1 < bytesize && line.getbyte(next_i) == quote_byte
                  # doubled quote ("" → ") with another byte following: consume the pair,
                  # stay inside the quoted field (precedence over the closing-quote check;
                  # terminal "" keeps the parser's lenient close — see parse_csv_line_ruby)
                  i = next_i
                # closing quote: only valid if followed by col_sep, row_sep, or end of line
                elsif next_i >= bytesize ||
                      line.getbyte(next_i) == col_sep_byte ||
                      (row_sep_bytesize > 0 && line.byteslice(next_i, row_sep_bytesize) == row_sep)
                  in_quotes     = false
                  field_started = true
                end
                # else: quote inside quoted field → literal
              end
            elsif !field_started # at field boundary: open quoted field
              in_quotes     = true
              field_started = true
            end
            # else: mid-field quote → literal, no state change
          else
            unless in_quotes
              # rubocop:disable Style/MultipleComparison -- two direct == comparisons are faster than Array#include? in this hot loop
              field_started = true unless strip && (b == 32 || b == 9) # ' ' == 32, '\t' == 9
              # rubocop:enable Style/MultipleComparison
            end
          end
          i += 1
        end
      else
        # Multi-char col_sep: character-by-character (original path)
        line_size = line.size
        i = 0

        while i < line_size
          # Check for column separator (only outside quotes)
          if !in_quotes && line[i...i + col_sep_size] == col_sep
            field_started = false
            i += col_sep_size
            next
          end

          if line[i] == quote
            if in_quotes
              escaped = false
              if allow_escaped_quotes
                k = i - 1
                k -= 1 while k >= 0 && line[k] == '\\'
                escaped = (i - 1 - k).odd?
              end
              unless escaped # escaped quote → literal, stays inside the quoted field
                next_i = i + 1
                if next_i + 1 < line_size && line[next_i] == quote
                  # doubled quote ("" → ") with another character following: consume the
                  # pair, stay inside the quoted field (see byte path above)
                  i = next_i
                # closing quote: only valid if followed by col_sep, row_sep, or end of line
                elsif next_i >= line_size ||
                      line[next_i...next_i + col_sep_size] == col_sep ||
                      (row_sep_size > 0 && line[next_i...next_i + row_sep_size] == row_sep)
                  in_quotes     = false
                  field_started = true
                end
                # else: quote inside quoted field → literal
              end
            elsif !field_started # at field boundary: open quoted field
              in_quotes     = true
              field_started = true
            end
            # else: mid-field quote → literal, no state change
          elsif !in_quotes
            # Non-quote character: track whether field has started
            if strip # -- two direct == comparisons are faster than Array#include? in this hot loop
              field_started = true unless [' ', "\t"].include?(line[i])
            else
              field_started = true
            end
          end
          i += 1
        end
      end

      in_quotes # true → line ends inside a quoted field → needs stitching
    end

    protected

    # SEE: https://github.com/rails/rails/blob/32015b6f369adc839c4f0955f2d9dce50c0b6123/activesupport/lib/active_support/core_ext/object/blank.rb#L121
    # and in the future we might also include UTF-8 space characters: https://www.compart.com/en/unicode/category/Zs
    BLANK_RE = /\A[[:space:]]*\z/.freeze # Unicode whitespace, same as Rails' String#blank?

    # Optimization #5: fast-path empty string and nil checks before regex
    def blank?(value)
      case value
      when String
        # A string with invalid bytes for its encoding would make the regex raise —
        # and it necessarily contains non-blank bytes, so it is not blank.
        value.empty? || (value.valid_encoding? && BLANK_RE.match?(value))
      when NilClass
        true
      when Array
        value.all? { |elem| blank?(elem) }
      when Hash
        value.values.all? { |elem| blank?(elem) } # Focus on values only
      else
        false
      end
    end

    private

    # Called when the parser reports that the row may continue on the next line, see LineLookahead.
    def row_continues?(line, lines)
      # :auto only: backslash escaping may see an open quoted field after the last wanted column
      # which is closed without backslash escaping, e.g. "C:\"
      if @stops_early && @quote_escaping_auto && line.include?('\\')
        _hash, data_size, may_continue = if @use_acceleration
                                           parse_line_to_hash_ctx_c(line, @parse_ctx_double)
                                         else
                                           parse_line_to_hash_ruby(line, @headers, @quote_escaping_double, true)
                                         end
        return false unless may_continue || data_size == -1
      end

      lines.field_continues?(line)
    end

    # Parses a CSV line into a hash, applying transformations and filtering.
    # Returns the finished hash, or nil if the row should be skipped.
    def process_line_to_hash(line, options)
      # --- SPLIT LINE & DATA TRANSFORMATIONS --------------------------------
      # we are now stripping whitespace inside the parse() methods
      # we create additional columns on-the-fly when we find more data fields than headers
      hash, data_size = parse_line_to_hash(line, @headers, options)

      # Unclosed quote at end of line: signal caller to stitch next physical line
      return :needs_more if data_size == -1

      # Handle extra columns (more data fields than headers)
      if data_size > @headers.size
        if options[:missing_headers] == :raise
          raise SmarterCSV::HeaderSizeMismatch, "extra columns detected on line #{@file_line_count}"
        end

        # Update headers array for subsequent rows
        while @headers.size < data_size
          @headers << "#{options[:missing_header_prefix]}#{@headers.size + 1}".to_sym
        end
      end

      # if all values were blank (hash is nil) we ignore this CSV line
      return nil if hash.nil?

      # Apply column selection (only_headers / except_headers)
      hash.select! { |k, _| @only_headers_set.include?(k) }   if @only_headers_set
      hash.reject! { |k, _| @except_headers_set.include?(k) } if @except_headers_set

      # --- HASH TRANSFORMATIONS / POST-FILTERS --------------------------------
      if @use_acceleration
        # C already handled: remove_empty_values, convert_values_to_numeric, remove_zero_values.
        # Remove nil/"" keys left by key_mapping or empty CSV headers.
        if @delete_nil_keys
          hash.delete(nil)
          hash.delete('')
        end
        if @delete_empty_keys
          hash.delete(:"")
          hash.delete('')
        end

        if options[:nil_values_matching]
          # The C parser deferred numeric conversion and zero-removal (see
          # defer_value_transforms_to_ruby in the extension), so run the full Ruby
          # pipeline: nil-matching on the raw strings first, then zero-removal,
          # numeric conversion, and value_converters — the pure-Ruby-path order.
          hash = hash_transformations(hash, options)
        elsif options[:value_converters]
          options[:value_converters].each do |key, converter|
            hash[key] = converter.respond_to?(:convert) ? converter.convert(hash[key]) : converter.call(hash[key]) if hash.key?(key)
          end
        end
      else
        # Ruby fallback: all transformations done in Ruby
        hash = hash_transformations(hash, options)
      end

      # --- HASH VALIDATIONS -------------------------------------------------
      # will go here, and be able to:
      #  - validate correct format of the values for fields
      #  - required fields to be non-empty
      #  - ...
      # -----------------------------------------------------------------------

      return nil if options[:remove_empty_hashes] && hash.empty?

      hash
    end

    def enforce_utf8_encoding(line, options)
      replace = options[:invalid_byte_sequence]
      # ASCII_8BIT (Encoding::BINARY is an alias) has no codepoint mapping above 0x7F,
      # so encode('utf-8', ASCII_8BIT) would replace every non-ASCII byte. Relabel as
      # UTF-8 first so encode() treats the bytes as already-UTF-8 and only replaces
      # sequences that are actually invalid.
      line = line.force_encoding('utf-8') if line.encoding == Encoding::ASCII_8BIT
      line.encode('utf-8', line.encoding, invalid: :replace, undef: :replace, replace: replace)
    end

    def handle_bad_row(error, line, start_csv_line, start_file_line, options)
      @errors[:bad_row_count] = (@errors[:bad_row_count] || 0) + 1

      error_record = {
        csv_line_number: start_csv_line,
        file_line_number: start_file_line,
        file_lines_consumed: @file_line_count - start_file_line + 1,
        error_class: error.class,
        error_message: error.message,
      }
      error_record[:raw_logical_line] = line if options[:collect_raw_lines]

      on_bad_row = options[:on_bad_row]
      case on_bad_row
      when :skip
        # counted above; nothing more to collect
      when :collect
        (@errors[:bad_rows] ||= []) << error_record
      else
        # callable
        on_bad_row.call(error_record)
      end

      if options[:bad_row_limit] && @errors[:bad_row_count] > options[:bad_row_limit]
        raise TooManyBadRows, "Bad row limit of #{options[:bad_row_limit]} exceeded (#{@errors[:bad_row_count]} bad rows encountered)"
      end
    end
  end
end
