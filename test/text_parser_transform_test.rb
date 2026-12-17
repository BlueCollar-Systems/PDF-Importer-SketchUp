#!/usr/bin/env ruby

require 'minitest/autorun'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/text_parser'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/nominal_text_scanner'

class TextParserTransformTest < Minitest::Test
  TP = BlueCollarSystems::PDFVectorImporter::TextParser

  def parse_items(stream)
    TP.new([stream], {}, strict_text_fidelity: true).parse
  end

  def assert_origins(expected, streams)
    items = TP.new(streams, {}, strict_text_fidelity: true).parse
    anchors = BlueCollarSystems::PDFVectorImporter::NominalTextScanner.scan(streams)
    assert_equal expected, items.map { |item| [item.x, item.y] }
    assert_equal expected, anchors.map { |anchor| [anchor.x, anchor.y] }
  end

  def test_leading_starts_at_zero_and_td_sets_signed_leading_in_text_space
    assert_origins([[10,20],[10,20],[34,22],[58,22],[52,22]], [
      %q{BT /F1 10 Tf 0 1 -2 0 10 20 Tm (A) Tj T* (B) Tj 2 -12 TD (C) Tj},
      %q{/F1 8 Tf (D) ' -3 TL 0 0 (E) " ET}
    ])
  end

  def test_leading_survives_text_objects_and_graphics_state_restore
    assert_origins([[15,65],[10,47],[10,34]], [
      'BT /F1 10 Tf 23 TL ET q 1 0 0 1 5 7 cm BT 12 TL 10 70 Td T* (A) Tj ET',
      %q{Q BT 10 70 Td <42> ' 0 10 Td 0 0 <43> " ET}
    ])
  end

  def test_ctm_transforms_text_position_and_angle
    item = parse_items(
      'q 0 1 -1 0 100 200 cm BT /F1 12 Tf 1 0 0 1 10 20 Tm (A) Tj ET Q'
    ).first

    assert_equal 'A', item.text
    assert_in_delta 80.0, item.x, 1e-6
    assert_in_delta 210.0, item.y, 1e-6
    assert_in_delta(-90.0, item.angle, 1e-6)
  end

  def test_q_restore_removes_ctm_for_later_text
    items = parse_items(
      'q 0 1 -1 0 100 200 cm BT /F1 12 Tf 1 0 0 1 10 20 Tm (A) Tj ET Q ' \
      'BT /F1 12 Tf 1 0 0 1 10 20 Tm (B) Tj ET'
    )
    item = items.find { |candidate| candidate.text == 'B' }

    refute_nil item
    assert_in_delta 10.0, item.x, 1e-6
    assert_in_delta 20.0, item.y, 1e-6
    assert_in_delta 0.0, item.angle, 1e-6
  end
end
