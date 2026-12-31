# frozen_string_literal: true

require 'stringio'

# quote_char is a literal character, also when it has a special meaning in a regular expression.
[true, false].each do |bool|
  describe "quote_char with a special regex meaning with#{bool ? ' C-' : 'out '}acceleration" do
    %w[* + ? ( ) [ ] { } . | ^ $ " '].each do |char|
      context "with quote_char #{char.inspect}" do
        let(:options) { { quote_char: char, row_sep: "\n", acceleration: bool } }

        it 'keeps unquoted header names' do
          data = SmarterCSV.process(StringIO.new("name,city\nx,y\n"), options)
          expect(data).to eq [{ name: 'x', city: 'y' }]
        end

        it 'handles quoted headers and values' do
          csv = "#{char}name#{char},#{char}city#{char}\n#{char}x,y#{char},z\n"
          data = SmarterCSV.process(StringIO.new(csv), options)
          expect(data).to eq [{ name: 'x,y', city: 'z' }]
        end

        it 'removes leftover quote characters from inside a header name' do
          data = SmarterCSV.process(StringIO.new("na#{char}me,city\nx,y\n"), options)
          expect(data).to eq [{ name: 'x', city: 'y' }]
        end
      end
    end

    it 'accepts an ASCII control character' do
      csv = "\cCname\cC\cAcity\cB\cCx\cAy\cC\cAz\cB"
      data = SmarterCSV.process(StringIO.new(csv), quote_char: "\cC", col_sep: "\cA", row_sep: "\cB", acceleration: bool)
      expect(data).to eq [{ name: "x\cAy", city: 'z' }]
    end

    %i[auto double_quotes backslash].each do |quote_escaping|
      it "raises ValidationError for a backslash with quote_escaping #{quote_escaping.inspect}" do
        options = { quote_char: '\\', quote_escaping: quote_escaping, acceleration: bool }
        expect { SmarterCSV.process(StringIO.new("name,city\nx,y\n"), options) }
          .to raise_error(SmarterCSV::ValidationError, /invalid quote_char: must not be a backslash/)
      end
    end

    {
      'UTF-8' => "\xE9",
      'ISO-8859-1' => "\xE9".dup.force_encoding('ISO-8859-1'),
      'BINARY' => "\xE9".b,
    }.each do |encoding, char|
      it "raises ValidationError for a single non-ASCII byte tagged as #{encoding}" do
        expect { SmarterCSV.process(StringIO.new("name,city\nx,y\n"), quote_char: char, acceleration: bool) }
          .to raise_error(SmarterCSV::ValidationError, /invalid quote_char: must be an ASCII character/)
      end
    end
  end
end
