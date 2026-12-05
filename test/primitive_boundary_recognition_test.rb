require 'minitest/autorun'

src = File.expand_path('../extracted/sketchup_ext/bc_pdf_vector_importer', __dir__)
%w[cli generic_classifier document_profiler generic_recognizer recognizer].each do |file|
  require File.join(src, file)
end

class PrimitiveBoundaryRecognitionTest < Minitest::Test
  Importer = BlueCollarSystems::PDFVectorImporter
  TRIANGLE = '144 144 m 360 144 l 360 360 l'

  def analyze(stream, scale = 1.0)
    path = Importer::ContentStreamParser.new([stream], nil).parse.fetch(0)
    page = Importer::PrimitiveExtractor.extract([path], [], [0, 0, 612, 792], 1, scale: scale)
    primitive = page.primitives.fetch(0)
    [Importer::CLI.primitive_to_h(primitive), Importer::Recognizer.run(page, mode: :generic)[:generic]]
  end

  def test_near_closed_open_stroke_has_no_exported_area_or_recognized_boundary
    [0.5, 1.0, 36.0].each do |scale|
      primitive, recognition = analyze("#{TRIANGLE} 144.0288 144 l S", scale)
      assert_equal :polyline, primitive[:type].to_sym
      assert_equal false, primitive[:closed]
      assert_nil primitive[:area]
      assert_in_delta 2.0004 * scale, primitive[:points].last[0], 1e-12
      assert_empty recognition.closed_boundaries
      assert_equal 0, recognition.page_profile.closed_loop_count
    end
  end

  def test_tiny_open_tail_survives_cleanup_after_returning_to_start
    primitive, recognition = analyze("#{TRIANGLE} 144 144 l 144.0288 144 l S")
    assert_equal false, primitive[:closed]
    assert_equal [[2.0, 2.0], [2.0004, 2.0]], primitive[:points].last(2)
    assert_nil primitive[:area]
    assert_empty recognition.closed_boundaries
  end

  def test_closed_operators_exact_returns_and_filled_contours_still_have_area
    ['s', 'h S', '144 144 l S', 'f', 'f*', 'B', 'B*', 'b', 'b*'].each do |ending|
      primitive, recognition = analyze("#{TRIANGLE} #{ending}")
      assert_equal :closed_loop, primitive[:type].to_sym, ending
      assert_equal true, primitive[:closed], ending
      assert_in_delta 4.5, primitive[:area], 1e-12, ending
      assert_equal 1, recognition.closed_boundaries.length, ending
      assert_in_delta 4.5, recognition.closed_boundaries.first[:area], 1e-12, ending
    end
  end
end
