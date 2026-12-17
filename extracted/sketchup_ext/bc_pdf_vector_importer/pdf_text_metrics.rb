# PDF character advances in thousandths of an em. Decoded Unicode strings
# cannot be used to count glyphs or identify the codes eligible for Tw.
require_relative 'pdf_color_space'

module BlueCollarSystems
  module PDFVectorImporter
    class PdfTextMetrics
      # Adobe Helvetica AFM 002.000, StandardEncoding codes 32 through 126.
      # These are advances in thousandths of an em, never crop dimensions.
      HELVETICA_ASCII_WIDTHS = [
        278, 278, 355, 556, 556, 889, 667, 222, 333, 333, 389, 584, 278, 333, 278, 278,
        556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 278, 278, 584, 584, 584, 556,
        1015, 667, 667, 722, 722, 667, 611, 778, 722, 278, 500, 667, 556, 833, 722, 778,
        667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 278, 278, 278, 469, 556,
        222, 556, 556, 500, 556, 556, 278, 556, 556, 222, 222, 500, 222, 833, 556, 556,
        556, 556, 333, 500, 278, 556, 500, 722, 500, 500, 500, 334, 260, 334, 584,
      ].freeze

      # Shared with item Raster. Never synthesize glyph widths for its proof.
      def self.simple_widths(objects, font)
        return nil unless font && %w[/Type1 /TrueType /Type3 /MMType1].include?(font['/Subtype'])
        if font['/Subtype'] == '/Type3'
          matrix = Array(objects.array(font['/FontMatrix'])).map { |n| objects.number(n) }
          return nil unless matrix == [0.001, 0, 0, 0.001, 0, 0]
        end
        first = objects.number(font['/FirstChar'])
        widths = Array(objects.array(font['/Widths'])).map { |n| objects.number(n) }
        standard = font['/Subtype'] == '/Type1' &&
          !font.key?('/Widths') && !font.key?('/FontDescriptor') &&
          [nil, '/StandardEncoding', '/WinAnsiEncoding', '/MacRomanEncoding'].include?(font['/Encoding'])
        if standard && %w[/Courier /Courier-Bold /Courier-Oblique /Courier-BoldOblique].include?(font['/BaseFont'])
          first, widths = 32, Array.new(95, 600)
        elsif standard && %w[/Helvetica /Helvetica-Oblique].include?(font['/BaseFont'])
          first, widths = 32, HELVETICA_ASCII_WIDTHS
          if %w[/WinAnsiEncoding /MacRomanEncoding].include?(font['/Encoding'])
            widths = widths.dup
            widths[39 - first], widths[96 - first] = 191, 333 # quotesingle, grave
            if font['/Encoding'] == '/WinAnsiEncoding'
              { 145=>222, 146=>222, 147=>333, 148=>333, 150=>556, 151=>1000,
                160=>278, 188=>834, 189=>834, 190=>834 }.each do |code, width|
                widths[code - first] = width
              end
            end
          end
        end
        [first, widths]
      end

      def self.for_font(parser, ref)
        objects = PdfColorSpace::Objects.new(parser)
        font = objects.dict(ref)
        return nil unless font
        if font['/Subtype'] == '/Type0'
          return nil unless font['/Encoding'] == '/Identity-H'
          cid = parser.first_descendant_font(font)
          return nil unless cid
          return new(0, parser.parse_w_array(cid['/W']), objects.number(cid['/DW']) || 1000, 2)
        end
        simple = simple_widths(objects, font)
        return nil unless simple
        descriptor = objects.dict(font['/FontDescriptor'])
        missing = descriptor && objects.number(descriptor['/MissingWidth'])
        new(simple[0], simple[1], missing, 1)
      end

      def initialize(first, widths, missing, code_bytes)
        @first, @widths, @missing, @code_bytes = first, widths, missing, code_bytes
      end

      # For a missing resource/width, separate the shows by an estimated
      # half em. This is a layout fallback only, never evidence of glyph ink.
      UNKNOWN = new(nil, [], nil, 1)

      def word_gap?(adjustment)
        space = @code_bytes == 1 && @first && @first <= 32 ? @widths[(32 - @first).to_i] : nil
        # TJ offsets are thousandths of an em. Allow rounding around one
        # space width, without turning normal kerning into word breaks.
        threshold = space && space > 0 ? space * 0.8 : 250
        -adjustment >= threshold
      end

      def advance(tokens, size, state)
        distance = 0.0
        tokens.each do |token|
          if token.key?(:adjustment)
            distance -= token[:adjustment] * size / 1000.0
            next
          end
          bytes = [token.fetch(:raw_hex)].pack('H*')
          codes = @code_bytes == 2 ? bytes.unpack('n*') : bytes.each_byte
          codes.each do |code|
            width = @first && code >= @first ? @widths[(code - @first).to_i] : nil
            distance += (width || @missing || 500) * size / 1000.0 + state[:char_spacing]
            distance += state[:word_spacing] if @code_bytes == 1 && code == 32
          end
        end
        distance * state[:horizontal_scale]
      end
    end
  end
end
