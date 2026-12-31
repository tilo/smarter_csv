# frozen_string_literal: true

require 'spec_helper'

# With headers: { only: }, parsing stops after the last wanted column. Line breaks in the quoted fields after it still
# belong to the same row, and must not lead to extra rows.
[true, false].each do |acceleration|
  describe "column selection and line breaks in unwanted columns with acceleration: #{acceleration}" do
    let(:options) { { acceleration: acceleration, row_sep: "\n", col_sep: ',' } }

    def process(csv, extra_options = {})
      SmarterCSV.process(StringIO.new(csv), options.merge(headers: { only: [:a] }).merge(extra_options))
    end

    it 'skips the whole row when the wanted column is empty' do
      expect(process("a,b\n,\"x\ny\"\n2,z\n")).to eq [{ a: 2 }]
    end

    it 'skips the whole row when all columns except an unwanted one are empty' do
      csv = "a,b\n,\"say \"\"hi\"\"\nbye\"\n2,z\n"
      expect(process(csv, headers: { except: [:b] })).to eq [{ a: 2 }]
    end

    it 'returns one row when a line in the unwanted column ends with a doubled quote' do
      expect(process("a,b\n1,\"say \"\"hi\"\"\nbye\"\n2,z\n")).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row when the line break is in the last of several quoted columns' do
      expect(process("a,b,c,d\n1,\"p, \"\"q\"\"\",\"\", \"x\ny\"\n2,3,4,5\n")).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row when two unwanted columns contain line breaks' do
      expect(process("a,b,c\n1,\"x\ny\",\"p\nq\"\n2,3,4\n")).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row with \r\n line endings' do
      expect(process("a,b\r\n1,\"x\r\ny\"\r\n2,z\r\n", row_sep: "\r\n")).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row with a column separator of several characters' do
      expect(process("a::b\n1::\"x\ny\"\n2::z\n", col_sep: '::')).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row with quote_boundary: :legacy' do
      expect(process("a,b\n1,\"x\ny\"\n2,z\n", quote_boundary: :legacy)).to eq [{ a: 1 }, { a: 2 }]
    end

    %i[auto double_quotes backslash].each do |quote_escaping|
      it "returns one row with quote_escaping: #{quote_escaping.inspect}" do
        expect(process("a,b\n1,\"x\ny\"\n2,z\n", quote_escaping: quote_escaping)).to eq [{ a: 1 }, { a: 2 }]
      end
    end

    it 'returns one row when the unwanted column contains an escaped quote with quote_escaping: :backslash' do
      expect(process("a,b\n1,\"x\\\"\ny\"\n2,z\n", quote_escaping: :backslash)).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'keeps rows separate when unwanted columns end with a backslash' do
      expect(process("a,b\n1,\"C:\\\"\n2,\",D:\\\"\n3,z\n")).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
    end

    it 'keeps rows separate when an unquoted unwanted column contains a quote' do
      expect(process("a,b,c\n1,5\" pipe,x\n2,\"y\",6\"\n3,4,5\n")).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
    end

    it 'ignores unclosed quotes in several rows' do
      expect(process("a,b\n1,\"x\n2,\"y\n3,z\n")).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
    end

    it 'keeps rows separate when a quoted unwanted column contains a quote that is not doubled' do
      expect(process("a,b,c\n1,\"x\"y\",z\n2,y\"\n3,4,5\n")).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
    end

    it 'keeps rows separate when the line ends with a column separator after an unquoted column with a quote' do
      expect(process("a,b,c\n1,5\" pipe,\n2,6\"\n3,4,5\n")).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
    end

    it 'keeps rows separate when a quote comes after a space with strip_whitespace: false' do
      expect(process("a,b\n1, \"x\n2,y\"\n3,z\n", strip_whitespace: false)).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
    end

    it 'keeps rows separate when closed unwanted columns contain escaped quotes with quote_escaping: :backslash' do
      expect(process("a,b\n1,\"x\\\"y\"\n2,\"z\\\"\"\n3,4\n", quote_escaping: :backslash)).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
    end

    # The C extension counts quotes in one byte.
    [127, 128].each do |count|
      it "returns one row when the line with the line break contains #{(2 * count) + 1} quotes" do
        expect(process("a,b\n1,\"#{'""' * count}x\ny\"\n2,z\n")).to eq [{ a: 1 }, { a: 2 }]
      end
    end

    it 'keeps rows separate when a line contains 256 quotes and all unwanted columns are closed' do
      expect(process("a,b\n1,\"#{'""' * 127}x\"\n2,y\"\n3,z\n", quote_boundary: :legacy)).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
    end

    it 'returns one row when the escaped quote is before the line break with quote_escaping: :backslash and quote_boundary: :legacy' do
      expect(process("a,b\n1,\"x\\\"\ny\"\n2,z\n", quote_escaping: :backslash, quote_boundary: :legacy)).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row when a backslash is the last character before the line break' do
      expect(process("a,b\n1,\"x\\\ny\"\n2,z\n", quote_escaping: :backslash)).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row when unwanted columns contain a part of the column separator' do
      expect(process("a::b::c\n1::x:y::\"p:q\n:s\"\n2::3::4\n", col_sep: '::')).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row when empty unwanted columns come before the line break in a tab-separated file' do
      expect(process("a\tb\tc\td\n1\t\t\t\"x\ny\"\n2\t3\t4\t5\n", col_sep: "\t")).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row with a different quote_char' do
      expect(process("a,b\n1,'x\n\"y'\n2,z\n", quote_char: "'")).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row when the wanted column is between two columns with line breaks' do
      expect(process("a,b,c\n\"p\nq\",1,\"x\ny\"\n2,3,4\n", headers: { only: [:b] })).to eq [{ b: 1 }, { b: 3 }]
    end

    it 'returns one row when the wanted column has a doubled quote at the end of a line' do
      expect(process("a,b\n\"say \"\"hi\"\"\nbye\",\"x\ny\"\n2,z\n")).to eq [{ a: "say \"hi\"\nbye" }, { a: 2 }]
    end

    it 'returns one row for the last row of a file without a line break at the end' do
      expect(process("a,b\n1,z\n2,\"x\ny\"")).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row when a line in the unwanted column looks like a comment' do
      expect(process("a,b\n1,\"x\n# y\"\n# comment\n2,z\n", comment_regexp: /\A#/)).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'returns one row for non-ASCII text in its own encoding' do
      csv = "a,b\n\xE9,\"caf\xE9\ncr\xE8me\"\n2,z\n".dup.force_encoding('ISO-8859-1')
      rows = process(csv, file_encoding: 'iso-8859-1', force_utf8: false)
      expect(rows).to eq [{ a: 'é'.encode(rows.first[:a].encoding) }, { a: 2 }]
    end

    it 'returns complete chunks' do
      csv = "a,b\n1,\"x\ny\"\n2,\"x\ny\"\n3,\"x\ny\"\n4,\"x\ny\"\n"
      expect(process(csv, chunk_size: 2)).to eq [[{ a: 1 }, { a: 2 }], [{ a: 3 }, { a: 4 }]]
    end

    it 'returns the correct line numbers' do
      expect(process("a,b\n1,\"x\ny\"\n2,z\n", with_line_numbers: true)).to eq [{ a: 1, csv_line_number: 2 }, { a: 2, csv_line_number: 3 }]
    end

    it 'returns one row when the unwanted column is closed on the 1,000th following line' do
      expect(process("a,b\n1,\"x\n#{"y\n" * 999}z\"\n2,z\n")).to eq [{ a: 1 }, { a: 2 }]
    end

    it 'keeps rows separate when the unwanted column is not closed within 1,000 lines' do
      expect(process("a,b\n1,\"x\n#{"5,y\n" * 1000}6,z\"\n2,z\n").size).to eq 1003
    end

    it 'does not raise when only the lines read ahead exceed field_size_limit' do
      expect(process("a,b\n1,\"x\n#{"2,ok\n" * 900}", field_size_limit: 4096).size).to eq 901
    end

    # A quote inside a quoted field should be doubled. When it is not, the field is still read up to its closing quote.
    context 'when an unwanted column contains a quote that is not doubled before the line break' do
      {
        'the next line contains the closing quote' => "1,\"x\"y\nz\",w\n",
        'there are several line breaks' => "1,\"x\"y\nk\nz\",w\n",
        'the next line starts with the closing quote' => "1,\"x\"y\n\",w\n",
        'it is not the first unwanted column' => "1,w,\"x\"y\nz\"\n",
        'there is a space before the opening quote' => "1, \"x\"y\nz\",w\n",
        'a closed quoted column comes before it' => "1,\"w\",\"x\"y\nz\"\n",
        'the quote comes after a column separator' => "1,\"x,\"y\nz\",w\n",
        'the quote is followed by a doubled quote' => "1,\"x\"y\"\"z\nz\",w\n",
        'the text after the quote is long' => "1,\"x\"#{'y' * 200}\nz\",w\n",
        'the text before the quote is long' => "1,\"#{'x' * 200}\"y\nz\",w\n",
      }.each do |description, row|
        it "returns one row when #{description}" do
          expect(process("a,b,c\n#{row}2,\"p\",q\n3,r,s\n")).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
        end
      end

      it 'returns one row with \r\n line endings' do
        expect(process("a,b\r\n1,\"x\"y\r\n\"\r\n2,\"p\"\r\n", row_sep: "\r\n")).to eq [{ a: 1 }, { a: 2 }]
      end

      it 'returns one row in a tab-separated file' do
        expect(process("a\tb\n1\t \"x\"y\n\"\n2\t\"p\"\n", col_sep: "\t")).to eq [{ a: 1 }, { a: 2 }]
      end

      it 'returns one row with a column separator of several characters' do
        expect(process("a::b\n1::\"x\"y\n\"\n2::\"p\"\n", col_sep: '::')).to eq [{ a: 1 }, { a: 2 }]
      end

      it 'returns one row when the column also contains an escaped quote with quote_escaping: :backslash' do
        expect(process("a,b,c\n1,\"x\"y\\\"z\n\",w\n2,\"p\",q\n", quote_escaping: :backslash)).to eq [{ a: 1 }, { a: 2 }]
      end

      it 'returns the same rows as without column selection' do
        csv = "a,b,c\n1,\"x\"y\n\",w\n2,\"p\",q\n3,\"r\"s\nt\",u\n"
        all = SmarterCSV.process(StringIO.new(csv), options)
        expect(process(csv)).to eq(all.map { |row| row.slice(:a) })
      end
    end

    # The second row would close an open quoted field. It must stay a row of its own.
    context 'when all quoted fields are closed at the end of the line' do
      {
        'a quoted column contains only a column separator' => '1,",",w',
        'a quoted column contains a quote and a column separator' => '1,"x",y",w',
        'an unquoted column contains two quotes' => '1,x"y"z,w',
        'an unquoted column ends with doubled quotes' => '1,x"",w',
        'a quoted column contains only a doubled quote' => '1,"""",w',
        'the last column is an empty quoted column' => '1,w,""',
      }.each do |description, row|
        it "keeps rows separate when #{description}" do
          expect(process("a,b,c\n#{row}\n2,p\"\n3,r,s\n")).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
        end
      end

      it 'keeps rows separate when the line ends with a column separator after an escaped quote' do
        expect(process("a,b,c\n1,\"x\\\"y\",\n2,p\"\n3,r,s\n", quote_escaping: :backslash)).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
      end
    end

    context 'with a column separator of several characters' do
      it 'keeps rows separate when an unquoted column starts with a part of the separator and a quote' do
        expect(process("a::b::c\n1::w:::\"x\n2::p::q\"\n3::r::s\n", col_sep: '::')).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
      end

      it 'returns one row when an empty column comes before the column with the line break' do
        expect(process("a::b::c\n1::::\"x\"y\n\"\n2::\"p\"::q\n", col_sep: '::')).to eq [{ a: 1 }, { a: 2 }]
      end

      it 'returns one row when the separator ends with a space' do
        expect(process("a, b, c\n1, w, \"x\"y\n\"\n2, \"p\", q\n", col_sep: ', ')).to eq [{ a: 1 }, { a: 2 }]
      end

      it 'keeps rows separate when all quoted columns are closed' do
        expect(process("a::b::c\n1::\"::\"::\"x:\"\n2::p::q\"\n3::r::s\n", col_sep: '::')).to eq [{ a: 1 }, { a: 2 }, { a: 3 }]
      end
    end
  end
end
