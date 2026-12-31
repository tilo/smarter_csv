# frozen_string_literal: true

require 'stringio'

describe 'disambiguation of blank and duplicate headers' do
  [true, false].each do |bool|
    context "with#{bool ? ' C-' : 'out '}acceleration" do
      def headers_for(header_line, bool, extra = {})
        options = { col_sep: ',', row_sep: "\n", acceleration: bool }.merge(extra)
        reader = SmarterCSV::Reader.new(StringIO.new("#{header_line}\n1\n"), options)
        reader.process
        reader.headers
      end

      {
        'a,a,a' => %i[a a2 a3],
        'a,a,a2' => %i[a a3 a2],
        'a,a2,a,a3,a' => %i[a a2 a4 a3 a5],
        'a,a,b,b,a' => %i[a a2 b b2 a3],
        'a1,a1,a,a,a12' => %i[a1 a13 a a2 a12],
        ',,' => %i[column_1 column_2 column_3],
        'column_2,,column_2_' => %i[column_2 column_2__ column_2_],
        ',column_1,column_1' => %i[column_1_ column_1 column_12],
        'a,,a,,a' => %i[a column_2 a2 column_4 a3],
      }.each do |header_line, expected|
        it "names the headers of #{header_line.inspect}" do
          expect(headers_for(header_line, bool)).to eq expected
        end
      end

      it 'skips names that are taken when a suffix is given' do
        expect(headers_for('a,a,a_2,a', bool, duplicate_header_suffix: '_')).to eq %i[a a_3 a_2 a_4]
      end

      it 'handles non-ASCII duplicates' do
        expect(headers_for('größe,größe,größe2', bool)).to eq %i[größe größe3 größe2]
      end

      context 'with 30,000 headers' do
        let(:count) { 30_000 }

        it 'names duplicate headers' do
          headers = headers_for((['a'] * count).join(','), bool)
          expect(headers).to eq [:a] + (2..count).map { |i| :"a#{i}" }
        end

        it 'names blank headers' do
          headers = headers_for(',' * (count - 1), bool)
          expect(headers).to eq((1..count).map { |i| :"column_#{i}" })
        end
      end
    end
  end
end
