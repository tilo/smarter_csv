# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

[true, false].each do |acceleration|
  describe "convert_values_to_numeric with only: / except: with acceleration: #{acceleration}" do
    let(:options) { { acceleration: acceleration, row_sep: "\n", col_sep: ',' } }

    def process(csv, numeric, extra_options = {})
      SmarterCSV.process(StringIO.new(csv), options.merge(convert_values_to_numeric: numeric).merge(extra_options))
    end

    it 'converts only the listed columns' do
      expect(process("a,b,c\n1,2,3.5\n4,5,6.5\n", { only: %i[a c] })).to eq [{ a: 1, b: '2', c: 3.5 }, { a: 4, b: '5', c: 6.5 }]
    end

    it 'converts all columns except the listed ones' do
      expect(process("a,b,c\n1,2,3.5\n4,5,6.5\n", { except: %i[a c] })).to eq [{ a: '1', b: 2, c: '3.5' }, { a: '4', b: 5, c: '6.5' }]
    end

    it 'accepts names given as Strings' do
      expect(process("a,b\n1,2\n", { only: ['a'] })).to eq [{ a: 1, b: '2' }]
      expect(process("a,b\n1,2\n", { except: ['a'] })).to eq [{ a: '1', b: 2 }]
    end

    it 'accepts a name that is listed twice' do
      expect(process("a,b\n1,2\n", { only: %i[a a] })).to eq [{ a: 1, b: '2' }]
      expect(process("a,b\n1,2\n", { except: %i[a a] })).to eq [{ a: '1', b: 2 }]
    end

    it 'ignores names which are not in the file' do
      expect(process("a,b\n1,2\n", { only: %i[x] })).to eq [{ a: '1', b: '2' }]
      expect(process("a,b\n1,2\n", { except: %i[x] })).to eq [{ a: 1, b: 2 }]
    end

    it 'uses the names after key_mapping' do
      expect(process("a,b\n1,2\n", { only: :id }, key_mapping: { a: :id })).to eq [{ id: 1, b: '2' }]
      expect(process("a,b\n1,2\n", { except: :id }, key_mapping: { a: :id })).to eq [{ id: '1', b: 2 }]
    end

    it 'applies to extra columns without a header' do
      expect(process("a\n1,2\n", { only: :column_2 })).to eq [{ a: '1', column_2: 2 }]
      expect(process("a\n1,2\n", { except: :column_2 })).to eq [{ a: 1, column_2: '2' }]
    end

    it 'works with non-ASCII names as Strings' do
      expect(process("größe,b\n1,2\n", { only: 'größe' }, strings_as_keys: true)).to eq [{ 'größe' => 1, 'b' => '2' }]
      expect(process("größe,b\n1,2\n", { except: 'größe' }, strings_as_keys: true)).to eq [{ 'größe' => '1', 'b' => 2 }]
    end

    it 'works together with nil_values_matching' do
      extra_options = { nil_values_matching: /\A-9\z/ }
      expect(process("a,b\n1,2\n-9,3\n", { only: :a }, extra_options)).to eq [{ a: 1, b: '2' }, { b: '3' }]
      expect(process("a,b\n1,2\n-9,3\n", { except: :a }, extra_options)).to eq [{ a: '1', b: 2 }, { b: 3 }]
    end

    it 'does not change the given options' do
      numeric = { only: [:a].freeze }.freeze
      process("a,b\n1,2\n", numeric)
      expect(numeric).to eq(only: [:a])
    end

    it 'uses the names of each reader when two readers are used in turns' do
      first = SmarterCSV::Reader.new(StringIO.new("a,b\n1,2\n3,4\n"), options.merge(convert_values_to_numeric: { only: :a })).each
      second = SmarterCSV::Reader.new(StringIO.new("a,b\n1,2\n3,4\n"), options.merge(convert_values_to_numeric: { except: :a })).each
      rows = [first.next, second.next, first.next, second.next]
      expect(rows).to eq [{ a: 1, b: '2' }, { a: '1', b: 2 }, { a: 3, b: '4' }, { a: '3', b: 4 }]
    end

    it 'keeps the names when garbage collection runs while reading' do
      csv = "a,b\n#{"1,2\n" * 20}"
      rows = []
      SmarterCSV.process(StringIO.new(csv), options.merge(convert_values_to_numeric: { only: %w[a c d] }, strings_as_keys: true)) do |chunk|
        GC.start
        Array.new(1_000) { {} } # reuse memory that was freed
        rows.concat(chunk)
      end
      expect(rows).to eq [{ 'a' => 1, 'b' => '2' }] * 20
    end

    context 'with 2,000 columns' do
      let(:names) { (1..2_000).map { |i| :"h#{i}" } }
      let(:csv) { "#{names.join(',')}\n#{"#{(1..2_000).to_a.join(',')}\n" * 250}" }

      it 'converts all columns when all columns are listed in only:' do
        expect(process(csv, { only: names }).last).to eq names.zip(1..2_000).to_h
      end

      it 'converts no column when all columns are listed in except:' do
        expect(process(csv, { except: names }).last).to eq names.zip(('1'..'2000').to_a).to_h
      end
    end
  end
end
