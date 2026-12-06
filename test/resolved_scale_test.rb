#!/usr/bin/env ruby

require 'minitest/autorun'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/primitives'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/dimension_parser'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/resolved_scale'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/import_run_control'

class ResolvedScaleTest < Minitest::Test
  M = BlueCollarSystems::PDFVectorImporter

  def page_with_text(raw, insertion, tags = [])
    txt = M::NormalizedText.new(
      1, raw, raw.upcase, insertion, nil, 0.12, 0.0, 'Arial', 1, tags
    )
    M::PageData.new(1, 36.0, 24.0, [], [txt], [], [])
  end

  def test_ratio_scale_1_to_50
    page = page_with_text('SCALE 1:50', [30.0, 4.0], [:scale_like, :titleblock_like])
    scale = M::ResolvedScaleDetect.resolve(page)
    assert scale.confidence > 0.7
    assert_in_delta 50.0, scale.factor, 0.01
  end

  def test_architectural_scale_quarter_inch
    page = page_with_text('1/4" = 1\'-0"', [30.0, 3.0], [:scale_like, :titleblock_like])
    scale = M::ResolvedScaleDetect.resolve(page)
    assert scale.confidence > 0.7
    assert_in_delta 48.0, scale.factor, 0.5
  end

  def test_mixed_fraction_and_engineering_scales
    mixed = M::ResolvedScaleDetect.resolve(
      page_with_text('1-1/2" = 1\'-0"', [30.0, 3.0], [:scale_like, :titleblock_like])
    )
    assert_in_delta 8.0, mixed.factor, 0.01

    eng = M::ResolvedScaleDetect.resolve(
      page_with_text('1" = 10\'', [30.0, 3.0], [:scale_like, :titleblock_like])
    )
    assert_in_delta 120.0, eng.factor, 0.01
  end

  def test_spacing_and_repeat_count_notes_rejected_as_scale
    notes = [
      "10@11=9'-2",
      "12@11=11'-0",
      "11@11=10'-1",
      "8@4=2'-8",
      "3@4=1'-0",
      '10 @ 11" = 9\'-2"',
      '10 SP @ 4" = 3\'-4"',
      '10 TREADS @ 11" = 9\'-2"',
      '6X11=5\'-6"',
      '6 x 11" = 5\'-6"',
      '(10) @ 11" = 9\'-2"',
      '10 BALUSTERS @ 4" = 3\'-4"',
      '10 SPCS @ 11" = 9\'-2"',
      '17R @ 7" = 9\'-11"',
      '16T @ 11" = 14\'-8"',
      '3 @ 1/2 in = 1 1/2 inches',
      '3 SPACES @ 1 ft 6 in. = 4 ft 6 in.',
      "11 = 9'-2",
      'EQ 4 = 12',
      '4/15/2025 8:30:00 AM'
    ]
    notes.each do |note|
      scale = M::ResolvedScaleDetect.resolve(
        page_with_text(note, [30.0, 3.0], [:scale_like, :titleblock_like])
      )
      assert_equal 'default', scale.source, "expected default for #{note}"
      assert_equal 0.0, scale.confidence, "expected 0.0 confidence for #{note}"
      assert_equal 'no_scale_detected', scale.fallback_reason, "expected fallback for #{note}"
    end
  end

  def test_spacing_note_on_same_line_preserves_real_scale
    scale = M::ResolvedScaleDetect.resolve(
      page_with_text("10@11=9'-2 SCALE: 1/4\" = 1'-0\"", [30.0, 3.0], [:scale_like, :titleblock_like])
    )
    sheet_dim = M::ResolvedScaleDetect.resolve(
      page_with_text('24X36 SHEET: 1/4" = 1\'-0"', [30.0, 3.0], [:scale_like, :titleblock_like])
    )
    plate_dim = M::ResolvedScaleDetect.resolve(
      page_with_text('PL 3/8 X 6 - SCALE: 1" = 1\'-0"', [30.0, 3.0], [:scale_like, :titleblock_like])
    )
    assert_in_delta 48.0, scale.factor, 0.01
    assert_equal 'titleblock', scale.source
    assert_in_delta 48.0, sheet_dim.factor, 0.01
    assert_in_delta 12.0, plate_dim.factor, 0.01
  end

  def test_spacing_regex_stays_linear_on_long_letter_runs_and_preserves_word_x_scales
    ['1 ' + ('A' * 5000), '1 ' + ('X' * 5000), '1 ' + ('A.' * 2500)].each do |payload|
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      cleaned = M::ResolvedScaleDetect.without_non_scale_context(payload)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      assert_equal payload, cleaned
      assert elapsed < 0.5, "spacing regex took #{elapsed}s on #{payload.length} chars"
    end

    assert_in_delta 16.0, M::ResolvedScaleDetect.resolve(
      page_with_text('2 BOX 3/4" = 1\'-0"', [30.0, 3.0], [:scale_like, :titleblock_like])
    ).factor, 0.01
    assert_in_delta 48.0, M::ResolvedScaleDetect.resolve(
      page_with_text('TYP 2 APPROX 1/4" = 1\'-0"', [30.0, 3.0], [:scale_like, :titleblock_like])
    ).factor, 0.01
    assert_in_delta 12.0, M::ResolvedScaleDetect.resolve(
      page_with_text('DETAIL 2 MAX 1" = 1\'-0"', [30.0, 3.0], [:scale_like, :titleblock_like])
    ).factor, 0.01
  end

  def test_fractional_spacing_preserves_an_independent_drawing_scale
    [
      ['SCALE: 1:25', 25],
      ['SCALE: 1:25; 3 @ 1/2 in = 1 1/2 inches', 25],
      ['3 @ 1/2 in = 1 1/2 inches; SCALE: 1:25', 25],
      ['4 x 4 POST; 1/4" = 1\'-0"', 48],
      ['3 @ 1/2 inch = 1 1/2 inches; 1/4" = 1\'-0"', 48]
    ].each do |note, expected|
      scale = M::ResolvedScaleDetect.resolve(
        page_with_text(note, [30.0, 3.0], [:scale_like, :titleblock_like])
      )
      assert_equal 'titleblock', scale.source, note
      assert_in_delta expected, scale.factor, 0.01, note
    end
  end

  def test_default_when_no_scale_text
    page = M::PageData.new(1, 36.0, 24.0, [], [], [], [])
    scale = M::ResolvedScaleDetect.resolve(page)
    assert_equal 1.0, scale.factor
    assert_equal 'no_scale_detected', scale.fallback_reason
  end

  def test_merge_best_keeps_higher_confidence
    low = M::ResolvedScale.new(1.0, '1:1', 'default', 0.0, 'no_scale_detected')
    high = M::ResolvedScale.new(50.0, '1:50', 'titleblock', 0.9, nil)
    merged = M::ResolvedScaleDetect.merge_best(
      M::ResolvedScaleDetect.to_hash(low),
      high
    )
    assert_in_delta 50.0, merged[:factor], 0.01
  end

  def test_orchestrator_merge_stats_does_not_sum_resolved_scale_or_leak_fallback
    orch = M::ImportRunControl::PageOrchestrator.allocate
    agg = {}
    orch.send(:merge_stats!, agg, {
      :primitives => 100,
      :resolved_scale => { :factor => 48.0, :notation => '1/4"=1\'-0"', :source => 'titleblock', :confidence => 0.98 }
    })
    orch.send(:merge_stats!, agg, {
      :primitives => 200,
      :resolved_scale => { :factor => 48.0, :notation => '1/4"=1\'-0"', :source => 'titleblock', :confidence => 0.98 }
    })
    orch.send(:merge_stats!, agg, {
      :primitives => 50,
      :resolved_scale => { :factor => 1.0, :notation => '1:1', :source => 'default', :confidence => 0.0, :fallback_reason => 'no_scale_detected' }
    })
    assert_equal 350, agg[:primitives]
    assert_in_delta 48.0, agg[:resolved_scale][:factor], 0.001
    assert_in_delta 0.98, agg[:resolved_scale][:confidence], 0.001
    assert_nil agg[:resolved_scale][:fallback_reason]
  end
end
