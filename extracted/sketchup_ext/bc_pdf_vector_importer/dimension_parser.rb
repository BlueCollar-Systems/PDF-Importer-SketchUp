# bc_pdf_vector_importer/dimension_parser.rb
# Converts raw dimension text into structured ParsedDimension.
# Separates semantic parsing (what KIND of dimension) from
# token parsing (what NUMERIC VALUE).
#
# Copyright 2024-2026 BlueCollar Systems — BUILT. NOT BOUGHT.

require_relative 'length_reader'

module BlueCollarSystems
  module PDFVectorImporter
    module DimensionParser

      # ---------------------------------------------------------------
      # Parse dimension text → ParsedDimension
      # ---------------------------------------------------------------
      def self.parse(text, config = nil)
        raw = text.to_s
        s = normalize(raw)

        result = ParsedDimension.new(raw, :unknown, nil, nil, nil, s, 0.0, [])

        # Extract quantity prefix: "4-13/16 DIA" → qty=4
        qty = extract_quantity(s)
        result.quantity = qty if qty

        # 1. Slot pattern: 13/16 x 1 1/4 SLOT
        slot = match_slot_size(s)
        if slot
          result.kind = :slot
          result.value = slot
          result.units = :in
          result.confidence = 0.95
          return result
        end

        # 2. Diameter marker: Ø13/16, 13/16 DIA
        if has_diameter_marker?(s)
          val = parse_length_token(remove_diameter_words(s))
          if val
            result.kind = :diameter
            result.value = val
            result.units = :in
            result.confidence = 0.95
            return result
          end
        end

        # 3. Radius marker: R2.5, RAD 1/2
        if has_radius_marker?(s)
          val = parse_length_token(remove_radius_words(s))
          if val
            result.kind = :radius
            result.value = val
            result.units = :in
            result.confidence = 0.90
            return result
          end
        end

        # 4. The whole text is one length: 1'-4", 10ft-6in, 3,200 mm
        whole = LengthReader.read_length(s, false)
        if whole.ok?
          # 4-13/16 is four holes, but 4-13/16" is one length
          result.quantity = nil
          result.kind = :linear
          result.value, result.units = metric_value(s, whole.inches) || [whole.inches, :in]
          result.confidence = 0.95
          return result
        end

        # A length with a foot mark inside a note
        fi = parse_feet_inches(s)
        if fi
          result.kind = :linear
          result.value = fi
          result.units = :in
          result.confidence = 0.95
          return result
        end

        # 5. Imperial fraction/decimal with inch mark
        imp = parse_imperial(s, result.quantity)
        if imp
          result.kind = :linear
          result.value = imp
          result.units = :in
          result.confidence = 0.85
          return result
        end

        # 6. Metric: 406.4 mm, 25 cm
        met = parse_metric(s)
        if met
          result.kind = :linear
          result.value = met[:value]
          result.units = met[:units]
          result.confidence = 0.90
          return result
        end

        # 7. Scale: 1/4" = 1'-0", 1:50
        sc = parse_scale(s)
        if sc
          result.kind = :scale
          result.value = sc
          result.units = nil
          result.confidence = 0.80
          return result
        end

        # 8. Plain number (ambiguous)
        if s =~ /\A\s*(\d+(?:\.\d+)?)\s*\z/
          result.kind = :linear
          result.value = $1.to_f
          result.units = :unknown
          result.confidence = 0.40
          result.warnings << "Ambiguous plain number — units unknown"
          return result
        end

        result.confidence = 0.1
        result.warnings << "Could not parse dimension text"
        result
      end

      private

      # ── Normalization ────────────────────────────────────────────
      def self.normalize(text)
        s = LengthReader.plain_marks(text)
        s.gsub!(/DIA\.?/i, 'DIA')
        s.gsub!(/\bHOLES?\b/i, 'HOLE')
        s.gsub!(/\bSLOTS?\b/i, 'SLOT')
        s.gsub!(/\s+/, ' ')
        s.strip
      end

      # ── Quantity extraction ──────────────────────────────────────
      def self.extract_quantity(s)
        # (4) 13/16, 4-13/16, 2x Ø3/4
        if s =~ /\A\s*\((\d+)\)/
          return $1.to_i
        end
        if s =~ /\A\s*(\d+)\s*[-xX]\s*(?:Ø|\d)/
          return $1.to_i
        end
        nil
      end

      # ── Slot size ────────────────────────────────────────────────
      def self.match_slot_size(s)
        if s =~ /(\d+(?:\.\d+)?(?:\s*\/\s*\d+)?)\s*"?\s*[xX×]\s*(\d+(?:\.\d+)?(?:\s+\d+\s*\/\s*\d+)?(?:\s*\/\s*\d+)?)\s*"?\s*(?:SLOT|SSL|LSL)/i
          w = parse_length_token($1)
          l = parse_length_token($2)
          return { width: w, length: l } if w && l
        end
        nil
      end

      # ── Diameter / Radius markers ────────────────────────────────
      def self.has_diameter_marker?(s)
        s =~ /Ø|DIA\b|\bHOLE\b/i
      end

      def self.has_radius_marker?(s)
        s =~ /\AR\s*\d|RAD\b/i
      end

      def self.remove_diameter_words(s)
        s.gsub(/Ø|DIA\b|\bHOLE\b|\(\d+\)|\d+\s*[-xX]\s*/i, ' ').strip
      end

      def self.remove_radius_words(s)
        s.gsub(/\AR\s*|\bRAD\b/i, ' ').strip
      end

      # ── Feet-inches ──────────────────────────────────────────────
      def self.parse_feet_inches(s)
        LengthReader.find_feet_inches(s)
      end

      # ── Imperial fraction/decimal ────────────────────────────────
      def self.parse_imperial(s, quantity = nil)
        # 10' - 18" was refused above. Its inches are not the length.
        return nil if LengthReader.feet?(s)
        # Fractions with no mark: 13/16, or 3 3/4 in a note
        bare = LengthReader.read_bare(s)
        # 4-13/16 can be four holes, and 6-01/4 was 6'-0 1/4"
        return bare.inches if bare.ok? && s.include?('/') && !quantity
        marked = LengthReader.find_inches(s)
        return marked if marked
        note = s.match(/(?<![0-9.,\/-])[0-9]+ [0-9]+ ?\/ ?[0-9]+(?![0-9.,\/]| ?(?:mm|cm|m)\b)/i)
        note ? LengthReader.read_bare(note[0]).inches : nil
      end

      # ── Metric ───────────────────────────────────────────────────
      def self.parse_metric(s)
        inches = LengthReader.find_metric(s)
        return nil unless inches
        value, unit = metric_value(s, inches)
        { value: value, units: unit }
      end

      # The length in the metric unit it was written in, or nil when it is not metric.
      def self.metric_value(s, inches)
        units = s.scan(/[0-9]\s*(mm|millimet|cm|centimet|met|m\b)/i).flatten.map { |u| u.downcase }
        return nil if units.empty?
        unit = if units.length > 1 || units[0].start_with?('mm', 'milli') then :MM
               elsif units[0].start_with?('c') then :CM
               else :M
               end
        per_inch = { :MM => 25.4, :CM => 2.54, :M => 0.0254 }[unit]
        [(inches * per_inch).round(9), unit]
      end

      # ── Scale ────────────────────────────────────────────────────
      def self.parse_scale(s)
        if s =~ /(\d+(?:\.\d+)?(?:\s*\/\s*\d+)?)\s*"?\s*=\s*(\S+)/
          return { from: $1, to: $2 }
        end
        if s =~ /(\d+)\s*:\s*(\d+)/
          return { ratio: [$1.to_f, $2.to_f] }
        end
        nil
      end

      # ── Generic length token → Float ─────────────────────────────
      def self.parse_length_token(s)
        return nil unless s
        whole = LengthReader.read_length(s, false)
        return whole.inches if whole.ok?
        LengthReader.read_bare(s.strip.gsub(/["']\z/, '')).inches
      end

    end
  end
end
