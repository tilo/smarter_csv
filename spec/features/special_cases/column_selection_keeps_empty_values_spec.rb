# frozen_string_literal: true

require 'spec_helper'

# Column selection removes the unwanted columns from the hash.
# With remove_empty_values: false, empty values of the wanted columns stay in the hash.
# remove_empty_hashes removes a hash only when no key/value pairs are left.
[true, false].each do |acceleration|
  describe "column selection with remove_empty_values: false with acceleration: #{acceleration}" do
    let(:options) { { acceleration: acceleration, col_sep: ',', row_sep: "\n", remove_empty_values: false } }

    def process(csv, headers, extra_options = {})
      SmarterCSV.process(StringIO.new(csv), options.merge(headers: headers).merge(extra_options))
    end

    context 'when only unwanted columns have a value' do
      it 'keeps the empty value of the column listed in only:' do
        expect(process("a,b\nx,\n", { only: [:b] })).to eq [{ b: '' }]
      end

      it 'keeps the empty value of the column not listed in except:' do
        expect(process("a,b\nx,\n", { except: [:a] })).to eq [{ b: '' }]
      end

      it 'keeps the empty value when the unwanted column comes after it with except:' do
        expect(process("a,b\n,x\n", { except: [:b] })).to eq [{ a: '' }]
      end

      it 'keeps the empty value between two unwanted columns with only:' do
        expect(process("a,b,c\nx,,y\n", { only: [:b] })).to eq [{ b: '' }]
      end

      it 'keeps the empty value between two unwanted columns with except:' do
        expect(process("a,b,c\nx,,y\n", { except: %i[a c] })).to eq [{ b: '' }]
      end

      it 'keeps a value of only spaces as an empty value' do
        expect(process("a,b\nx, \n", { only: [:b] })).to eq [{ b: '' }]
      end

      it 'keeps the empty value when the unwanted column is quoted' do
        expect(process("a,b\n\"x\",\n", { only: [:b] })).to eq [{ b: '' }]
      end

      it 'keeps the empty value when the unwanted column is a number' do
        expect(process("a,b\n5,\n", { only: [:b] })).to eq [{ b: '' }]
      end

      it 'keeps the nil value of a missing column with only:' do
        expect(process("a,b\nx\n", { only: [:b] })).to eq [{ b: nil }]
      end

      it 'keeps the nil value of a missing column with except:' do
        expect(process("a,b\nx\n", { except: [:a] })).to eq [{ b: nil }]
      end

      it 'keeps the rows before and after such a row' do
        expect(process("a,b\nx,1\ny,\nz,2\n", { only: [:b] })).to eq [{ b: 1 }, { b: '' }, { b: 2 }]
      end

      it 'removes the row when the empty value is removed too' do
        expect(process("a,b\nx,\n", { only: [:b] }, remove_empty_values: true)).to eq []
        expect(process("a,b\nx,\n", { except: [:a] }, remove_empty_values: true)).to eq []
      end

      it 'returns an empty hash when the empty value is removed too and remove_empty_hashes is false' do
        expect(process("a,b\nx,\n", { only: [:b] }, remove_empty_values: true, remove_empty_hashes: false)).to eq [{}]
        expect(process("a,b\nx,\n", { except: [:a] }, remove_empty_values: true, remove_empty_hashes: false)).to eq [{}]
      end
    end
  end
end
