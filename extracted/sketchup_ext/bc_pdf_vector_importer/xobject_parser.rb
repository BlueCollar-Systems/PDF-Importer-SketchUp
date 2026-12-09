# bc_pdf_vector_importer/xobject_parser.rb
# Form XObject parser — detects reusable content blocks in PDFs
# and maps them to SketchUp Component Definitions.
#
# Many CAD PDFs reuse geometry through Form XObjects (repeated elements,
# symbols, repeated details, title block elements). This parser
# identifies them and creates SketchUp components placed as instances,
# dramatically reducing model size and enabling easy editing.
#
# Copyright 2024-2026 BlueCollar Systems — BUILT. NOT BOUGHT.

module BlueCollarSystems
  module PDFVectorImporter
    class XObjectParser
      # Operators the placement tracker needs from a content stream.
      PLACEMENT_OPERATORS = { 'q' => true, 'Q' => true, 'cm' => true, 'Do' => true }.freeze

      # Represents a reusable Form XObject
      FormXObject = Struct.new(
        :obj_num,       # PDF object number
        :name,          # Resource name (e.g., "Fm0", "X1")
        :bbox,          # Bounding box [x0, y0, x1, y1]
        :matrix,        # Optional transformation matrix [a,b,c,d,e,f]
        :stream_data,   # Decoded content stream
        :usage_count,   # How many times this XObject is referenced
        :paths,         # Parsed vector paths (lazy, filled on first use)
        :instance_xforms, # Array of CTM transforms where Do is called
        :color_spaces   # Form /ColorSpace resource map, or nil
      )

      attr_reader :form_xobjects  # { name => FormXObject }

      def initialize(pdf_parser)
        @pdf = pdf_parser
        @form_xobjects = {}
      end

      # ---------------------------------------------------------------
      # Scan a page's resources for Form XObjects
      # ---------------------------------------------------------------
      def scan_page(page_num)
        page_data = @pdf.page_data(page_num)
        return unless page_data

        # We need to access the page object's /Resources /XObject dict
        # This requires reaching into the parser a bit
        page_ref = @pdf.instance_variable_get(:@pages)[page_num - 1]
        return unless page_ref

        page_obj = @pdf.resolve_object(page_ref)
        page_dict = to_dict(page_obj)
        return unless page_dict

        # Get resources — may be inherited from parent
        resources = find_inherited(page_dict, '/Resources')
        return unless resources

        res_dict = to_dict(@pdf.resolve_object(resources))
        return unless res_dict

        # Get XObject sub-dictionary
        xobj_ref = res_dict['/XObject']
        return unless xobj_ref

        xobj_dict = to_dict(@pdf.resolve_object(xobj_ref))
        return unless xobj_dict

        # Iterate over each XObject entry
        xobj_dict.each do |name, ref|
          next if name == '/Type' || name == '/Subtype'
          next unless ref.is_a?(String) && ref =~ /\A(\d+)\s+(\d+)\s+R\z/

          obj_num = $1.to_i
          xobj = @pdf.resolve_object(ref)
          xobj_d = to_dict(xobj)
          next unless xobj_d

          # Only process Form XObjects (not Image XObjects)
          subtype = xobj_d['/Subtype']
          next unless subtype == '/Form'

          # Extract BBox
          bbox = parse_array_nums(xobj_d['/BBox']) if xobj_d['/BBox']
          bbox ||= [0, 0, 100, 100]

          # Extract optional Matrix
          matrix = nil
          if xobj_d['/Matrix']
            matrix = parse_array_nums(xobj_d['/Matrix'])
          end

          # Get the stream content
          stream_data = @pdf.get_stream_data(obj_num)
          # parse_xobject_paths parses this stream on its own: colour-space
          # names resolve in the Form's resources first, then the page's.
          if defined?(PdfColorSpace)
            form_resources = xobj_d.key?('/Resources') ? to_dict(@pdf.resolve_object(xobj_d['/Resources'])) : nil
            PdfColorSpace::ResourceScope.attach(
              stream_data, PdfColorSpace::ResourceScope.new([form_resources, res_dict])
            )
          end

          clean_name = name.to_s.gsub(/\A\//, '')

          form = FormXObject.new(
            obj_num,
            clean_name,
            bbox,
            matrix,
            stream_data,
            0,
            nil,
            []
          )
          form_resources = to_dict(@pdf.resolve_object(xobj_d['/Resources'])) if xobj_d['/Resources']
          if form_resources && @pdf.respond_to?(:color_spaces_in)
            form.color_spaces = @pdf.color_spaces_in(form_resources)
          end

          @form_xobjects[clean_name] = form
        end
      end

      # ---------------------------------------------------------------
      # Count XObject references in content streams (Do operator)
      # ---------------------------------------------------------------
      def count_references(streams)
        return unless streams

        streams.each do |stream|
          next unless stream
          # Scan for "/<name> Do" patterns
          stream.scan(/\/(\S+)\s+Do/) do |match|
            name = match[0]
            if @form_xobjects[name]
              @form_xobjects[name].usage_count += 1
            end
          end
        end
      end

      # ---------------------------------------------------------------
      # Track where each Form XObject is used (capture CTM at Do time)
      # ---------------------------------------------------------------
      def track_placements(streams)
        return unless streams
        # This method recomputes the supplied page streams. expanded_paths
        # may call it after an explicit tracking pass; never append duplicates.
        @form_xobjects.each_value { |form| form.instance_xforms = [] }
        # Streaming q/Q/cm/Do walk (ContentStreamParser.scan_operators): no
        # token array and no token cap, so a `Do` late in a dense sheet is
        # placed just like one at the top. The CTM stack persists across the
        # page's stream array, as PDF requires.
        ctm_stack = [[1, 0, 0, 1, 0, 0]]
        current_ctm = [1, 0, 0, 1, 0, 0]

        streams.each do |stream|
          next unless stream
          ContentStreamParser.scan_operators(stream, PLACEMENT_OPERATORS) do |op, operands|
            case op
            when 'q'
              ctm_stack.push(current_ctm.dup)
            when 'Q'
              current_ctm = ctm_stack.pop || [1, 0, 0, 1, 0, 0]
            when 'cm'
              nums = operands.select { |value| value.is_a?(Float) }
              if nums.length >= 6
                # PDF cm concatenation is pre-multiplied: CTM = M * CTM
                # (same order used by ContentStreamParser#concat_matrix).
                current_ctm = multiply_matrices(
                  [nums[0], nums[1], nums[2], nums[3], nums[4], nums[5]],
                  current_ctm
                )
              end
            when 'Do'
              name_value = operands.find { |value| value.is_a?(String) }
              if name_value
                name = name_value.gsub(/\A\//, '')
                if @form_xobjects[name]
                  @form_xobjects[name].instance_xforms << current_ctm.dup
                  @form_xobjects[name].usage_count = @form_xobjects[name].instance_xforms.length
                end
              end
            end
          end
        end
      end

      # ---------------------------------------------------------------
      # Parse the content stream of a Form XObject into vector paths
      # (lazy — only when needed for component creation)
      # ---------------------------------------------------------------
      def parse_xobject_paths(name)
        form = @form_xobjects[name]
        return [] unless form && form.stream_data

        # Re-use the content stream parser
        cs_parser = ContentStreamParser.new([form.stream_data], @pdf, {}, {}, form.color_spaces || {})
        paths = cs_parser.parse
        form.paths = paths
        paths
      end

      # ---------------------------------------------------------------
      # Expand referenced Form XObjects into transformed VectorPath objects.
      # This lets downstream extraction/import work on PDFs where most
      # geometry is emitted via Do operators.
      # ---------------------------------------------------------------
      def expanded_paths(streams)
        return [] if @form_xobjects.empty?

        track_placements(streams)

        expanded = []
        @form_xobjects.each_value do |form|
          placements = (form.instance_xforms || []).dup
          if placements.empty? && form.usage_count.to_i > 0
            placements = [identity_matrix]
          end
          next if placements.empty?

          base_paths = parse_xobject_paths(form.name)
          next if base_paths.nil? || base_paths.empty?

          form_matrix = normalize_matrix(form.matrix)

          placements.each do |placement|
            combined = multiply_matrices(form_matrix, normalize_matrix(placement))
            expanded.concat(transform_paths(base_paths, combined))
          end
        end

        expanded
      end

      # ---------------------------------------------------------------
      # Get XObjects that are worth making into Components
      # (referenced more than once)
      # ---------------------------------------------------------------
      def reusable_xobjects(min_uses: 2)
        @form_xobjects.values.select { |f| f.usage_count >= min_uses }
      end

      private

      def to_dict(obj)
        return obj if obj.is_a?(Hash)
        if obj.is_a?(String) && obj.include?('<<')
          begin
            @pdf.send(:parse_dict_string, obj)
          rescue StandardError => e
            Logger.warn("XObjectParser", "parse_dict_string failed: #{e.message}")
            nil
          end
        else
          nil
        end
      end

      MAX_INHERIT_DEPTH = 32

      def find_inherited(dict, key, depth = 0)
        return dict[key] if dict[key]
        return nil if depth >= MAX_INHERIT_DEPTH
        if dict['/Parent']
          parent = @pdf.resolve_object(dict['/Parent'])
          parent_dict = to_dict(parent)
          return find_inherited(parent_dict, key, depth + 1) if parent_dict
        end
        nil
      end

      def parse_array_nums(val)
        if val.is_a?(Array)
          return val.map { |v| v.to_s.to_f }
        elsif val.is_a?(String)
          begin
            @pdf.send(:parse_array_string, val).map { |v| v.to_s.to_f }
          rescue StandardError => e
            Logger.warn("XObjectParser", "parse_array_string failed: #{e.message}")
            []
          end
        else
          []
        end
      end

      def identity_matrix
        [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]
      end

      def normalize_matrix(m)
        return identity_matrix unless m.is_a?(Array) && m.length >= 6
        [
          m[0].to_f, m[1].to_f, m[2].to_f,
          m[3].to_f, m[4].to_f, m[5].to_f
        ]
      end

      def transform_point(pt, matrix)
        x = pt[0].to_f
        y = pt[1].to_f
        [
          matrix[0] * x + matrix[2] * y + matrix[4],
          matrix[1] * x + matrix[3] * y + matrix[5]
        ]
      end

      def transform_paths(paths, matrix)
        paths.map do |path|
          new_subpaths = path.subpaths.map do |sp|
            new_segments = sp.segments.map do |seg|
              points = seg.points.map { |pt| transform_point(pt, matrix) }
              ContentStreamParser::Segment.new(seg.type, points)
            end
            built = ContentStreamParser::SubPath.new(new_segments, sp.closed)
            built.source_collinear = sp.source_collinear
            built.source_point_stroke = sp.source_point_stroke
            built.fill_closed = true if sp.respond_to?(:fill_closed) && sp.fill_closed
            built
          end

          transformed = ContentStreamParser::VectorPath.new(
            new_subpaths,
            path.stroke,
            path.fill,
            path.stroke_color ? path.stroke_color.dup : nil,
            path.fill_color ? path.fill_color.dup : nil,
            path.line_width,
            path.line_cap,
            path.line_join,
            path.dash_pattern ? path.dash_pattern.dup : nil,
            multiply_matrices(path.ctm, matrix),
            path.layer_name,
            path.clip_fill_rule
          )
          [:source_stroke_opacity, :source_clip_clear,
           :source_miter_limit, :source_stroke_style_proven,
           :source_stroke_ctm_proven, :source_stroke_solid_color_proven,
           :source_paint_order, :source_fill_opacity, :fill_rule].each do |field|
            transformed.send("#{field}=", path.send(field)) if path.respond_to?(field)
          end
          transformed.source_stroke_clip = StrokeClipping.transform(path.source_stroke_clip, matrix)
          transformed
        end
      end

      def multiply_matrices(m1, m2)
        [
          m1[0] * m2[0] + m1[1] * m2[2],
          m1[0] * m2[1] + m1[1] * m2[3],
          m1[2] * m2[0] + m1[3] * m2[2],
          m1[2] * m2[1] + m1[3] * m2[3],
          m1[4] * m2[0] + m1[5] * m2[2] + m2[4],
          m1[4] * m2[1] + m1[5] * m2[3] + m2[5]
        ]
      end
    end
  end
end
