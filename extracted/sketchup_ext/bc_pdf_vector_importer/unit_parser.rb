# bc_pdf_vector_importer/unit_parser.rb
# Parses dimension strings into inches (SketchUp's internal unit).
# Handles: feet-inches compound (5'-6"), mixed fractions (1 1/2 in),
# pure fractions (3/8"), decimals with units, and metric.
#
# Mirrors the FreeCAD version's parse_dimension_mm but outputs inches.
#
# Copyright 2024-2026 BlueCollar Systems — BUILT. NOT BOUGHT.

require_relative 'length_reader'

module BlueCollarSystems
  module PDFVectorImporter
    module UnitParser

      MAX_TEXT_BYTES = 128

      # ---------------------------------------------------------------
      # Parse a dimension string → value in inches.
      # Returns nil if unparseable.
      #
      # Examples:
      #   "5'-6\""        → 66.0
      #   "1'-4"          → 16.0
      #   "5' 6 1/2\""    → 66.5
      #   "1 1/2 in"      → 1.5
      #   "3/8"           → 0.375 (assumes inches)
      #   "406.4 mm"      → 16.0
      #   "2.5 ft"        → 30.0
      #   "10ft - 6 1/2in" → 126.5 (every spelling Tag Logic and Steel Logic read)
      #   "120"           → 120.0 (standalone inches)
      # ---------------------------------------------------------------
      def self.parse_inches(text)
        text = normalized_input(text)
        return nil unless text

        reading = LengthReader.read_length(text)
        reading = LengthReader.read_bare(text) unless reading.ok?
        finite_dimension(reading.inches)
      end

      # ---------------------------------------------------------------
      # Parse a dimension string → value in the model's current unit.
      # Convenience for the scale tool — uses SketchUp's unit settings.
      # ---------------------------------------------------------------
      def self.parse_model_units(text)
        # Validate the entire grammar before the host can accept a prefix.
        inches = parse_inches(text)
        return nil if inches.nil?
        bare = LengthReader.read_bare(normalized_input(text)).ok?
        # Explicit units have exact arithmetic and do not depend on locale.
        return inches unless bare
        # Standalone/headless use has no model-unit parser; preserve inches.
        return inches unless text.respond_to?(:to_l)
        begin
          # The host reads 6 1/2 but not every dash or fraction sign.
          len = host_number(text).to_l
          # Length ceased inheriting Float in SketchUp 2015.
          return nil unless len.is_a?(Numeric) || (defined?(::Length) && len.is_a?(::Length))
          return finite_dimension(len.to_f) # host storage is inches
        rescue StandardError => e
          if defined?(Logger) && Logger.respond_to?(:warn)
            Logger.warn('UnitParser', "parse_model_units SketchUp parse failed: #{e.message.to_s[0,160]}")
          end
          # A valid bare value must not silently become inches after failure
          # in a host whose model units may instead be millimeters or feet.
          nil
        end
      end

      private

      def self.normalized_input(text)
        return nil unless text.is_a?(String) && text.bytesize <= MAX_TEXT_BYTES && text.valid_encoding?
        return nil unless text.encoding.ascii_compatible?
        return nil unless text.ascii_only? || text.encoding == Encoding::UTF_8
        return nil if text =~ /[\x00-\x08\x0a-\x1f\x7f]/
        text = text.strip
        text = text[1..-1].strip if text.start_with?('+')
        text.empty? ? nil : text
      end

      def self.finite_dimension(value)
        return nil unless value.is_a?(Numeric)
        number = value.to_f
        number.finite? && number >= 0.0 ? number : nil
      end

      # 6-1/2 and 6 1/2 with a fraction sign, as 6 1/2. Other text is passed on as typed.
      def self.host_number(text)
        return text unless text =~ /[^0-9+.\/ \t]/
        plain = LengthReader.plain_marks(normalized_input(text)).gsub(/ ?\/ ?/, '/')
        plain.sub(/\A([0-9]+) ?- ?(?=[0-9])/) { "#{$1} " }
      end

    end
  end
end
