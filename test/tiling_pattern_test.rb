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

  def test_cell_clip_repeats_without_clipping_later_paint_after_restore
    cell = 'q 1 0 1 4 re W n 0 g 0 0 4 4 re f Q 1 0 0 rg 3 1 0.5 2 re f'
    with_pattern('/Pattern cs /Grid scn 0 0 8 4 re f', cell) do |paths|
      boxes = marks(paths.first).map { |rgb, loop| [rgb, Importer::VisiblePaint.bounds(loop)] }
      assert_equal [[[0,0,0], [1,0,2,4]], [[1,0,0], [3,1,3.5,3]],
                    [[0,0,0], [5,0,6,4]], [[1,0,0], [7,1,7.5,3]]], boxes
    end
  end

  def test_straight_dashes_leave_gaps_in_each_repeated_cell
    cell = '[1 1] 0 d 1 w 0 2 m 4 2 l S'
    with_pattern('/Pattern cs /Grid scn 0 0 12 12 re f', cell) do |paths|
      boxes = marks(paths.first).map { |_, loop| Importer::VisiblePaint.bounds(loop) }
      expected = [0,2,4,6,8,10].product([2,6,10]).map { |x,y| [x,y-0.5,x+1,y+0.5] }
      assert_equal expected, boxes.sort
    end
  end

  def test_dash_phase_precedes_cell_clip_and_width_survives_outside_centerline
    # Double x only. The odd dash array repeats as [0.5 0.5] in source units.
    # The cell clip admits only the bottom quarter of each one-unit stroke.
    cell = '0.25 1.5 3.5 0.25 re W n 2 0 0 1 0 0 cm [0.5] 0.25 d 1 w -1 2 m 3 2 l S'
    with_pattern('/Pattern cs /Grid scn 0 0 8 4 re f', cell) do |paths|
      boxes = marks(paths.first).map { |_, loop| Importer::VisiblePaint.bounds(loop) }
      expected = [[0.25,0.5],[1.5,2.5],[3.5,3.75]]
      assert_equal [0,4].flat_map { |dx|
        expected.map { |l,r| [l+dx,1.5,r+dx,1.75] }
      }, boxes.sort
    end
  end

  def test_dash_square_cap_is_clipped_after_expansion
    cell = '1.25 0 2 4 re W n [1 3] 0 d 2 J 1 w 0 2 m 4 2 l S'
    with_pattern('/Pattern cs /Grid scn 0 0 4 4 re f', cell) do |paths|
      boxes = marks(paths.first).map { |_, loop| Importer::VisiblePaint.bounds(loop) }
      assert_equal [[1.25,1.5,1.5,2.5]], boxes
    end
  end

  def test_dash_phase_restarts_at_each_subpath_in_its_own_direction
    cell = '[1 1] 0.25 d 0.5 w 4 1 m 0 1 l 0 3 m 4 3 l S'
    with_pattern('/Pattern cs /Grid scn 0 0 4 4 re f', cell) do |paths|
      boxes = marks(paths.first).map { |_, loop| Importer::VisiblePaint.bounds(loop) }
      assert_equal [[3.25,4],[1.25,2.25],[0,0.25],
                    [0,0.75],[1.75,2.75],[3.75,4]], boxes.map { |l,_,r,_| [l,r] }
    end
  end

  def test_round_caps_keep_separate_dash_faces_and_open_gaps
    cell = '1 J 0.5 w [1 1] 0.5 d 0 2 m 4 2 l S'
    with_pattern('/Pattern cs /Grid scn 0 0 4 4 re f', cell) do |paths|
      loops = marks(paths.first).map(&:last)
      assert_equal [[0,0.75],[1.25,2.75],[3.25,4]],
                   loops.map { |loop| loop.map(&:first).minmax }
      # Two units of stroke and four polygonal semicircles of radius 0.25.
      n = Pattern::Paint::ROUND_SEGMENTS
      area = loops.inject(0) { |sum, loop| sum + Pattern::Paint.area2(loop).abs / 2 }
      assert_in_delta 1 + n * Math.sin(Math::PI / n) / 8, area, 1.0e-10
    end
  end

  def test_bad_gap_and_excessive_round_dash_expansion_are_rejected
    ['[1 /bad] 0 d', '1 J [0.001 0.001] 0 d'].each do |style|
      with_pattern('/Pattern cs /Grid scn 0 0 4 4 re f', style + ' 0 1 m 4 1 l S') do |paths|
        assert_raises(Pattern::Unsupported) { marks(paths.first) }
      end
    end
  end

  def test_unsupported_dash_geometry_never_turns_into_solid_ink
    ['0 1 m 2 1 l 2 3 l S', '0 1 m 1 1 2 1 3 1 c S', '0 0 3 3 re S'].each do |paint|
      with_pattern('/Pattern cs /Grid scn 0 0 4 4 re f', '[1 1] 0 d ' + paint) do |paths|
        assert_raises(Pattern::Unsupported) { marks(paths.first) }
      end
    end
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
