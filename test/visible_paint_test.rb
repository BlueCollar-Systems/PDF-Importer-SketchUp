require 'minitest/autorun'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/content_stream_parser'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/visible_paint'

class VisiblePaintTest < Minitest::Test
  Importer = BlueCollarSystems::PDFVectorImporter
  Parser = Importer::ContentStreamParser
  Paint = Importer::VisiblePaint
  Page = [0, 0, 100, 100].freeze

  def test_later_cover_preserves_native_hatch_fill_and_dimension_gaps
    raw = 'q 10 10 80 80 re W n 0.8 g 10 10 80 80 re f 1 w 0 50 m 100 50 l S Q ' +
      '[7 3] 2 d 5 55 m 95 55 l S 1 g 40 30 20 40 re f 0 56 m 100 56 l S'
    input = Parser.new([raw], nil).parse
    pieces = Paint.prepare(input, Page)
    fills = pieces.select { |p| p.source_paint_order == input.first.source_paint_order }
    assert_equal 5600, fills.inject(0) { |sum,p| l,b,r,t = Importer::StrokeClipping.rectangle(p.subpaths); sum+(r-l)*(t-b) }
    wire = pieces.find { |p| p.source_paint_order == input[2].source_paint_order }
    painted = Paint.segments(wire, [[5,55],[95,55]], false, Page, true)
    assert_equal [[5,10],[13,20],[23,30],[33,40],[63,70],[73,80],[83,90],[93,95]], painted.map { |a,b| [a[0].round(8),b[0].round(8)] }
    assert_nil pieces.last.source_visibility_covers
    assert_nil input[2].source_visibility_covers
  end

  def test_form_qualified_alpha_and_perimeter
    raw = '0 50 m 100 50 l S /Thin gs 40 30 20 40 re f'
    state = {'/Thin'=>{:alpha=>0.5,:mask_clear=>true,:blend_normal=>true}}
    input = Parser.new([raw],nil,{},state).parse
    assert_nil Paint.prepare(input,Page).first.source_visibility_covers
    assert_equal [[[0,30],[95,30]]], Paint.cut_segment([[0,30],[95,30]],[40,30,60,70])
  end

  def test_graphics_state_dash_parameters_round_trip
    objects = Object.new
    def objects.resolve_object(value); value; end
    effect = Parser.fill_opacity_effect({'/D'=>[[7,3],2],'/LW'=>2}, objects)
    paths = Parser.new(['q /S gs 5 55 m 95 55 l S Q 5 56 m 95 56 l S'],nil,{}, {'/S'=>effect}).parse
    assert_equal [[7,3],2], paths.first.dash_pattern
    assert_equal 2, paths.first.line_width
    assert_equal 1, paths.last.line_width
    assert paths.first.source_stroke_style_proven
    refute Parser.fill_opacity_effect({'/D'=>[[-1],2]}, objects)[:stroke_style_proven]
  end

  def test_clipped_opaque_inset_cuts_only_earlier_polygon_fill
    polygon = '0 0 m 12 0 l 12 4 l 4 4 l 4 12 l 0 12 l h B '
    inset = 'q 0 0 6 12 re W n 1 g 2 1 8 2 re f Q '
    earlier, cover, later = paths = Parser.new([polygon + inset + polygon],nil).parse
    cells = Paint.inset_cells(paths,Page)
    assert_equal [earlier.object_id], cells.keys
    area = cells.fetch(earlier.object_id).inject(0) do |sum,loop|
      sum + Importer::VectorStrokeFootprint.area2(loop).abs / 2
    end
    assert_equal 72, area
    assert earlier.stroke
    refute cells.key?(later.object_id)
    cover.source_fill_opacity = 0.5
    assert_empty Paint.inset_cells(paths,Page)
  end

  def test_spanning_stroke_partitions_inset_at_source_width
    raw = '0 0 15 15 re B 1 g 2 4 10 5 re f 2 w 0 G 12 6 m 2 6 l S'
    paths = Parser.new([raw],nil).parse
    ink = {}
    fills = Paint.inset_cells(paths, Page, ink)
    white = fills.fetch(paths[1].object_id).map { |cell| Paint.bounds(cell) }
    assert_equal [[2,4,12,5],[2,7,12,9]], white.sort
    assert_equal [[2,5,12,7]], ink.fetch(paths[2].object_id).map { |cell| Paint.bounds(cell) }
    covered = Parser.new([raw + ' 5 5 2 2 re f'],nil).parse
    ink = {}
    Paint.inset_cells(covered, Page, ink)
    assert_empty ink
  end
end
