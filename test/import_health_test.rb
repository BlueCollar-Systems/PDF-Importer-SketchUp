#!/usr/bin/env ruby
# test/import_health_test.rb
# Unit tests for ImportHealth helpers without SketchUp runtime.

require 'json'
require 'minitest/autorun'

module UI
  class << self
    attr_reader :last_message
  end

  def self.messagebox(msg)
    @last_message = msg
    nil
  end
end

require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/import_health'

class ImportHealthTest < Minitest::Test
  H = BlueCollarSystems::PDFVectorImporter::ImportHealth

  def test_short_path_empty
    assert_equal 'n/a', H.short_path('')
    assert_equal 'n/a', H.short_path(nil)
  end

  def test_short_path_unchanged_when_short
    path = 'C:/Projects/drawing.pdf'
    assert path.length <= 72
    assert_equal path, H.short_path(path)
  end

  def test_short_path_unchanged_at_boundary
    path = 'x' * 72
    assert_equal 72, path.length
    assert_equal path, H.short_path(path)
  end

  def test_short_path_truncates_long_paths_with_ruby22_slice
    path = 'C:/very/long/' + ('nested/' * 12) + 'import_report.json'
    assert path.length > 72, 'fixture path should exceed display limit'

    result = H.short_path(path)
    assert result.start_with?('...'), 'expected leading ellipsis'
    assert_equal 72, result.length, '3-char prefix + 69-char tail'
    assert_equal path[-69, 69], result[3..-1], 'tail must use two-arg String#[] (Ruby 2.2 safe)'
  end

  def test_failed_representation_contract_is_preserved_and_shown_loudly
    H.record!({
      pages: 1, edges: 2, text: 0, layers: [],
      import_contract_ready: {
        ready: false,
        errors: ['source_delivery_set_mismatch']
      },
      representation_fidelity: {
        ready: false,
        errors: ['source_delivery_set_mismatch']
      }
    }, 'fixture.pdf')

    assert_equal false, H.snapshot[:import_contract_ready][:ready]
    H.show
    assert_includes UI.last_message, 'QA contract: NOT READY'
    assert_includes UI.last_message, 'source_delivery_set_mismatch'
  end
end

# Import Health displays the actual report summary. A visual-review warning
# stays separate from the native delivery contract and requested text mode.
class ImportHealthTest
  def test_embedded_image_display_warning_actual_report_summary_reaches_import_health
    require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/qa_report'
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    stats = { :pages=>1,:primitives=>100,:edges=>100,:text=>1,:embedded_images=>1,
      :layers=>['PDF'],:text_mode=>:text3d,:peak_mb=>1.0,:ownership_bookkeeping=>{},
      :result_status=>'success',:requested_pages=>[1],:retained_pages=>[1],
      :embedded_image_paint_order=>[{ :page=>1,:qualified_count=>0,
        :unqualified=>[{ :image_id=>'persistent_id:42',:reason=>'clip is not one four-corner contour' }] }] }
    report = q.build_from_stats('fictional-picture.pdf',{},stats)
    # This fixture declares a separate delivery contract for UI rendering only;
    # it does not claim fictional geometry or image pixels were certified.
    stats[:import_contract_ready] = { :ready=>true }
    stats[:human_summary] = report[:extra][:human_summary]
    H.record!(stats,'fictional-picture.pdf')
    H.show
    assert_includes UI.last_message,'QA contract: READY'
    assert_includes UI.last_message,'Picture clipping or overlap remains unverified for 1 picture on page 1'
    assert_includes UI.last_message,'Content review: review'
    assert_includes UI.last_message,'1 warning recorded'
    refute_includes UI.last_message,'four-corner'
    refute_includes UI.last_message,'persistent_id:'
    assert_equal 'text3d',H.snapshot[:text_mode]
    assert_equal 'success',H.snapshot[:result_status]
  end

  def test_embedded_image_display_warning_older_health_snapshot_without_field_is_graceful
    H.record!({ :pages=>1,:edges=>100,:text=>1,:layers=>[],
      :text_mode=>:text3d,:result_status=>'success',
      :import_contract_ready=>{ :ready=>true },:human_summary=>'Imported the retained page.' },'older.pdf')
    H.show
    assert_includes UI.last_message,'QA contract: READY'
    assert_includes UI.last_message,'Imported the retained page.'
    refute_includes UI.last_message,'Picture clipping or overlap remains unverified'
  end

  def test_show_renders_symbol_keyed_text_entity_counts_and_resolved_scale
    H.record!({
      :pages => 1,
      :edges => 24,
      :text => 14,
      :layers => ['PDF'],
      :text_mode => :text3d,
      :actual_text_entity_types => {
        :count => 14,
        :entity_type => '3d_text'
      },
      :resolved_scale => {
        :factor => 48.0,
        :notation => '1/4" = 1\'-0"',
        :source => 'titleblock'
      },
      :import_contract_ready => { :ready => true }
    }, 'fictional-symbol.pdf')

    H.show
    assert_includes UI.last_message, 'Text entities: 14 as 3d_text'
    assert_includes UI.last_message, 'Scale: 1/4" = 1\'-0" (titleblock)'
    refute_includes UI.last_message, 'Scale: not resolved'
  end

  def test_show_renders_json_deserialized_string_keyed_text_entity_counts_and_resolved_scale
    entity_info = JSON.parse(JSON.generate({
      :count => 19,
      :entity_type => 'labels'
    }))
    resolved_scale = JSON.parse(JSON.generate({
      :factor => 96.0,
      :notation => '1/8" = 1\'-0"',
      :source => 'dimension_crosscheck'
    }))

    H.record!({
      :pages => 1,
      :edges => 30,
      :text => 19,
      :layers => ['PDF'],
      :text_mode => :labels,
      :actual_text_entity_types => entity_info,
      :resolved_scale => resolved_scale,
      :import_contract_ready => { 'ready' => true }
    }, 'fictional-json.pdf')

    H.show
    assert_includes UI.last_message, 'Text entities: 19 as labels'
    assert_includes UI.last_message, 'Scale: 1/8" = 1\'-0" (dimension_crosscheck)'
    refute_includes UI.last_message, 'Scale: not resolved'
  end

  def test_show_string_keyed_fallbacks_for_text_mode_and_scale_defaults
    H.record!({
      :pages => 1,
      :edges => 10,
      :text => 3,
      :layers => [],
      :text_mode => :text3d,
      :actual_text_entity_types => { 'count' => 3 },
      :resolved_scale => { 'factor' => 16.0 },
      :import_contract_ready => { :ready => true }
    }, 'fictional-fallback.pdf')

    H.show
    assert_includes UI.last_message, 'Text entities: 3 as text3d'
    assert_includes UI.last_message, 'Scale: 16.0 (resolved)'
    refute_includes UI.last_message, 'Scale: not resolved'
  end

  def test_show_omits_zero_count_text_entities_and_reports_unresolved_scale_for_string_keys
    H.record!({
      :pages => 1,
      :edges => 10,
      :text => 0,
      :layers => [],
      :text_mode => :text3d,
      :actual_text_entity_types => { 'count' => 0, 'entity_type' => '3d_text' },
      :resolved_scale => { 'factor' => nil, 'notation' => '1:10' },
      :import_contract_ready => { :ready => true }
    }, 'fictional-empty.pdf')

    H.show
    refute_includes UI.last_message, 'Text entities:'
    assert_includes UI.last_message, 'Scale: not resolved (use Scale to Real Dimensions if needed)'
  end

  def test_show_renders_qa_report_normalized_actual_text_entity_types_and_resolved_scale
    require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/qa_report'
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    stats = {
      :pages => 1,
      :primitives => 12,
      :edges => 10,
      :text => 2,
      :layers => ['PDF'],
      :text_mode => :labels,
      :peak_mb => 1.0,
      :ownership_bookkeeping => {},
      :result_status => 'success',
      :requested_pages => [1],
      :retained_pages => [1],
      :resolved_scale => {
        :factor => 48.0,
        :notation => '1/4" = 1\'-0"',
        :source => 'titleblock',
        :confidence => 0.95
      },
      :source_provenance_objects => [
        { :created_entity_type => 'native_label' },
        { :created_entity_type => 'native_label' }
      ]
    }
    report = q.build_from_stats('fictional-normalized.pdf', {}, stats)
    extra = report[:extra]
    assert_equal 2, extra[:actual_text_entity_types]['count']
    assert_equal 48.0, extra[:resolved_scale]['factor']

    stats[:actual_text_entity_types] = extra[:actual_text_entity_types]
    stats[:resolved_scale] = extra[:resolved_scale]
    stats[:import_contract_ready] = { :ready => true }
    H.record!(stats, 'fictional-normalized.pdf')

    H.show
    assert_includes UI.last_message, 'Text entities: 2 as labels'
    assert_includes UI.last_message, 'Scale: 1/4" = 1\'-0" (titleblock)'
    refute_includes UI.last_message, 'Scale: not resolved'
  end
end
