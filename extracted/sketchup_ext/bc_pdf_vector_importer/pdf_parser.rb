# bc_pdf_vector_importer/pdf_parser.rb
# Pure-Ruby PDF parser for extracting page geometry data.
# Handles cross-reference tables, object streams, FlateDecode, LZWDecode,
# page trees, MediaBox, and content streams.
#
# Copyright 2024-2026 BlueCollar Systems — BUILT. NOT BOUGHT.

require 'zlib'
require_relative 'pdf_text_metrics'
require File.join(File.dirname(__FILE__), 'pdf_color_space')

module BlueCollarSystems
  module PDFVectorImporter
    class PDFParser

      attr_reader :page_count, :pages

      def initialize(filepath)
        @filepath = filepath
        @data = nil
        @objects = {}       # obj_num => { :gen, :offset, :raw, :parsed }
        @pages = []         # ordered array of page object references
        @page_count = 0
        @xref_offsets = []
        @trailer = nil
        @font_map_cache = {}
        @font_glyph_status_cache = {}
        @ocg_map_cache = {}
        @color_space_cache = {}
      end

      # ---------------------------------------------------------------
      # Top-level parse
      # ---------------------------------------------------------------
      MAX_FILE_SIZE = 500 * 1024 * 1024  # 500 MB

      def parse
        file_size = File.size(@filepath)
        if file_size > MAX_FILE_SIZE
          raise "PDF file too large (#{(file_size / 1024.0 / 1024.0).round(1)} MB). " \
                "Maximum supported size is #{MAX_FILE_SIZE / 1024 / 1024} MB."
        end

        @data = File.binread(@filepath)

        # Validate PDF header
        unless @data[0, 5] == '%PDF-'
          raise "Not a valid PDF file (missing %PDF- header)"
        end

        find_xref
        parse_xref

        # Detect encrypted PDFs early and give a clear message
        if @trailer && @trailer.key?('/Encrypt')
          raise "This PDF is encrypted (password-protected). " \
                "Please remove the password protection before importing. " \
                "You can do this with Adobe Acrobat, Preview (macOS), " \
                "or a free tool like qpdf."
        end

        build_page_list
        @page_count = @pages.length
      end

      # ---------------------------------------------------------------
      # Release the raw file buffer and object cache to free memory.
      # Call this after all pages have been processed.
      # ---------------------------------------------------------------
      def release
        @data = nil
        @objects = {}
        @font_map_cache = {}
        @font_glyph_status_cache = {}
        @ocg_map_cache = {}
        @color_space_cache = {}
      end

      # ---------------------------------------------------------------
      # Return data for a given 1-based page number
      # ---------------------------------------------------------------
      def page_data(page_num)
        return nil if page_num < 1 || page_num > @page_count
        page_ref = @pages[page_num - 1]
        page_obj = resolve_object(page_ref)
        return nil unless page_obj

        dict = to_dict(page_obj)
        return nil unless dict

        # Page boxes — may be inherited from parent
        media_box = find_inherited(dict, '/MediaBox')
        media_box = parse_array_nums(media_box) if media_box
        crop_box = find_inherited(dict, '/CropBox')
        crop_box = parse_array_nums(crop_box) if crop_box
        rotation = normalize_rotation(find_inherited(dict, '/Rotate'))

        # Content streams
        contents = dict['/Contents']
        streams = []
        if contents
          streams = collect_content_streams(contents)
        end

        # Round 18: content may live inside Form XObjects (Acrobat's
        # "optimize" and several CAD exporters wrap whole pages in one).
        # Expand each `/Name Do` inline as `q <Matrix> cm <form> Q` so the
        # vector parser, text parser, and nominal scanner all see it in the
        # graphics state active at the invocation point.
        # Resource-aware consumers must walk the original Form invocations.
        # Expanded streams retain inner /Image names but not their Form-local
        # resource dictionaries, so looking those names up at page scope can
        # silently omit an image or substitute an unrelated page image.
        source_content_streams = streams
        # Colour-space names are scoped by resource dictionary. Each returned
        # stream carries the page's resources plus the byte ranges that came
        # from an inlined Form and that Form's resources (ResourceScope), so
        # the vector parser resolves "/Cs8 CS" where a viewer would.
        resources = page_resource_dictionary(dict)
        form_ranges = []
        unless streams.empty?
          streams = expand_form_xobjects(streams, dict, 0, form_ranges, resources ? [resources] : [])
        end
        attach_resource_scopes(source_content_streams, resources, nil)
        attach_resource_scopes(streams, resources, form_ranges) unless streams.equal?(source_content_streams)

        { media_box: media_box, crop_box: crop_box, rotation: rotation,
          content_streams: streams, source_content_streams: source_content_streams }
      end

      # Annotation appearances are outside /Contents. The native path parser
      # cannot infer their paint from page streams; normalize them once first.
      def page_has_annotations?(page_num)
        !page_annotation_entries(page_num).empty?
      end

      # Navigation rectangles without a source appearance are not drawing ink.
      # Ghostscript fabricates a default black Link border when /Border and
      # /BS are absent. Keep genuine authored appearances and explicit style.
      def page_has_annotation_appearances?(page_num)
        page_annotation_entries(page_num).any? do |entry|
          !navigation_only_link?(entry)
        end
      end

      def page_annotation_entries(page_num)
        raise ArgumentError, 'annotation page is out of range' unless (1..@page_count).include?(page_num)
        dict = to_dict(resolve_object(@pages[page_num - 1]))
        raise 'annotation page dictionary is unavailable' unless dict
        value = dict['/Annots']
        return [] if value.nil? || value == 'null'
        entries = resolve_object(value)
        return [] if entries == 'null'
        if entries.is_a?(String) && entries.strip.start_with?('[')
          entries = parse_array_string(entries)
        end
        raise 'annotation array is unresolved or malformed' unless entries.is_a?(Array)
        entries
      end

      def navigation_only_link?(entry)
        dict = to_dict(resolve_object(entry))
        raise 'annotation dictionary is unresolved or malformed' unless dict
        return false unless dict['/Subtype'] == '/Link'
        # Any authored appearance/appearance characteristics require rendering;
        # an unknown or broken appearance is never evidence of source absence.
        return false if ['/AP', '/MK', '/C'].any? do |key|
          dict.key?(key) && !dict[key].nil? && dict[key] != 'null'
        end
        if dict.key?('/BS') && !dict['/BS'].nil? && dict['/BS'] != 'null'
          style = to_dict(resolve_object(dict['/BS']))
          raise 'Link border style is unresolved or malformed' unless style
          return annotation_border_width(style.fetch('/W', '1')) == 0.0
        end
        if dict.key?('/Border') && !dict['/Border'].nil? && dict['/Border'] != 'null'
          border = resolve_object(dict['/Border'])
          border = parse_array_string(border) if border.is_a?(String) && border.strip.start_with?('[')
          raise 'Link border array is unresolved or malformed' unless border.is_a?(Array) && [3, 4].include?(border.length)
          return annotation_border_width(border[2]) == 0.0
        end
        true
      end

      def annotation_border_width(value)
        number = Float(resolve_object(value))
        raise 'Link border width is invalid' unless number.finite? && number >= 0.0
        number
      rescue ArgumentError, TypeError
        raise 'Link border width is unresolved or malformed'
      end

      # With an authored normal appearance, Ghostscript still adds a black
      # default Link border unless the preparation input explicitly suppresses
      # it. Do not change any authored border/style/color or the AP itself.
      def link_appearance_needs_zero_border?(dict)
        return false unless dict['/Subtype'] == '/Link'
        return false unless dict.key?('/AP') && !dict['/AP'].nil? && dict['/AP'] != 'null'
        return false if ['/Border', '/BS', '/C'].any? do |key|
          dict.key?(key) && !dict[key].nil? && dict[key] != 'null'
        end
        appearance = to_dict(resolve_object(dict['/AP']))
        raise 'Link normal appearance is unresolved or malformed' unless
          appearance && appearance['/N'] && appearance['/N'] != 'null'
        normal = to_dict(resolve_object(appearance['/N']))
        raise 'Link normal appearance is unresolved or malformed' unless normal
        unless normal['/Subtype'] == '/Form'
          state = dict['/AS']
          normal = state && normal[state] && to_dict(resolve_object(normal[state]))
          raise 'Link normal appearance state is unresolved or malformed' unless
            normal && normal['/Subtype'] == '/Form'
        end
        true
      end

      # Only a private preparation copy is written. Original objects/streams
      # remain byte-for-byte intact; an incremental update replaces /Annots on
      # affected page dictionaries. This also handles a mixture of invisible
      # navigation Links and visible Link/custom markup appearances.
      def write_annotation_appearance_copy(destination)
        raise 'annotation copy cannot replace the source' if File.expand_path(destination) == File.expand_path(@filepath)
        raise 'annotation copy destination already exists' if File.exist?(destination)
        raise 'annotation copy requires an unencrypted parsed source' unless @data && @trailer && !@trailer.key?('/Encrypt')
        updates = []
        next_object = [@trailer['/Size'].to_i, (@objects.keys.max || 0) + 1].max
        (1..@page_count).each do |page|
          entries = page_annotation_entries(page)
          kept = []
          changed = false
          entries.each do |entry|
            if navigation_only_link?(entry)
              changed = true
              next
            end
            annotation = to_dict(resolve_object(entry))
            if link_appearance_needs_zero_border?(annotation)
              annotation = annotation.dup
              annotation['/Border'] = ['0', '0', '0']
              updates << [next_object, 0, annotation]
              kept << next_object.to_s + ' 0 R'
              next_object += 1
              changed = true
            else
              kept << entry
            end
          end
          next unless changed
          ref = @pages[page - 1]
          match = /\A(\d+)\s+(\d+)\s+R\z/.match(ref.to_s)
          raise 'annotation copy page reference is invalid' unless match
          dict = to_dict(resolve_object(ref)).dup
          dict['/Annots'] = kept
          updates << [match[1].to_i, match[2].to_i, dict]
        end
        return false if updates.empty?
        write_incremental_update(destination, updates, next_object, @trailer['/Root'])
      end

      # Private Ghostscript input for the picture display check in
      # EmbeddedImageExtractor#build_opaque_displays! (design: Codex). For
      # each picture an incremental update appends two pages on the picture's
      # own pixel grid (1 pt = 1 sample): the picture with its bound Forms, then the whole
      # original page mapped onto that grid and clipped by the page's
      # MediaBox and CropBox, which a viewer always applies. Both pages paint
      # the original image object with its own soft mask and colour space,
      # so a pixel renders the same on both only where nothing else on the
      # page changes it. The grid and the clip are set before the original
      # content runs and outside any q, so an unbalanced Q in that content
      # cannot remove them. Annotation appearances are painted after
      # /Contents, in their own order, so those pages are refused. Original
      # objects and streams stay byte-for-byte intact.
      def write_image_display_check_copy(destination, checks)
        raise 'display check copy cannot replace the source' if File.expand_path(destination) == File.expand_path(@filepath)
        raise 'display check copy requires an unencrypted parsed source' unless @data && @trailer && !@trailer.key?('/Encrypt')
        raise 'display check copy has no pictures' if Array(checks).empty?
        first = [@trailer['/Size'].to_i, (@objects.keys.max || 0) + 1].max
        tree = "#{first + 1} 0 R"
        next_object = first + 2
        updates = []
        kids = []
        add = lambda do |value|
          number = next_object
          next_object += 1
          updates << [number, 0, value]
          "#{number} 0 R"
        end
        stream = lambda { |text| "<< /Length #{text.bytesize} >>\nstream\n#{text}endstream" }
        checks.each do |check|
          image_ref = check.fetch(:image_ref).to_s
          width = check.fetch(:width)
          height = check.fetch(:height)
          page_number = check.fetch(:page)
          matrix = check.fetch(:matrix)
          raise 'invalid image reference' unless image_ref =~ /\A\d+\s+\d+\s+R\z/
          raise 'invalid image dimensions' unless [width, height].all? { |v| v.is_a?(Integer) && v > 0 }
          raise 'invalid page-to-pixel matrix' unless matrix.is_a?(Array) && matrix.length == 6 &&
            matrix.all? { |n| n.is_a?(Numeric) && n.to_f.finite? }
          raise 'display check page is out of range' unless page_number.is_a?(Integer) && (1..@page_count).include?(page_number)
          raise 'separate page annotations require their own display order' if page_has_annotation_appearances?(page_number)
          page_dict = to_dict(resolve_object(@pages[page_number - 1]))
          raise 'display check page dictionary is unavailable' unless page_dict
          box = ['0', '0', width.to_s, height.to_s]
          xobjects = { '/BCImg' => image_ref }
          paint = "q #{width} 0 0 #{height} 0 0 cm /BCImg Do Q\n"
          Array(check[:overlays]).each_with_index do |mark, index|
            ref = mark.fetch(:ref)
            raise 'invalid overlaid Form reference' unless ref.is_a?(String) && ref =~ /\A\d+\s+\d+\s+R\z/
            transform = mark.fetch(:matrix)
            raise 'invalid overlaid Form matrix' unless transform.is_a?(Array) && transform.length == 6 &&
              transform.all? { |number| number.is_a?(Numeric) && number.to_f.finite? }
            name = "/BCMark#{index}"
            xobjects[name] = ref
            paint << "q #{display_check_numbers(transform)} cm #{name} Do Q\n"
          end
          alone = add.call(stream.call(paint))
          kids << add.call({ '/Type' => '/Page', '/Parent' => tree, '/MediaBox' => box,
                             '/Resources' => { '/XObject' => xobjects }, '/Contents' => alone })
          setup = display_check_numbers(matrix) + " cm\n"
          ['/MediaBox', '/CropBox'].each do |key|
            value = find_inherited(page_dict, key)
            next unless value
            bounds = parse_array_nums(resolve_object(value))
            raise 'invalid source page clip' unless bounds.length == 4 && bounds.all? { |n| n.finite? }
            x0, x1 = [bounds[0], bounds[2]].minmax
            y0, y1 = [bounds[1], bounds[3]].minmax
            raise 'invalid source page clip' unless x0 < x1 && y0 < y1
            setup << display_check_numbers([x0, y0, x1 - x0, y1 - y0]) << " re W n\n"
          end
          page = { '/Type' => '/Page', '/Parent' => tree, '/MediaBox' => box,
                   '/Contents' => [add.call(stream.call(setup))] + page_content_references(page_dict['/Contents']) }
          resources = find_inherited(page_dict, '/Resources')
          page['/Resources'] = resources if resources
          page['/Group'] = page_dict['/Group'] if page_dict['/Group']
          kids << add.call(page)
        end
        updates << [first, 0, { '/Type' => '/Catalog', '/Pages' => tree }]
        updates << [first + 1, 0, { '/Type' => '/Pages', '/Count' => kids.length.to_s, '/Kids' => kids }]
        write_incremental_update(destination, updates, next_object, "#{first} 0 R")
      end

      def display_check_numbers(values)
        values.map { |n| format('%.10f', n.to_f) }.join(' ')
      end

      # The page's own content stream references, in order. Ghostscript
      # decodes them itself, so a stream this reader cannot decode is never
      # silently left out of the comparison page.
      def page_content_references(contents)
        return [] if contents.nil? || contents == 'null'
        value = contents
        if value.is_a?(String) && value =~ /\A\d+\s+\d+\s+R\z/
          resolved = resolve_object(value)
          value = resolved if resolved.is_a?(Array) || (resolved.is_a?(String) && resolved.strip.start_with?('['))
        end
        value = parse_array_string(value) if value.is_a?(String) && value.strip.start_with?('[')
        refs = value.is_a?(Array) ? value : [value]
        unless refs.all? { |ref| ref.is_a?(String) && ref =~ /\A\d+\s+\d+\s+R\z/ }
          raise 'page content stream reference is invalid'
        end
        refs
      end

      # Appends one incremental update section to a private copy of the
      # parsed source. Original objects and streams stay byte-for-byte intact.
      def write_incremental_update(destination, updates, next_object, root)
        previous = @xref_offsets.first
        raise 'annotation copy root or cross-reference is invalid' unless
          root.is_a?(String) && root =~ /\A\d+\s+\d+\s+R\z/ &&
          previous.is_a?(Integer) && previous > 0 && previous < @data.bytesize
        # An update section must use the same cross-reference form as the
        # section it chains to. A classic xref table whose /Prev names a
        # cross-reference stream (Acrobat/linearized PDF 1.5+ files) makes
        # Ghostscript's pdfwrite reject the file with /rangecheck in runpdf.
        stream_xref = !@data[previous, 64].to_s.lstrip.start_with?('xref')
        xref_object = nil
        if stream_xref
          xref_object = next_object
          next_object += 1
        end
        trailer = { '/Root' => root, '/Size' => next_object.to_s, '/Prev' => previous.to_s }
        ['/Info', '/ID'].each { |key| trailer[key] = @trailer[key] if @trailer.key?(key) }
        created = false
        complete = false
        begin
          File.open(destination, File::WRONLY | File::CREAT | File::EXCL) do |file|
            created = true
            file.binmode
            file.write(@data)
            file.write("\n")
            offsets = []
            updates.sort_by { |row| row[0] }.each do |number, generation, dict|
              raise 'annotation copy generation is invalid' unless generation >= 0 && generation < 65535
              offsets << [number, generation, file.pos]
              file.write(number.to_s + ' ' + generation.to_s + " obj\n")
              file.write(annotation_pdf_value(dict))
              file.write("\nendobj\n")
            end
            xref = file.pos
            if stream_xref
              write_annotation_xref_stream(file, xref_object, offsets + [[xref_object, 0, xref]], trailer)
            else
              file.write("xref\n")
              offsets.each do |number, generation, position|
                file.write(number.to_s + " 1\n" + format('%010d %05d n ', position, generation) + "\n")
              end
              file.write("trailer\n" + annotation_pdf_value(trailer) + "\n")
            end
            file.write("startxref\n" + xref.to_s + "\n%%EOF\n")
          end
          complete = true
          true
        ensure
          File.delete(destination) if created && !complete && File.file?(destination)
        end
      end

      # Uncompressed cross-reference stream (PDF 32000-1 7.5.8) for an update
      # chained to a source cross-reference stream. Entries are type 1 with
      # 4-byte offsets and 2-byte generations; the stream object lists itself.
      def write_annotation_xref_stream(file, object_number, entries, trailer)
        rows = entries.sort_by { |row| row[0] }
        index = []
        body = ''.dup.force_encoding(Encoding::BINARY)
        rows.each do |number, generation, position|
          raise 'annotation copy offset exceeds cross-reference stream width' unless position >= 0 && position < 4_294_967_296
          index << number.to_s << '1'
          body << [1, position, generation].pack('CNn')
        end
        dict = { '/Type' => '/XRef' }
        trailer.each { |key, value| dict[key] = value }
        dict['/W'] = ['1', '4', '2']
        dict['/Index'] = index
        dict['/Length'] = body.bytesize.to_s
        file.write(object_number.to_s + " 0 obj\n" + annotation_pdf_value(dict) + "\nstream\n")
        file.write(body)
        file.write("\nendstream\nendobj\n")
      end

      def annotation_pdf_value(value)
        case value
        when Hash
          '<< ' + value.map { |key, item| key + ' ' + annotation_pdf_value(item) }.join(' ') + ' >>'
        when Array
          '[ ' + value.map { |item| annotation_pdf_value(item) }.join(' ') + ' ]'
        when String
          value
        when TrueClass
          'true'
        when FalseClass
          'false'
        when NilClass
          'null'
        else
          raise 'unsupported annotation copy dictionary token'
        end
      end

      # ---------------------------------------------------------------
      # Form XObject inline expansion (Round 18)
      # ---------------------------------------------------------------
      FORM_EXPANSION_MAX_DEPTH = 6
      FORM_EXPANSION_MAX_BYTES = 64_000_000
      FORM_DO_PATTERN = %r{/([^\s\/\[\]()<>{}%]+)\s+Do(?![0-9A-Za-z])}n

      # scope_ranges (optional Array) receives, per returned stream, the
      # [start, stop, resource_chain] byte ranges of the inlined Forms;
      # resource_chain is the invoking scope's resource dictionaries,
      # innermost first. Both are bookkeeping only: the expanded bytes are
      # the same with or without them.
      def expand_form_xobjects(streams, owner_dict, depth = 0, scope_ranges = nil, resource_chain = nil)
        xmap = xobject_ref_map(owner_dict)
        return streams if xmap.empty?
        budget = [FORM_EXPANSION_MAX_BYTES]
        collected = []
        expanded = streams.map do |s|
          ranges = []
          collected << ranges
          expand_forms_in_stream(s, xmap, depth, budget, ranges, resource_chain)
        end
        scope_ranges.replace(collected) if scope_ranges
        expanded
      rescue StandardError
        streams
      end

      def page_resource_dictionary(page_dict)
        to_dict(resolve_object(find_inherited(page_dict, '/Resources')))
      rescue StandardError
        nil
      end

      def attach_resource_scopes(streams, resources, form_ranges)
        Array(streams).each_with_index do |stream, index|
          ranges = form_ranges ? form_ranges[index] : nil
          PdfColorSpace::ResourceScope.attach(
            stream, PdfColorSpace::ResourceScope.new(resources, ranges)
          )
        end
      end

      # XObject resource map: bare name => "N G R" reference string.
      def xobject_ref_map(owner_dict)
        map = {}
        return map unless owner_dict
        res = find_inherited(owner_dict, '/Resources')
        res_dict = to_dict(resolve_object(res))
        return map unless res_dict
        xo_dict = to_dict(resolve_object(res_dict['/XObject']))
        return map unless xo_dict
        xo_dict.each do |k, v|
          next unless v.is_a?(String) && v =~ /\A\d+\s+\d+\s+R\z/
          map[k.sub(/\A\//, '')] = v
        end
        map
      rescue StandardError
        {}
      end

      def expand_forms_in_stream(stream, xmap, depth, budget, ranges = nil, resource_chain = nil)
        return stream unless stream.is_a?(String)
        return stream if depth >= FORM_EXPANSION_MAX_DEPTH
        bin = stream.dup.force_encoding(Encoding::BINARY)
        found = []
        shift = 0
        expanded = bin.gsub(FORM_DO_PATTERN) do |whole|
          match = Regexp.last_match
          name = match[1]
          start = match.begin(0) + shift
          ref = xmap[name]
          inner = []
          expansion = ref ? form_expansion_for(ref, depth, budget, inner, resource_chain) : nil
          if expansion
            inner.each { |row| found << [row[0] + start, row[1] + start, row[2]] }
            shift += expansion.bytesize - whole.bytesize
            expansion
          else
            whole
          end
        end
        ranges.concat(found) if ranges
        expanded
      rescue StandardError
        stream
      end

      # ranges (optional Array) receives [start, stop, resource_chain] rows
      # relative to the returned text: the Form itself, then every Form
      # inlined inside it. A Form with /Resources is looked up there first
      # and then in the invoking scope; one without uses the invoking scope.
      def form_expansion_for(ref, depth, budget, ranges = nil, resource_chain = nil)
        fdict = to_dict(resolve_object(ref))
        return nil unless fdict
        return nil unless fdict['/Subtype'].to_s =~ /Form/
        obj_num = ref[/\A(\d+)/, 1].to_i
        body = get_stream_data(obj_num)
        return nil unless body.is_a?(String) && !body.empty?
        budget[0] -= body.bytesize
        return nil if budget[0] < 0
        chain = resource_chain.is_a?(Array) ? resource_chain : []
        own = fdict.key?('/Resources') ? to_dict(resolve_object(fdict['/Resources'])) : nil
        chain = [own] + chain if own
        inner = []
        inner_map = xobject_ref_map(fdict)
        unless inner_map.empty?
          body = expand_forms_in_stream(body, inner_map, depth + 1, budget, inner, chain)
        end
        matrix = parse_array_nums(fdict['/Matrix'])
        matrix = [1.0, 0.0, 0.0, 1.0, 0.0, 0.0] unless matrix && matrix.length == 6
        mtx = matrix.map { |v| format('%.6g', v.to_f) }.join(' ')
        head = ("q\n" + mtx + " cm\n").dup.force_encoding(Encoding::BINARY)
        tail = "\nQ\n".dup.force_encoding(Encoding::BINARY)
        text = head + body.dup.force_encoding(Encoding::BINARY) + tail
        if ranges
          ranges << [0, text.bytesize, chain]
          inner.each { |row| ranges << [row[0] + head.bytesize, row[1] + head.bytesize, row[2]] }
        end
        text
      rescue StandardError
        nil
      end

      # ---------------------------------------------------------------
      # Return OCG property map for a page: { "MC0" => "Layer Name", ... }
      # Maps Properties names to their resolved OCG layer names.
      # ---------------------------------------------------------------
      def page_ocg_map(page_num)
        return {} if page_num < 1 || page_num > @page_count
        return @ocg_map_cache[page_num] if @ocg_map_cache.key?(page_num)

        page_ref = @pages[page_num - 1]
        page_obj = resolve_object(page_ref)
        page_dict = to_dict(page_obj)
        return (@ocg_map_cache[page_num] = {}) unless page_dict

        resources = find_inherited(page_dict, '/Resources')
        res_dict = to_dict(resolve_object(resources))
        return (@ocg_map_cache[page_num] = {}) unless res_dict

        props = res_dict['/Properties']
        props_dict = to_dict(resolve_object(props))
        return (@ocg_map_cache[page_num] = {}) unless props_dict.is_a?(Hash)

        result = {}
        props_dict.each do |mc_name, mc_ref|
          # mc_name is like "/MC0", mc_ref points to an OCMD or OCG dict
          ocmd = to_dict(resolve_object(mc_ref))
          next unless ocmd.is_a?(Hash)

          key = mc_name.to_s.sub(/\A\//, '')  # "MC0"

          if ocmd['/Type'] == '/OCG' && ocmd['/Name']
            # Direct OCG reference
            result[key] = ocmd['/Name'].to_s.gsub(/\A\(|\)\z/, '')
          elsif ocmd['/OCGs']
            # OCMD — resolve first OCG for the name
            ocgs_val = resolve_object(ocmd['/OCGs'])
            refs = ocgs_val.is_a?(Array) ? ocgs_val : [ocgs_val]
            refs.each do |ref|
              ocg = to_dict(resolve_object(ref))
              next unless ocg.is_a?(Hash) && ocg['/Name']
              result[key] = ocg['/Name'].to_s.gsub(/\A\(|\)\z/, '')
              break
            end
          end
        end

        @ocg_map_cache[page_num] = result
      end

      # Named /ColorSpace resources for one page. Form-only names are
      # included when the page does not define them, because expanded form
      # streams keep those names. A page definition wins on a clash.
      def page_color_spaces(page_num)
        return {} if page_num < 1 || page_num > @page_count
        return @color_space_cache[page_num] if @color_space_cache.key?(page_num)

        page_dict = to_dict(resolve_object(@pages[page_num - 1]))
        spaces = {}
        if page_dict
          resources = find_inherited(page_dict, '/Resources')
          res_dict = to_dict(resolve_object(resources))
          spaces = color_spaces_in(res_dict)
          merge_form_color_spaces(res_dict, spaces)
        end
        @color_space_cache[page_num] = spaces
      rescue StandardError
        @color_space_cache[page_num] = {}
      end

      def color_spaces_in(res_dict)
        return {} unless res_dict.is_a?(Hash)
        spaces = to_dict(resolve_object(res_dict['/ColorSpace']))
        return {} unless spaces.is_a?(Hash)
        result = {}
        spaces.each do |name, entry|
          next if name.nil?
          result[name.to_s] = normalize_color_space_entry(resolve_object(entry))
        end
        result
      rescue StandardError
        {}
      end

      def merge_form_color_spaces(res_dict, spaces, depth = 0)
        return unless res_dict.is_a?(Hash) && spaces.is_a?(Hash)
        return if depth > 4
        xobjects = to_dict(resolve_object(res_dict['/XObject']))
        return unless xobjects.is_a?(Hash)
        xobjects.each do |_name, ref|
          next unless ref.is_a?(String) && ref =~ /\A\d+\s+\d+\s+R\z/
          form = to_dict(resolve_object(ref))
          next unless form.is_a?(Hash) && form['/Subtype'].to_s =~ /Form/
          form_resources = to_dict(resolve_object(form['/Resources']))
          next unless form_resources.is_a?(Hash)
          color_spaces_in(form_resources).each do |key, value|
            spaces[key] = value unless spaces.key?(key)
          end
          merge_form_color_spaces(form_resources, spaces, depth + 1)
        end
      rescue StandardError
        nil
      end

      def normalize_color_space_entry(value, depth = 0)
        return value if depth > 6
        if value.is_a?(String) && value =~ /\A\d+\s+\d+\s+R\z/
          value = resolve_object(value)
        end
        if value.is_a?(String)
          stripped = value.strip
          if stripped.start_with?('[')
            parsed = parse_array_string(stripped)
            value = parsed if parsed.is_a?(Array) && !parsed.empty?
          elsif stripped.start_with?('<<')
            value = parse_dict_string(stripped)
          end
        end
        if value.is_a?(Array)
          return value.map { |item| normalize_color_space_entry(item, depth + 1) }
        end
        if value.is_a?(Hash)
          out = {}
          value.each { |key, item| out[key] = normalize_color_space_entry(item, depth + 1) }
          return out
        end
        value
      end

      # ---------------------------------------------------------------
      # Return page font maps keyed by font resource name
      # (example keys: "/F5", "F5"). Each value is:
      #   { map: { byte_string => utf8_string }, code_lengths: [2,1], metrics: ... }
      # A font can supply metrics even without a character map.
      # ---------------------------------------------------------------
      def page_font_maps(page_num)
        return {} if page_num < 1 || page_num > @page_count
        return @font_map_cache[page_num] if @font_map_cache.key?(page_num)

        page_ref = @pages[page_num - 1]
        page_obj = resolve_object(page_ref)
        page_dict = to_dict(page_obj)
        return (@font_map_cache[page_num] = {}) unless page_dict

        resources = find_inherited(page_dict, '/Resources')
        res_dict = to_dict(resolve_object(resources))
        return (@font_map_cache[page_num] = {}) unless res_dict

        fonts = res_dict['/Font']
        font_dict = to_dict(resolve_object(fonts))
        return (@font_map_cache[page_num] = {}) unless font_dict.is_a?(Hash)

        maps = {}
        font_dict.each do |font_name, font_ref|
          cmap = extract_font_to_unicode_map(font_ref)
          if cmap.nil? || !cmap[:map].is_a?(Hash) || cmap[:map].empty?
            cmap = simple_font_encoding_map(font_ref)
          elsif cmap[:code_lengths] == [1]
            # A ToUnicode range may cover only ASCII. Fill holes only for
            # simple fonts, using their encoding after Differences. Never
            # split composite codes or override an explicit Unicode value.
            simple = simple_font_encoding_map(font_ref)
            if simple
              cmap = simple.merge(:map => simple[:map].merge(cmap[:map]),
                                  :has_to_unicode => true)
            end
          end
          metrics = PdfTextMetrics.for_font(self, font_ref)
          next unless cmap || metrics
          cmap = (cmap || {}).merge(:metrics => metrics)

          key = font_name.to_s
          maps[key] = cmap
          maps[key.sub(/\A\//, '')] = cmap
        end

        @font_map_cache[page_num] = maps
      end

      # ---------------------------------------------------------------
      # Classify every font on a page by whether its codes can become
      # characters at all.
      #
      # A /Type0 font with an Identity CMap and no /ToUnicode leaves the
      # content stream holding glyph indices into a subset program, and
      # nothing in the PDF says what they mean. The bytes are frequently
      # printable ASCII, so text drawn from such a font is legible and
      # WRONG - a member mark reads "06-3" where the drawing says "MS-3" -
      # and no scan for control characters finds it.
      #
      # The trigger is deliberately that exact structure and nothing wider.
      # Plenty of fonts carry no /ToUnicode and decode perfectly, because
      # WinAnsi and MacRoman are real encodings; a check on "no /ToUnicode"
      # alone would condemn all of them.
      #
      # Returns an array of hashes, one per font resource:
      #   { :resource, :base_font, :subtype, :encoding, :has_to_unicode,
      #     :status, :reason }
      # :status is 'unmapped_glyph_codes' or 'mapped'.
      # ---------------------------------------------------------------
      UNMAPPED_GLYPH_CODES = 'unmapped_glyph_codes'.freeze
      MAPPED_TEXT = 'mapped'.freeze

      def page_font_glyph_code_status(page_num)
        return [] if page_num < 1 || page_num > @page_count
        if @font_glyph_status_cache.key?(page_num)
          return @font_glyph_status_cache[page_num]
        end

        font_dict = page_font_resource_dict(page_num)
        return (@font_glyph_status_cache[page_num] = []) unless font_dict.is_a?(Hash)

        out = []
        font_dict.each do |font_name, font_ref|
          out << classify_font_glyph_codes(font_name, font_ref)
        end
        @font_glyph_status_cache[page_num] = out
      rescue StandardError => e
        Logger.warn("PdfParser", "page_font_glyph_code_status failed: #{e.message}")
        @font_glyph_status_cache[page_num] = []
      end

      # The /Font resource dictionary of a page, or nil.
      def page_font_resource_dict(page_num)
        page_ref = @pages[page_num - 1]
        page_dict = to_dict(resolve_object(page_ref))
        return nil unless page_dict

        resources = find_inherited(page_dict, '/Resources')
        res_dict = to_dict(resolve_object(resources))
        return nil unless res_dict

        to_dict(resolve_object(res_dict['/Font']))
      end

      def classify_font_glyph_codes(font_name, font_ref)
        font_dict = to_dict(resolve_object(font_ref))
        record = {
          :resource => font_name.to_s,
          :base_font => '',
          :subtype => '',
          :encoding => '',
          :has_to_unicode => false,
          :status => MAPPED_TEXT,
          :reason => ''
        }
        unless font_dict.is_a?(Hash)
          record[:reason] = 'font dictionary could not be read'
          return record
        end

        record[:base_font] = font_dict['/BaseFont'].to_s
        record[:subtype] = font_dict['/Subtype'].to_s
        record[:encoding] = font_encoding_name(font_dict)
        record[:has_to_unicode] = font_has_to_unicode?(font_dict)

        if record[:has_to_unicode]
          record[:reason] = 'the PDF carries a /ToUnicode map for this font'
          return record
        end
        unless record[:subtype] == '/Type0'
          record[:reason] =
            'a simple font whose /Encoding is a real character encoding'
          return record
        end
        unless identity_cmap?(record[:encoding])
          record[:reason] =
            "the CMap #{record[:encoding]} maps codes to characters"
          return record
        end

        record[:status] = UNMAPPED_GLYPH_CODES
        record[:reason] =
          'a Type0 font with an Identity CMap and no /ToUnicode: its codes '           'are glyph indices into the embedded subset and the PDF does not '           'say what they mean'
        record
      end

      # /Encoding may be a name (/Identity-H) or an embedded CMap stream.
      # Only a name can be recognised as Identity without decoding it.
      def font_encoding_name(font_dict)
        enc = font_dict['/Encoding']
        enc.is_a?(String) ? enc.to_s.strip : ''
      end

      def identity_cmap?(encoding)
        encoding == '/Identity-H' || encoding == '/Identity-V'
      end

      # Mirrors extract_font_to_unicode_map: a descendant font may carry it.
      def font_has_to_unicode?(font_dict)
        return true if font_dict['/ToUnicode']
        descendants = font_dict['/DescendantFonts']
        return false unless descendants.is_a?(Array)
        descendants.each do |desc_ref|
          desc = to_dict(resolve_object(desc_ref))
          return true if desc.is_a?(Hash) && desc['/ToUnicode']
        end
        false
      end

      # ---------------------------------------------------------------
      # Everything the glyph-code recovery needs about one page's fonts that
      # cannot turn their codes into characters: the embedded font program,
      # the /W advances the PDF itself declares, and /DW.
      #
      # The advances matter as much as the program. They are the document's own
      # statement of how wide each glyph is, and requiring them to agree with a
      # reference face's advance is what stops a shape match answering the
      # wrong character.
      #
      # Returns { resource_name => { :base_font, :program, :widths,
      #                              :default_width } }.
      # ---------------------------------------------------------------
      def page_font_recovery_inputs(page_num)
        out = {}
        font_dict = page_font_resource_dict(page_num)
        return out unless font_dict.is_a?(Hash)

        page_font_glyph_code_status(page_num).each do |row|
          next unless row[:status] == UNMAPPED_GLYPH_CODES
          resource = row[:resource].to_s
          dict = to_dict(resolve_object(font_dict[resource]))
          next unless dict.is_a?(Hash)
          descendant = first_descendant_font(dict)
          out[resource] = {
            :base_font => row[:base_font].to_s,
            :program => embedded_font_program(descendant || dict),
            :widths => parse_w_array(descendant ? descendant['/W'] : nil),
            :default_width => descendant ? number_or_nil(descendant['/DW']) : nil
          }
        end
        out
      rescue StandardError => e
        Logger.warn("PdfParser", "page_font_recovery_inputs failed: #{e.message}")
        {}
      end

      def first_descendant_font(font_dict)
        list = font_dict['/DescendantFonts']
        list = resolve_object(list) unless list.is_a?(Array)
        return nil unless list.is_a?(Array) && !list.empty?
        to_dict(resolve_object(list[0]))
      end

      # /FontFile2 is a TrueType program. /FontFile3 is CFF and /FontFile is
      # Type1; neither is read here, and returning nil for them is how the
      # recovery comes to say it proved nothing rather than guessing.
      def embedded_font_program(font_dict)
        return nil unless font_dict.is_a?(Hash)
        descriptor = to_dict(resolve_object(font_dict['/FontDescriptor']))
        return nil unless descriptor.is_a?(Hash)
        ref = descriptor['/FontFile2']
        return nil unless ref
        stream_from_ref(ref)
      rescue StandardError
        nil
      end

      def number_or_nil(value)
        return nil if value.nil?
        text = value.to_s.strip
        return nil if text.empty?
        return nil unless text =~ /\A-?\d+(?:\.\d+)?\z/
        text.to_f
      end

      # A PDF /W array is either "c [w1 w2 ...]" or "cFirst cLast w", mixed
      # freely. Returns { glyph id => advance in 1000-em units }.
      def parse_w_array(value)
        out = {}
        raw = value.is_a?(String) ? value : value.to_s
        raw = resolve_object(raw).to_s if raw =~ /\A\d+\s+\d+\s+R\z/
        return out if raw.empty?
        tokens = raw.scan(/\[|\]|-?\d+(?:\.\d+)?/)
        i = 0
        while i < tokens.length
          token = tokens[i]
          if token == '[' || token == ']'
            i += 1
            next
          end
          first = token.to_i
          if tokens[i + 1] == '['
            gid = first
            j = i + 2
            while j < tokens.length && tokens[j] != ']'
              out[gid] = tokens[j].to_f
              gid += 1
              j += 1
            end
            i = j + 1
          else
            last = tokens[i + 1].to_i
            width = tokens[i + 2].to_f
            # A malformed range must not be expanded into millions of entries.
            if last >= first && (last - first) <= 65535
              (first..last).each { |g| out[g] = width }
            end
            i += 3
          end
        end
        out
      rescue StandardError
        {}
      end

      # ---------------------------------------------------------------
      # Resolve an indirect reference "X Y R" to its parsed value
      # ---------------------------------------------------------------
      def resolve_object(ref)
        if ref.is_a?(String) && ref =~ /\A(\d+)\s+(\d+)\s+R\z/
          obj_num = $1.to_i
          return resolve_parsed_object(obj_num)
        end
        ref
      end

      # ---------------------------------------------------------------
      # Decompress a stream given its object number
      # ---------------------------------------------------------------
      def get_stream_data(obj_num)
        raw = get_raw_object(obj_num)
        return nil unless raw

        # Find the stream within the object
        if raw =~ /stream\r?\n/
          stream_start = $~.end(0)
          dict_part = raw[0, raw.index('stream')]
          stream_len = parse_stream_length(raw)
          stream_bytes = nil

          if stream_len && stream_len > 0
            # Use declared /Length when possible. This avoids false early matches
            # when compressed binary data contains the literal word "endstream".
            if stream_start + stream_len <= raw.bytesize
              stream_bytes = raw.byteslice(stream_start, stream_len)
            end
          end

          unless stream_bytes
            # Fallback for malformed length entries.
            endstream_pos = raw.index('endstream', stream_start)
            return nil unless endstream_pos
            stream_bytes = raw[stream_start...endstream_pos]
            stream_bytes = stream_bytes.sub(/\r?\n\z/, '')
          end

          decoded = stream_bytes

          filters = extract_stream_filters(raw, dict_part)
          filters.each do |filter|
            case filter
            when '/ASCII85Decode'
              decoded = ascii85_decode(decoded)
            when '/ASCIIHexDecode'
              decoded = ascii_hex_decode(decoded)
            when '/FlateDecode'
              begin
                decoded = Zlib::Inflate.inflate(decoded)
              rescue Zlib::DataError
                begin
                  # Try raw deflate (no zlib header).
                  decoded = Zlib::Inflate.new(-Zlib::MAX_WBITS).inflate(decoded)
                rescue StandardError => e
                  Logger.warn("PdfParser", "FlateDecode failed: #{e.message}")
                  decoded = nil
                end
              rescue StandardError => e
                Logger.warn("PdfParser", "FlateDecode failed: #{e.message}")
                decoded = nil
              end
            when '/RunLengthDecode'
              Logger.warn("PdfParser",
                "RunLengthDecode filter is not fully supported — " \
                "stream content may be incomplete. Re-save the PDF " \
                "with a modern tool to use FlateDecode instead.")
              decoded = run_length_decode(decoded)
            when '/DCTDecode'
              # JPEG image streams — no further decode; keep current bytes.
            when '/LZWDecode'
              early_change = 1
              if dict_part =~ /\/EarlyChange\s+(\d+)/
                early_change = $1.to_i == 0 ? 0 : 1
              end
              decoded = lzw_decode(decoded, early_change)
              unless decoded
                Logger.warn("PdfParser", "LZWDecode failed — skipping stream.")
              end
            else
              Logger.warn("PdfParser",
                "Unsupported stream filter '#{filter}' — skipping stream. " \
                "Supported filters: FlateDecode, LZWDecode, ASCII85Decode, " \
                "ASCIIHexDecode, RunLengthDecode.")
              decoded = nil
            end
            break unless decoded
          end

          return nil unless decoded

          # Apply PNG predictor if specified in DecodeParms.
          # /Columns counts pixels per row, not bytes: a row is
          # Columns * Colors * BitsPerComponent / 8 bytes wide, and the Sub,
          # Average and Paeth filters reference the pixel to the left, which
          # is one whole pixel (Colors * BitsPerComponent / 8 bytes) back.
          # Reading only /Columns un-filtered every colour image against the
          # wrong row width and returned a buffer of the wrong length.
          if dict_part =~ /\/Predictor\s+(\d+)/
            predictor = $1.to_i
            columns = dict_part =~ /\/Columns\s+(\d+)/ ? $1.to_i : 1
            colors = dict_part =~ /\/Colors\s+(\d+)/ ? $1.to_i : 1
            bpc = dict_part =~ /\/BitsPerComponent\s+(\d+)/ ? $1.to_i : 8
            if predictor >= 10
              decoded = apply_png_predictor(decoded, columns, colors, bpc)
            elsif predictor == 2
              decoded = apply_tiff_predictor(decoded, columns, colors, bpc)
            end
          end

          decoded
        end
      end

      def parse_stream_length(raw_obj)
        dict = tokenize_dict(extract_dict(raw_obj))
        return nil unless dict.is_a?(Hash) && dict['/Length']

        val = resolve_numeric_object(dict['/Length'])
        return nil if val.nil?
        n = val.to_i
        n > 0 ? n : nil
      rescue StandardError => e
        Logger.warn("PdfParser", "stream length parse failed: #{e.message}")
        nil
      end

      def resolve_numeric_object(val)
        case val
        when Numeric
          val
        when String
          s = val.strip
          if s =~ /\A(\d+)\s+(\d+)\s+R\z/
            ref_val = resolve_object(s)
            return resolve_numeric_object(ref_val)
          end
          return s.to_i if s =~ /\A[+-]?\d+\z/
          nil
        else
          nil
        end
      rescue StandardError
        nil
      end

      def extract_stream_filters(raw_obj, dict_part)
        filters = []

        begin
          dict = tokenize_dict(extract_dict(raw_obj))
          f = dict['/Filter'] if dict.is_a?(Hash)
          if f.is_a?(Array)
            f.each { |v| filters << normalize_filter_name(v) }
          elsif f
            filters << normalize_filter_name(f)
          end
        rescue StandardError => e
          Logger.warn("PdfParser", "filter parse failed, using regex fallback: #{e.message}")
        end

        # Fallback for malformed dictionaries that fail tokenize_dict.
        if filters.empty?
          if dict_part =~ /\/Filter\s*\[([^\]]+)\]/m
            $1.scan(/\/([A-Za-z0-9]+)/) { |m| filters << "/#{m[0]}" }
          elsif dict_part =~ /\/Filter\s*\/([A-Za-z0-9]+)/m
            filters << "/#{$1}"
          end
        end

        filters.compact.uniq
      end

      def normalize_filter_name(val)
        s = val.to_s.strip
        return nil if s.empty?
        s.start_with?('/') ? s : "/#{s}"
      end

      def ascii85_decode(data)
        src = data.to_s.dup
        src.force_encoding('BINARY')
        src = src.sub(/\A\s*<~/, '')
        src = src.sub(/~>\s*\z/, '')
        src.gsub!(/\s+/, '')

        out = ''.dup.force_encoding('BINARY')
        tuple = []

        src.each_byte do |b|
          if b == 122 # 'z'
            if tuple.empty?
              out << "\x00\x00\x00\x00"
              next
            else
              Logger.warn("PdfParser", "Invalid ASCII85 stream ('z' inside tuple)")
              return nil
            end
          end

          next if b < 33 || b > 117
          tuple << (b - 33)

          if tuple.length == 5
            v = ((((tuple[0] * 85 + tuple[1]) * 85 + tuple[2]) * 85 + tuple[3]) * 85 + tuple[4])
            out << [v].pack('N')
            tuple.clear
          end
        end

        if !tuple.empty?
          pad = 5 - tuple.length
          while tuple.length < 5
            tuple << 84 # 'u' padding
          end
          v = ((((tuple[0] * 85 + tuple[1]) * 85 + tuple[2]) * 85 + tuple[3]) * 85 + tuple[4])
          chunk = [v].pack('N')
          out << chunk[0, 4 - pad]
        end

        out
      rescue StandardError => e
        Logger.warn("PdfParser", "ASCII85 decode failed: #{e.message}")
        nil
      end

      def ascii_hex_decode(data)
        src = data.to_s.gsub(/\s+/, '')
        src = src.sub(/>\z/, '')
        src += '0' if src.length.odd?
        [src].pack('H*')
      rescue StandardError => e
        Logger.warn("PdfParser", "ASCIIHex decode failed: #{e.message}")
        nil
      end

      # PDF LZWDecode. Codes are packed most-significant bit first.
      # /EarlyChange defaults to 1: the width grows when the table reaches
      # 511, 1023, or 2047 entries. /EarlyChange 0 waits until 512, 1024,
      # or 2048. The first code after a clear does not add a table entry.
      def lzw_decode(data, early_change = 1)
        src = data.to_s.dup
        src.force_encoding('BINARY')
        return ''.dup.force_encoding('BINARY') if src.empty?

        early = early_change.to_i == 0 ? 0 : 1
        limits = early == 0 ? [512, 1024, 2048] : [511, 1023, 2047]
        reader = LzwBitReader.new(src)
        table = nil
        code_size = 9
        prev = nil
        out = ''.dup.force_encoding('BINARY')

        reset_table = lambda do
          table = (0..255).map { |i| [i].pack('C') }
          table << nil
          table << nil
          code_size = 9
          prev = nil
        end
        reset_table.call

        loop do
          code = reader.read(code_size)
          break if code.nil? || code == 257
          if code == 256
            reset_table.call
            next
          end

          if prev.nil? || prev.empty?
            entry = table[code]
            return nil unless entry
            prev = entry
          else
            if code < table.length
              entry = table[code]
              return nil unless entry
              added = prev.dup
              added << entry.byteslice(0, 1)
              table << added if table.length < 4096
            elsif code == table.length && table.length < 4096
              entry = prev.dup
              entry << prev.byteslice(0, 1)
              table << entry
            else
              return nil
            end
            length = table.length
            if code_size < 12 && length == limits[code_size - 9]
              code_size += 1
            end
            prev = entry
          end
          out << entry
        end
        out
      rescue StandardError => e
        Logger.warn("PdfParser", "LZWDecode failed: #{e.message}")
        nil
      end

      # MSB-first bit reader for LZW codes. Ruby 2.2 safe.
      class LzwBitReader
        def initialize(data)
          @data = data
          @pos = 0
          @buf = 0
          @nbits = 0
        end

        def read(count)
          while @nbits < count
            return nil if @pos >= @data.bytesize
            @buf = (@buf << 8) | @data.getbyte(@pos)
            @pos += 1
            @nbits += 8
          end
          @nbits -= count
          code = (@buf >> @nbits) & ((1 << count) - 1)
          @buf &= (1 << @nbits) - 1 if @nbits > 0
          @buf = 0 if @nbits == 0
          code
        end
      end

      def run_length_decode(data)
        src = data.to_s
        out = ''.dup.force_encoding('BINARY')
        i = 0
        while i < src.bytesize
          len = src.getbyte(i)
          i += 1
          break if len.nil? || len == 128

          if len <= 127
            count = len + 1
            chunk = src.byteslice(i, count)
            break unless chunk
            out << chunk
            i += count
          else
            count = 257 - len
            b = src.getbyte(i)
            break if b.nil?
            out << b.chr * count
            i += 1
          end
        end
        out
      rescue StandardError => e
        Logger.warn("PdfParser", "RunLength decode failed: #{e.message}")
        nil
      end

      # PNG filtering operates on bytes, with one filter byte per row.
      # Columns count pixels; RGB rows and left neighbours span three samples.
      def apply_png_predictor(data, columns, colors = 1, bits = 8)
        unless columns > 0 && colors > 0 && [1, 2, 4, 8, 16].include?(bits)
          raise ArgumentError, 'invalid PNG predictor sample dimensions'
        end
        row_bytes = (columns * colors * bits + 7) / 8
        pixel_bytes = [(colors * bits + 7) / 8, 1].max
        row_size = row_bytes + 1
        unless data.bytesize % row_size == 0
          raise ArgumentError, 'PNG predictor stream ends inside a row'
        end
        out = ''.dup.force_encoding('BINARY')
        prev_row = Array.new(row_bytes, 0)
        (data.bytesize / row_size).times do |r|
          offset = r * row_size
          filter_type = data.getbyte(offset)
          unless (0..4).include?(filter_type)
            raise ArgumentError, "unsupported PNG predictor filter #{filter_type}"
          end
          current_row = Array.new(row_bytes) { |c| data.getbyte(offset + 1 + c) }
          row_bytes.times do |c|
            left = c >= pixel_bytes ? current_row[c - pixel_bytes] : 0
            up = prev_row[c]
            up_left = c >= pixel_bytes ? prev_row[c - pixel_bytes] : 0
            prediction = case filter_type
                         when 0 then 0
                         when 1 then left
                         when 2 then up
                         when 3 then (left + up) / 2
                         when 4 then paeth_predict(left, up, up_left)
                         end
            current_row[c] = (current_row[c] + prediction) & 0xFF
          end
          out << current_row.pack('C*')
          prev_row = current_row
        end
        out
      end

      # TIFF Predictor 2 (horizontal differencing): each sample is stored as
      # the difference from the same colour component one pixel to its left,
      # with no per-row filter byte. 8- and 16-bit samples are undone here;
      # other sample sizes are returned unchanged, as before.
      def apply_tiff_predictor(data, columns, colors = 1, bits = 8)
        return data unless [8, 16].include?(bits)
        unless columns > 0 && colors > 0
          raise ArgumentError, 'invalid TIFF predictor sample dimensions'
        end
        sample_bytes = bits / 8
        row_bytes = columns * colors * sample_bytes
        unless data.bytesize % row_bytes == 0
          raise ArgumentError, 'TIFF predictor stream ends inside a row'
        end
        out = data.dup.force_encoding('BINARY')
        (out.bytesize / row_bytes).times do |r|
          offset = r * row_bytes
          if sample_bytes == 1
            index = colors
            while index < row_bytes
              out.setbyte(offset + index,
                          (out.getbyte(offset + index) + out.getbyte(offset + index - colors)) & 0xFF)
              index += 1
            end
          else
            step = colors * 2
            index = step
            while index < row_bytes
              left = (out.getbyte(offset + index - step) << 8) | out.getbyte(offset + index - step + 1)
              value = (((out.getbyte(offset + index) << 8) | out.getbyte(offset + index + 1)) + left) & 0xFFFF
              out.setbyte(offset + index, value >> 8)
              out.setbyte(offset + index + 1, value & 0xFF)
              index += 2
            end
          end
        end
        out
      end

      def paeth_predict(a, b, c)
        p = a + b - c
        pa = (p - a).abs
        pb = (p - b).abs
        pc = (p - c).abs
        if pa <= pb && pa <= pc then a
        elsif pb <= pc then b
        else c
        end
      end

      def normalize_rotation(raw)
        rot = raw.to_i % 360
        [0, 90, 180, 270].include?(rot) ? rot : 0
      rescue StandardError
        0
      end

      private

      # ---------------------------------------------------------------
      # Find the startxref offset
      # ---------------------------------------------------------------
      def find_xref
        # Search from end of file for startxref
        tail = @data[-1024..-1] || @data
        latest = tail.scan(/startxref\s+(\d+)/).last
        if latest
          @xref_offsets << latest[0].to_i
        else
          raise "Cannot find startxref in PDF"
        end
      end

      # ---------------------------------------------------------------
      # Parse cross-reference table(s) and trailer(s)
      # ---------------------------------------------------------------
      def parse_xref
        @xref_offsets.each do |offset|
          parse_xref_at(offset)
        end
      end

      def parse_xref_at(offset)
        chunk = @data[offset, [40000, @data.length - offset].min]

        if chunk.start_with?('xref')
          parse_traditional_xref(offset)
        else
          # Cross-reference stream (PDF 1.5+)
          parse_xref_stream(offset)
        end
      end

      def parse_traditional_xref(offset)
        chunk = @data[offset..-1]
        lines = chunk.split(/\r?\n|\r/)
        i = 0
        # Skip 'xref' line
        i += 1 if lines[i] && lines[i].strip == 'xref'

        while i < lines.length
          line = lines[i].strip
          break if line.start_with?('trailer') || line.empty? && i > 2 && lines[i-1].strip.start_with?('trailer')

          if line =~ /\A(\d+)\s+(\d+)\z/
            first_obj = $1.to_i
            count = $2.to_i
            count.times do |j|
              i += 1
              entry = lines[i].to_s.strip
              if entry =~ /\A(\d{10})\s+(\d{5})\s+([fn])/
                obj_offset = $1.to_i
                gen = $2.to_i
                in_use = $3 == 'n'
                obj_num = first_obj + j
                if in_use && obj_offset > 0 && !@objects.key?(obj_num)
                  @objects[obj_num] = { gen: gen, offset: obj_offset }
                end
              end
            end
          end
          i += 1
        end

        # Parse trailer
        trailer_idx = chunk.index('trailer')
        trailer_text = trailer_idx ? chunk[trailer_idx..-1] : nil
        if trailer_text
          current_trailer = parse_trailer_dict(trailer_text)
          @trailer ||= current_trailer
          # Follow /Prev for incremental updates
          if current_trailer['/Prev']
            prev_offset = current_trailer['/Prev'].to_i
            unless @xref_offsets.include?(prev_offset)
              @xref_offsets << prev_offset
            end
          end
        end
      end

      def parse_xref_stream(offset)
        # Object number for the xref stream object
        chunk = @data[offset, [10000, @data.length - offset].min]
        if chunk =~ /\A(\d+)\s+(\d+)\s+obj/
          obj_num = $1.to_i
          @objects[obj_num] = { gen: $2.to_i, offset: offset } unless @objects.key?(obj_num)

          # Parse the xref stream dictionary and stream data
          dict_str = extract_dict(chunk)
          dict = tokenize_dict(dict_str)

          @trailer ||= dict

          # Decode the xref stream
          stream_data = get_stream_data(obj_num)
          if stream_data && dict['/W'] && dict['/Size']
            w_array = parse_array_ints(dict['/W'])
            size = dict['/Size'].to_i
            index_array = dict['/Index'] ? parse_array_ints(dict['/Index']) : [0, size]

            pos = 0
            i = 0
            while i < index_array.length
              first_obj = index_array[i]
              count = index_array[i + 1] || 0
              count.times do |j|
                fields = w_array.map do |w|
                  if w == 0
                    0
                  else
                    val = 0
                    w.times do
                      val = (val << 8) | (stream_data.getbyte(pos) || 0)
                      pos += 1
                    end
                    val
                  end
                end

                type = w_array[0] == 0 ? 1 : fields[0]
                on = first_obj + j

                case type
                when 1 # Regular object
                  unless @objects.key?(on)
                    @objects[on] = { gen: fields[2] || 0, offset: fields[1] }
                  end
                when 2 # Compressed object in object stream
                  unless @objects.key?(on)
                    @objects[on] = {
                      gen: 0,
                      offset: nil,
                      in_object_stream: fields[1],
                      index_in_stream: fields[2]
                    }
                  end
                end
              end
              i += 2
            end
          end

          # Follow /Prev
          if dict['/Prev']
            prev_offset = dict['/Prev'].to_i
            unless @xref_offsets.include?(prev_offset)
              @xref_offsets << prev_offset
              parse_xref_at(prev_offset)
            end
          end
        end
      end

      # ---------------------------------------------------------------
      # Page tree traversal
      # ---------------------------------------------------------------
      def build_page_list
        return unless @trailer
        root_ref = @trailer['/Root']
        return unless root_ref

        root = resolve_object(root_ref)
        root_dict = to_dict(root)
        return unless root_dict

        pages_ref = root_dict['/Pages']
        return unless pages_ref

        collect_pages(pages_ref)
      end

      MAX_PAGE_TREE_DEPTH = 64

      def collect_pages(ref, depth = 0)
        return if depth > MAX_PAGE_TREE_DEPTH  # guard against circular refs
        obj = resolve_object(ref)
        dict = to_dict(obj)
        return unless dict

        type = dict['/Type']
        if type == '/Page'
          @pages << ref
        elsif type == '/Pages'
          kids = dict['/Kids']
          if kids.is_a?(Array)
            kids.each { |kid_ref| collect_pages(kid_ref, depth + 1) }
          end
        end
      end

      # ---------------------------------------------------------------
      # Inherited attributes (MediaBox, CropBox, etc.)
      # ---------------------------------------------------------------
      def find_inherited(dict, key, depth = 0)
        return nil if depth > MAX_PAGE_TREE_DEPTH  # guard against circular refs
        return dict[key] if dict[key]
        if dict['/Parent']
          parent = resolve_object(dict['/Parent'])
          parent_dict = to_dict(parent)
          return find_inherited(parent_dict, key, depth + 1) if parent_dict
        end
        nil
      end

      # ---------------------------------------------------------------
      # Content stream collection
      # ---------------------------------------------------------------
      def collect_content_streams(contents)
        resolved = resolve_object(contents)
        if resolved.is_a?(Array)
          # Array of stream references
          resolved.map { |ref|
            r = resolve_object(ref)
            extract_stream_from_value(r, ref)
          }.compact
        elsif resolved.is_a?(String) && resolved =~ /\A(\d+)\s+(\d+)\s+R\z/
          obj_num = $1.to_i
          data = get_stream_data(obj_num)
          data ? [data] : []
        else
          # Single stream reference
          data = extract_stream_from_value(resolved, contents)
          data ? [data] : []
        end
      end

      def extract_stream_from_value(val, original_ref)
        if original_ref.is_a?(String) && original_ref =~ /\A(\d+)\s+(\d+)\s+R\z/
          return get_stream_data($1.to_i)
        end
        nil
      end

      # ---------------------------------------------------------------
      # Object access helpers
      # ---------------------------------------------------------------
      def get_raw_object(obj_num)
        info = @objects[obj_num]
        return nil unless info
        return info[:raw] if info[:raw]

        # Object in object stream
        if info[:in_object_stream]
          raw = get_object_from_object_stream(obj_num, info[:in_object_stream], info[:index_in_stream])
          info[:raw] = raw
          return raw
        end

        return nil unless info[:offset]
        offset = info[:offset]
        return nil if offset >= @data.length

        # Fast path for small objects.
        chunk_size = [32768, @data.length - offset].min
        chunk = @data[offset, chunk_size] || ''

        # Find endobj
        endobj_pos = chunk.index('endobj')
        if endobj_pos
          raw = chunk[0..endobj_pos + 5]
          info[:raw] = raw
          return raw
        end

        # Large stream objects can be much bigger than 128 KB. Find endobj
        # from the full buffer to avoid truncating content streams.
        marker = /(?:\r\n|\n|\r)endobj\b/.match(@data, offset)
        if marker
          raw = @data.byteslice(offset, marker.begin(0) - offset + marker[0].length)
          info[:raw] = raw
          return raw
        end

        raw = @data.byteslice(offset, @data.length - offset)
        info[:raw] = raw
        raw
      end

      def get_object_from_object_stream(obj_num, stream_obj_num, index)
        stream_data = get_stream_data(stream_obj_num)
        return nil unless stream_data

        # Get the object stream dictionary for /N and /First
        raw = get_raw_object(stream_obj_num)
        return nil unless raw
        dict_str = extract_dict(raw)
        dict = tokenize_dict(dict_str)

        n = (dict['/N'] || '0').to_i
        first = (dict['/First'] || '0').to_i

        # Parse the index pairs
        header = stream_data[0, first]
        pairs = header.strip.split(/\s+/).map(&:to_i)

        # Find our object
        target_offset = nil
        i = 0
        while i < pairs.length
          on = pairs[i]
          off = pairs[i + 1]
          if on == obj_num
            target_offset = first + off
            break
          end
          i += 2
        end

        return nil unless target_offset

        # Find the end (next object offset or end of stream)
        next_offset = nil
        i = 0
        while i < pairs.length
          off = pairs[i + 1]
          adjusted = first + off
          if adjusted > target_offset
            next_offset = adjusted if next_offset.nil? || adjusted < next_offset
          end
          i += 2
        end
        next_offset ||= stream_data.length

        stream_data[target_offset...next_offset]
      end

      def resolve_parsed_object(obj_num)
        info = @objects[obj_num]
        if info && info.key?(:parsed)
          return info[:parsed]
        end

        raw = get_raw_object(obj_num)
        return nil unless raw

        parsed = parse_object_value(raw, obj_num)
        info[:parsed] = parsed if info
        parsed
      end

      # ---------------------------------------------------------------
      # Font / ToUnicode extraction
      # ---------------------------------------------------------------
      # SketchUp's embedded Ruby need not ship the Windows/Mac transcoders.
      # Index the predefined PDF single-byte encodings directly. In particular,
      # BD is onehalf in WinAnsi but NOT in MacRoman or StandardEncoding.
      WIN_ANSI_80 = "€•‚ƒ„…†‡ˆ‰Š‹Œ•Ž••‘’“”•–—˜™š›œ•žŸ".freeze
      MAC_ROMAN_80 = (
        "ÄÅÇÉÑÖÜáàâäãåçéèêëíìîïñóòôöõúùûü" \
        "†°¢£§•¶ß®©™´¨≠ÆØ∞±≤≥¥µ∂∑∏π∫ªºΩæø" \
        "¿¡¬√ƒ≈∆«»… ÀÃÕŒœ–—“”‘’÷◊ÿŸ⁄¤‹›ﬁﬂ" \
        "‡·‚„‰ÂÊÁËÈÍÎÏÌÓÔ\uF8FFÒÚÛÙıˆ˜¯˘˙˚¸˝˛ˇ"
      ).freeze
      STANDARD_A0 = (
        " ¡¢£⁄¥ƒ§¤'“«‹›ﬁﬂ –†‡· ¶•‚„”»…‰ ¿" \
        " `´ˆ˜¯˘˙¨ ˚¸ ˝˛ˇ—               " \
        " Æ ª    ŁØŒº     æ   ı  łøœß    "
      ).freeze

      def predefined_encoding(name)
        @predefined_encodings ||= {}
        return @predefined_encodings[name] if @predefined_encodings.key?(name)
        values = {}
        (32..126).each { |code| values[code] = code.chr }
        case name
        when '/WinAnsiEncoding'
          values[127] = '•'
          WIN_ANSI_80.each_char.with_index { |char, i| values[128 + i] = char }
          (160..255).each { |code| values[code] = [code].pack('U') }
          values[160], values[173] = ' ', '-'
        when '/MacRomanEncoding'
          MAC_ROMAN_80.each_char.with_index { |char, i| values[128 + i] = char }
        when '/StandardEncoding'
          values[39], values[96] = '’', '‘'
          STANDARD_A0.each_char.with_index { |char, i| values[160 + i] = char unless char == ' ' }
        else
          return {}
        end
        map = {}
        values.each { |code, char| map[[code].pack('C')] = char }
        @predefined_encodings[name] = map.freeze
      end

      STANDARD_LATIN_FONTS = %w[
        /Helvetica /Helvetica-Bold /Helvetica-Oblique /Helvetica-BoldOblique
        /Courier /Courier-Bold /Courier-Oblique /Courier-BoldOblique
        /Times-Roman /Times-Bold /Times-Italic /Times-BoldItalic
      ].freeze

      # Only simple fonts use these encodings. A usable ToUnicode map takes
      # precedence, then Differences override only their own base codes.
      def simple_font_encoding_map(font_ref)
        font_dict = to_dict(resolve_object(font_ref))
        return nil unless font_dict.is_a?(Hash)
        subtype = font_dict['/Subtype'].to_s
        return nil unless ['/Type1', '/MMType1', '/TrueType', '/Type3'].include?(subtype)

        encoding = resolve_object(font_dict['/Encoding'])
        dictionary = to_dict(encoding)
        base = dictionary ? dictionary['/BaseEncoding'] : encoding
        if !base && (!font_dict.key?('/Encoding') || dictionary) &&
            subtype == '/Type1' && !font_dict['/FontDescriptor'] &&
            STANDARD_LATIN_FONTS.include?(font_dict['/BaseFont'])
          base = '/StandardEncoding'
        end
        map = predefined_encoding(base)
        diffs = dictionary && resolve_object(dictionary['/Differences'])
        unless diffs.is_a?(Array)
          return { :map => map, :code_lengths => [1], :simple_encoding => true }
        end
        map = map.dup
        code = 0
        diffs.each do |entry|
          text = entry.to_s.strip
          if text =~ /\A\d+\z/
            code = text.to_i
            next
          end
          name = text.sub(/\A\//, '')
          utf8 = glyph_name_to_utf8(name)
          if code >= 0 && code <= 255
            key = [code].pack('C')
            if utf8
              map[key] = utf8
            else
              map.delete(key)
            end
          end
          code += 1
        end
        { :map => map, :code_lengths => [1], :simple_encoding => true }
      rescue StandardError => e
        Logger.warn("PdfParser", "encoding differences failed: #{e.message}")
        nil
      end

      def glyph_name_to_utf8(name)
        return nil if name.nil? || name.empty? || name == '.notdef'
        if name =~ /\Auni([0-9A-Fa-f]{4,6})\z/ || name =~ /\Au([0-9A-Fa-f]{4,6})\z/
          codepoint = $1.to_i(16)
          return nil if codepoint <= 0 || codepoint > 0x10FFFF
          return [codepoint].pack('U')
        end
        unless defined?(GlyphCodeRecovery::GLYPH_NAMES)
          require File.join(File.dirname(__FILE__), 'glyph_code_recovery')
        end
        codepoint = GlyphCodeRecovery::GLYPH_NAMES[name]
        return nil unless codepoint
        [codepoint].pack('U')
      rescue StandardError
        nil
      end

      def extract_font_to_unicode_map(font_ref)
        font_obj = resolve_object(font_ref)
        font_dict = to_dict(font_obj)
        return nil unless font_dict.is_a?(Hash)

        to_unicode_ref = font_dict['/ToUnicode']

        # Some PDFs may put ToUnicode on descendant font dictionaries.
        if !to_unicode_ref && font_dict['/DescendantFonts'].is_a?(Array)
          font_dict['/DescendantFonts'].each do |desc_ref|
            desc = to_dict(resolve_object(desc_ref))
            if desc && desc['/ToUnicode']
              to_unicode_ref = desc['/ToUnicode']
              break
            end
          end
        end
        return nil unless to_unicode_ref

        stream_data = stream_from_ref(to_unicode_ref)
        return nil unless stream_data && !stream_data.empty?

        parse_tounicode_cmap(stream_data)
      rescue StandardError => e
        Logger.warn("PdfParser", "get_tounicode_map failed: #{e.message}")
        nil
      end

      def stream_from_ref(ref)
        if ref.is_a?(String) && ref =~ /\A(\d+)\s+(\d+)\s+R\z/
          return get_stream_data($1.to_i)
        end

        resolved = resolve_object(ref)
        if resolved.is_a?(String) && resolved =~ /\A(\d+)\s+(\d+)\s+R\z/
          return get_stream_data($1.to_i)
        end

        nil
      end

      def parse_tounicode_cmap(data)
        text = data.to_s.dup
        text.force_encoding(Encoding::BINARY) if text.respond_to?(:force_encoding)

        map = {}
        code_lens = {}

        # beginbfchar ... endbfchar
        text.scan(/beginbfchar(.*?)endbfchar/m).each do |match|
          section = match[0].to_s
          section.scan(/<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>/) do |src_hex, dst_hex|
            src_bytes = [src_hex].pack('H*')
            utf8 = unicode_hex_to_utf8(dst_hex)
            next if utf8.nil? || utf8.empty?
            map[src_bytes] = utf8
            code_lens[src_bytes.bytesize] = true
          end
        end

        # beginbfrange ... endbfrange
        text.scan(/beginbfrange(.*?)endbfrange/m).each do |match|
          section = match[0].to_s
          section.each_line do |line|
            s = line.strip
            next if s.empty?

            # Form: <srcLo> <srcHi> <dstStart>
            if s =~ /<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>/
              src_lo = $1
              src_hi = $2
              dst_start = $3

              src_lo_i = src_lo.to_i(16)
              src_hi_i = src_hi.to_i(16)
              dst_i = dst_start.to_i(16)
              src_hex_len = [src_lo.length, src_hi.length].max
              dst_hex_len = [dst_start.length, 4].max

              idx = 0
              (src_lo_i..src_hi_i).each do |src_i|
                src_hex = src_i.to_s(16).rjust(src_hex_len, '0')
                src_bytes = [src_hex].pack('H*')
                dst_hex = (dst_i + idx).to_s(16).rjust(dst_hex_len, '0')
                utf8 = unicode_hex_to_utf8(dst_hex)
                unless utf8.nil? || utf8.empty?
                  map[src_bytes] = utf8
                  code_lens[src_bytes.bytesize] = true
                end
                idx += 1
              end
              next
            end

            # Form: <srcLo> <srcHi> [<dst1> <dst2> ...]
            if s =~ /<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*\[(.+)\]/
              src_lo = $1
              src_hi = $2
              arr = $3.to_s
              dsts = arr.scan(/<([0-9A-Fa-f]+)>/).flatten
              next if dsts.empty?

              src_lo_i = src_lo.to_i(16)
              src_hi_i = src_hi.to_i(16)
              src_hex_len = [src_lo.length, src_hi.length].max

              idx = 0
              (src_lo_i..src_hi_i).each do |src_i|
                break if idx >= dsts.length
                src_hex = src_i.to_s(16).rjust(src_hex_len, '0')
                src_bytes = [src_hex].pack('H*')
                utf8 = unicode_hex_to_utf8(dsts[idx])
                unless utf8.nil? || utf8.empty?
                  map[src_bytes] = utf8
                  code_lens[src_bytes.bytesize] = true
                end
                idx += 1
              end
            end
          end
        end

        return nil if map.empty?
        {
          map: map,
          code_lengths: code_lens.keys.sort.reverse
        }
      rescue StandardError => e
        Logger.warn("PdfParser", "parse_tounicode_cmap failed: #{e.message}")
        nil
      end

      def unicode_hex_to_utf8(hex)
        h = hex.to_s.gsub(/[^0-9A-Fa-f]/, '')
        return "" if h.empty?
        h = "0#{h}" if h.length.odd?
        bytes = [h].pack('H*')

        begin
          txt = bytes.dup.force_encoding(Encoding::UTF_16BE).encode(
            Encoding::UTF_8,
            invalid: :replace,
            undef: :replace,
            replace: ''
          )
          return txt unless txt.empty?
        rescue StandardError => e
          Logger.warn("PdfParser", "unicode_hex_to_utf8 UTF-16BE conversion failed: #{e.message}")
        end

        bytes.encode(Encoding::UTF_8, Encoding::BINARY, invalid: :replace, undef: :replace, replace: '')
      rescue StandardError => e
        Logger.warn("PdfParser", "unicode_hex_to_utf8 failed: #{e.message}")
        ""
      end

      # ---------------------------------------------------------------
      # Object value parsing
      # ---------------------------------------------------------------
      def parse_object_value(raw, obj_num = nil)
        # Strip "X Y obj" prefix if present
        text = raw.sub(/\A\s*\d+\s+\d+\s+obj\s*/, '').sub(/\s*endobj\s*\z/, '').strip

        if text.start_with?('<<')
          return parse_dict_string(text)
        elsif text.start_with?('[')
          return parse_array_string(text)
        else
          return text
        end
      end

      # ---------------------------------------------------------------
      # Dictionary parsing
      # ---------------------------------------------------------------
      def extract_dict(text)
        start = text.index('<<')
        return '' unless start
        stop = pdf_compound_end(text, start) || text.length
        text[start...stop]
      end

      def parse_dict_string(text)
        tokenize_dict(extract_dict(text))
      end

      def tokenize_dict(text)
        dict = {}
        return dict unless text

        # Remove outer << >>
        inner = text.sub(/\A\s*<<\s*/, '').sub(/\s*>>\s*\z/, '')

        tokens = tokenize_pdf(inner)
        i = 0
        while i < tokens.length
          token = tokens[i]
          if token.start_with?('/')
            key = token
            i += 1
            value = collect_value(tokens, i)
            i = value[:next_index]
            dict[key] = value[:value]
          else
            i += 1
          end
        end
        dict
      end

      def parse_trailer_dict(text)
        dict_text = extract_dict(text)
        tokenize_dict(dict_text)
      end

      # ---------------------------------------------------------------
      # Array parsing
      # ---------------------------------------------------------------
      def parse_array_string(text)
        start = text.index('[')
        return [] unless start
        stop = pdf_compound_end(text, start)
        return [] unless stop
        tokenize_array(text[start + 1...stop - 1])
      end

      def tokenize_array(inner)
        tokens = tokenize_pdf(inner)
        result = []
        i = 0
        while i < tokens.length
          val = collect_value(tokens, i)
          result << val[:value]
          i = val[:next_index]
        end
        result
      end

      # Index just past a literal string, comment, or hex string that
      # starts at j. nil when j is ordinary PDF syntax. The scan always
      # moves forward so a delimiter loop cannot spin.
      def skip_pdf_delimited_atom(text, j)
        len = text.length
        return nil if j.nil? || j >= len
        char = text[j]
        if char == '('
          return end_of_pdf_literal(text, j)
        end
        if char == '%'
          eol = text.index(/[\r\n]/, j) || len
          nxt = eol + 1
          return nxt > j ? nxt : nil
        end
        if char == '<' && (j + 1 >= len || text[j + 1] != '<')
          end_hex = text.index('>', j)
          return end_hex ? end_hex + 1 : len
        end
        nil
      end

      def end_of_pdf_literal(text, start)
        len = text.length
        depth = 1
        j = start + 1
        while j < len && depth > 0
          if text[j] == '\\'
            j += 2
            next
          end
          if text[j] == '('
            depth += 1
          elsif text[j] == ')'
            depth -= 1
          end
          j += 1
        end
        j > start ? j : start + 1
      end

      # ---------------------------------------------------------------
      # PDF tokenizer
      # ---------------------------------------------------------------
      def tokenize_pdf(text)
        tokens = []
        i = 0
        len = text.length

        while i < len
          c = text[i]

          # Skip whitespace
          if c =~ /[\s\x00]/
            i += 1
            next
          end

          # Comment
          if c == '%'
            eol = text.index(/[\r\n]/, i) || len
            i = eol + 1
            next
          end

          # Name
          if c == '/'
            j = i + 1
            while j < len && text[j] !~ /[\s\[\]<>(){}\/\%]/
              j += 1
            end
            tokens << text[i...j]
            i = j
            next
          end

          # Delimiters inside literal strings, hex strings and comments are
          # data, not array/dictionary boundaries.
          if c == '('
            j = pdf_literal_end(text, i)
            tokens << text[i...j]
            i = j
            next
          end

          if c == '<' && text[i + 1] != '<'
            stop = text.index('>', i + 1)
            j = stop ? stop + 1 : len
            tokens << text[i...j]
            i = j
            next
          end

          if c == '[' || (c == '<' && text[i + 1] == '<')
            j = pdf_compound_end(text, i) || len
            tokens << text[i...j]
            i = j
            next
          end

          if c == ']'
            i += 1
            next
          end

          if c == '>' && text[i+1] == '>'
            i += 2
            next
          end

          # Number, keyword, or reference
          j = i
          while j < len && text[j] !~ /[\s\[\]<>(){}\/\%]/
            j += 1
          end
          tokens << text[i...j] if j > i
          # An unmatched delimiter in malformed input must never leave this
          # loop at the same position, notably after a truncated literal string.
          i = j > i ? j : i + 1
        end

        tokens
      end

      # Exclusive end of a PDF literal string. Skipping each escape pair
      # handles escaped parentheses AND even runs of backslashes correctly.
      def pdf_literal_end(text, start)
        depth = 1
        i = start + 1
        while i < text.length && depth > 0
          if text[i] == '\\'
            i += 2
            next
          end
          depth += 1 if text[i] == '('
          depth -= 1 if text[i] == ')'
          i += 1
        end
        [i, text.length].min
      end

      # Iterative matching of arrays/dictionaries, shared by all object-entry
      # paths. Literal/hex strings and comments are opaque to the delimiter
      # stack. Nil means an unterminated compound; no scan can stall.
      def pdf_compound_end(text, start)
        stack = [text[start] == '[' ? ']' : '>>']
        i = start + (stack.first == ']' ? 1 : 2)
        while i < text.length
          c = text[i]
          if c == '%'
            i = text.index(/[\r\n]/, i) || text.length
          elsif c == '('
            i = pdf_literal_end(text, i)
          elsif c == '<' && text[i + 1] != '<'
            stop = text.index('>', i + 1)
            i = stop ? stop + 1 : text.length
          elsif c == '['
            stack << ']'
            i += 1
          elsif text[i, 2] == '<<'
            stack << '>>'
            i += 2
          elsif c == ']' && stack.last == ']'
            stack.pop
            i += 1
            return i if stack.empty?
          elsif text[i, 2] == '>>' && stack.last == '>>'
            stack.pop
            i += 2
            return i if stack.empty?
          else
            i += 1
          end
        end
        nil
      end

      def collect_value(tokens, index)
        return { value: nil, next_index: index + 1 } if index >= tokens.length

        token = tokens[index]

        # Check for indirect reference: "X Y R"
        if token =~ /\A\d+\z/ && index + 2 < tokens.length &&
           tokens[index + 1] =~ /\A\d+\z/ && tokens[index + 2] == 'R'
          ref = "#{token} #{tokens[index + 1]} R"
          return { value: ref, next_index: index + 3 }
        end

        # Nested dict
        if token.start_with?('<<')
          return { value: tokenize_dict(token), next_index: index + 1 }
        end

        # Array
        if token.start_with?('[')
          inner = token[1..-1]
          inner = inner.sub(/\]\z/, '') if inner.end_with?(']')
          return { value: tokenize_array(inner), next_index: index + 1 }
        end

        # Boolean / null
        return { value: true, next_index: index + 1 } if token == 'true'
        return { value: false, next_index: index + 1 } if token == 'false'
        return { value: nil, next_index: index + 1 } if token == 'null'

        # Number
        if token =~ /\A[+-]?\d*\.?\d+\z/
          return { value: token, next_index: index + 1 }
        end

        # Default: return as string
        { value: token, next_index: index + 1 }
      end

      # ---------------------------------------------------------------
      # Utility: dict coercion
      # ---------------------------------------------------------------
      def to_dict(obj)
        return obj if obj.is_a?(Hash)
        if obj.is_a?(String)
          if obj.include?('<<')
            return parse_dict_string(obj)
          end
        end
        nil
      end

      def parse_array_nums(val)
        if val.is_a?(Array)
          return val.map { |v| v.to_s.to_f }
        elsif val.is_a?(String)
          arr = parse_array_string(val)
          return arr.map { |v| v.to_s.to_f }
        end
        []
      end

      def parse_array_ints(val)
        parse_array_nums(val).map(&:to_i)
      end

    end
  end
end
