# frozen_string_literal: true

require 'stringio'

# missing_header_prefix must be a non-blank String or Symbol.
describe 'missing_header_prefix type handling' do
  let(:csv) { "a,b\n1,2,3\n" }

  [true, false].each do |bool|
    context "with#{bool ? ' C-' : 'out '}acceleration" do
      def process(csv, bool, prefix)
        SmarterCSV.process(StringIO.new(csv), missing_header_prefix: prefix, acceleration: bool)
      end

      [nil, 123, 1.5, true, false, [], ['col_'], {}, Object.new].each do |value|
        it "raises ValidationError for #{value.instance_of?(Object) ? 'an arbitrary object' : value.inspect}" do
          expect { process(csv, bool, value) }
            .to raise_error(SmarterCSV::ValidationError, /invalid missing_header_prefix/)
        end
      end

      ['', ' ', "\t", " \n ", :"", :" "].each do |value|
        it "raises ValidationError for the blank value #{value.inspect}" do
          expect { process(csv, bool, value) }
            .to raise_error(SmarterCSV::ValidationError, /invalid missing_header_prefix: must not be blank/)
        end
      end

      it 'accepts a String' do
        expect(process(csv, bool, 'col_')).to eq [{ a: 1, b: 2, col_3: 3 }]
      end

      it 'treats a Symbol like the matching String' do
        expect(process(csv, bool, :col_)).to eq [{ a: 1, b: 2, col_3: 3 }]
      end

      it 'uses a Symbol prefix for blank headers' do
        expect(process("a,\n1,2\n", bool, :col_)).to eq [{ a: 1, col_2: 2 }]
      end

      it 'handles a Symbol longer than the fixed-size C buffer without cutting it off' do
        long = "x#{'y' * 99}"
        expect(process(csv, bool, long.to_sym)).to eq [{ a: 1, b: 2, "#{long}3": 3 }]
      end

      it 'uses the default prefix when the option is not given' do
        data = SmarterCSV.process(StringIO.new(csv), acceleration: bool)
        expect(data).to eq [{ a: 1, b: 2, column_3: 3 }]
      end
    end
  end

  # The C methods do not exist on other Ruby implementations (JRuby, TruffleRuby).
  if RUBY_ENGINE == 'ruby'
    context 'when the C methods are called directly, without option validation' do
      let(:options) { { col_sep: ',', row_sep: "\n", quote_char: '"', missing_header_prefix: prefix } }

      [123, :col_, false, []].each do |value|
        context "with #{value.inspect}" do
          let(:prefix) { value }

          it 'new_parse_context_c raises TypeError' do
            expect { SmarterCSV::Parser.new_parse_context_c(%i[a b], options) }.to raise_error(TypeError)
          end

          it 'parse_line_to_hash_c raises TypeError' do
            expect { SmarterCSV::Parser.parse_line_to_hash_c('1,2,3', %i[a b], options) }.to raise_error(TypeError)
          end
        end
      end
    end
  end
end
