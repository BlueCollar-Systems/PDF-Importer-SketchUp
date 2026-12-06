# bc_pdf_vector_importer/embedded_image_extractor.rb
# Extracts PDF Image XObjects as individual files plus metadata.
#
# JPEG/JPX/JBIG2/CCITT streams are preserved in their native encoded form.
# Flate/other decoded image streams are written as raw bytes with enough
# metadata for external tools or later importers to reconstruct the image.
#
# Copyright 2024-2026 BlueCollar Systems -- BUILT. NOT BOUGHT.

require 'fileutils'
require 'json'
require 'zlib'
require 'digest'
require_relative 'content_stream_parser'
require_relative 'png_cropper'
require_relative 'inline_image_composite'
require_relative 'command_runner'
require_relative 'dependency_resolver'

module BlueCollarSystems
  module PDFVectorImporter
    class EmbeddedImageExtractor
      # Operators the image walk needs from a content stream (BI only to
      # count inline images).
      PLACEMENT_OPERATORS = {
        'q' => true, 'Q' => true, 'cm' => true, 'Do' => true, 'BI' => true,
        'W' => true, 'W*' => true, 'Tr' => true, 'ET' => true,
        'n' => true, 'S' => true, 's' => true, 'f' => true, 'F' => true,
        'f*' => true, 'B' => true, 'B*' => true, 'b' => true, 'b*' => true
      }.freeze
      MAX_FORM_DEPTH = 12
      MAX_IMAGE_PIXELS = 25_000_000
      # Encoded image filters whose pixels the bundled Ghostscript decodes so
      # a PDF soft mask can be applied (masked JPEG review stamps, logos).
      MASKED_DECODE_FILTERS = { '.jpg' => '/DCTDecode', '.jp2' => '/JPXDecode' }.freeze
      MASKED_DECODE_SPACES = { '/DeviceGray' => 1, '/DeviceRGB' => 3, '/DeviceCMYK' => 4 }.freeze

      ImageAsset = Struct.new(
        :page_number,
        :name,
        :obj_num,
        :placement_index,
        :width,
        :height,
        :bits_per_component,
        :color_space,
        :filters,
        :decode_parms,
        :ctm,
        :corners_pts,
        :bbox_pts,
        :file_path,
        :metadata_path,
        :bytes_written,
        :encoded,
        :soft_mask_obj_num,
        :fully_transparent,
        :placement_error,
        :original_clip_proof,
        :inline_composite,
        :opaque_display, :appearance_warning
      )

      # Inline images (BI/ID/EI) captured during the walk when assets are
      # written; composited into native PNG assets by extract_page.
      InlineMember = Struct.new(
        :sequence, :dictionary_text, :data, :ctm, :clip_state, :resources
      )
      INLINE_CAPTURE_LIMIT = 250_000

      attr_reader :assets, :inline_image_count,
                  :inline_image_composites, :inline_image_omissions
      # Test hook and override: the Ghostscript executable used to decode
      # masked encoded images. nil means resolve the bundled one when needed.
      attr_writer :ghostscript_executable

      def initialize(pdf_parser, output_dir = nil)
        @pdf = pdf_parser
        @output_dir = output_dir
        @assets = []
        @sequence = 0
        @inline_image_count = 0
        @inline_members = []
        @inline_image_composites = []
        @inline_image_omissions = []
        @capture_inline_images = false
        @soft_mask_cache = {}
        @masked_encoded_pending = []
        @color_space_cache = {}
      end

      def extract_page(page_num, output_dir = @output_dir, write_files = true)
        @assets = []
        @sequence = 0
        @inline_image_count = 0
        @inline_members = []
        @inline_image_composites = []
        @inline_image_omissions = []
        @capture_inline_images = write_files && !output_dir.nil?
        @soft_mask_cache.clear
        @masked_encoded_pending = []

        raw = @pdf.page_data(page_num)
        return [] unless raw

        resources = page_resources(page_num)
        streams = raw[:source_content_streams] || raw[:content_streams] || []
        walk_streams(
          page_num,
          streams,
          resources,
          identity_matrix,
          output_dir,
          write_files,
          {},
          0,
          original_page_clip_state(page_num, raw, streams)
        )
        composite_masked_encoded_images! unless @masked_encoded_pending.empty?
        composite_inline_images!(page_num, output_dir) if @capture_inline_images
        @assets
      end

      def self.supported_sketchup_image?(path)
        ext = File.extname(path.to_s).downcase
        ['.jpg', '.jpeg', '.png'].include?(ext)
      end

      def self.placeable_sketchup_image?(asset)
        asset &&
          !asset.fully_transparent &&
          !asset.placement_error &&
          supported_sketchup_image?(asset.file_path)
      end

      private

      # ---- inline images (BI/ID/EI) -------------------------------------
      # The walk hands each inline image's dictionary text and proved data
      # bytes here (ContentStreamParser.inline_image_boundary). Members are
      # kept in paint order and composited once the page walk is complete.

      def capture_inline_image(operands, ctm, clip_state, resources)
        text = operands[0]
        data = operands[1]
        unless text.is_a?(String) && data.is_a?(String)
          note_inline_omission('inline image bytes could not be delimited', 1)
          return
        end
        if @inline_members.length >= INLINE_CAPTURE_LIMIT
          note_inline_omission(
            "inline image count exceeds the #{INLINE_CAPTURE_LIMIT}-image composite budget", 1
          )
          return
        end
        @inline_members << InlineMember.new(
          @inline_image_count, text, data, normalize_matrix(ctm), clip_state, resources
        )
      end

      def note_inline_omission(reason, count)
        text = reason.to_s
        entry = @inline_image_omissions.find { |row| row[:reason] == text }
        if entry
          entry[:count] += count
        else
          @inline_image_omissions << { :count => count, :reason => text }
        end
      end

      def composite_inline_images!(page_num, output_dir)
        members = @inline_members
        @inline_members = []
        return if members.empty?
        prepared = []
        members.each do |member|
          begin
            prepared << prepare_inline_member(member)
          rescue InlineImageComposite::Unsupported => error
            note_inline_omission(error.message, 1)
          rescue StandardError => error
            note_inline_omission("inline image could not be prepared: #{error.message}", 1)
          end
        end
        jpegs = prepared.select { |entry| entry[:spec][:kind] == :jpeg }
        strips = prepared.reject { |entry| entry[:spec][:kind] == :jpeg }
        jpegs.each { |entry| deliver_inline_jpeg(page_num, entry, output_dir) }
        groups = {}
        strips.each { |entry| (groups[entry[:frame][:key]] ||= []) << entry }
        groups.values.each { |group| composite_inline_group(page_num, group, output_dir) }
      end

      def prepare_inline_member(member)
        dictionary = InlineImageComposite.normalize_dictionary(
          InlineImageComposite.parse_dictionary(member.dictionary_text)
        )
        spec = InlineImageComposite.describe(dictionary)
        frame = InlineImageComposite.frame_for(member.ctm)
        unless frame
          raise InlineImageComposite::Unsupported,
                'sheared or degenerate inline image placement is not composited'
        end
        entry = { :member => member, :dictionary => dictionary, :spec => spec, :frame => frame }
        if spec[:kind] == :lossless
          device = inline_device_color_space(dictionary['/ColorSpace'], member.resources)
          info = color_space_info(device)
          validate_color_info!(info)
          entry[:device] = device
          entry[:color_info] = info
          entry[:components] = InlineImageComposite.components_for(device)
        end
        entry
      end

      # Reduce the inline colour space (abbreviated, inline array, or a name
      # from the page's /ColorSpace resources) to a device form.
      def inline_device_color_space(value, resources)
        resolved = value
        if value.is_a?(String) &&
           !InlineImageComposite::DEVICE_COMPONENTS.key?(value) &&
           !['/CalGray', '/CalRGB'].include?(value)
          resolved = named_color_space(value, resources)
          unless resolved
            raise InlineImageComposite::Unsupported,
                  "colour space #{value} is not defined in the page resources"
          end
        end
        if resolved.is_a?(Array) && resolved.length > 1 && reference?(resolved[1])
          resolved = resolved.dup
          resolved[1] = normalize_pdf_value(@pdf.resolve_object(resolved[1]))
        end
        stream_n = lambda do |ref|
          dict = to_dict(@pdf.resolve_object(ref))
          dict ? int_value(dict['/N']) : nil
        end
        InlineImageComposite.device_color_space(resolved, stream_n)
      end

      def named_color_space(name, resources)
        return nil unless resources
        spaces = to_dict(@pdf.resolve_object(resources['/ColorSpace']))
        return nil unless spaces
        entry = spaces[name] || spaces[name.sub(%r{\A/}, '')]
        return nil unless entry
        normalize_pdf_value(@pdf.resolve_object(entry))
      rescue StandardError
        nil
      end

      def reference?(value)
        value.is_a?(String) && !(value =~ /\A\d+\s+\d+\s+R\z/).nil?
      end

      def inline_lossless_prefix(data, filters)
        out = data
        filters.each do |filter|
          out = case filter
                when '/ASCIIHexDecode' then InlineImageComposite.ascii_hex_decode(out)
                when '/ASCII85Decode' then InlineImageComposite.ascii85_decode(out)
                when '/RunLengthDecode' then InlineImageComposite.run_length_decode(out)
                when '/FlateDecode' then InlineImageComposite.inflate(out)
                else out
                end
        end
        out
      end

      # A DCT (JPEG) inline image is delivered as its own encoded file, the
      # way a JPEG XObject is; JPEG bytes are never resampled here.
      def deliver_inline_jpeg(page_num, entry, output_dir)
        member = entry[:member]
        spec = entry[:spec]
        data = inline_lossless_prefix(member.data, spec[:filters][0...-1])
        @sequence += 1
        ctm = member.ctm.dup
        corners = unit_image_corners(ctm)
        base = 'page_%03d_inline_%03d_jpeg' % [page_num, @sequence]
        FileUtils.mkdir_p(output_dir)
        path = File.join(output_dir, base + '.jpg')
        File.open(path, 'wb') { |f| f.write(data) }
        info = {
          :schema => 'bcs.inline_image_composite/1.0', :kind => 'jpeg',
          :instance_count => 1,
          :member_sequences => [member.sequence, member.sequence],
          :region_box_pts => bbox_for(corners),
          :orientation_deg => entry[:frame][:angle_deg],
          :canvas_pixel_width => spec[:width], :canvas_pixel_height => spec[:height],
          :downsampled => false, :coverage => 1.0,
          :source_sha256 => Digest::SHA256.hexdigest(member.dictionary_text + "\n" + member.data),
          :file_sha256 => Digest::SHA256.hexdigest(data)
        }
        asset = ImageAsset.new(
          page_num, "inline_#{@sequence}", nil, @sequence,
          spec[:width], spec[:height], spec[:bits],
          normalize_pdf_value(entry[:dictionary]['/ColorSpace']),
          spec[:filters], normalize_pdf_value(entry[:dictionary]['/DecodeParms']),
          normalize_matrix(ctm), corners, bbox_for(corners),
          path, nil, data.bytesize, true, nil, false, nil,
          original_image_clip_proof(page_num, nil, ctm, corners, member.clip_state),
          info
        )
        write_inline_metadata(asset, output_dir, base)
        @assets << asset
        @inline_image_composites << inline_composite_record(asset)
      rescue StandardError => error
        note_inline_omission("inline JPEG could not be delivered: #{error.message}", 1)
      end

      def composite_inline_group(page_num, group, output_dir)
        angle = group.first[:frame][:angle_deg]
        u, n = InlineImageComposite.axes_for_angle(angle)
        boxes = group.map { |entry| InlineImageComposite.frame_box(entry[:member].ctm, u, n) }
        regions = InlineImageComposite.cluster(boxes, InlineImageComposite::TOUCH_GAP_PT)
        density = lambda do |indices|
          sx = indices.map { |i| group[i][:spec][:width] / group[i][:frame][:u_length] }.max
          sy = indices.map { |i| group[i][:spec][:height] / group[i][:frame][:v_length] }.max
          [sx, sy]
        end
        member_area = lambda do |indices|
          indices.inject(0.0) { |sum, i| sum + InlineImageComposite.box_area(boxes[i]) }
        end
        all_sx, all_sy = density.call((0...group.length).to_a)
        pixels_for = lambda do |box|
          ((box[2] - box[0]) * all_sx).ceil * ((box[3] - box[1]) * all_sy).ceil
        end
        regions = InlineImageComposite.merge_regions(regions, member_area, pixels_for)
        regions.each do |region|
          composite_inline_region(page_num, group, region, boxes, u, n, angle, density, output_dir)
        end
      end

      def composite_inline_region(page_num, group, region, boxes, u, n, angle, density, output_dir)
        indices = region[:members]
        box = region[:box]
        composited = []
        sx, sy = density.call(indices)
        plan = InlineImageComposite.plan_canvas(box, sx, sy, MAX_IMAGE_PIXELS)
        wc, hc = plan[:width], plan[:height]
        canvas = InlineImageComposite.blank_canvas(wc, hc)
        painted = 0
        indices.each do |i|
          entry = group[i]
          member = entry[:member]
          begin
            samples = InlineImageComposite.decode_samples(
              entry[:dictionary], member.data, entry[:spec], entry[:components],
              entry[:device].is_a?(Array)
            )
            painted += InlineImageComposite.paint_member!(
              canvas, plan, box, u, n,
              { :ctm => member.ctm, :width => entry[:spec][:width],
                :height => entry[:spec][:height], :samples => samples,
                :components => entry[:components], :color_info => entry[:color_info] },
              boxes[i]
            )
            composited << member
          rescue InlineImageComposite::Unsupported, ArgumentError, Zlib::Error => error
            note_inline_omission(error.message, 1)
          end
        end
        return if composited.empty?

        @sequence += 1
        full = painted == wc * hc
        channels = full ? 3 : 4
        raw = full ? InlineImageComposite.strip_alpha(canvas, wc, hc) : canvas
        base = 'page_%03d_inline_composite_%03d' % [page_num, @sequence]
        FileUtils.mkdir_p(output_dir)
        raw_path = File.join(output_dir, base + '.raw')
        png_path = File.join(output_dir, base + '.png')
        File.open(raw_path, 'wb') { |f| f.write(raw) }
        png = begin
          PngCropper.raw_to_png!(raw_path, wc, hc, channels, png_path)
        ensure
          delete_file(raw_path)
        end
        ctm = InlineImageComposite.canvas_ctm(box, u, n)
        corners = unit_image_corners(ctm)
        digest = Digest::SHA256.new
        composited.each do |member|
          digest.update(member.dictionary_text)
          digest.update("\n")
          digest.update(member.data)
        end
        info = {
          :schema => 'bcs.inline_image_composite/1.0', :kind => 'composite',
          :instance_count => composited.length,
          :member_sequences => [composited.first.sequence, composited.last.sequence],
          :region_box_pts => bbox_for(corners), :orientation_deg => angle,
          :canvas_pixel_width => wc, :canvas_pixel_height => hc, :channels => channels,
          :native_density_px_per_pt => [sx, sy],
          :canvas_density_px_per_pt => [wc / plan[:width_pt], hc / plan[:height_pt]],
          :downsampled => plan[:downsampled],
          :coverage => painted.to_f / (wc * hc),
          :source_sha256 => digest.hexdigest,
          :file_sha256 => png[:content_sha256]
        }
        asset = ImageAsset.new(
          page_num, "inline_composite_#{@sequence}", nil, @sequence,
          wc, hc, 8, '/DeviceRGB', [], nil,
          normalize_matrix(ctm), corners, bbox_for(corners),
          png[:png_path], nil, png[:content_byte_size].to_i, false, nil, false, nil,
          original_image_clip_proof(page_num, nil, ctm, corners, shared_inline_clip_state(composited)),
          info
        )
        write_inline_metadata(asset, output_dir, base)
        @assets << asset
        @inline_image_composites << inline_composite_record(asset)
      rescue StandardError => error
        note_inline_omission(
          "inline composite failed: #{error.message}",
          composited.empty? ? indices.length : composited.length
        )
      end

      def shared_inline_clip_state(members)
        first = members.first.clip_state
        return first if members.all? { |member| member.clip_state == first }
        first.merge(
          :unknown => first[:unknown] + ['inline composite members were painted under differing clip states']
        )
      end

      def write_inline_metadata(asset, output_dir, base)
        meta_path = File.join(output_dir, base + '.json')
        File.open(meta_path, 'w') do |f|
          f.write(JSON.pretty_generate(metadata_for(asset)) + "\n")
        end
        asset.metadata_path = meta_path
      end

      def inline_composite_record(asset)
        info = asset.inline_composite
        {
          :asset => asset, :kind => info[:kind],
          :instance_count => info[:instance_count],
          :file_path => asset.file_path, :sha256 => info[:file_sha256],
          :pixel_width => asset.width, :pixel_height => asset.height,
          :region_box_pts => asset.bbox_pts, :downsampled => info[:downsampled],
          :coverage => info[:coverage], :source_sha256 => info[:source_sha256],
          :member_sequences => info[:member_sequences]
        }
      end

      def page_resources(page_num)
        if @pdf.respond_to?(:page_resources)
          return @pdf.page_resources(page_num)
        end

        pages = @pdf.instance_variable_get(:@pages)
        return {} unless pages && pages[page_num - 1]

        page_obj = @pdf.resolve_object(pages[page_num - 1])
        page_dict = to_dict(page_obj)
        return {} unless page_dict

        resources_ref = find_inherited(page_dict, '/Resources')
        resources = to_dict(@pdf.resolve_object(resources_ref))
        resources || {}
      rescue StandardError => e
        Logger.warn('EmbeddedImages', "page resource scan failed: #{e.message}")
        {}
      end

      def find_inherited(dict, key, depth = 0)
        return nil unless dict
        return dict[key] if dict[key]
        return nil if depth >= 32
        return nil unless dict['/Parent']

        parent = @pdf.resolve_object(dict['/Parent'])
        parent_dict = to_dict(parent)
        find_inherited(parent_dict, key, depth + 1)
      end

      # This independent original-PDF proof never assumes Cairo's generated
      # integer image clip is the PDF's actual clipping path. Unknown clipping
      # stays unproved; it does not affect ordinary image extraction.
      def original_source_numbers(value, count)
        resolved = @pdf.resolve_object(value)
        values = resolved.is_a?(Array) ? resolved : @pdf.send(:parse_array_string, resolved.to_s)
        return nil unless values.is_a?(Array) && values.length == count
        numbers = values.map { |v| Float(v) }
        numbers.all? { |v| v.finite? } ? numbers : nil
      rescue StandardError
        nil
      end

      def original_box_polygon(value, matrix)
        box = original_source_numbers(value, 4)
        return nil unless box && box[2] > box[0] && box[3] > box[1]
        [[box[0],box[1]],[box[2],box[1]],[box[2],box[3]],[box[0],box[3]]].map { |p| transform_point(p,matrix) }
      end

      def original_page_clip_state(page_num, raw, streams)
        state = { :clips=>[], :unknown=>[], :source_streams=>[], :form_chain=>[] }
        data = @pdf.instance_variable_get(:@data)
        if data.is_a?(String) && data.start_with?('%PDF-')
          @parsed_pdf_sha256 ||= Digest::SHA256.hexdigest(data)
          state[:parsed_pdf_sha256] = @parsed_pdf_sha256
        else
          state[:unknown] << 'parsed PDF bytes unavailable'
        end
        pages = @pdf.respond_to?(:pages) ? @pdf.pages : @pdf.instance_variable_get(:@pages)
        page = pages && to_dict(@pdf.resolve_object(pages[page_num - 1]))
        media = page && find_inherited(page, '/MediaBox')
        crop = page && find_inherited(page, '/CropBox')
        [[:media_box, media], [:crop_box, crop || media]].each do |kind,value|
          polygon = original_box_polygon(value, identity_matrix)
          if polygon
            state[:clips] << { :kind=>kind.to_s, :corners_pts=>polygon }
          else
            state[:unknown] << "missing or invalid original #{kind}"
          end
        end
        state[:unknown] << 'unexpanded original page streams unavailable' unless raw.key?(:source_content_streams)
        Array(streams).each_with_index do |stream,index|
          if stream.is_a?(String)
            state[:source_streams] << { :kind=>'page', :index=>index, :sha256=>Digest::SHA256.hexdigest(stream) }
          else
            state[:unknown] << 'original page stream unavailable'
          end
        end
        state
      rescue StandardError => error
        { :clips=>[], :unknown=>['original page clip inventory failed: ' + error.message], :source_streams=>[], :form_chain=>[] }
      end

      def original_quad_covered?(polygon, quad)
        return false unless polygon.length == 4 && quad.length == 4 &&
          (polygon + quad).all? { |p| p.is_a?(Array) && p.length == 2 && p.all? { |v| v.is_a?(Numeric) && v.to_f.finite? } }
        edges = polygon.each_with_index.map { |a,i| b=polygon[(i+1)%4]; [b[0]-a[0],b[1]-a[1]] }
        turns = edges.each_with_index.map { |a,i| b=edges[(i+1)%4]; a[0]*b[1]-a[1]*b[0] }
        return false unless turns.all? { |v| v > 0 } || turns.all? { |v| v < 0 }
        # Only arithmetic roundoff is allowed. This is not the Cairo identity
        # grid and cannot enlarge a genuinely narrower original PDF clip.
        scale = (polygon + quad).flatten.map { |v| v.abs }.max
        points = polygon + quad
        span = [points.map { |p| p[0] }.max-points.map { |p| p[0] }.min,
                points.map { |p| p[1] }.max-points.map { |p| p[1] }.min].max
        epsilon = 64.0 * Float::EPSILON * [scale * span, 1.0].max
        quad.all? do |point|
          cross = polygon.each_with_index.map do |a,index|
            b = polygon[(index+1)%4]
            (b[0]-a[0])*(point[1]-a[1])-(b[1]-a[1])*(point[0]-a[0])
          end
          cross.all? { |v| v >= -epsilon } || cross.all? { |v| v <= epsilon }
        end
      end

      def original_image_clip_proof(page_num, obj_num, ctm, corners, state)
        reasons = state[:unknown].dup
        reasons << 'image affine is degenerate or nonfinite' unless ctm.length == 6 &&
          ctm.all? { |v| v.is_a?(Numeric) && v.to_f.finite? } && (ctm[0]*ctm[3]-ctm[1]*ctm[2]) != 0
        state[:clips].each do |clip|
          reasons << "original #{clip[:kind]} does not contain full image" unless original_quad_covered?(clip[:corners_pts],corners)
        end
        { :schema=>'bcs.original_image_clip/1', :status=>reasons.empty? ? 'FULL_FOOTPRINT' : 'UNPROVEN',
          :parsed_pdf_sha256=>state[:parsed_pdf_sha256], :page_number=>page_num,
          :image_object_number=>obj_num, :placement_index=>@sequence,
          :ctm=>ctm.dup, :corners_pts=>corners.map { |p| p.dup },
          :clip_polygons_pts=>state[:clips], :source_streams=>state[:source_streams],
          :form_chain=>state[:form_chain], :unproven_reasons=>reasons }
      end

      def walk_streams(page_num, streams, resources, initial_ctm, output_dir, write_files, seen_forms, depth, initial_clip_state)
        return if depth > MAX_FORM_DEPTH

        # Streaming q/Q/cm/Do walk (ContentStreamParser.scan_operators): no
        # token array and no token cap, so an image placed late in a dense
        # sheet is found just like one at the top.
        # /Contents arrays are one logical graphics program. q/cm in one
        # stream can affect an image in the next; Form recursion starts its
        # own walk and therefore still has an isolated graphics state.
        ctm_stack = [initial_ctm.dup]
        current_ctm = initial_ctm.dup
        clip_stack, clip_state = [], initial_clip_state
        pending_path_clip, pending_text_clip = false, false
        Array(streams).each do |stream|
          next unless stream

          ContentStreamParser.scan_operators(stream, PLACEMENT_OPERATORS) do |op, operands|
            case op
            when 'BI'
              @inline_image_count += 1
              if @capture_inline_images
                capture_inline_image(operands, current_ctm, clip_state, resources)
              end
            when 'q'
              ctm_stack << current_ctm.dup
              clip_stack << clip_state
            when 'Q'
              current_ctm = ctm_stack.pop || initial_ctm.dup
              clip_state = clip_stack.pop || initial_clip_state.merge(:unknown=>initial_clip_state[:unknown] + ['unbalanced original Q'])
            when 'cm'
              nums = operands.select { |value| value.is_a?(Float) }
              unless nums.length == 6 && nums.all? { |value| value.finite? }
                clip_state = clip_state.merge(:unknown=>clip_state[:unknown] + ['invalid original image CTM'])
              end
              if nums.length >= 6
                current_ctm = multiply_matrices(
                  [nums[0], nums[1], nums[2], nums[3], nums[4], nums[5]],
                  current_ctm
                )
              end
            when 'W', 'W*'
              # The current path is not part of q/Q graphics state. W takes
              # effect only at the following path-ending operator.
              pending_path_clip = true
            when 'n', 'S', 's', 'f', 'F', 'f*', 'B', 'B*', 'b', 'b*'
              if pending_path_clip
                clip_state = clip_state.merge(:unknown=>clip_state[:unknown] + ['active original path clipping is unproved'])
                pending_path_clip = false
              end
            when 'Tr'
              mode = operands.last
              unless mode.is_a?(Float) && mode.finite? && mode == mode.to_i && mode >= 0 && mode <= 3
                clip_state = clip_state.merge(:unknown=>clip_state[:unknown] + ['original text clipping is unproved'])
                pending_text_clip = true
              end
            when 'ET'
              if pending_text_clip
                clip_state = clip_state.merge(:unknown=>clip_state[:unknown] + ['original text clipping is unproved'])
                pending_text_clip = false
              end
            when 'Do'
              name_value = operands.reverse.find { |value| value.is_a?(String) }
              occurrence_clip = clip_state
              if pending_path_clip || pending_text_clip
                occurrence_clip = clip_state.merge(:unknown=>clip_state[:unknown] + ['unfinished original clipping program'])
              end
              handle_xobject_do(
                page_num,
                name_value,
                resources,
                current_ctm,
                output_dir,
                write_files,
                seen_forms,
                depth,
                occurrence_clip
              )
            end
          end
        end
      end

      def handle_xobject_do(page_num, raw_name, resources, current_ctm, output_dir, write_files, seen_forms, depth, clip_state)
        clean_name = raw_name.to_s.sub(/\A\//, '')
        return if clean_name.empty?

        ref = xobject_ref(resources, clean_name)
        return unless ref

        obj_num = ref_obj_num(ref)
        xobj = @pdf.resolve_object(ref)
        dict = to_dict(xobj)
        return unless dict

        subtype = dict['/Subtype'].to_s
        if subtype == '/Image'
          record_image(page_num, clean_name, obj_num, dict, current_ctm, output_dir, write_files, clip_state, ref)
        elsif subtype == '/Form'
          return unless obj_num
          key = "#{obj_num}:#{depth}"
          return if seen_forms[key]

          seen_forms[key] = true
          form_stream = @pdf.get_stream_data(obj_num)
          return unless form_stream

          form_resources = to_dict(@pdf.resolve_object(dict['/Resources'])) || resources
          form_matrix = parse_array_nums(dict['/Matrix'])
          form_matrix = identity_matrix unless form_matrix && form_matrix.length >= 6
          combined = multiply_matrices(form_matrix, current_ctm)
          if depth == 0 && write_files && !@masked_encoded_pending.empty? && clip_state[:unknown].empty? && dict['/Resources']
            bind_pattern_mark(ref, dict, form_stream, form_resources, current_ctm, clip_state)
          end
          strict_matrix = dict.key?('/Matrix') ? original_source_numbers(dict['/Matrix'],6) : identity_matrix
          polygon = original_box_polygon(dict['/BBox'], combined)
          reasons = clip_state[:unknown].dup
          reasons << 'missing or invalid original Form BBox' unless polygon
          reasons << 'invalid original Form matrix' unless strict_matrix && strict_matrix == form_matrix
          form_clip = polygon ? [{ :kind=>'form_bbox', :obj_num=>obj_num, :corners_pts=>polygon }] : []
          child_clip_state = clip_state.merge(
            :clips=>clip_state[:clips] + form_clip, :unknown=>reasons,
            :source_streams=>clip_state[:source_streams] + [{ :kind=>'form', :obj_num=>obj_num, :sha256=>Digest::SHA256.hexdigest(form_stream) }],
            :form_chain=>clip_state[:form_chain] + [{ :obj_num=>obj_num, :bbox=>original_source_numbers(dict['/BBox'],4),
              :matrix=>strict_matrix, :parent_ctm=>current_ctm.dup, :combined_ctm=>combined.dup }])
          walk_streams(
            page_num,
            [form_stream],
            form_resources,
            combined,
            output_dir,
            write_files,
            seen_forms,
            depth + 1,
            child_clip_state
          )
          seen_forms.delete(key)
        end
      rescue StandardError => e
        Logger.warn('EmbeddedImages', "XObject #{raw_name} scan failed: #{e.message}")
      end

      def record_image(page_num, name, obj_num, dict, ctm, output_dir, write_files, clip_state, ref = nil)
        return unless obj_num

        @sequence += 1
        filters = normalize_filters(dict['/Filter'], obj_num)
        data_info = image_stream_data(obj_num, filters)
        data = data_info[:data]
        return unless data

        corners = unit_image_corners(ctm)
        bbox = bbox_for(corners)
        asset = ImageAsset.new(
          page_num,
          name,
          obj_num,
          @sequence,
          int_value(dict['/Width']),
          int_value(dict['/Height']),
          int_value(dict['/BitsPerComponent']),
          normalize_pdf_value(dict['/ColorSpace']),
          filters,
          normalize_pdf_value(dict['/DecodeParms']),
          normalize_matrix(ctm),
          corners,
          bbox,
          nil,
          nil,
          data.bytesize,
          data_info[:encoded],
          ref_obj_num(dict['/SMask']),
          false,
          nil,
          original_image_clip_proof(page_num, obj_num, ctm, corners, clip_state)
        )

        if write_files && output_dir
          write_asset_files(asset, data, output_dir, data_info[:extension], dict, ref)
        end

        @assets << asset
      rescue StandardError => e
        Logger.warn('EmbeddedImages', "image #{name} extraction failed: #{e.message}")
      end

      def write_asset_files(asset, data, output_dir, extension, dict = nil, ref = nil)
        FileUtils.mkdir_p(output_dir)
        base = "page_%03d_image_%03d_%s_obj_%s" % [
          asset.page_number.to_i,
          asset.placement_index.to_i,
          safe_token(asset.name),
          asset.obj_num.to_i
        ]
        image_path = File.join(output_dir, base + extension)
        File.open(image_path, 'wb') { |f| f.write(data) }

        if asset.soft_mask_obj_num && extension != '.raw'
          reason = "encoded #{extension} image soft mask cannot be safely composited"
          plan = if MASKED_DECODE_FILTERS.key?(extension) && masked_decode_executable
                   masked_decode_image_dict(asset, extension, dict, data.bytesize)
                 end
          if plan && plan[:dict]
            # Decoded with the bundled Ghostscript once the page walk is done,
            # then masked here exactly like a raw image (see
            # composite_masked_encoded_images!). Unplaceable until then.
            asset.placement_error = reason
            @masked_encoded_pending << {
              :asset => asset, :data => data, :extension => extension,
              :image_dict => plan[:dict], :space => plan[:space],
              :output_dir => output_dir, :base => base, :image_ref => ref
            }
          elsif plan
            mark_unplaceable(asset, "#{reason}: #{plan[:error]}")
          else
            mark_unplaceable(asset, reason)
          end
        elsif extension == '.raw' && asset.width > 0 && asset.height > 0
          pixels = asset.width.to_i * asset.height.to_i
          unless safe_conversion_size?(pixels)
            mark_unplaceable(
              asset,
              "image conversion exceeds the #{MAX_IMAGE_PIXELS}-pixel safety limit"
            )
          end
          if !asset.placement_error &&
             asset.bits_per_component.to_i != 8
            mark_unplaceable(
              asset,
              'decoded raw image conversion requires 8-bit samples'
            )
          end
          if !asset.placement_error &&
             pixels > 0 &&
             data.bytesize % pixels == 0
            channels = data.bytesize / pixels
            if [1, 2, 3, 4].include?(channels)
              png_path = File.join(output_dir, base + '.png')
              conversion_path = image_path
              temporary_path = nil
              begin
                mask = nil
                if asset.soft_mask_obj_num
                  mask = soft_mask_bytes(asset, pixels)
                  unless mask
                    raise ArgumentError,
                          'declared PDF soft mask could not be decoded safely'
                  end
                  asset.fully_transparent = fully_transparent_mask?(mask)
                end
                converted, converted_channels = convert_raw_pixels(
                  data,
                  pixels,
                  channels,
                  mask,
                  asset.color_space
                )
                if converted
                  temporary_path = File.join(output_dir, base + '.converted')
                  File.open(temporary_path, 'wb') { |f| f.write(converted) }
                  conversion_path = temporary_path
                  channels = converted_channels
                end
                PngCropper.raw_to_png!(
                  conversion_path,
                  asset.width,
                  asset.height,
                  channels,
                  png_path
                )
                image_path = png_path
              rescue StandardError => e
                mark_unplaceable(
                  asset,
                  "raw image conversion failed: #{e.message}"
                )
              ensure
                delete_file(temporary_path)
              end
            else
              mark_unplaceable(
                asset,
                "decoded raw image has unsupported #{channels}-channel data"
              )
            end
          elsif !asset.placement_error
            mark_unplaceable(
              asset,
              'decoded raw image byte length does not match its dimensions'
            )
          end
        end

        asset.file_path = image_path

        asset.metadata_path = File.join(output_dir, base + '.json')
        write_asset_metadata(asset)
      end

      def write_asset_metadata(asset)
        File.open(asset.metadata_path, 'w') do |f|
          f.write(JSON.pretty_generate(metadata_for(asset)) + "\n")
        end
      end

      def masked_decode_executable
        return @masked_decode_executable if @masked_decode_executable_resolved
        @masked_decode_executable_resolved = true
        exe = @ghostscript_executable
        if exe.nil? && defined?(DependencyResolver) &&
           DependencyResolver.respond_to?(:find_ghostscript)
          exe = begin
            DependencyResolver.find_ghostscript
          rescue StandardError
            nil
          end
        end
        @masked_decode_executable = exe && File.file?(exe.to_s) ? exe.to_s : nil
      end

      # Image dictionary for the one-image decode page, or { :error => why }.
      def masked_decode_image_dict(asset, extension, dict, length)
        width = asset.width.to_i
        height = asset.height.to_i
        return { :error => 'image has no positive dimensions' } unless width > 0 && height > 0
        unless safe_conversion_size?(width * height)
          return { :error => "image conversion exceeds the #{MAX_IMAGE_PIXELS}-pixel safety limit" }
        end
        space = masked_decode_color_space(asset.color_space)
        return space if space.is_a?(Hash)
        parts = ['/Type /XObject', '/Subtype /Image', "/Width #{width}", "/Height #{height}",
                 "/Filter #{MASKED_DECODE_FILTERS[extension]}", "/Length #{length}"]
        if space
          parts << "/ColorSpace #{space}"
          if extension == '.jpg'
            bits = asset.bits_per_component.to_i
            parts << "/BitsPerComponent #{bits > 0 ? bits : 8}"
          end
        elsif extension == '.jpg'
          return { :error => 'JPEG image declares no colour space' }
        end
        decode = dict ? parse_array_nums(resolve_value(dict['/Decode'])) : []
        unless decode.empty?
          unless space && decode.length == 2 * MASKED_DECODE_SPACES[space]
            return { :error => 'image /Decode array does not match its colour space' }
          end
          parts << "/Decode [#{decode.map { |value| pdf_number(value) }.join(' ')}]"
        end
        transform = jpeg_color_transform(asset.decode_parms)
        parts << "/DecodeParms << /ColorTransform #{transform} >>" if transform
        { :dict => "<< #{parts.join(' ')} >>", :space => space }
      end

      # Device colour space Ghostscript should decode into, nil when the image
      # declares none (allowed for JPEG 2000), or { :error => why }.
      def masked_decode_color_space(value)
        resolved = normalize_pdf_value(resolve_value(value))
        resolved = resolved.first if resolved.is_a?(Array) && resolved.length == 1
        if resolved.is_a?(String)
          return nil if resolved.empty?
          return resolved if MASKED_DECODE_SPACES.key?(resolved)
        elsif resolved.is_a?(Array)
          case resolved[0].to_s
          when '/ICCBased'
            stream = to_dict(resolve_value(resolved[1]))
            components = stream ? int_value(stream['/N']) : 0
            space = MASKED_DECODE_SPACES.key(components)
            return space if space
          when '/CalRGB' then return '/DeviceRGB'
          when '/CalGray' then return '/DeviceGray'
          end
        end
        { :error => "colour space #{resolved.inspect[0, 60]} is not supported for soft-mask compositing" }
      end

      def resolve_value(value)
        @pdf.resolve_object(value)
      rescue StandardError
        value
      end

      def jpeg_color_transform(decode_parms)
        candidates = decode_parms.is_a?(Array) ? decode_parms : [decode_parms]
        candidates.each do |parms|
          next unless parms.is_a?(Hash) && parms.key?('/ColorTransform')
          value = parms['/ColorTransform'].to_s.to_i
          return value if [0, 1].include?(value)
        end
        nil
      end

      def pdf_number(value)
        number = value.to_f
        return number.to_i.to_s if number == number.round
        format('%.6f', number).sub(/0+\z/, '')
      end

      # One Ghostscript run per page decodes every pending masked encoded
      # image into exact RGB samples (a one-image page per picture at 72 dpi,
      # so one image sample is one output pixel). The soft mask, its /Decode
      # array and /Matte are then applied here, the same way as for a raw
      # image, and the result is written as an RGBA PNG. Any failure leaves
      # that picture unplaceable with the reason, as before; the page goes on.
      def composite_masked_encoded_images!
        pending = @masked_encoded_pending
        @masked_encoded_pending = []
        decoded = nil
        failure = nil
        begin
          decoded = decode_masked_encoded(pending)
        rescue StandardError => e
          failure = e.message
        end
        finished = []
        pending.each_with_index do |entry, index|
          asset = entry[:asset]
          begin
            raise ArgumentError, failure if failure
            finish_masked_encoded(entry, decoded[index])
            finished << entry
          rescue StandardError => e
            mark_unplaceable(
              asset,
              "encoded #{entry[:extension]} image soft mask could not be composited: #{e.message}"
            )
          end
        end
        decoded = nil
        build_opaque_displays!(finished)
        pending.each do |entry|
          write_asset_metadata(entry[:asset]) if entry[:asset].metadata_path
        end
      end

      # Some stamped pictures have a separate vector-only Form painted over
      # them. Include that Form in the isolated display comparison. The
      # full-page render still decides which pixels survive later paint.
      MARK_OPERATORS = %w[q Q cm Do BT BI sh gs m l c v y h re W W* n S s f F f* B B* b b* cs scn].inject({}) { |h,k| h[k]=true; h }.freeze
      MARK_PAINT = %w[S s f F f* B B* b b*].freeze

      def pattern_mark_bounds(dict, stream, resources, parent, depth)
        return nil if depth > MAX_FORM_DEPTH || stream.bytesize > 131072 || dict['/Group'] || dict['/OC']
        matrix = dict['/Matrix'] ? original_source_numbers(dict['/Matrix'],6) : identity_matrix
        return nil unless matrix
        combined = multiply_matrices(matrix, parent)
        current, stack, calls = combined, [], []
        painted = pattern_space = patterned = false
        ContentStreamParser.scan_operators(stream, MARK_OPERATORS) do |op, args|
          case op
          when 'BT', 'BI', 'sh', 'gs' then return nil
          when 'q' then stack << [current, pattern_space]
          when 'Q'
            return nil if stack.empty?
            current, pattern_space = stack.pop
          when 'cm'
            return nil unless args.length == 6 && args.all? { |x| x.is_a?(Numeric) && x.finite? }
            current = multiply_matrices(args, current)
          when 'Do' then calls << [args.last, current]
          when 'cs' then pattern_space = args.last == '/Pattern'
          when 'scn' then patterned = true if pattern_space && args.last.is_a?(String)
          else painted = true if MARK_PAINT.include?(op)
          end
        end
        return nil unless stack.empty?
        if painted && patterned && calls.empty? && resources['/Pattern']
          return original_box_polygon(dict['/BBox'], combined)
        end
        return nil unless !painted && calls.length == 1
        name, child_matrix = calls.first
        child_ref = xobject_ref(resources, name.to_s.sub(/\A\//,''))
        child = child_ref && to_dict(@pdf.resolve_object(child_ref))
        return nil unless child && child['/Subtype'] == '/Form'
        next_stream = @pdf.get_stream_data(ref_obj_num(child_ref))
        next_resources = to_dict(@pdf.resolve_object(child['/Resources'])) || resources
        next_stream && pattern_mark_bounds(child, next_stream, next_resources, child_matrix, depth + 1)
      end

      def bind_pattern_mark(ref, dict, stream, resources, matrix, clip)
        bounds = pattern_mark_bounds(dict, stream, resources, matrix, 0)
        return unless bounds && clip[:clips].all? { |c| original_quad_covered?(c[:corners_pts], bounds) }
        owners = @assets.select { |item| original_quad_covered?(item.corners_pts, bounds) }
        return unless owners.length == 1
        picture = @masked_encoded_pending.find { |candidate| candidate[:asset].equal?(owners.first) }
        return unless picture
        page_to_pixels = display_check_for(picture).fetch(:matrix)
        (picture[:overlays] ||= []) << { :ref => ref, :matrix => multiply_matrices(matrix, page_to_pixels) }
      rescue StandardError => error
        # Failure to qualify a graphic must not suppress the ordinary Form walk.
        Logger.warn('EmbeddedImages', "Could not classify an overlaid graphic: #{error.message}")
      end

      # A SketchUp Image is a flat picture, so native faces and solid text
      # that the PDF painted underneath a picture can still be drawn over
      # it. For each masked picture, keep a copy of only the pixels the
      # original page really shows from it: fully opaque in the picture and
      # rendered identically on a page holding the picture and its bound
      # patterned Forms, in their original order, and on the
      # whole original page mapped onto the picture's own pixel grid (page
      # clip applied; see PDFParser#write_image_display_check_copy). Partly
      # transparent pixels and anything painted later stay transparent, so
      # later text and lines stay visible. main.rb places the copy just above
      # overlapping native geometry. Any failure only leaves the picture as it
      # was, with the reason in appearance_warning; the page goes on.
      # Design: Codex (a61e131, 82d5d23), adapted to this Ghostscript decode.
      def build_opaque_displays!(finished)
        entries = Array(finished).reject { |entry| entry[:asset].fully_transparent || !entry[:rgba] }
        return if entries.empty?
        exe = masked_decode_executable
        raise ArgumentError, 'the bundled Ghostscript helper is unavailable' unless exe
        unless @pdf.respond_to?(:write_image_display_check_copy)
          raise ArgumentError, 'this PDF reader cannot write the page comparison'
        end
        checks = entries.map { |entry| display_check_for(entry) }
        # SafeTemp, never a profile-derived temp path (see poppler_output_path_alphabet_test).
        dir = SafeTemp.mktmpdir('bcs-image-display-')
        begin
          pdf_path = File.join(dir, 'display-check.pdf')
          @pdf.write_image_display_check_copy(pdf_path, checks)
          if entries.any? { |entry| Array(entry[:overlays]).empty? }
            pixels = entries.inject(0) { |sum, entry| sum + entry[:asset].width.to_i * entry[:asset].height.to_i }
            # Unlike the picture decode, the original page may draw with
            # repaired fonts and the like, so warnings are allowed; a real
            # error stops the comparison rather than leave later paint out.
            args = [exe, '-q', '-dSAFER', '-dBATCH', '-dNOPAUSE', '-dPDFSTOPONERROR', '-dNOINTERPOLATE',
                    '-sDEVICE=ppmraw', '-r72', '-sOutputFile=' + File.join(dir, 'check_%04d.ppm'),
                    '-f', pdf_path]
            opts = { :timeout_s => [60.0 + pixels / 100_000.0, 300.0].min, :context => 'ImageDisplayCheck' }
            if defined?(ItemRasterPageRenderer) && ItemRasterPageRenderer.respond_to?(:environment)
              opts[:env] = ItemRasterPageRenderer.environment(exe)
            end
            run = CommandRunner.run(args, opts)
            unless run[:ok] && run[:exitstatus] == 0 && !run[:timed_out]
              output = [run[:stderr], run[:stdout]].map(&:to_s).join("\n")
              detail = output.each_line.find { |line| line =~ /error/i }.to_s.strip[0, 200]
              detail = 'timed out' if run[:timed_out]
              message = "Ghostscript page comparison failed (exit #{run[:exitstatus].inspect})"
              message += ": #{detail}" unless detail.empty?
              raise ArgumentError, message
            end
          end
          entries.each_with_index do |entry, index|
            asset = entry[:asset]
            begin
              width = asset.width.to_i
              height = asset.height.to_i
              if Array(entry[:overlays]).empty?
                alone = read_ppm_rgb(File.join(dir, format('check_%04d.ppm', 2 * index + 1)), width, height)
                page = read_ppm_rgb(File.join(dir, format('check_%04d.ppm', 2 * index + 2)), width, height)
                write_opaque_display!(entry, alone, page)
              else
                # Pattern boundaries need the source renderer's antialiasing
                # and alpha. Compare the isolated and final pages pixel by pixel.
                pair = [2 * index + 1, 2 * index + 2].map do |number|
                  marked_display_rgba(pdf_path, number, width, height, dir)
                end
                write_opaque_display!(entry, pair[0], pair[1], 4)
              end
            rescue StandardError => e
              asset.opaque_display = nil
              asset.appearance_warning = "Could not compare the picture with the source page: #{e.message}"
            end
          end
        ensure
          FileUtils.rm_rf(dir)
        end
      rescue StandardError => e
        Array(entries).each do |entry|
          entry[:asset].opaque_display = nil
          entry[:asset].appearance_warning ||= "Could not compare the picture with the source page: #{e.message}"
        end
      ensure
        Array(finished).each { |entry| entry.delete(:rgba) }
      end

      def marked_display_rgba(pdf_path, number, width, height, dir)
        exe = DependencyResolver.find_pdftocairo
        raise ArgumentError, 'the patterned graphic renderer is unavailable' unless exe
        prefix = File.join(dir, "mark-#{number}")
        args = [exe, '-png', '-singlefile', '-transp', '-r', '72', '-f', number.to_s,
                '-l', number.to_s, pdf_path, prefix]
        run = CommandRunner.run(args, :timeout_s => 90, :context => 'Patterned image display')
        raise ArgumentError, 'patterned graphic rendering failed' unless run[:ok]
        diagnostics = run[:stderr].to_s
        unless diagnostics.strip.empty?
          require_relative 'svg_text_renderer'
          unless SvgTextRenderer.symbol_startup_diagnostics_only?(diagnostics) &&
                 SvgTextRenderer.source_missing_display_fonts(diagnostics, pdf_path, exe).empty?
            raise ArgumentError, 'patterned graphic render has unverified diagnostics'
          end
        end
        raw = prefix + '.rgba'
        image = PngCropper.prepare_rgba!(prefix + '.png', raw, false)
        unless image[:pixel_width] == width && image[:pixel_height] == height
          raise ArgumentError, 'patterned graphic dimensions disagree with the source picture'
        end
        File.binread(raw)
      end

      # Page user space to the picture's pixel grid: the inverse of the
      # picture's CTM, then its sample size, so the unit square lands on
      # [0, width] x [0, height] and one sample is one 72 dpi pixel.
      def display_check_for(entry)
        asset = entry[:asset]
        a, b, c, d, e, f = asset.ctm.map(&:to_f)
        det = a * d - b * c
        raise ArgumentError, 'picture placement is singular' unless det.finite? && det != 0.0
        inverse = [d / det, -b / det, -c / det, a / det, (c * f - d * e) / det, (b * e - a * f) / det]
        width = asset.width.to_i
        height = asset.height.to_i
        { :image_ref => entry[:image_ref] || "#{asset.obj_num.to_i} 0 R",
          :width => width, :height => height, :page => asset.page_number.to_i, :overlays => Array(entry[:overlays]),
          :matrix => multiply_matrices(inverse, [width.to_f, 0.0, 0.0, height.to_f, 0.0, 0.0]) }
      end

      # Only pixels that are fully opaque in the delivered picture and equal
      # in both renders are kept; every other pixel becomes transparent.
      def write_opaque_display!(entry, alone, page, channels = 3)
        asset = entry[:asset]
        pixels = asset.width.to_i * asset.height.to_i
        rgba = entry[:rgba]
        raise ArgumentError, 'decoded picture length differs from its dimensions' unless rgba.bytesize == pixels * 4
        unless alone.bytesize == pixels * channels && page.bytesize == alone.bytesize
          raise ArgumentError, 'display comparison samples differ from the picture dimensions'
        end
        output = rgba.dup
        marked = !Array(entry[:overlays]).empty?
        verified = 0
        pixel = 0
        while pixel < pixels
          target = pixel * 4
          source = pixel * channels
          fully_painted = channels == 3 || (alone.getbyte(source + 3) == 255 && page.getbyte(source + 3) == 255)
          if fully_painted && output.getbyte(target + 3) == 255 &&
             alone.getbyte(source) == page.getbyte(source) &&
             alone.getbyte(source + 1) == page.getbyte(source + 1) &&
             alone.getbyte(source + 2) == page.getbyte(source + 2)
            if marked
              output[target, 3] = alone.byteslice(source, 3)
            end
            verified += 1
          else
            output.setbyte(target + 3, 0)
          end
          pixel += 1
        end
        return if verified == 0
        path = File.join(entry[:output_dir], entry[:base] + '_opaque_display.png')
        temporary_path = File.join(entry[:output_dir], entry[:base] + '_opaque_display.converted')
        begin
          File.open(temporary_path, 'wb') { |f| f.write(output) }
          PngCropper.raw_to_png!(temporary_path, asset.width, asset.height, 4, path)
        ensure
          delete_file(temporary_path)
        end
        asset.opaque_display = {
          :path => path, :sha256 => Digest::SHA256.file(path).hexdigest,
          :verified_opaque_pixels => verified,
          :source_image_sha256 => Digest::SHA256.file(asset.file_path).hexdigest
        }
      end

      def decode_masked_encoded(pending)
        exe = masked_decode_executable
        raise ArgumentError, 'the bundled Ghostscript helper is unavailable' unless exe
        # SafeTemp, never a profile-derived temp path (see poppler_output_path_alphabet_test).
        dir = SafeTemp.mktmpdir('bcs-masked-image-')
        begin
          pdf_path = File.join(dir, 'images.pdf')
          write_masked_decode_pdf(pdf_path, pending)
          pixels = pending.inject(0) { |sum, entry| sum + entry[:asset].width.to_i * entry[:asset].height.to_i }
          # A damaged JPEG is only a warning to Ghostscript, which then paints
          # a blank picture and exits 0; treat warnings as failures.
          args = [exe, '-q', '-dSAFER', '-dBATCH', '-dNOPAUSE', '-dPDFSTOPONERROR', '-dPDFSTOPONWARNING',
                  '-sDEVICE=ppmraw', '-r72', '-sOutputFile=' + File.join(dir, 'image_%04d.ppm'),
                  '-f', pdf_path]
          opts = { :timeout_s => [30.0 + pixels / 200_000.0, 300.0].min, :context => 'MaskedImageDecode' }
          if defined?(ItemRasterPageRenderer) && ItemRasterPageRenderer.respond_to?(:environment)
            opts[:env] = ItemRasterPageRenderer.environment(exe)
          end
          run = CommandRunner.run(args, opts)
          unless run[:ok] && run[:exitstatus] == 0 && !run[:timed_out]
            detail = [run[:stderr], run[:stdout]].map(&:to_s).join("\n").each_line.find do |line|
              line =~ /error/i
            end.to_s.strip[0, 200]
            detail = 'timed out' if run[:timed_out]
            message = "Ghostscript image decode failed (exit #{run[:exitstatus].inspect})"
            message += ": #{detail}" unless detail.empty?
            raise ArgumentError, message
          end
          pending.each_with_index.map do |entry, index|
            read_ppm_rgb(File.join(dir, format('image_%04d.ppm', index + 1)),
                         entry[:asset].width.to_i, entry[:asset].height.to_i)
          end
        ensure
          FileUtils.rm_rf(dir)
        end
      end

      def write_masked_decode_pdf(path, pending)
        bodies = ['<< /Type /Catalog /Pages 2 0 R >>']
        kids = pending.each_index.map { |index| "#{3 + index * 3} 0 R" }
        bodies << "<< /Type /Pages /Kids [#{kids.join(' ')}] /Count #{pending.length} >>"
        pending.each_with_index do |entry, index|
          width = entry[:asset].width.to_i
          height = entry[:asset].height.to_i
          page = 3 + index * 3
          content = "q #{width} 0 0 #{height} 0 0 cm /Im0 Do Q"
          bodies << "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 #{width} #{height}] " \
                    "/Resources << /XObject << /Im0 #{page + 2} 0 R >> >> /Contents #{page + 1} 0 R >>"
          bodies << ["<< /Length #{content.bytesize} >>", content]
          bodies << [entry[:image_dict], entry[:data]]
        end
        File.open(path, 'wb') do |file|
          file.write("%PDF-1.5\n%")
          file.write([0xE2, 0xE3, 0xCF, 0xD3].pack('C*'))
          file.write("\n")
          offsets = []
          bodies.each_with_index do |body, index|
            offsets << file.pos
            file.write("#{index + 1} 0 obj\n")
            if body.is_a?(Array)
              file.write(body[0])
              file.write("\nstream\n")
              file.write(body[1])
              file.write("\nendstream\nendobj\n")
            else
              file.write(body)
              file.write("\nendobj\n")
            end
          end
          xref = file.pos
          file.write("xref\n0 #{bodies.length + 1}\n0000000000 65535 f \n")
          offsets.each { |offset| file.write(format("%010d 00000 n \n", offset)) }
          file.write("trailer\n<< /Size #{bodies.length + 1} /Root 1 0 R >>\nstartxref\n#{xref}\n%%EOF\n")
        end
      end

      # Binary PPM (P6) from Ghostscript: exact width x height RGB samples.
      def read_ppm_rgb(path, width, height)
        raise ArgumentError, 'Ghostscript wrote no decoded image' unless File.file?(path)
        data = File.binread(path)
        tokens = []
        position = 0
        while tokens.length < 4 && position < data.bytesize
          byte = data.getbyte(position)
          if byte == 35 # '#': comment to end of line
            position += 1 while position < data.bytesize && data.getbyte(position) != 10
          elsif [9, 10, 13, 32].include?(byte)
            position += 1
          else
            start = position
            position += 1 while position < data.bytesize && ![9, 10, 13, 32, 35].include?(data.getbyte(position))
            tokens << data.byteslice(start, position - start)
          end
        end
        position += 1 # the single whitespace byte after the maximum value
        unless tokens == ['P6', width.to_s, height.to_s, '255']
          raise ArgumentError, "decoded image header #{tokens.join(' ')} does not match #{width}x#{height} 8-bit RGB"
        end
        samples = data.byteslice(position, width * height * 3)
        unless samples && samples.bytesize == width * height * 3
          raise ArgumentError, 'decoded image is shorter than its dimensions'
        end
        samples
      end

      def finish_masked_encoded(entry, rgb)
        asset = entry[:asset]
        pixels = asset.width.to_i * asset.height.to_i
        mask = soft_mask_bytes(asset, pixels)
        raise ArgumentError, 'declared PDF soft mask could not be decoded safely' unless mask
        asset.fully_transparent = fully_transparent_mask?(mask)
        converted, channels = convert_raw_pixels(
          rgb, pixels, 3, mask, '/DeviceRGB', soft_mask_matte(asset, entry[:space])
        )
        png_path = File.join(entry[:output_dir], entry[:base] + '.png')
        temporary_path = File.join(entry[:output_dir], entry[:base] + '.converted')
        begin
          File.open(temporary_path, 'wb') { |f| f.write(converted) }
          PngCropper.raw_to_png!(temporary_path, asset.width, asset.height, channels, png_path)
        ensure
          delete_file(temporary_path)
        end
        asset.file_path = png_path
        asset.placement_error = nil
        # Kept for build_opaque_displays!, which releases it.
        entry[:rgba] = converted if channels == 4
        true
      end

      # /Matte in device RGB 0..255, only where the decoded samples are in
      # the matte's own colour space (DeviceRGB, or DeviceGray replicated).
      def soft_mask_matte(asset, space)
        return nil unless ['/DeviceRGB', '/DeviceGray'].include?(space)
        mask_dict = to_dict(resolve_value("#{asset.soft_mask_obj_num} 0 R"))
        return nil unless mask_dict && mask_dict['/Matte']
        values = parse_array_nums(resolve_value(mask_dict['/Matte']))
        values *= 3 if values.length == 1 && space == '/DeviceGray'
        return nil unless values.length == 3 && values.all? { |value| value >= 0.0 && value <= 1.0 }
        values.map { |value| (value * 255.0).round }
      end

      def safe_conversion_size?(pixels)
        pixels > 0 && pixels <= MAX_IMAGE_PIXELS
      end

      def mark_unplaceable(asset, reason)
        asset.placement_error = reason.to_s
        Logger.warn('EmbeddedImages', "#{asset.name}: #{asset.placement_error}")
        nil
      end

      def convert_raw_pixels(data, pixels, channels, mask, color_space, matte = nil)
        color_info = color_space_info(color_space)
        validate_color_info!(color_info)
        requires_color_conversion =
          ['/DeviceCMYK', '/Indexed'].include?(color_info[:type])
        return [nil, channels] unless mask || requires_color_conversion

        output_channels = mask ? 4 : 3
        output = binary_zero_string(pixels * output_channels)
        pixel = 0
        while pixel < pixels
          source = pixel * channels
          target = pixel * output_channels
          red, green, blue = pixel_rgb(
            data,
            source,
            channels,
            color_info
          )
          output.setbyte(target, red)
          output.setbyte(target + 1, green)
          output.setbyte(target + 2, blue)
          if mask
            alpha = (
              intrinsic_alpha(data, source, channels, color_info) *
              mask.getbyte(pixel) + 127
            ) / 255
            if matte && alpha > 0 && alpha < 255
              output.setbyte(target, unmatte(red, matte[0], alpha))
              output.setbyte(target + 1, unmatte(green, matte[1], alpha))
              output.setbyte(target + 2, unmatte(blue, matte[2], alpha))
            end
            output.setbyte(target + 3, alpha)
          end
          pixel += 1
        end
        [output, output_channels]
      end

      # PDF soft mask /Matte: the colour samples were pre-blended with the
      # matte colour, c' = m + a(c - m). Undo it: c = m + (c' - m) / a.
      def unmatte(value, matte, alpha)
        restored = (matte + ((value - matte) * 255.0 / alpha)).round
        return 0 if restored < 0
        return 255 if restored > 255
        restored
      end

      def binary_zero_string(length)
        value = "\0" * length
        value.force_encoding(Encoding::BINARY) if
          value.respond_to?(:force_encoding) && defined?(Encoding::BINARY)
        value
      end

      def validate_color_info!(color_info)
        return unless color_info[:type] == '/Indexed'
        raise ArgumentError, color_info[:error] if color_info[:error]
      end

      def metadata_for(asset)
        {
          schema: 'bcs.embedded_image/1.0',
          page: asset.page_number,
          name: asset.name,
          object: asset.obj_num,
          placement_index: asset.placement_index,
          width: asset.width,
          height: asset.height,
          bits_per_component: asset.bits_per_component,
          color_space: asset.color_space,
          filters: asset.filters,
          decode_parms: asset.decode_parms,
          ctm: asset.ctm,
          corners_pts: asset.corners_pts,
          bbox_pts: asset.bbox_pts,
          file: asset.file_path,
          bytes_written: asset.bytes_written,
          encoded: asset.encoded,
          soft_mask_object: asset.soft_mask_obj_num,
          fully_transparent: asset.fully_transparent,
          placement_error: asset.placement_error,
          original_clip_proof: asset.original_clip_proof,
          opaque_display: asset.opaque_display,
          appearance_warning: asset.appearance_warning,
          inline_composite: asset.inline_composite
        }
      end

      def fully_transparent_mask?(mask)
        mask.each_byte do |value|
          return false unless value == 0
        end
        true
      end

      def soft_mask_bytes(asset, pixels)
        obj_num = asset.soft_mask_obj_num
        return nil unless obj_num && obj_num > 0

        cache_key =
          "#{obj_num}:#{asset.width.to_i}x#{asset.height.to_i}:#{pixels}"
        return @soft_mask_cache[cache_key] if @soft_mask_cache.key?(cache_key)

        mask_dict = to_dict(@pdf.resolve_object("#{obj_num} 0 R"))
        return cache_soft_mask(cache_key, nil) unless mask_dict
        return cache_soft_mask(cache_key, nil) unless
          int_value(mask_dict['/Width']) == asset.width.to_i &&
          int_value(mask_dict['/Height']) == asset.height.to_i
        return cache_soft_mask(cache_key, nil) unless
          int_value(mask_dict['/BitsPerComponent']) == 8
        return cache_soft_mask(cache_key, nil) unless
          color_space_info(mask_dict['/ColorSpace'])[:type] == '/DeviceGray'

        data = begin
          @pdf.get_stream_data(obj_num)
        rescue StandardError
          nil
        end
        return cache_soft_mask(cache_key, nil) unless data
        return cache_soft_mask(cache_key, nil) unless data.bytesize == pixels

        values = binary_zero_string(pixels)
        index = 0
        while index < pixels
          values.setbyte(index, data.getbyte(index))
          index += 1
        end
        apply_decode_string!(values, mask_dict['/Decode'])
        cache_soft_mask(cache_key, values)
      end

      def cache_soft_mask(key, value)
        @soft_mask_cache[key] = value
        value
      end

      def apply_decode_string!(values, decode_value)
        decode = parse_array_nums(decode_value)
        return values unless decode.length >= 2

        low = decode[0].to_f
        high = decode[1].to_f
        index = 0
        while index < values.length
          mapped = low + ((values[index].to_f / 255.0) * (high - low))
          byte = (mapped * 255.0).round
          byte = 0 if byte < 0
          byte = 255 if byte > 255
          values.setbyte(index, byte)
          index += 1
        end
        values
      end

      def color_space_info(value)
        key = normalize_pdf_value(value)
        return @color_space_cache[key] if @color_space_cache.key?(key)

        resolved = begin
          @pdf.resolve_object(value)
        rescue StandardError
          value
        end
        info = if resolved.is_a?(Array) &&
                  resolved[0].to_s == '/Indexed'
                 indexed_color_space_info(resolved)
               else
                 { type: resolved.to_s }
               end
        @color_space_cache[key] = info
        info
      end

      def indexed_color_space_info(resolved)
        lookup_ref = resolved[3]
        lookup_obj_num = ref_obj_num(lookup_ref)
        lookup = if lookup_obj_num
                   begin
                     @pdf.get_stream_data(lookup_obj_num)
                   rescue StandardError
                     nil
                   end
                 else
                   indexed_inline_lookup(lookup_ref)
                 end
        components = indexed_components(resolved[1].to_s)
        required = (resolved[2].to_i + 1) * components
        error = nil
        if components <= 0
          error = "indexed color-space base #{resolved[1]} is unsupported"
        elsif !lookup || lookup.bytesize < required
          error =
            "indexed color-space lookup is missing or truncated " \
            "(expected #{required} bytes)"
        end
        {
          type: '/Indexed',
          base: resolved[1].to_s,
          high: resolved[2].to_i,
          lookup: lookup,
          error: error
        }
      end

      def indexed_components(base)
        return 4 if base == '/DeviceCMYK'
        return 3 if base == '/DeviceRGB'
        return 1 if base == '/DeviceGray'
        0
      end

      def indexed_inline_lookup(value)
        text = value.to_s.strip
        return indexed_hex_lookup(text) if
          text.start_with?('<') && text.end_with?('>')
        return indexed_literal_lookup(text) if
          text.start_with?('(') && text.end_with?(')')
        nil
      rescue StandardError
        nil
      end

      def indexed_hex_lookup(text)
        hex = text[1...-1].gsub(/\s+/, '')
        hex += '0' if hex.length.odd?
        [hex].pack('H*')
      end

      def indexed_literal_lookup(text)
        source = text[1...-1]
        output = ''.dup
        output.force_encoding(Encoding::BINARY) if
          output.respond_to?(:force_encoding) && defined?(Encoding::BINARY)
        index = 0
        while index < source.length
          byte = source.getbyte(index)
          unless byte == 92
            output << byte
            index += 1
            next
          end

          index += 1
          break if index >= source.length
          escaped = source.getbyte(index)
          mapped = {
            110 => 10, 114 => 13, 116 => 9,
            98 => 8, 102 => 12,
            40 => 40, 41 => 41, 92 => 92
          }[escaped]
          if mapped
            output << mapped
            index += 1
          elsif escaped == 13 || escaped == 10
            index += 1
            index += 1 if escaped == 13 &&
                          source.getbyte(index) == 10
          elsif escaped >= 48 && escaped <= 55
            octal = ''.dup
            count = 0
            while count < 3 && index < source.length
              digit = source.getbyte(index)
              break unless digit >= 48 && digit <= 55
              octal << digit
              index += 1
              count += 1
            end
            output << octal.to_i(8)
          else
            output << escaped
            index += 1
          end
        end
        output
      end

      def pixel_rgb(data, source, channels, color_info)
        if color_info[:type] == '/Indexed'
          return indexed_rgb(data.getbyte(source), color_info)
        end
        if color_info[:type] == '/DeviceCMYK' && channels >= 4
          return cmyk_to_rgb(
            data.getbyte(source),
            data.getbyte(source + 1),
            data.getbyte(source + 2),
            data.getbyte(source + 3)
          )
        end
        if color_info[:type] == '/DeviceGray' || channels <= 2
          gray = data.getbyte(source)
          return [gray, gray, gray]
        end

        [
          data.getbyte(source),
          data.getbyte(source + 1),
          data.getbyte(source + 2)
        ]
      end

      def indexed_rgb(index, color_info)
        high = color_info[:high].to_i
        index = high if index > high
        base = color_info[:base]
        components = indexed_components(base)
        lookup = color_info[:lookup]
        offset = index * components
        unless components > 0 &&
               lookup &&
               lookup.bytesize >= offset + components
          raise ArgumentError, 'indexed color-space lookup is unavailable'
        end

        if base == '/DeviceCMYK'
          return cmyk_to_rgb(
            lookup.getbyte(offset),
            lookup.getbyte(offset + 1),
            lookup.getbyte(offset + 2),
            lookup.getbyte(offset + 3)
          )
        end
        if base == '/DeviceRGB'
          return [
            lookup.getbyte(offset),
            lookup.getbyte(offset + 1),
            lookup.getbyte(offset + 2)
          ]
        end

        gray = lookup.getbyte(offset)
        [gray, gray, gray]
      end

      def cmyk_to_rgb(cyan, magenta, yellow, black)
        [
          255 - [255, cyan + black].min,
          255 - [255, magenta + black].min,
          255 - [255, yellow + black].min
        ]
      end

      def intrinsic_alpha(data, source, channels, color_info)
        return 255 if color_info[:type] == '/Indexed'
        return 255 if color_info[:type] == '/DeviceCMYK'
        return data.getbyte(source + 1) if channels == 2
        return data.getbyte(source + 3) if channels == 4
        255
      end

      def delete_file(path)
        File.delete(path) if path && File.file?(path)
      rescue StandardError
        nil
      end

      def image_stream_data(obj_num, filters)
        terminal = terminal_image_filter(filters)
        raw = raw_stream_bytes(obj_num)
        return { data: nil, extension: '.bin', encoded: false } unless raw

        if terminal
          data = decode_lossless_prefix(raw, filters, terminal)
          return {
            data: data,
            extension: extension_for_filter(terminal),
            encoded: true
          }
        end

        decoded = begin
          @pdf.get_stream_data(obj_num)
        rescue StandardError
          nil
        end
        decoded ||= raw
        {
          data: decoded,
          extension: '.raw',
          encoded: false
        }
      end

      def terminal_image_filter(filters)
        Array(filters).find do |filter|
          ['/DCTDecode', '/JPXDecode', '/JBIG2Decode', '/CCITTFaxDecode'].include?(filter)
        end
      end

      def extension_for_filter(filter)
        case filter
        when '/DCTDecode' then '.jpg'
        when '/JPXDecode' then '.jp2'
        when '/JBIG2Decode' then '.jb2'
        when '/CCITTFaxDecode' then '.ccitt'
        else '.bin'
        end
      end

      def decode_lossless_prefix(data, filters, terminal)
        out = data
        Array(filters).each do |filter|
          break if filter == terminal
          out = decode_lossless_filter(out, filter)
          break unless out
        end
        out
      end

      def decode_lossless_filter(data, filter)
        case filter
        when '/ASCII85Decode'
          @pdf.ascii85_decode(data)
        when '/ASCIIHexDecode'
          @pdf.ascii_hex_decode(data)
        when '/FlateDecode'
          inflate_data(data)
        when '/RunLengthDecode'
          @pdf.run_length_decode(data)
        when '/LZWDecode'
          @pdf.lzw_decode(data, 1)
        else
          data
        end
      end

      def inflate_data(data)
        begin
          Zlib::Inflate.inflate(data)
        rescue Zlib::DataError
          Zlib::Inflate.new(-Zlib::MAX_WBITS).inflate(data)
        end
      end

      def raw_stream_bytes(obj_num)
        raw = @pdf.send(:get_raw_object, obj_num)
        return nil unless raw

        marker = /stream\r?\n/.match(raw)
        return nil unless marker

        stream_start = marker.end(0)
        length = begin
          @pdf.send(:parse_stream_length, raw)
        rescue StandardError
          nil
        end

        if length && length > 0 && stream_start + length <= raw.bytesize
          return raw.byteslice(stream_start, length)
        end

        endstream_pos = raw.index('endstream', stream_start)
        return nil unless endstream_pos

        bytes = raw.byteslice(stream_start, endstream_pos - stream_start)
        bytes ? bytes.sub(/\r?\n\z/, '') : nil
      end

      def normalize_filters(value, obj_num = nil)
        filters = []
        if value.is_a?(Array)
          value.each { |v| filters << normalize_filter_name(v) }
        elsif value
          filters << normalize_filter_name(value)
        elsif obj_num
          raw = @pdf.send(:get_raw_object, obj_num)
          if raw
            dict_part = raw[0, raw.index('stream') || 0]
            filters = @pdf.extract_stream_filters(raw, dict_part)
          end
        end
        filters.compact
      rescue StandardError
        []
      end

      def normalize_filter_name(value)
        s = normalize_pdf_value(value).to_s.strip
        return nil if s.empty?
        s.start_with?('/') ? s : "/#{s}"
      end

      def xobject_ref(resources, name)
        return nil unless resources
        xobjs = to_dict(@pdf.resolve_object(resources['/XObject']))
        return nil unless xobjs
        xobjs["/#{name}"] || xobjs[name]
      end

      def ref_obj_num(ref)
        return ref[:obj_num] if ref.is_a?(Hash) && ref[:obj_num]
        if ref.to_s =~ /\A(\d+)\s+(\d+)\s+R\z/
          return $1.to_i
        end
        nil
      end

      def to_dict(obj)
        return obj if obj.is_a?(Hash)
        @pdf.send(:to_dict, obj)
      rescue StandardError
        nil
      end

      def parse_array_nums(value)
        if value.is_a?(Array)
          value.map { |v| v.to_s.to_f }
        elsif value
          @pdf.send(:parse_array_string, value.to_s).map { |v| v.to_s.to_f }
        else
          []
        end
      rescue StandardError
        []
      end

      def int_value(value)
        resolved = @pdf.resolve_object(value)
        resolved.to_i
      rescue StandardError
        value.to_i
      end

      def normalize_pdf_value(value)
        case value
        when Array
          value.map { |v| normalize_pdf_value(v) }
        when Hash
          out = {}
          value.each { |k, v| out[k.to_s] = normalize_pdf_value(v) }
          out
        else
          value.to_s
        end
      end

      def identity_matrix
        [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]
      end

      def normalize_matrix(matrix)
        m = matrix.is_a?(Array) ? matrix : identity_matrix
        [
          m[0].to_f, m[1].to_f, m[2].to_f,
          m[3].to_f, m[4].to_f, m[5].to_f
        ]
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

      def transform_point(pt, matrix)
        x = pt[0].to_f
        y = pt[1].to_f
        [
          matrix[0] * x + matrix[2] * y + matrix[4],
          matrix[1] * x + matrix[3] * y + matrix[5]
        ]
      end

      def unit_image_corners(matrix)
        [[0, 0], [1, 0], [1, 1], [0, 1]].map { |pt| transform_point(pt, matrix) }
      end

      def bbox_for(points)
        xs = points.map { |pt| pt[0].to_f }
        ys = points.map { |pt| pt[1].to_f }
        [xs.min, ys.min, xs.max, ys.max]
      end

      def safe_token(value)
        s = value.to_s.gsub(/[^A-Za-z0-9_.-]+/, '_')
        s.empty? ? 'image' : s
      end
    end
  end
end
