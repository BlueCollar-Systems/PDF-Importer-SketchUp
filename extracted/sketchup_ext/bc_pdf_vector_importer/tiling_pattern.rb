# Coloured PDF tiling patterns built from opaque vector marks in pattern space.
require_relative 'content_stream_parser'
require_relative 'bezier'
require_relative 'visible_paint'

module BlueCollarSystems
  module PDFVectorImporter
    module TilingPattern
      class Unsupported < StandardError; end
      Paint = VectorStrokeFootprint
      MAX_TILES = 4096
      MAX_MARKS = 100_000

      class CellParser < ContentStreamParser
        OPERATORS = %w[q Q cm w J j M d g G rg RG k K m l c v y h re W W* n
                       f F f* S s B B* b b*].freeze
        private
        def handle_operator(op, operands)
          raise Unsupported, "unsupported tile operator #{op}" unless OPERATORS.include?(op)
          if op == 'd'
            # The general parser coerces unknown array members to zero. A
            # malformed gap must never become a continuous band of paint.
            unless operands.map { |t| t[:type] } == [:array, :number] &&
                   operands.first[:value][1...-1].split.all? { |n| n =~ PdfColorSpace::NUMBER }
              raise Unsupported, 'invalid tile dash operands'
            end
          end
          super
        end
      end

      module_function

      def read(binding)
        raise Unsupported, 'unresolved pattern resource' unless binding.is_a?(Array)
        objects, ref = binding
        dict = objects.dict(ref)
        unless dict && objects.number(dict['/PatternType']) == 1 && objects.number(dict['/PaintType']) == 1
          raise Unsupported, 'expected a coloured Type 1 tiling pattern'
        end
        bbox = objects.numbers(dict['/BBox'])
        step = %w[/XStep /YStep].map { |key| objects.number(dict[key]) }
        matrix = objects.numbers(dict.fetch('/Matrix', [1,0,0,1,0,0]))
        unless StrokeClipping.finite_box?(bbox) && step.all? { |n| n && n.finite? && n != 0 } &&
            matrix && matrix.size == 6 && matrix.all?(&:finite?) && determinant(matrix) != 0
          raise Unsupported, 'invalid pattern bounds, matrix or step'
        end
        step.map!(&:abs)
        raise Unsupported, 'overlapping tile cells' if bbox[2]-bbox[0] > step[0] || bbox[3]-bbox[1] > step[1]
        bytes = objects.stream(ref)
        raise Unsupported, 'missing or oversized pattern stream' unless bytes && bytes.bytesize <= 2_000_000
        parser = CellParser.new([bytes], nil)
        paths = parser.parse
        raise Unsupported, 'non-vector tile content' unless parser.nonpath_paint_orders.empty?
        if paths.inject(0) { |count,path| count + path.subpaths.size } > 1024
          raise Unsupported, 'pattern cell contour budget exceeded'
        end
        dash_budget = { :remaining => MAX_MARKS }
        marks = paths.flat_map { |path| cell_marks(path, bbox, dash_budget) }
        { :bbox=>bbox, :step=>step, :matrix=>matrix, :marks=>marks }
      end

      def determinant(m)
        m[0]*m[3] - m[1]*m[2]
      end

      def map(m, x, y)
        [m[0]*x + m[2]*y + m[4], m[1]*x + m[3]*y + m[5]]
      end

      def inverse(m, point)
        x, y = point[0]-m[4], point[1]-m[5]
        det = determinant(m)
        [(m[3]*x-m[2]*y)/det, (m[0]*y-m[1]*x)/det]
      end

      def points(sub)
        loop = []
        sub.segments.each do |segment|
          if segment.type == :curve
            loop.concat(Bezier.cubic_to_points(*segment.points, :max_segments=>8, :tolerance=>0.03).drop(1))
          else
            loop << segment.points.last
          end
        end
        loop.pop if loop.size > 1 && loop.first == loop.last
        loop
      end

      def convex_hull(points)
        sorted = points.uniq.sort
        halves = [sorted, sorted.reverse].map do |list|
          hull = []
          list.each do |p|
            while hull.size >= 2 && Paint.cross(Paint.sub(hull[-1], hull[-2]), Paint.sub(p, hull[-1])) <= 0
              hull.pop
            end
            hull << p
          end
          hull[0...-1]
        end
        halves.flatten(1)
      end

      def stroke_polygons(stroke, sub, line, clip, dash_budget)
        dash = stroke.dash_pattern
        if !dash || dash.first.empty?
          return Paint.plan(stroke, line, sub.closed, clip, sub.source_point_stroke)[:polygons]
        end
        if sub.closed || line.size != 2 || sub.segments.map(&:type) != [:move, :line]
          raise Unsupported, 'dashed tile stroke requires a single straight segment per subpath'
        end

        # Walk the full segment in its original stroke metric, including the
        # prefix outside the cell. Clip the painted width and caps afterwards.
        runs = StrokeClipping.visible_segments(line, false, VisiblePaint.bounds(line), dash, stroke.ctm)
        cost = stroke.line_cap == 1 ? 1 + 2 * Paint::ROUND_SEGMENTS : 1
        dash_budget[:remaining] -= runs.size * cost
        raise Unsupported, 'tile dash budget exceeded' if dash_budget[:remaining] < 0
        solid = stroke.dup
        solid.dash_pattern = nil
        runs.flat_map do |pair|
          pieces = Paint.plan(solid, pair, false, clip)[:polygons]
          # A single clipped capsule is convex. Collapse only its own cap
          # triangles so the host gets one face per dash and retains the gaps.
          pieces.size > 1 ? [convex_hull(pieces.flatten(1))] : pieces
        end
      end

      def cell_marks(path, bbox, dash_budget = { :remaining => MAX_MARKS })
        clip = StrokeClipping.effective_bounds(path.source_fill_clip || path.source_stroke_clip, bbox)
        return [] if clip == :empty
        outlines = path.subpaths.map { |sub| points(sub) }
        fills = []
        strokes = []
        bounds = []
        stroke = path.dup
        stroke.fill = false
        path.subpaths.each_with_index do |sub, i|
          loop = outlines[i]
          raise Unsupported, 'pattern cell vertex budget exceeded' if loop.size > 1024
          fill = path.fill && loop.size >= 3 && !sub.source_collinear
          if fill
            hull = convex_hull(loop)
            unless (Paint.area2(hull) - Paint.area2(loop).abs).abs <= 1.0e-8 * [Paint.area2(hull),1].max
              raise Unsupported, 'nonconvex tile mark'
            end
            box = VisiblePaint.bounds(loop)
            raise Unsupported, 'overlapping compound tile contours' if bounds.any? { |other| VisiblePaint.overlap?(box,other) }
            bounds << box
          end
          polygons = if path.stroke
                       stroke_polygons(stroke, sub, loop, clip, dash_budget)
                     else
                       []
                     end
          if fill && sub.closed && path.stroke && path.fill_color == path.stroke_color
            # The clipped union of a convex fill and its same-colour solid
            # stroke is convex. Drop the internal edges of the offset strips.
            outline = Paint.clip_polygon(loop, clip) + polygons.flatten(1)
            polygons = outline.empty? ? [] : [convex_hull(outline)]
          elsif fill
            fills << [path.fill_color, Paint.clip_polygon(loop, clip)]
          end
          polygons.each { |polygon| strokes << [path.stroke_color, polygon] }
        end
        (fills + strokes).select { |_,polygon| polygon.size >= 3 && Paint.area2(polygon) != 0 }.map do |rgb, polygon|
          polygon = polygon.map { |x,y| [x.to_f,y.to_f] }
          [rgb, polygon, VisiblePaint.bounds(polygon)]
        end
      end

      # Clip a convex painted mark to a convex owner cell. Vertices on the
      # boundary remain shared with adjacent cells.
      def clip_convex(polygon, cell)
        cell.each_with_index do |b,i|
          a = cell[i-1]
          edge = Paint.sub(b,a)
          output = []
          polygon.each_with_index do |q,j|
            p = polygon[j-1]
            dp = Paint.cross(edge, Paint.sub(p,a))
            dq = Paint.cross(edge, Paint.sub(q,a))
            if (dp < 0) != (dq < 0)
              output << Paint.add(p, Paint.mul(Paint.sub(q,p), dp.to_f/(dp-dq)))
            end
            output << q if dq >= 0
          end
          polygon = output
          break if polygon.empty?
        end
        polygon.uniq
      end

      def owner_cells(path, page)
        raise Unsupported, 'nonopaque pattern owner' unless path.source_fill_opacity == 1
        clip = StrokeClipping.effective_bounds(path.clip_fill_rule ? nil : path.source_fill_clip, page)
        return [] if clip == :empty
        loops = path.subpaths.map { |sub| points(sub) }
        rule = path.clip_fill_rule || path.fill_rule
        boundary = SvgRegionBoundary.normalize([{ :loops=>loops, :fill_rule=>rule }], :svg)
        raise Unsupported, 'unresolved pattern fill contour' unless boundary
        shells, holes = boundary.partition { |loop| SvgRegionBoundary.signed_area2(loop) > 0 }
        regions = shells.sort_by { |shell| SvgRegionBoundary.signed_area2(shell) }.map { |shell| { :loops=>[shell] } }
        holes.each do |hole|
          parent = regions.find { |region| SvgRegionBoundary.winding(hole.first, region[:loops].first) != 0 }
          raise Unsupported, 'unbound hole in pattern fill' unless parent
          parent[:loops] << hole
        end
        PlanarRegionPartition.partition(regions, []).map do |part|
          Paint.clip_polygon(part[:loop].map { |x,y,_| [x.to_f,y.to_f] }, clip)
        end.select { |cell| cell.size >= 3 && Paint.area2(cell) != 0 }
      end

      def each_tile(spec, path, page)
        bbox, step, matrix = spec.values_at(:bbox, :step, :matrix)
        remaining = MAX_MARKS
        tile_count = 0
        owner_cells(path, page).each do |owner|
          cell = owner.map { |p| inverse(matrix,p) }
          cell.reverse! if Paint.area2(cell) < 0
          l,b,r,t = VisiblePaint.bounds(cell)
          xs = (((l-bbox[2])/step[0]).floor+1)..(((r-bbox[0])/step[0]).ceil-1)
          ys = (((b-bbox[3])/step[1]).floor+1)..(((t-bbox[1])/step[1]).ceil-1)
          next if xs.size == 0 || ys.size == 0
          tile_count += xs.size * ys.size
          raise Unsupported, 'pattern repeat budget exceeded' if tile_count > MAX_TILES
          xs.each do |i|
            ys.each do |j|
              dx,dy = i*step[0],j*step[1]
              local = cell.map { |x,y| [x-dx,y-dy] }
              extent = VisiblePaint.bounds(local)
              remaining -= spec[:marks].size
              raise Unsupported, 'pattern mark budget exceeded' if remaining < 0
              marks = []
              spec[:marks].each do |rgb, loop, box|
                next unless VisiblePaint.overlap?(extent, box)
                polygon = clip_convex(loop,local)
                next if polygon.size < 3 || Paint.area2(polygon).abs < 1.0e-12
                marks << [rgb, polygon.map { |x,y| map(matrix,x+dx,y+dy) }]
              end
              yield marks unless marks.empty?
            end
          end
        end
      end
    end
  end
end
