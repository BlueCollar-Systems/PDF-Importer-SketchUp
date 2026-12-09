# Native stroke and fill geometry visible through later, opaque CAD rectangles.
require File.join(File.dirname(__FILE__), 'stroke_clipping')
require File.join(File.dirname(__FILE__), 'vector_stroke_footprint')

module BlueCollarSystems
  module PDFVectorImporter
    module VisiblePaint
      module_function

      # Only flatten masks when the page uses ordinary device paint. Forms,
      # layers, patterns and compositing resources keep their original paths.
      def simple_page?(parser, page_number)
        ref = parser.pages.fetch(page_number - 1)
        dict = parser.send(:to_dict, parser.resolve_object(ref))
        resources = parser.send(:page_resource_dictionary, dict)
        return false unless dict && !dict.key?('/Group') && resources.is_a?(Hash)
        objects = PdfColorSpace::Objects.new(parser)
        return false unless ordinary_resources?(resources, objects, ['/XObject'])
        return true unless resources.key?('/XObject')
        forms = objects.dict(resources['/XObject'])
        forms && forms.values.all? do |ref|
          form = objects.dict(ref)
          next false unless form && form['/Subtype'] == '/Form' && !form.key?('/Group') &&
            !form.key?('/OC') && ref.to_s =~ /\A(\d+)\s+\d+\s+R\z/
          stream = parser.get_stream_data(Regexp.last_match(1).to_i)
          # An OCR producer may put text in a Form alongside ordinary page paths.
          # A Form that can paint paths, images or shadings needs its own clip scope.
          next false unless stream.is_a?(String) && ContentStreamParser.scan_operators(
            stream, %w[S s f F f* B B* b b* BI Do sh]) { } == 0
          !form.key?('/Resources') || ordinary_resources?(objects.dict(form['/Resources']), objects, [])
        end
      rescue ArgumentError, IndexError, TypeError
        false
      end

      def ordinary_resources?(resources, objects, extra)
        return false unless resources && (resources.keys - ['/Font','/ProcSet','/ExtGState'] - extra).empty?
        return true unless resources.key?('/ExtGState')
        states = objects.dict(resources['/ExtGState'])
        states && states.values.all? do |value|
          state = objects.dict(value)
          # Overprint, transfer functions and soft masks require a compositor.
          state && (state.keys - %w[/Type /CA /ca /LW /D /LC /LJ /ML /Font]).empty?
        end
      end

      def overlap?(a, b)
        a[0] < b[2] && b[0] < a[2] && a[1] < b[3] && b[1] < a[3]
      end

      def bounds(points)
        xs, ys = points.map(&:first), points.map { |p| p[1] }
        [xs.min, ys.min, xs.max, ys.max]
      end

      # Four non-overlapping strips around the intersection.
      def outside(box, cover)
        return [box] unless overlap?(box, cover)
        x, y, u, v = box
        l, t, r, b = [x,cover[0]].max, [y,cover[1]].max, [u,cover[2]].min, [v,cover[3]].min
        [[x,y,l,v], [r,y,u,v], [l,y,r,t], [l,b,r,v]].select { |a| a[0]<a[2] && a[1]<a[3] }
      end

      def cells(box, page)
        xy = lambda { |v, axis| [[((v-page[axis])*16.0/(page[axis+2]-page[axis])).floor, 0].max, 15].min }
        (xy.call(box[0],0)..xy.call(box[2],0)).each do |x|
          (xy.call(box[1],1)..xy.call(box[3],1)).each { |y| yield(x*16+y) }
        end
      end

      def rect_path(path, box)
        l,b,r,t = box
        corners = [[l,b],[r,b],[r,t],[l,t]]
        segment = ContentStreamParser::Segment
        parts = [segment.new(:move,[corners.first])]
        corners.each_with_index { |a,i| parts << segment.new(:line,[a,corners[(i+1)%4]]) }
        copy = path.dup
        copy.subpaths = [ContentStreamParser::SubPath.new(parts,true)]
        copy
      end

      def prepare(paths, page)
        return paths unless StrokeClipping.finite_box?(page) && page[0]<page[2] && page[1]<page[3]
        grid = Hash.new { |h,k| h[k] = [] }
        paths.each do |p|
          next unless p.fill && p.source_fill_opacity == 1 && p.source_clip_clear &&
            !p.layer_name && p.source_paint_order
          rect = StrokeClipping.rectangle(p.subpaths)
          if rect
            record = [p.source_paint_order, rect]
            cells(rect,page) { |cell| grid[cell] << record }
          end
        end
        return paths if grid.empty?
        has_hatches = paths.any? do |path|
          clip = path.source_stroke_clip
          path.stroke && clip && clip[:rectangles] && !clip[:rectangles].empty?
        end
        paths.flat_map do |p|
          next [p] if p.layer_name || !p.source_paint_order || p.subpaths.empty?
          fill_rect = has_hatches && p.fill && !p.stroke && !p.clip_fill_rule &&
            StrokeClipping.rectangle(p.subpaths)
          stroke = !p.fill && p.stroke && p.line_cap == 0 && p.source_stroke_style_proven &&
            p.source_stroke_ctm_proven && p.subpaths.all? { |sub| !sub.closed &&
              sub.segments.all? { |seg| [:move,:line].include?(seg.type) } }
          next [p] unless fill_rect || stroke
          if fill_rect
            clip = p.source_fill_clip
            next [p] unless p.source_clip_clear || (clip && clip[:rectangles])
            next [p] if fill_rect[0] <= page[0] && fill_rect[1] <= page[1] &&
              fill_rect[2] >= page[2] && fill_rect[3] >= page[3]
            clipped = StrokeClipping.effective_bounds(clip, page, fill_rect)
            next [] if clipped == :empty
            box = clipped
          else
            points = p.subpaths.flat_map { |sub| sub.segments.flat_map(&:points) }
            next [p] if points.empty?
            box = bounds(points)
          end
          nearby = []
          cells(box,page) { |cell| nearby.concat(grid.fetch(cell,[])) }
          covers = nearby.uniq.select { |order,rect| (order <=> p.source_paint_order) == 1 && overlap?(box,rect) }.map(&:last)
          next [p] if covers.empty?
          if fill_rect
            pieces = [box]
            covers.each do |cover|
              pieces = pieces.flat_map { |part| outside(part,cover) }
              break if pieces.empty? || pieces.size > 1024
            end
            pieces.size > 1024 ? [p] : pieces.map { |part| rect_path(p,part) }
          else
            copy = p.dup
            copy.source_visibility_covers = covers
            [copy]
          end
        end
      end

      def cut_segment(pair, box)
        a,b = pair
        # A source line on the perimeter stays visible to the existing builder.
        return [pair] unless overlap?(bounds(pair), box)
        cut = StrokeClipping.line(a,b,box)
        return [pair] unless cut
        pieces = []
        # PDF dash distances are floats: a boundary shared by the cover and
        # a dash may differ by a few ulps after source-space interpolation.
        epsilon = 8 * Float::EPSILON * ([1.0] + a.map(&:abs) + b.map(&:abs)).max
        pieces << [a,cut.first] if (a[0]-cut.first[0]).abs > epsilon || (a[1]-cut.first[1]).abs > epsilon
        pieces << [cut.last,b] if (b[0]-cut.last[0]).abs > epsilon || (b[1]-cut.last[1]).abs > epsilon
        pieces
      end

      def segments(path, points, closed, clip, map_dashes)
        covers = path.respond_to?(:source_visibility_covers) && path.source_visibility_covers
        return nil if !covers || closed || points.length < 2
        original = StrokeClipping.visible_segments(points,false,clip)
        return nil unless original.any? { |pair| covers.any? { |box| cut_segment(pair,box) != [pair] } }
        dash = map_dashes && path.dash_pattern
        parts = dash ? StrokeClipping.visible_segments(points,false,clip,dash,path.ctm) : original
        covers.each { |box| parts = parts.flat_map { |pair| cut_segment(pair,box) } }
        parts
      end

      def footprint(polygons, covers)
        return polygons unless covers
        covers.each do |cover|
          polygons = polygons.flat_map do |poly|
            box = bounds(poly)
            next [poly] unless overlap?(box,cover)
            outside(box,cover).map { |part| VectorStrokeFootprint.clip_polygon(poly,part) }.
              select { |p| p.size >= 3 && VectorStrokeFootprint.area2(p) > 0 }
          end
        end
        polygons
      end
    end
  end
end
