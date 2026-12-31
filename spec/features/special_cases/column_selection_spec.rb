# frozen_string_literal: true

fixture_path = 'spec/fixtures'

[true, false].each do |bool|
  describe "column selection (headers: { only: } / { except: }) with#{bool ? ' C-' : 'out '}acceleration" do
    let(:base_options) { { acceleration: bool } }

    # --- headers: { only: } ---

    context "headers: { only: }" do
      it 'returns only the requested columns' do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { only: [:first_name, :last_name] }))
        expect(data).not_to be_empty
        data.each do |row|
          expect(row.keys).to match_array([:first_name, :last_name])
        end
      end

      it 'accepts string input and normalizes to symbols' do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { only: ['first_name', 'last_name'] }))
        data.each do |row|
          expect(row.keys).to match_array([:first_name, :last_name])
        end
      end

      it 'accepts a single symbol (not wrapped in an array)' do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { only: :first_name }))
        data.each do |row|
          expect(row.keys).to match_array([:first_name])
        end
      end

      it 'accepts a single string (not wrapped in an array)' do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { only: 'first_name' }))
        data.each do |row|
          expect(row.keys).to match_array([:first_name])
        end
      end

      it 'returns correct values for the selected columns' do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { only: [:first_name] }))
        expect(data.first[:first_name]).to eq('Dan')
      end

      it 'silently ignores column names not present in the file' do
        expect do
          data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { only: [:first_name, :nonexistent_column] }))
          data.each { |row| expect(row.keys).not_to include(:nonexistent_column) }
        end.not_to raise_error
      end
    end

    # --- headers: { except: } ---

    context "headers: { except: }" do
      it 'excludes the specified columns' do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { except: [:dogs, :cats, :birds, :fish] }))
        data.each do |row|
          expect(row.keys).not_to include(:dogs, :cats, :birds, :fish)
          expect(row.keys).to include(:first_name, :last_name)
        end
      end

      it 'accepts string input and normalizes to symbols' do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { except: ['dogs', 'cats'] }))
        data.each { |row| expect(row.keys).not_to include(:dogs, :cats) }
      end

      it 'accepts a single symbol (not wrapped in an array)' do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { except: :dogs }))
        data.each { |row| expect(row.keys).not_to include(:dogs) }
      end

      it 'accepts a single string (not wrapped in an array)' do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { except: 'dogs' }))
        data.each { |row| expect(row.keys).not_to include(:dogs) }
      end

      it 'silently ignores column names not present in the file' do
        expect do
          data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { except: [:nonexistent_column] }))
          data.each { |row| expect(row.keys).to include(:first_name, :last_name) }
        end.not_to raise_error
      end
    end

    # --- mutual exclusion ---

    it 'raises ValidationError when both headers: { only: } and headers: { except: } are given' do
      expect do
        SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { only: [:first_name], except: [:last_name] }))
      end.to raise_error(SmarterCSV::ValidationError, /cannot use both/)
    end

    # --- element type validation ---

    it 'raises ValidationError when headers: { only: } contains non-String/Symbol elements' do
      expect do
        SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { only: [1, 2] }))
      end.to raise_error(SmarterCSV::ValidationError, /only.*String or Symbol/i)
    end

    it 'raises ValidationError when headers: { except: } contains non-String/Symbol elements' do
      expect do
        SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { except: [1, 2] }))
      end.to raise_error(SmarterCSV::ValidationError, /except.*String or Symbol/i)
    end

    # --- interaction with key_mapping ---

    context "headers: { only: } uses post-mapping names" do
      it 'filters by the mapped name, not the original header' do
        options = base_options.merge(
          key_mapping: { first_name: :given_name, last_name: :surname },
          headers: { only: [:given_name] }
        )
        data = SmarterCSV.process("#{fixture_path}/basic.csv", options)
        data.each do |row|
          expect(row.keys).to eq([:given_name])
        end
        expect(data.first[:given_name]).to eq('Dan')
      end
    end

    context "headers: { except: } uses post-mapping names" do
      it 'excludes by the mapped name, not the original header' do
        options = base_options.merge(
          key_mapping: { first_name: :given_name, last_name: :surname },
          headers: { except: [:surname] }
        )
        data = SmarterCSV.process("#{fixture_path}/basic.csv", options)
        data.each do |row|
          expect(row.keys).not_to include(:surname, :last_name)
          expect(row.keys).to include(:given_name)
        end
      end
    end

    # --- interaction with with_line_numbers ---

    context "headers: { only: } with with_line_numbers: true" do
      it 'always includes :csv_line_number even when not in the only list' do
        options = base_options.merge(headers: { only: [:first_name] }, with_line_numbers: true)
        data = SmarterCSV.process("#{fixture_path}/basic.csv", options)
        data.each do |row|
          expect(row.keys).to include(:first_name, :csv_line_number)
        end
      end
    end

    context "headers: { except: } with with_line_numbers: true" do
      it 'always includes :csv_line_number even when not in the except list' do
        options = base_options.merge(headers: { except: [:last_name] }, with_line_numbers: true)
        data = SmarterCSV.process("#{fixture_path}/basic.csv", options)
        data.each do |row|
          expect(row.keys).to include(:first_name, :csv_line_number)
          expect(row.keys).not_to include(:last_name)
        end
      end
    end

    # --- interaction with extra columns (missing_headers: :auto, the default) ---

    context "headers: { only: } with extra columns in data" do
      it 'silently drops extra columns not in the only list' do
        # basic.csv has 6 columns; headers: { only: } picks 2 — extras are just dropped
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(headers: { only: [:first_name, :last_name] }))
        data.each do |row|
          expect(row.keys).to match_array([:first_name, :last_name])
        end
      end

      it 'raises HeaderSizeMismatch when missing_headers: :raise and data has extra columns' do
        csv = "name,value\nAlice,1,unexpected_extra\n"
        expect do
          SmarterCSV.process(StringIO.new(csv), base_options.merge(headers: { only: [:name] }, missing_headers: :raise))
        end.to raise_error(SmarterCSV::HeaderSizeMismatch)
      end
    end

    # --- C slow path: quoted fields (exercises Section 5 of rb_parse_line_to_hash) ---

    context "with quoted field values (C slow path)" do
      let(:quoted_csv) { "name,notes,value\nAlice,\"hello, world\",42\nBob,plain,99\n" }

      it 'headers: { only: } correctly filters columns containing quoted values' do
        data = SmarterCSV.process(StringIO.new(quoted_csv), base_options.merge(headers: { only: [:name, :value] }))
        expect(data.map { |r| r[:name] }).to eq(%w[Alice Bob])
        expect(data.map { |r| r[:value] }).to eq([42, 99])
        data.each { |row| expect(row.keys).not_to include(:notes) }
      end

      it 'headers: { except: } correctly excludes columns containing quoted values' do
        data = SmarterCSV.process(StringIO.new(quoted_csv), base_options.merge(headers: { except: [:notes] }))
        data.each do |row|
          expect(row.keys).to include(:name, :value)
          expect(row.keys).not_to include(:notes)
        end
      end
    end

    # --- C slow path: multi-char separator (exercises Section 5 of rb_parse_line_to_hash) ---

    context "with multi-char separator (C slow path)" do
      let(:multisep_csv) { "name::notes::value\nAlice::hello::42\nBob::plain::99\n" }

      it 'headers: { only: } correctly filters columns with multi-char col_sep' do
        data = SmarterCSV.process(StringIO.new(multisep_csv), base_options.merge(col_sep: '::', headers: { only: [:name, :value] }))
        expect(data.map { |r| r[:name] }).to eq(%w[Alice Bob])
        expect(data.map { |r| r[:value] }).to eq([42, 99])
        data.each { |row| expect(row.keys).not_to include(:notes) }
      end

      it 'headers: { except: } correctly excludes columns with multi-char col_sep' do
        data = SmarterCSV.process(StringIO.new(multisep_csv), base_options.merge(col_sep: '::', headers: { except: [:notes] }))
        data.each do |row|
          expect(row.keys).to include(:name, :value)
          expect(row.keys).not_to include(:notes)
        end
      end
    end

    # --- C Section 7: nil-padding for short rows (remove_empty_values: false) ---

    context "with short rows and remove_empty_values: false" do
      # Row with fewer fields than headers triggers nil-padding in the C extension.
      # headers: { only: } must suppress padding for excluded columns.
      let(:short_row_csv) { "name,value,extra\nAlice,1\nBob,2,bonus\n" }

      it 'headers: { only: } does not pad excluded columns with nil' do
        data = SmarterCSV.process(StringIO.new(short_row_csv), base_options.merge(
                                                                 headers: { only: [:name] },
                                                                 remove_empty_values: false
                                                               ))
        data.each { |row| expect(row.keys).to match_array([:name]) }
        expect(data.map { |r| r[:name] }).to eq(%w[Alice Bob])
      end

      it 'headers: { except: } does not pad excluded columns with nil' do
        data = SmarterCSV.process(StringIO.new(short_row_csv), base_options.merge(
                                                                 headers: { except: [:value, :extra] },
                                                                 remove_empty_values: false
                                                               ))
        data.each do |row|
          expect(row.keys).to match_array([:name])
          expect(row.keys).not_to include(:value, :extra)
        end
      end
    end

    # --- BUG: headers: { except: } + UNDECLARED extra columns of varying width ---
    # The C ctx parser captures keep_bitmap sized to the declared header width, but @headers grows
    # in-place as undeclared extras appear. Indexing the bitmap by the live (grown) headers_len
    # instead of the captured keep_bitmap_len reads PAST the bitmap allocation (out-of-bounds) and
    # silently drops kept columns on the C path. The Ruby path is correct. Both paths must agree.
    context "headers: { except: } with undeclared extra columns of varying width" do
      it "keeps a later narrower row's extra column (wide row first, then narrower)" do
        csv = "name,value\nAlice,1,bonus_x,bonus_y\nBob,2,bonus_z\n"
        data = SmarterCSV.process(StringIO.new(csv), base_options.merge(headers: { except: [:value] }))
        expect(data).to eq([
                             { name: "Alice", column_3: "bonus_x", column_4: "bonus_y" },
                             { name: "Bob", column_3: "bonus_z" },
                           ])
      end

      it "keeps a MIDDLE extra column on a later wider row (narrow row first, then wider)" do
        csv = "name,value\nBob,2,bonus_z\nAlice,1,bonus_x,bonus_y\n"
        data = SmarterCSV.process(StringIO.new(csv), base_options.merge(headers: { except: [:value] }))
        expect(data).to eq([
                             { name: "Bob", column_3: "bonus_z" },
                             { name: "Alice", column_3: "bonus_x", column_4: "bonus_y" },
                           ])
      end

      # remove_empty_values: false forces the C nil-pad path (the 4th OOB site). For except:,
      # short rows must pad the grown extra columns with nil; the OOB read drops them on the C path.
      it "nil-pads grown extra columns on short rows (remove_empty_values: false)" do
        csv = "name,value\nAlice,1,bonus_x,bonus_y\nBob,2\nCarol,3,bonus_z\n"
        data = SmarterCSV.process(StringIO.new(csv),
                                  base_options.merge(headers: { except: [:value] }, remove_empty_values: false))
        expect(data).to eq([
                             { name: "Alice", column_3: "bonus_x", column_4: "bonus_y" },
                             { name: "Bob", column_3: nil, column_4: nil },
                             { name: "Carol", column_3: "bonus_z", column_4: nil },
                           ])
      end
    end

    # only: is structurally protected (early_exit truncates the returned field count, so headers
    # never grow). Green today; kept as a regression guard so it stays correct after the C fix.
    context "headers: { only: } with undeclared extra columns of varying width" do
      it "drops all undeclared extras and agrees across both paths" do
        csv = "name,value\nAlice,1,bonus_x,bonus_y\nBob,2,bonus_z\n"
        data = SmarterCSV.process(StringIO.new(csv), base_options.merge(headers: { only: [:name] }))
        expect(data).to eq([{ name: "Alice" }, { name: "Bob" }])
      end
    end

    # --- backwards compatibility: deprecated only_headers: / except_headers: still work ---

    it 'deprecated only_headers: still works (emits warning)' do
      expect do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(only_headers: [:first_name]))
        data.each { |row| expect(row.keys).to match_array([:first_name]) }
      end.to output(/DEPRECATION WARNING.*only_headers/).to_stderr
    end

    it 'deprecated except_headers: still works (emits warning)' do
      expect do
        data = SmarterCSV.process("#{fixture_path}/basic.csv", base_options.merge(except_headers: [:dogs]))
        data.each { |row| expect(row.keys).not_to include(:dogs) }
      end.to output(/DEPRECATION WARNING.*except_headers/).to_stderr
    end

    # The whole point of headers: { only: } is the SHORT-CUT: stop parsing each row right
    # after the last wanted column and ignore everything behind it — including extra
    # columns (no :column_N discovery, reader.headers does not grow) and even quote
    # structure in unwanted trailing columns. Both paths must short-cut identically.
    context "headers: { only: } short-cut (stops parsing after the last wanted column)" do
      it 'does not discover extra columns behind the last wanted column' do
        reader = SmarterCSV::Reader.new(StringIO.new("a,b\n1,2,3\n"), base_options.merge(headers: { only: [:a] }))
        rows = reader.process
        expect(rows).to eq [{ a: 1 }]
        expect(reader.headers).to eq [:a, :b]
      end

      it 'ignores an unclosed quote in an unwanted trailing column' do
        data = "a,b\n1,2,\"unclosed\n3,4\n"
        rows = SmarterCSV.process(StringIO.new(data), base_options.merge(headers: { only: [:a] }))
        expect(rows).to eq [{ a: 1 }, { a: 3 }]
      end

      it 'still parses a quoted wanted column correctly' do
        reader = SmarterCSV::Reader.new(StringIO.new("a,b\n\"x,y\",2,3\n"), base_options.merge(headers: { only: [:a] }))
        rows = reader.process
        expect(rows).to eq [{ a: 'x,y' }]
        expect(reader.headers).to eq [:a, :b]
      end
    end

    # A quoted field in an unwanted trailing column can contain line breaks. The lines after
    # the first one belong to the same row and must not be returned as rows of their own.
    context "headers: { only: } with line breaks in an unwanted trailing column" do
      def process(csv, only, options)
        SmarterCSV.process(StringIO.new(csv), options.merge(col_sep: ',', row_sep: "\n", headers: { only: only }))
      end

      it 'returns one row when the unwanted column contains a line break' do
        csv = "a,b\n1,\"x\ny\"\n2,z\n"
        expect(process(csv, [:a], base_options)).to eq [{ a: 1 }, { a: 2 }]
      end

      it 'returns one row when another unwanted column comes before the line break' do
        csv = "a,b,c\n1,2,\"x\ny\"\n3,4,z\n"
        expect(process(csv, [:a], base_options)).to eq [{ a: 1 }, { a: 3 }]
      end

      it 'returns one row when the text after the line break looks like a row' do
        csv = "a,b,c\n1,\"x\n7,8,9\",3\n2,y,z\n"
        expect(process(csv, [:a], base_options)).to eq [{ a: 1 }, { a: 2 }]
      end

      it 'returns one row when the unwanted column contains several line breaks' do
        csv = "a,b,c\n1,2,\"x\n\ny\nz\"\n4,5,6\n"
        expect(process(csv, %i[a b], base_options)).to eq [{ a: 1, b: 2 }, { a: 4, b: 5 }]
      end

      it 'returns one row when a wanted and an unwanted column contain line breaks' do
        csv = "a,b\n\"x\ny\",\"p\nq\"\n2,z\n"
        expect(process(csv, [:a], base_options)).to eq [{ a: "x\ny" }, { a: 2 }]
      end

      it 'returns the same values as without column selection' do
        csv = "id,name,note\n1,Ann,\"first\nsecond, third\"\n2,Bob,\"one\n\"\"two\"\" and\nthree\"\n3,Cid,none\n"
        all = SmarterCSV.process(StringIO.new(csv), base_options)
        expect(process(csv, %i[id name], base_options)).to eq(all.map { |row| row.slice(:id, :name) })
      end

      it 'keeps line breaks in a wanted column when the unwanted column has none' do
        csv = "a,b\n\"x\ny\",\"z\"\n2,3\n"
        expect(process(csv, [:a], base_options)).to eq [{ a: "x\ny" }, { a: 2 }]
      end
    end

    # Same rule as 'ignores an unclosed quote in an unwanted trailing column' above, for a row
    # in which the wanted column contains a line break.
    context "headers: { only: } with an unclosed quote after a wanted column with a line break" do
      it 'ignores the unclosed quote in the unwanted trailing column' do
        csv = "a,b\n\"x\ny\",1,\"unclosed\n"
        rows = SmarterCSV.process(StringIO.new(csv), base_options.merge(col_sep: ',', row_sep: "\n", headers: { only: [:a] }))
        expect(rows).to eq [{ a: "x\ny" }]
      end
    end

    # Column selection must work together with strings_as_keys: the selector values are
    # normalized to the row-key type (Strings in that mode), otherwise nothing matches
    # and every row comes back empty — silent total data loss.
    context "headers: { only: } / { except: } combined with strings_as_keys" do
      it 'selects the requested column using string keys' do
        result = SmarterCSV.process(StringIO.new("name,age\njohn,33\n"), base_options.merge(headers: { only: ['name'] }, strings_as_keys: true))
        expect(result).to eq [{ 'name' => 'john' }]
      end

      it 'selects the requested column when given as a Symbol' do
        result = SmarterCSV.process(StringIO.new("name,age\njohn,33\n"), base_options.merge(headers: { only: [:name] }, strings_as_keys: true))
        expect(result).to eq [{ 'name' => 'john' }]
      end

      it 'excludes the requested column using string keys' do
        result = SmarterCSV.process(StringIO.new("name,age\njohn,33\n"), base_options.merge(headers: { except: ['age'] }, strings_as_keys: true))
        expect(result).to eq [{ 'name' => 'john' }]
      end
    end
  end
end
