# frozen_string_literal: true

require 'spec_helper'

# A quoted field can contain line breaks and doubled quotes. When a line inside such a field ends with a doubled quote,
# the field is still open, and the next line belongs to the same row.

[true, false].each do |acceleration|
  [:auto, :double_quotes, :backslash].each do |quote_escaping|
    describe "doubled quote at the end of a line with acceleration: #{acceleration}, quote_escaping: #{quote_escaping.inspect}" do
      let(:options) { { acceleration: acceleration, quote_escaping: quote_escaping } }

      def process(csv, extra_options = {})
        SmarterCSV.process(StringIO.new(csv), options.merge(extra_options))
      end

      context 'when the quoted field continues on the next line' do
        it 'keeps the field together when the first line ends with a doubled quote' do
          csv = "id,note\n1,\"say \"\"hi\"\"\nbye\"\n2,ok\n"
          expect(process(csv)).to eq [{ id: 1, note: "say \"hi\"\nbye" }, { id: 2, note: 'ok' }]
        end

        it 'keeps the field together when a middle line ends with a doubled quote' do
          csv = "id,note\n1,\"one\n\"\"two\"\"\nthree\"\n2,ok\n"
          expect(process(csv)).to eq [{ id: 1, note: "one\n\"two\"\nthree" }, { id: 2, note: 'ok' }]
        end

        it 'keeps the field together when several lines end with a doubled quote' do
          csv = "id,note\n1,\"\"\"one\"\"\n\"\"two\"\"\n\"\"three\"\"\"\n2,ok\n"
          expect(process(csv)).to eq [{ id: 1, note: "\"one\"\n\"two\"\n\"three\"" }, { id: 2, note: 'ok' }]
        end

        it 'keeps the field together when a line contains only a doubled quote' do
          csv = "id,note\n1,\"one\n\"\"\nthree\"\n2,ok\n"
          expect(process(csv)).to eq [{ id: 1, note: "one\n\"\nthree" }, { id: 2, note: 'ok' }]
        end

        it 'keeps the field together when a line ends with two doubled quotes' do
          csv = "id,note\n1,\"one\"\"\"\"\ntwo\"\n2,ok\n"
          expect(process(csv)).to eq [{ id: 1, note: "one\"\"\ntwo" }, { id: 2, note: 'ok' }]
        end

        it 'keeps the field together when an empty line follows' do
          csv = "id,note\n1,\"say \"\"hi\"\"\n\nbye\"\n2,ok\n"
          expect(process(csv)).to eq [{ id: 1, note: "say \"hi\"\n\nbye" }, { id: 2, note: 'ok' }]
        end

        it 'keeps the columns after the field' do
          csv = "id,note,city\n1,\"say \"\"hi\"\"\nbye\",Rome\n2,ok,Oslo\n"
          expect(process(csv)).to eq [{ id: 1, note: "say \"hi\"\nbye", city: 'Rome' }, { id: 2, note: 'ok', city: 'Oslo' }]
        end

        it 'keeps the field together with \r\n line endings' do
          csv = "id,note\r\n1,\"say \"\"hi\"\"\r\nbye\"\r\n2,ok\r\n"
          expect(process(csv, row_sep: "\r\n")).to eq [{ id: 1, note: "say \"hi\"\r\nbye" }, { id: 2, note: 'ok' }]
        end

        it 'keeps the field together with a column separator of several characters' do
          csv = "id::note\n1::\"say \"\"hi\"\"\nbye\"\n2::ok\n"
          expect(process(csv, col_sep: '::')).to eq [{ id: 1, note: "say \"hi\"\nbye" }, { id: 2, note: 'ok' }]
        end

        it 'keeps a header together' do
          csv = "id,\"my \"\"big\"\"\nnote\"\n1,ok\n"
          expect(process(csv)).to eq [{ id: 1, my_big_note: 'ok' }]
        end
      end

      context 'when the closing quote is missing after a quote at the end of the field' do
        it 'closes the field at the end of the line when the next row has no quotes' do
          csv = "id,note\n1,\"abc\"\"\n2,ok\n"
          expect(process(csv)).to eq [{ id: 1, note: 'abc"' }, { id: 2, note: 'ok' }]
        end

        it 'closes the field at the end of the line when the next row has a quoted field' do
          csv = "id,note\n1,\"abc\"\"\n2,\"ok\"\n"
          expect(process(csv)).to eq [{ id: 1, note: 'abc"' }, { id: 2, note: 'ok' }]
        end

        it 'closes the field at the end of the line when all fields of the next row are quoted' do
          csv = "\"id\",\"note\"\n\"1\",\"abc\"\"\n\"2\",\"ok\"\n"
          expect(process(csv)).to eq [{ id: 1, note: 'abc"' }, { id: 2, note: 'ok' }]
        end

        it 'closes the field in each of several such rows' do
          csv = "id,note\n1,\"abc\"\"\n2,\"def\"\"\n3,ok\n"
          expect(process(csv)).to eq [{ id: 1, note: 'abc"' }, { id: 2, note: 'def"' }, { id: 3, note: 'ok' }]
        end

        it 'closes the field in the last row of the file' do
          csv = "id,note\n1,ok\n2,\"abc\"\""
          expect(process(csv)).to eq [{ id: 1, note: 'ok' }, { id: 2, note: 'abc"' }]
        end
      end

      context 'when the field is closed correctly at the end of the line' do
        it 'keeps rows separate after an empty quoted field' do
          csv = "id,note\n1,\"\"\n2,\"ok\"\n"
          expect(process(csv)).to eq [{ id: 1 }, { id: 2, note: 'ok' }]
        end

        it 'keeps rows separate after a doubled quote followed by the closing quote' do
          csv = "id,note\n1,\"say \"\"hi\"\"\"\n2,\"ok\"\n"
          expect(process(csv)).to eq [{ id: 1, note: 'say "hi"' }, { id: 2, note: 'ok' }]
        end
      end
    end
  end
end
