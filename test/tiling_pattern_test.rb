require 'minitest/autorun'
require 'tmpdir'
require_relative 'support/synthetic_pdf_builder'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/pdf_parser'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/tiling_pattern'

class TilingPatternTest < Minitest::Test
  Importer = BlueCollarSystems::PDFVectorImporter
  Pattern = Importer::TilingPattern
  Parser = Importer::ContentStreamParser
  Page = [0,0,40,40].freeze

  def with_pattern(owner, cell, matrix = '1 0 0 1 0 0', step = '4')
    dict = "/Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 4 4] " +
      "/XStep #{step} /YStep 4 /Matrix [#{matrix}] /Resources << >>"
    bodies = ['<< /Type /Catalog /Pages 2 0 R >>',
      '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] /Resources << /Pattern 6 0 R >> /Contents 4 0 R >>',
      SyntheticPdfBuilder.stream_object('',owner), SyntheticPdfBuilder.stream_object(dict,cell),
      '<< /Grid 5 0 R >>']
    Dir.mktmpdir do |dir|
      parser = Importer::PDFParser.new(SyntheticPdfBuilder.write(File.join(dir,'tiles.pdf'), bodies))
      parser.parse
      paths = Parser.new(parser.page_data(1)[:content_streams],parser).parse
      yield paths
    end
  end

  def marks(path)
    output = []
    Pattern.each_tile(Pattern.read(path.source_fill_pattern),path,Page) { |list| output.concat(list) }
    output
  end

  def test_scoped_resource_affine_phase_spacing_and_clipped_stroke
    # A one-unit band across each cell becomes a vertical band after rotation.
    # The active clip crosses two complete bands and cuts a third band in half.
    owner = 'q 3.5 0 10 8 re W n /Pattern cs /Grid scn 0 0 16 12 re B Q 0 0 1 1 re f'
    with_pattern(owner,'1 0 0 RG 1 w -2 1.5 m 6 1.5 l S','0 1 -1 0 1 0','-4') do |paths|
      assert_nil paths.last.source_fill_pattern
      assert paths.first.stroke
      painted = marks(paths.first)
      assert painted.all? { |color,_| color == [1,0,0] }
      boxes = painted.map { |_,loop| Importer::VisiblePaint.bounds(loop) }
      assert_equal [[3.5,4.0],[7.0,8.0],[11.0,12.0]], boxes.map { |l,b,r,t| [l,r] }.uniq.sort
      assert_in_delta 20, painted.inject(0) { |a,(_,loop)| a + Pattern::Paint.area2(loop).abs/2 }, 1.0e-7
    end
  end

  def test_transparent_cell_repeats_inside_concave_path_with_no_closing_border
    owner = '/Pattern cs /Grid scn 1 1 m 11 1 l 11 5 l 5 5 l 5 11 l 1 11 l h f'
    cell = '0 .5 0 rg 1 1 2 2 re f'
    with_pattern(owner,cell) do |paths|
      painted = marks(paths.first)
      assert_equal 5, painted.size
      assert_in_delta 20, painted.inject(0) { |a,(_,loop)| a + Pattern::Paint.area2(loop).abs/2 }, 1.0e-7
      assert painted.all? { |_,loop| loop.all? { |x,y| x <= 5 || y <= 5 } }
    end
  end

  def test_background_then_curved_ink_and_graphics_state_restore
    owner = '/Pattern cs /Grid scn q 0 g 0 0 4 4 re f Q 0 0 4 4 re f'
    cell = '.7 g 0 0 4 4 re f 0 g 1 2 m 1 3 3 3 3 2 c 3 1 1 1 1 2 c h f'
    with_pattern(owner,cell) do |paths|
      assert_nil paths.first.source_fill_pattern
      painted = marks(paths.last)
      assert_equal [[0.7]*3,[0]*3], painted.map(&:first)
      assert_operator painted.last.last.size, :>, 6
    end
  end

  def test_missing_or_nonvector_cell_does_not_claim_solid_paint
    with_pattern('/Pattern cs /Missing scn 0 0 4 4 re f /Grid scn 0 0 4 4 re f','/Im Do') do |paths|
      paths.each { |path| assert_raises(Pattern::Unsupported) { marks(path) } }
    end
  end

  def test_evenodd_owner_leaves_counter_open
    with_pattern('/Pattern cs /Grid scn 0 0 12 12 re 4 4 4 4 re f*','0.4 g 0 0 4 4 re f') do |paths|
      painted = marks(paths.first)
      assert_in_delta 128, painted.inject(0) { |area,(_,loop)| area + Pattern::Paint.area2(loop).abs/2 }, 1.0e-7
      refute painted.any? { |_,loop| Importer::VisiblePaint.overlap?([4,4,8,8], Importer::VisiblePaint.bounds(loop)) }
    end
  end
end
