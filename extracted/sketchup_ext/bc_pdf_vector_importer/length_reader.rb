# bc_pdf_vector_importer/length_reader.rb
# One reader for every length that is typed or printed as feet, inches or metric.
#
# The same rules as length_reader.py in the FreeCAD, Blender and LibreCAD importers, and
# as the length readers of Tag Logic and Steel Logic: 10'-6", 10ft-6in, 10 ft. 6 in. and
# 10'-6-1/2" are one length in every BlueCollar tool. Text that could mean two lengths is
# refused with a reason. Nothing is guessed, and a part of a number is never read as the
# whole (3,200 mm is not 200 mm).
#
# A dash between feet and inches joins them, even with spaces. The one exception is twelve
# inches or more after a spaced dash (10' - 18"), which could be a subtraction.
#
# Ruby 2.2 compatible.
#
# Copyright 2024-2026 BlueCollar Systems — BUILT. NOT BOUGHT.

module BlueCollarSystems
  module PDFVectorImporter
    module LengthReader

      MAX_TEXT = 128

      # inches is nil when the text was refused; reason then says why.
      Reading = Struct.new(:inches, :reason) do
        def ok?
          !inches.nil?
        end
      end

      VULGAR = {
        "\u00bd" => '1/2', "\u00bc" => '1/4', "\u00be" => '3/4', "\u215b" => '1/8',
        "\u215c" => '3/8', "\u215d" => '5/8', "\u215e" => '7/8', "\u2153" => '1/3',
        "\u2154" => '2/3', "\u2159" => '1/6', "\u215a" => '5/6'
      }.freeze
      VULGAR_MARK = /[\u00bc-\u00be\u2153\u2154\u2159-\u215e]/

      NOT_ONE_LENGTH = 'It could not be read as one length.'.freeze
      NO_UNIT = 'It has no unit. Add a foot mark, an inch mark or mm.'.freeze
      BAD_FRACTION = 'The fraction is not smaller than one inch or foot, so it could mean two things.'.freeze
      ZERO_FRACTION = 'Zero denominator: the fraction has a zero under the line.'.freeze
      COMMA = 'Check the comma: it could be a decimal point or a thousands mark, so it is not one length.'.freeze
      DECIMAL_AND_FRACTION = 'It has a decimal and a fraction together, so it could mean two things.'.freeze
      PART_FEET = 'Part of a foot and a dash could be a subtraction.'.freeze
      SUBTRACTION = 'Twelve inches or more after feet and a dash could be a subtraction.'.freeze

      DEC = '(?:[0-9]+(?:\\.[0-9]+)?|\\.[0-9]+)'.freeze
      FRAC = '[0-9]+/[0-9]+'.freeze
      FOOT = "(?: ?'| ?-?ft\\.?)".freeze
      INCH = '(?: ?"| ?-?in\\.?)'.freeze
      # 6, 6.5, 1/2, 6 1/2, 6-1/2 and 6- 1/2. A space before the dash (6 -1/2) could subtract.
      MIXED = "(?:(#{DEC})(?:(?: |- ?)(#{FRAC}))?|(#{FRAC}))".freeze

      INCH_END = /#{INCH}\z/
      DECIMAL_COMMA = /\A([0-9]+),([0-9]+)(?: ?(?:mm|cm|m|yd)\.?|#{FOOT}|#{INCH})\z/
      INCH_COMMA = /\A([0-9]+),([0-9]+)#{INCH}?\z/
      THOUSANDS_MM = /\A[1-9][0-9]{0,2}(?:,[0-9]{3})+(?:\.[0-9]+)? ?mm\.?\z/
      METRIC = /\A#{MIXED} ?(mm|cm|m)\.?\z/
      METRES_AND = /\A([0-9]+) ?m ?([0-9]{1,3}(?:\.[0-9]+)?(?= ?mm)|[0-9]{1,2}(?:\.[0-9]+)?(?= ?cm)) ?(mm|cm)\z/
      YARDS = /\A#{MIXED} ?yd\.?\z/
      FEET = /\A#{MIXED}#{FOOT}\z/
      INCHES = /\A#{MIXED}#{INCH}\z/
      # 6"1/2 and 6" 1/2": the inch mark written before the fraction.
      INCHES_MARK_FIRST = /\A([0-9]+)#{INCH} ?(#{FRAC})#{INCH}?\z/
      FEET_INCHES = /\A(#{DEC})(#{FOOT})( ?- ?| ?[,&] ?| and | y | ?)([^0-9]?.*)\z/
      INCH_PART = /\A#{MIXED}#{INCH}?\z/
      # 10'-6 -1/2": after feet and whole inches a dash that touches the fraction joins it.
      # With a space on both sides of the dash it could subtract, so that is refused.
      SPACED_FRACTION = /\A([0-9]+) -(?=#{FRAC}#{INCH}?\z)/
      # Shop shorthand with both marks left off: 10-6, 10 6 1/2 and 10-6".
      NO_FOOT_MARK = /\A([0-9]+)(?:- ?| )([0-9]+(?:[ -]#{FRAC})?(?=#{INCH}?\z)|[0-9]+\.[0-9]+(?=#{INCH}\z))#{INCH}?\z/
      # Drawing text loses its spaces: 3'-858/ was 3'-8 5/8", not 858 inches.
      RUN_TOGETHER = /(?:'|ft\.?)[ -]*[0-9]{3}/
      # 0'-5 34/ was 5 3/4: some fonts write the slash last. Only one shop fraction fits.
      SLASH_LAST = /(?<=[0-9] )([0-9]{1,2}?)(2|4|8|16|32)\/(?! ?[0-9]+(?![0-9A-Za-z]))(?![0-9])/
      BARE = /\A#{MIXED}\z/

      METRIC_INCHES = {
        'mm' => Rational(5, 127), 'cm' => Rational(50, 127), 'm' => Rational(5000, 127)
      }.freeze

      UNIT_WORDS = [
        ['pies?|feet|foot', 'ft'],
        ['pulgadas?|pulg|plg|inch(?:es)?', 'in'],
        ['yards?|yds?', 'yd'],
        ['millimet(?:er|re)s?', 'mm'],
        ['centimet(?:er|re)s?', 'cm'],
        ['met(?:er|re)s?', 'm']
      ].map { |words, unit| [/([0-9] ?-? ?)(?:#{words})(?![a-z])/, unit] }.freeze

      # One length inside a longer note.
      FEET_WORD = '(?:feet|foot|ft|pies?)(?![a-z]|\\.?\\s*[-./]?\\s*(?:lbs?|kips?|\\#|\\^|\\u00b2|\\u00b3)|[23]\\b)'.freeze
      INCH_WORD = '(?:inch(?:es)?|in|pulgadas?|pulg|plg)(?![a-z])'.freeze
      NUMBER = '(?:[0-9]+(?:(?:\\s+|\\s*-\\s*)[0-9]+\\s*/\\s*[0-9]+|\\s*/\\s*[0-9]+)|[0-9][0-9.,]*|\\.[0-9]+)'.freeze
      # Never start in the middle of a number: 3,200 is not 200 and 10.5 is not 5.
      # The full stop in EL.21'-4" ends a word, but the one in X.5" is a decimal point.
      START = '(?<![0-9])(?<![0-9][.,/])(?<![0-9]\\s/)(?<!\\A\\.)(?<![^A-WYZa-wyz]\\.)'.freeze
      POINT = '(?<![A-WYZa-wyz])\\.[0-9]+'.freeze
      FIND_INCH_MARK = "(?:\"|''|#{INCH_WORD}\\.?)".freeze
      FIND_FEET = /
        #{START}(?:[0-9]+(?:\s+|-)[0-9]+\s*\/\s*[0-9]+|[0-9]+\s*\/\s*[0-9]+|[0-9]+(?:[.,][0-9]+)*|#{POINT})
        \s*(?:'(?!')|-?#{FEET_WORD}\.?)
        (?:(?:\s*[-,&]\s*|\s+and\s+|\s+y\s+|\s*)#{NUMBER}(?:\s*#{FIND_INCH_MARK})?
        (?:\s*-?\s*[0-9]+\/[0-9]+\s*#{FIND_INCH_MARK}(?!\s*=)|(?<=")[0-9]+\/[0-9]+(?![0-9\/]))?)?
      /xi
      # Not GRADE 50 IN ACCORDANCE, and not the list number of 4. "TYPICAL".
      INCH_NOTE = "(?:(?<!\\.\\s)\"|''|(?!in\\s+(?!(?:x|lg|long|wide|deep|high|o\\.?c|typ|min|max)\\b)[a-z])#{INCH_WORD}\\.?)".freeze
      FIND_INCHES = /#{START}(?<![0-9]-)(?!\.(?<=[A-WYZa-wyz]\.))#{NUMBER}\s*#{INCH_NOTE}/i
      # 0'-3 916 was 3 9/16: the fraction lost its slash. 10'-6 132 could also be a weight.
      LOST_SLASH = /\A ([0-9]{1,2})(16|32|64)(?![0-9])/
      FIND_METRIC = /#{START}(?:[0-9]+\s*m\s*[0-9]+(?:\.[0-9]+)?\s*(?:mm|cm)|(?:[0-9][0-9.,]*|#{POINT})\s*(?:mm|cm|m))\b/i

      module_function

      # The text with keyboard marks only: straight quotes, plain dashes, 1/2.
      def plain_marks(raw)
        text = utf8(raw)
        text = text.gsub(/[\u2018\u2019\u201b\u2032\u00b4\u02b9\u02bc\uff07`]/, "'")
        text = text.gsub(/[\u201c\u201d\u201f\u2033\u02ba\uff02]/, '"')
        text = text.gsub(/[\u2010-\u2015\u2212\ufe63\uff0d]/, '-')
        text = text.gsub(/[\u2044\u2215]/, '/')
        text = text.gsub(VULGAR_MARK) { |mark| " #{VULGAR[mark]} " }
        text.gsub(/[[:space:]]+/, ' ').strip
      end

      # Read a whole text as one length in inches, or refuse it with a reason.
      # shorthand reads 10-6 as 10'-6" in a length field. Turn it off for text on a
      # drawing, where 10-6 can be a mark.
      def read_length(raw, shorthand = true)
        return refuse(NOT_ONE_LENGTH) if raw.to_s.length > MAX_TEXT
        text = plain(raw)
        return refuse('No length is given.') if text.empty?
        return refuse('A length cannot have a plus or minus sign.') if text =~ /\A[-+]/
        return refuse(NOT_ONE_LENGTH) if !shorthand && text =~ RUN_TOGETHER
        reading = read_one(text, shorthand)
        reading.reason == NOT_ONE_LENGTH && text.include?(',') ? refuse(COMMA) : reading
      end

      # A number with no unit (6, 6.5, 1/2, 6 1/2, 6-1/2), as written.
      def read_bare(raw)
        return refuse(NOT_ONE_LENGTH) if raw.to_s.length > MAX_TEXT
        m = BARE.match(plain_marks(raw).gsub(/ ?\/ ?/, '/'))
        return refuse(NOT_ONE_LENGTH) unless m
        answer(mixed(m[1], m[2] || m[3]))
      end

      # The first length with a foot mark in a note such as W10X22 11'-6 1/2", in inches.
      def find_feet_inches(text)
        find(FIND_FEET, text)
      end

      # The first length with an inch mark in a note, in inches.
      def find_inches(text)
        find(FIND_INCHES, text)
      end

      # The first length in mm, cm or m in a note, in inches.
      def find_metric(text)
        find(FIND_METRIC, text)
      end

      # True when the note has a number with a foot mark, readable or not.
      def feet?(text)
        !FIND_FEET.match(plain_marks(text)).nil?
      end

      # -- helpers ----------------------------------------------------

      # PDF text can arrive as binary; a Unicode pattern would raise on it.
      def utf8(raw)
        text = raw.to_s.dup
        text.force_encoding(Encoding::UTF_8) if text.encoding == Encoding::ASCII_8BIT
        text = text.encode(Encoding::UTF_8, :invalid => :replace, :undef => :replace)
        text.valid_encoding? ? text : text.scrub('?')
      end

      def refuse(reason)
        Reading.new(nil, reason)
      end

      def find(pattern, text)
        note = plain_marks(text).gsub(SLASH_LAST) do |all|
          $1.to_i.odd? && $1.to_i < $2.to_i ? "#{$1}/#{$2}" : all
        end
        m = pattern.match(note)
        return nil if m.nil? || part_of_a_number?(m)
        read_length(m[0].sub(/[ ,.]+\z/, ''), false).inches
      end

      # True when the drawing text around a match shows that the match is not the whole.
      def part_of_a_number?(m)
        found, after = m[0], m.post_match
        # In 0'-4 38/ 77z123 the second number is the next mark, not the bottom of the fraction.
        return true if found =~ /[0-9]\/ [0-9]+\z/ && after =~ /\A[[:alpha:]]/
        # 4 8 ' is 48 ft, printed letter by letter
        return true if found =~ /\A[0-9] '/ && m.pre_match =~ /(?<![0-9])[0-9] \z/
        return false unless found =~ /[0-9]\z/
        return true if after =~ /\A ?\//
        lost = found =~ /\/[0-9]+\z/ ? nil : LOST_SLASH.match(after)
        !lost.nil? && lost[1].to_i.odd? && lost[1].to_i < lost[2].to_i
      end

      # One plain spelling: keyboard marks, lower case, ft, in, yd, mm, cm and m.
      def plain(raw)
        text = plain_marks(raw)
        # 10'-6'' is an inch mark. In 10''13/16" it could be a foot mark typed twice.
        text = text.gsub(/''(?![- ]*[0-9.])/, '"')
        text = text.gsub(/ ?\/ ?/, '/').downcase
        UNIT_WORDS.each { |pattern, unit| text = text.gsub(pattern) { "#{$1}#{unit}" } }
        # Allow 6. in and a full stop after a unit mark. Never strip a second separator.
        text = text.gsub(/(^|[^0-9.,])([0-9]+)\.(?= ?["'a-z]|$)/) { "#{$1}#{$2}" }
        text = text.sub(/(["'])\.\z/) { $1 }
        if text.include?(',')
          # Only millimetres use thousands groups. Check the whole number first.
          return text.delete(',') if text =~ THOUSANDS_MM
          decimal = DECIMAL_COMMA.match(text)
          return text.tr(',', '.') if decimal && (decimal[1] == '0' || decimal[2].length != 3)
        end
        text
      end

      # Rational('.5') is refused by Ruby 2.2, so write the zero.
      def number(text)
        Rational(text.to_s.sub(/\A\./, '0.'))
      end

      # Whole, fraction or both. 6 4/2 and 61/2 are refused: 61/2 may be 6 1/2.
      def mixed(whole, fraction)
        return number(whole || '0') unless fraction
        top, bottom = fraction.split('/').map { |part| part.to_i }
        return ZERO_FRACTION if bottom == 0
        return DECIMAL_AND_FRACTION if whole && whole.include?('.')
        return BAD_FRACTION if top >= bottom
        number(whole || '0') + Rational(top, bottom)
      end

      def answer(value, scale = 1)
        value.is_a?(String) ? refuse(value) : Reading.new((value * scale).to_f, '')
      end

      def read_one(text, shorthand)
        m = METRIC.match(text)
        return answer(mixed(m[1], m[2] || m[3]), METRIC_INCHES[m[4]]) if m
        m = METRES_AND.match(text)
        if m
          return answer(number(m[1]) * METRIC_INCHES['m'] + number(m[2]) * METRIC_INCHES[m[3]])
        end
        [[FEET, 12], [INCHES, 1], [YARDS, 36]].each do |pattern, scale|
          m = pattern.match(text)
          return answer(mixed(m[1], m[2] || m[3]), scale) if m
        end
        m = INCHES_MARK_FIRST.match(text)
        return answer(mixed(m[1], m[2])) if m
        m = FEET_INCHES.match(text)
        return feet_and_inches(m[1], m[2], m[3], m[4]) if m
        return refuse(NO_UNIT) if text =~ BARE
        m = NO_FOOT_MARK.match(text)
        if m && shorthand
          reading = feet_and_inches(m[1], "'", '-', "#{m[2]}\"")
          return reading if !reading.ok? || reading.inches - m[1].to_f * 12 < 12
          return refuse(NO_UNIT)
        end
        refuse(text =~ /\A[0-9 .\/,-]+\z/ ? NO_UNIT : NOT_ONE_LENGTH)
      end

      def feet_and_inches(feet, foot, join, rest)
        return refuse(PART_FEET) if feet.include?('.') && join.include?('-')
        word = foot.include?('ft')
        has_unit = !(rest =~ INCH_END).nil?
        if word && join.empty? && !has_unit && rest =~ /\A[23](?![0-9.]| [0-9])/
          return refuse('It could be square or cubic feet.')
        end
        if word && foot.end_with?('.') && join.empty? && rest =~ /\A[0-9.]/
          return refuse('The full stop after ft could be a decimal point.')
        end
        # After feet a remainder under 12 is in inches. A second comma is no decimal point.
        if rest.include?(',')
          decimal = INCH_COMMA.match(rest)
          if decimal.nil? || join.include?(',') || decimal[1].to_i >= 12
            return refuse(NOT_ONE_LENGTH)
          end
          rest = rest.tr(',', '.')
        end
        rest = rest.sub(SPACED_FRACTION) { "#{$1} " }
        first = INCHES_MARK_FIRST.match(rest)
        part = first || INCH_PART.match(rest)
        return refuse(NOT_ONE_LENGTH) unless part
        whole = part[1]
        fraction = first ? part[2] : (part[2] || part[3])
        if !has_unit && first.nil? && whole.nil? && join =~ /[,&a-z]/
          return refuse('The fraction could be part of a foot or part of an inch.')
        end
        inches = mixed(whole, fraction)
        return refuse(inches) if inches.is_a?(String)
        return refuse(SUBTRACTION) if join.include?('-') && join != '-' && inches >= 12
        answer(number(feet) * 12 + inches)
      end
    end
  end
end
