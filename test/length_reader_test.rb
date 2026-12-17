# encoding: utf-8
# test/length_reader_test.rb
# Drawing-text readers share the length rules of Tag Logic and Steel Logic. Ruby 2.2 compatible.

require 'minitest/autorun'
B = File.expand_path('../../extracted/sketchup_ext/bc_pdf_vector_importer', __FILE__)
require File.join(B, 'primitives')
require File.join(B, 'dimension_parser')
require File.join(B, 'parts_bootstrap')
require File.join(B, 'resolved_scale')

class LengthReaderTest < Minitest::Test
  IMPORTER = BlueCollarSystems::PDFVectorImporter

  def linear(text)
    parsed = IMPORTER::DimensionParser.parse(text)
    return nil unless parsed.kind == :linear
    parsed.value * { :in => 1.0, :MM => 1 / 25.4, :CM => 1 / 2.54, :M => 1 / 0.0254 }.fetch(parsed.units, 0)
  end

  def test_feet_are_never_dropped
    ['10ft 6 1/2 in', "10'-6-1/2\"", "10\u2019 - 6\u00bd\u201d", "LENGTH 10'-6 1/2\"", "10'-6 1/2\" LONG",
     '10 ft. 6 1/2 in. TYP'].each { |text| assert_in_delta 126.5, linear(text), 1e-6, text }
  end

  def test_part_of_a_number_is_never_the_length
    { '3,200 mm' => 3200 / 25.4, '25,4 mm' => 1.0, '.5 mm' => 0.5 / 25.4, 'GAP .5 mm MAX' => 0.5 / 25.4,
      'TOTAL 3,200 mm' => 3200 / 25.4, '3 m 200 mm' => 3200 / 25.4, '3-1/2"' => 3.5, '.5"' => 0.5
    }.each { |text, inches| assert_in_delta inches, linear(text), 1e-6, text }
    ['1,250 cm', "10' - 18\"", "10'-61/2\"", '61/2"'].each { |text| assert_nil linear(text), text }
  end

  def test_metric_keeps_the_unit_on_the_drawing
    parsed = IMPORTER::DimensionParser.parse('25 cm')
    assert_equal [25.0, :CM], [parsed.value, parsed.units]
    parsed = IMPORTER::DimensionParser.parse('406.4 mm')
    assert_equal [406.4, :MM], [parsed.value, parsed.units]
  end

  def test_hole_counts_and_marks_stay_as_they_were
    parsed = IMPORTER::DimensionParser.parse('4-13/16 DIA')
    assert_equal [4, :diameter, 0.8125], [parsed.quantity, parsed.kind, parsed.value]
    assert_nil linear('10-6')
    assert_nil linear('10-6"')
    assert_nil linear('55 FT-LB')
    assert_nil linear('100 FT2')
  end

  def test_bom_lengths
    { "W8X31 10'-6-1/2\"" => 126.5, "W8X31 10\u2019-6\u201d" => 126.0, 'W8X31 10ft - 6in' => 126.0,
      "L3X3X1/4X5'-6\"" => 66.0, "10.5' PIPE" => 126.0, 'PL 3/8 X 4' => nil }.each do |text, inches|
      value = IMPORTER::PartsBootstrap.extract_length(text)
      inches ? assert_in_delta(inches, value, 1e-3, text) : assert_nil(value, text)
    end
  end

  def test_lengths_as_pdf_text_prints_them
    { "EL.21'-4\"" => 256.0, "EL.9'-7\"3/8" => 115.375, "X 0'-5 34/ X 2'-1 12/" => 5.75,
      "STD X 0'-4 38/ 77z123" => 4.375, "3'-858/" => nil, "4'-21116" => nil, '10-ft 6 in LG' => 126.0,
      "X 0'-5 716" => nil, "9'-8 1316" => nil, "7 2 ' 0 \"" => nil, "1/2\"=3'-0\" 3/8\"=2'-0\"" => 36.0 }.each do |text, inches|
      value = IMPORTER::LengthReader.find_feet_inches(text)
      inches ? assert_in_delta(inches, value, 1e-9, text) : assert_nil(value, text)
    end
    ['31/2', "5'-0516", '6-03/4', '2. IN ALL ROOMS', '4. "NOTE" BELOW', 'GRADE 50 IN ACCORDANCE'].each { |text| assert_nil linear(text), text }
  end

  def test_scales
    { "\u00bd\"=1'-0\"" => 24.0, '1/4"=12"' => 48.0, "1\"=10'" => 120.0, "1-1/2\"=1'-0\"" => 8.0 }.each do |text, factor|
      assert_in_delta factor, IMPORTER::ResolvedScaleDetect.enlargement_from_text(text), 1e-9, text
      assert_in_delta factor, IMPORTER::ResolvedScaleDetect.factor_from_arch_match(IMPORTER::LengthReader.plain_marks(text))[0], 1e-9, text
    end
  end

  def test_in_before_a_size_word_is_an_inch_mark
    ['6 in x 4 in', '6 IN LG', '6 IN O.C.'].each { |text| assert_in_delta 6.0, linear(text), 1e-9, text }
  end

  def test_a_scale_that_could_mean_two_sizes_is_refused
    assert_nil IMPORTER::ResolvedScaleDetect.enlargement_from_text("11/2\"=1'-0\"")
    assert_nil IMPORTER::ResolvedScaleDetect.factor_from_arch_match("11/2\"=1'-0\"")
    assert_in_delta 48.0, IMPORTER::ResolvedScaleDetect.enlargement_from_text("1/4''=1'-0''"), 1e-9
  end

  def test_binary_pdf_text_does_not_raise
    assert_nil IMPORTER::LengthReader.read_length("10\xFF".dup.force_encoding('ASCII-8BIT')).inches
    assert_in_delta 126.0, IMPORTER::LengthReader.read_length("10'-6\"".dup.force_encoding('ASCII-8BIT')).inches, 1e-9
  end
end
