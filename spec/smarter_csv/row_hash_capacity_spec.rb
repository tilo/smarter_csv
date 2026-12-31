# frozen_string_literal: true

require 'stringio'
require 'objspace'

# The size of a row's hash depends on the fields in the row, not on the number of headers.
describe 'row hash capacity' do
  let(:header_count) { 5_000 }
  let(:headers) { (1..header_count).map { |i| "h#{i}" } }

  [true, false].each do |bool|
    context "with#{bool ? ' C-' : 'out '}acceleration" do
      def process(headers, rows, col_sep, bool, extra = {})
        csv = "#{headers.join(col_sep)}\n#{rows.join("\n")}\n"
        SmarterCSV.process(StringIO.new(csv), { col_sep: col_sep, row_sep: "\n", acceleration: bool }.merge(extra))
      end

      [',', '||'].each do |col_sep|
        context "with col_sep #{col_sep.inspect}" do
          it 'returns correct rows for short and full rows' do
            full = (1..header_count).to_a
            data = process(headers, ['1', "1#{col_sep}2", "\"x\"#{col_sep}2", full.join(col_sep)], col_sep, bool)
            expect(data[0..2]).to eq [{ h1: 1 }, { h1: 1, h2: 2 }, { h1: 'x', h2: 2 }]
            expect(data[3]).to eq headers.map(&:to_sym).zip(full).to_h
          end

          it 'returns all keys with remove_empty_values: false' do
            data = process(headers, ['1'], col_sep, bool, remove_empty_values: false)
            expect(data.first.size).to eq header_count
            expect(data.first.compact).to eq({ h1: 1 })
          end

          it 'handles rows with more fields than headers' do
            data = process(%w[a], [(1..20).to_a.join(col_sep)], col_sep, bool)
            expect(data.first.values).to eq((1..20).to_a)
          end

          # ObjectSpace.memsize_of is specific to MRI
          if RUBY_ENGINE == 'ruby'
            it 'keeps the hash small for a short row' do
              data = process(headers, ['1', '"x"'], col_sep, bool)
              expect(data.map { |row| ObjectSpace.memsize_of(row) }).to all(be < 1_000)
            end
          end
        end
      end
    end
  end

  if RUBY_ENGINE == 'ruby'
    it 'keeps the hash small when parse_line_to_hash_c is called directly' do
      options = { col_sep: ',', row_sep: "\n", quote_char: '"', remove_empty_values: true }
      hash, size = SmarterCSV::Parser.parse_line_to_hash_c('1', headers.map(&:to_sym), options)
      expect([hash.keys, size]).to eq [[:h1], 1]
      expect(ObjectSpace.memsize_of(hash)).to be < 1_000
    end
  end
end
