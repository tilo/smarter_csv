# frozen_string_literal: true

require 'spec_helper'

# When a line ends with a doubled quote inside a quoted field, the reader checks up to 1,000 following lines to decide if the field continues.

[true, false].each do |acceleration|
  describe "reading ahead after a doubled quote at the end of a line with acceleration: #{acceleration}" do
    let(:options) { { acceleration: acceleration, row_sep: "\n", col_sep: ',' } }

    def process(csv, extra_options = {}, &block)
      SmarterCSV.process(StringIO.new(csv), options.merge(extra_options), &block)
    end

    it 'keeps the field together when it is closed on the 1,000th following line' do
      csv = "id,note\n1,\"say \"\"hi\"\"\n#{"x\n" * 999}bye\"\n2,ok\n"
      expect(process(csv)).to eq [{ id: 1, note: "say \"hi\"\n#{"x\n" * 999}bye" }, { id: 2, note: 'ok' }]
    end

    it 'closes the field at the end of the line when no closing quote follows within 1,000 lines' do
      csv = "id,note\n1,\"say \"\"hi\"\"\n#{"x,y\n" * 1000}bye\"\n2,ok\n"
      data = process(csv)
      expect(data.size).to eq 1003
      expect(data.first).to eq(id: 1, note: 'say "hi"')
      expect(data.last).to eq(id: 2, note: 'ok')
    end

    it 'returns all following rows in order when the field is closed at the end of the line' do
      csv = "id,note\n1,\"abc\"\"\n#{(2..2500).map { |i| "#{i},ok\n" }.join}"
      expect(process(csv).map { |row| row[:id] }).to eq (1..2500).to_a
    end

    it 'closes the field when the following line contains a closing quote only after a misplaced quote' do
      csv = "id,note\n1,\"abc\"\"\n2,\"x\",\"y\"\n3,ok\n"
      expect(process(csv).map { |row| row[:id] }).to eq [1, 2, 3]
    end

    it 'closes the field at the end of the line when joining the lines would leave another field open' do
      csv = "id,note\n1,\"abc\"\"\n\",\"\n3,ok\n"
      expect(process(csv)).to eq [{ id: 1, note: 'abc"' }, { id: ',' }, { id: 3, note: 'ok' }]
    end

    it 'closes the field at the end of the line when joining the lines would misplace a later quote' do
      csv = "id,note\n1,\"abc\"\"\n2,\",x\"\n3,ok\n"
      expect(process(csv)).to eq [{ id: 1, note: 'abc"' }, { id: 2, note: ',x' }, { id: 3, note: 'ok' }]
    end

    it 'keeps the field together when quoted and unquoted fields follow it' do
      csv = "id,note,a,b,c\n1,\"say \"\"hi\"\"\nbye\",x, \"y, \"\"z\"\"\",\"\"\n2,ok,1,2,3\n"
      expect(process(csv)).to eq [{ id: 1, note: "say \"hi\"\nbye", a: 'x', b: 'y, "z"' }, { id: 2, note: 'ok', a: 1, b: 2, c: 3 }]
    end

    it 'keeps the field together when a later field of the row also has line breaks' do
      csv = "id,note,more\n1,\"say \"\"hi\"\"\nbye\",\"x\ny\"\n2,ok,z\n"
      expect(process(csv)).to eq [{ id: 1, note: "say \"hi\"\nbye", more: "x\ny" }, { id: 2, note: 'ok', more: 'z' }]
    end

    it 'keeps the field together when the closing quote comes after a backslash' do
      csv = "id,path\n1,\"drive \"\"C\"\"\nD:\\\"\n2,\"ok\"\n"
      expect(process(csv)).to eq [{ id: 1, path: "drive \"C\"\nD:\\" }, { id: 2, path: 'ok' }]
    end

    it 'keeps two such fields in one row together' do
      csv = "id,a,b\n1,\"one \"\"x\"\"\ntwo\",\"three \"\"y\"\"\nfour\"\n2,c,d\n"
      expect(process(csv)).to eq [{ id: 1, a: "one \"x\"\ntwo", b: "three \"y\"\nfour" }, { id: 2, a: 'c', b: 'd' }]
    end

    it 'keeps non-ASCII text unchanged in its own encoding' do
      csv = "id,note\n1,\"caf\xE9 \"\"x\"\"\ncr\xE8me\"\n2,ok\n".dup.force_encoding('ISO-8859-1')
      note = process(csv, file_encoding: 'iso-8859-1', force_utf8: false).first[:note]
      expect(note).to eq "café \"x\"\ncrème".encode(note.encoding)
    end

    it 'reports the correct line numbers for a bad row after a field closed at the end of the line' do
      csv = "id,note\n1,\"abc\"\"\n2,ok\n3,x,extra\n4,ok\n"
      reader = SmarterCSV::Reader.new(StringIO.new(csv), options.merge(on_bad_row: :collect, missing_headers: :raise))
      expect(reader.process.map { |row| row[:id] }).to eq [1, 2, 4]
      expect(reader.errors[:bad_rows].map { |row| [row[:csv_line_number], row[:file_line_number]] }).to eq [[4, 4]]
    end

    it 'reports the correct line numbers for a bad row after a field with several lines' do
      csv = "id,note\n1,\"say \"\"hi\"\"\nbye\"\n2,ok\n3,x,extra\n4,ok\n"
      reader = SmarterCSV::Reader.new(StringIO.new(csv), options.merge(on_bad_row: :collect, missing_headers: :raise))
      expect(reader.process.map { |row| row[:id] }).to eq [1, 2, 4]
      expect(reader.errors[:bad_rows].map { |row| [row[:csv_line_number], row[:file_line_number]] }).to eq [[4, 5]]
    end

    it 'keeps the field together when it fits into field_size_limit' do
      csv = "id,note\n1,\"say \"\"hi\"\"\n#{'x' * 4000}\"\n2,ok\n"
      expect(process(csv, field_size_limit: 4096)).to eq [{ id: 1, note: "say \"hi\"\n#{'x' * 4000}" }, { id: 2, note: 'ok' }]
    end

    it 'does not raise when only the lines read ahead exceed field_size_limit' do
      csv = "id,note\n1,\"abc\"\"\n#{"2,ok\n" * 900}"
      expect(process(csv, field_size_limit: 4096).size).to eq 901
    end

    it 'returns all chunks when the last rows were read ahead' do
      csv = "id,note\n1,\"abc\"\"\n2,b\n3,c\n4,d\n"
      expect(process(csv, chunk_size: 2).map { |chunk| chunk.map { |row| row[:id] } }).to eq [[1, 2], [3, 4]]
    end

    it 'skips comments and empty lines which were read ahead' do
      csv = "id,note\n1,\"abc\"\"\n# comment\n\n2,ok\n"
      expect(process(csv, comment_regexp: /\A#/)).to eq [{ id: 1, note: 'abc"' }, { id: 2, note: 'ok' }]
    end

    it 'works with input that cannot be rewound' do
      input, output = IO.pipe
      output.write("id,note\n1,\"say \"\"hi\"\"\nbye\"\n2,\"abc\"\"\n3,ok\n")
      output.close
      expect(SmarterCSV.process(input, options)).to eq [{ id: 1, note: "say \"hi\"\nbye" }, { id: 2, note: 'abc"' }, { id: 3, note: 'ok' }]
    end

    it 'returns all rows when many rows end with a doubled quote' do
      csv = "id,note\n#{"1,\"\"a\"\"\n" * 50_000}"
      expect(process(csv).size).to eq 50_000
    end
  end
end
