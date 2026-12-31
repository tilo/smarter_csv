# frozen_string_literal: true

require 'spec_helper'

# remove_zero_values removes the key/value pairs whose value is zero.
# With remove_empty_values: false, empty values stay in the hash.
# remove_empty_hashes removes a hash only when no key/value pairs are left.
[true, false].each do |acceleration|
  describe "remove_zero_values with remove_empty_values: false with acceleration: #{acceleration}" do
    let(:options) { { acceleration: acceleration, col_sep: ',', row_sep: "\n", remove_zero_values: true, remove_empty_values: false } }

    def process(csv, extra_options = {})
      SmarterCSV.process(StringIO.new(csv), options.merge(extra_options))
    end

    it 'keeps the empty value when the other value is a zero' do
      expect(process("a,b\n0,\n")).to eq [{ b: '' }]
    end

    it 'keeps the empty value when the zero comes after it' do
      expect(process("a,b\n,0\n")).to eq [{ a: '' }]
    end

    it 'keeps the empty value when the other value is a quoted zero' do
      expect(process("a,b\n\"0\",\n")).to eq [{ b: '' }]
    end

    it 'keeps the empty value when the other value is 0.0' do
      expect(process("a,b\n0.0,\n")).to eq [{ b: '' }]
    end

    it 'keeps a value of only spaces as an empty value' do
      expect(process("a,b\n0, \n")).to eq [{ b: '' }]
    end

    it 'keeps the empty values between two zeros' do
      expect(process("a,b,c,d\n0,,,0\n")).to eq [{ b: '', c: '' }]
    end

    it 'keeps the nil value of a missing column' do
      expect(process("a,b\n0\n")).to eq [{ b: nil }]
    end

    it 'keeps the rows before and after such a row' do
      expect(process("a,b\n1,x\n0,\n2,y\n")).to eq [{ a: 1, b: 'x' }, { b: '' }, { a: 2, b: 'y' }]
    end

    it 'removes the row when all values are zeros' do
      expect(process("a,b\n0,0\n")).to eq []
    end

    it 'returns an empty hash when all values are zeros and remove_empty_hashes is false' do
      expect(process("a,b\n0,0\n", remove_empty_hashes: false)).to eq [{}]
    end

    it 'removes the row when the empty value is removed too' do
      expect(process("a,b\n0,\n", remove_empty_values: true)).to eq []
    end

    it 'returns an empty hash when the empty value is removed too and remove_empty_hashes is false' do
      expect(process("a,b\n0,\n", remove_empty_values: true, remove_empty_hashes: false)).to eq [{}]
    end
  end
end
