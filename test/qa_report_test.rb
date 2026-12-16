#!/usr/bin/env ruby

require 'minitest/autorun'
require 'json'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/qa_report'

QAReportTextItem = Struct.new(:text, :page_number, :bbox_x0, :bbox_y0, :id)

class QAReportTest < Minitest::Test
  # Reporting fixtures exercise delivered-kind accounting, not native geometry
  # or pixel certification. The existing fidelity validator stays independent.
  def mixed_summary_stats(native_count = 61, raster_count = 7)
    {
      pages: 1, primitives: 0, edges: 0, text: native_count + raster_count,
      layers: [], text_mode: :text3d, raster_fallback_used: raster_count > 0,
      source_provenance_objects: Array.new(native_count) do
        { created_entity_type: 'source_glyph_3d_text' }
      end,
      terminal_text_delivery_records: Array.new(raster_count) do |index|
        id = "text_span:1:#{index}"
        { page: 1, source_span_ids: [id], created_entity_type: 'raster_image',
          delivered_mode: :raster, delivery_scope: :item_raster,
          resulting_entity_ids: ["persistent_id:#{index + 1}"],
          cleanup_outcome: :not_required, real_raster_verified: true,
          source_crop_binding_verified: true, visual_fidelity_verified: true,
          artifact_evidence: { source_span_id: id, page_number: 1,
            source_crop_binding_verified: true } }
      end,
      text_renderers: raster_count > 0 ? [{ requested_mode: :text3d,
        delivered_mode: :raster, degraded: true, count: raster_count,
        reason: 'source_item_identity_unavailable' }] : []
    }
  end

  def test_mixed_native_text_and_item_images_are_not_reported_empty_or_all_raster
    qa = BlueCollarSystems::PDFVectorImporter::QAReport
    stats = mixed_summary_stats
    report = qa.build_from_stats('fictional-source.pdf', {}, stats)
    diagnostics = report[:extra][:diagnostics]
    assert_equal 0, report[:result][:primitives]
    assert_equal 68, report[:result][:text_entities]
    assert_equal 'review', diagnostics[:quality_level]
    assert_includes diagnostics[:signals], 'delivered_text_content'
    refute_includes diagnostics[:signals], 'no_vector_geometry_created'
    assert_equal({ requested: '3d_text', delivered: 'raster',
      reason: 'source_item_identity_unavailable', count: 7 }, report[:fallback][:text])
    assert diagnostics[:recommended_actions].any? { |s| s.include?("7 fallback items requested as '3d_text' were delivered as 'raster'") }
    assert diagnostics[:recommended_actions].any? { |s| s.include?('other delivered content was kept') }
    refute diagnostics[:recommended_actions].any? { |s| s.include?('Vector or Hybrid') }
    summary = report[:extra][:human_summary]
    assert_includes summary, 'Text delivery: 61 source-outline 3D Text items, 7 raster image items'
    assert_includes summary, 'Content review: review'
    refute_includes summary, 'Vector content: empty'
    assert_equal 61, report[:extra][:actual_text_entity_types]['source_glyph_3d_text']
    assert_equal 7, report[:extra][:actual_text_entity_types]['raster_image']
    # Reporting counts cannot turn incomplete fictional provenance into READY.
    assert_equal false, report[:extra][:representation_fidelity][:ready]
    assert_equal false, report[:extra][:import_contract_ready][:ready]
  end

  def test_unqualified_raster_source_ink_coverage_is_plain_in_human_summary
    qa = BlueCollarSystems::PDFVectorImporter::QAReport
    stats = mixed_summary_stats(0, 1)
    stats[:raster_delivery_records] = [{ :artifact_evidence => {
      :source_bounds_evidence => { :status => 'extractor_bbox_only',
        :reason => 'source_ink_ownership_unqualified' } } }]
    report = qa.build_from_stats('fictional-source.pdf', {}, stats)
    assert_includes report[:extra][:human_summary], 'Source-ink coverage could not be checked for 1 Raster text item(s)'
    assert_includes report[:extra][:human_summary], 'may clip overhanging ink'
    records = JSON.parse(JSON.generate(report[:extra][:raster_delivery_records]))
    assert_equal 'source_ink_ownership_unqualified', records[0]['artifact_evidence']['source_bounds_evidence']['reason']
  end

  def test_native_text_without_page_path_primitives_requires_review_not_empty
    qa = BlueCollarSystems::PDFVectorImporter::QAReport
    report = qa.build_from_stats('fictional-source.pdf', {}, mixed_summary_stats(1, 0))
    assert_equal 'review', report[:extra][:diagnostics][:quality_level]
    refute_includes report[:extra][:diagnostics][:signals], 'no_vector_geometry_created'
    assert_includes report[:extra][:human_summary], 'Text delivery: 1 source-outline 3D Text item.'
  end

  def test_verified_item_images_without_embedded_images_are_reported_image_only
    qa = BlueCollarSystems::PDFVectorImporter::QAReport
    report = qa.build_from_stats('fictional-source.pdf', {}, mixed_summary_stats(0, 1))
    diagnostics = report[:extra][:diagnostics]
    assert_equal 'image_only', diagnostics[:quality_level]
    assert_includes diagnostics[:signals], 'item_raster_content_created'
    refute_includes diagnostics[:signals], 'embedded_images_extracted'
    refute_includes diagnostics[:signals], 'no_vector_geometry_created'
    assert diagnostics[:recommended_actions].any? { |s| s.include?("1 fallback item requested as '3d_text' was delivered as 'raster'") }
  end

  def test_page_raster_fallback_is_not_named_a_text_item_when_another_page_has_one_item_image
    qa = BlueCollarSystems::PDFVectorImporter::QAReport
    stats = mixed_summary_stats(1, 1)
    stats[:text_renderers][0][:page] = 1
    stats[:text_renderers] << { page: 2, requested_mode: :text3d,
      delivered_mode: :raster, degraded: true, count: 1,
      reason: 'inline image paint order requires one terminal page image' }
    fallback = qa.fallback_block(stats, stats[:text_renderers])
    assert_equal 1, qa.delivered_text_entity_counts(stats)['raster_image']
    assert_equal 1, fallback[:text][:count]
    assert_equal 'inline image paint order requires one terminal page image', fallback[:text][:reason]
    diagnostics = qa.diagnostics_block(stats, 0, stats[:text_renderers])
    assert diagnostics[:recommended_actions].any? { |s| s.include?("1 fallback item requested as '3d_text' was delivered as 'raster'") }
    refute diagnostics[:recommended_actions].any? { |s| s.include?('1 text item requested') }
  end

  def test_unverified_or_absent_delivery_records_do_not_promote_empty_content
    qa = BlueCollarSystems::PDFVectorImporter::QAReport
    stats = mixed_summary_stats(0, 1)
    stats[:terminal_text_delivery_records][0][:real_raster_verified] = false
    [stats, stats.merge(terminal_text_delivery_records: []),
      stats.merge(terminal_text_delivery_records: [], source_provenance_objects: [
        { created_entity_type: 'unrecognized_kind' }
      ])].each do |candidate|
      report = qa.build_from_stats('fictional-source.pdf', {}, candidate)
      assert_equal 'empty', report[:extra][:diagnostics][:quality_level]
      assert_includes report[:extra][:diagnostics][:signals], 'no_vector_geometry_created'
      refute_includes report[:extra][:human_summary], 'Text delivery:'
      refute report[:extra][:diagnostics][:recommended_actions].any? { |s| s.include?('1 text item requested') }
    end
  end

  def test_unresolved_source_lineweights_count_as_warnings_and_require_review_in_human_summary
    q=BlueCollarSystems::PDFVectorImporter::QAReport
    stage={:page=>2,:stroke_footprints=>{:requested_mode=>'Preserve visually',:unresolved_path_count=>2,
      :unresolved_reasons=>{'dashed stroke footprint is not yet represented'=>2},:all_source_widths_represented=>false}}
    [{:geometry_staging=>[stage]},JSON.parse(JSON.generate(:geometry_staging=>[stage]))].each do |data|
      stats={:pages=>2,:primitives=>100,:edges=>100,:text=>0,:layers=>[]}.merge(data)
      report=q.build_from_stats('fictional-source.pdf',{:import_mode=>'auto'},stats)
      assert_equal 2,report[:result][:warnings]
      assert_equal 'review',report[:extra][:diagnostics][:quality_level]
      assert_includes report[:extra][:diagnostics][:signals],'approximate_source_lineweights'
      assert_equal [2],report[:extra][:lineweight_approximations][:pages]
      assert_equal false,report[:extra][:lineweight_approximations][:whole_page_visual_fidelity_claimed]
      summary=q.build_human_summary(report)
      assert_includes summary,'Line widths remain approximate for 2 vector paths on page 2'
      refute_includes summary,'Overall fidelity:'
    end
  end
  def test_width_organization_or_successful_footprints_do_not_add_approximation_warnings
    q=BlueCollarSystems::PDFVectorImporter::QAReport
    ['Ignore','Group by lineweight','Map to tags','Preserve visually'].each do |mode|
      stage={:page=>1,:stroke_footprints=>{:requested_mode=>mode,:unresolved_path_count=>0}}
      report=q.build_from_stats('fictional-source.pdf',{:import_mode=>'auto'},:geometry_staging=>[stage])
      assert_equal 0,report[:result][:warnings]
      assert_equal 0,report[:extra][:lineweight_approximations][:unresolved_path_count]
    end
  end
  def test_ordinary_report_retains_source_qualified_display_policy_and_unqualified_scope
    qualification = [{ page: 1, source_svg_sha256: 'a' * 64,
      qualified_count: 1, unqualified: [{ image_id: 'persistent_id:9', reason: 'unproven source mask' }] }]
    ledger = [{ schema: 'bcs.decorative_display/1.0',
      policy: 'source_image_then_later_text_z_only/1.0', page: 1,
      source_pdf_sha256: 'b' * 64, image_display_z: 0.02,
      placements: [{ image_id: 'persistent_id:8', later_text: [{ root_id: 'persistent_id:7', wrapper_id: 'persistent_id:6' }] }] }]
    [{ embedded_image_paint_order: qualification, decorative_display_placements: ledger },
     { 'embedded_image_paint_order' => qualification, 'decorative_display_placements' => ledger }].each do |stats|
      report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
        'fictional-source.pdf', { import_mode: 'auto' }, stats)
      persisted = JSON.parse(JSON.generate(report))['extra']
      assert_equal JSON.parse(JSON.generate(qualification)), persisted['embedded_image_paint_order']
      assert_equal JSON.parse(JSON.generate(ledger)), persisted['decorative_display_placements']
    end
  end

  def test_report_preserves_immutable_normalized_and_salvage_lineage
    lineage = {
      original_pdf_path: 'C:/owner/original.pdf',
      original_pdf_sha256: '1' * 64,
      immutable_pdf_path: 'C:/evidence/source.pdf',
      immutable_pdf_sha256: '2' * 64,
      normalized_pdf_path: 'C:/temp/salvaged.pdf',
      normalized_pdf_sha256: '3' * 64,
      salvage_note: 'normalized damaged xref'
    }
    stats = {
      pages: 1, primitives: 1, edges: 1, text: 0, layers: [],
      text_renderers: [], source_lineage: lineage
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      lineage[:immutable_pdf_path], { import_mode: 'vector' }, stats
    )

    assert_equal JSON.parse(JSON.generate(lineage)),
                 JSON.parse(JSON.generate(report[:extra][:source_lineage]))
  end

  def test_report_binds_requested_mode_session_and_full_provenance_even_when_empty
    stats = {
      pages: 1,
      primitives: 1,
      edges: 1,
      text: 0,
      arcs: 0,
      layers: [],
      text_renderers: [],
      requested_text_mode: :labels,
      text_mode: :labels,
      import_session_id: 'session-report-1',
      source_provenance_objects: []
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.
      build_from_stats('sample.pdf', { import_mode: 'vector' }, stats)

    assert_equal 'labels', report[:extra][:requested_text_mode]
    assert_equal 'session-report-1', report[:extra][:import_session_id]
    assert_equal 'session-report-1',
                 report[:extra][:source_provenance][:import_session_id]
    assert_equal [], report[:extra][:source_provenance][:objects]
  end

  def test_report_records_exact_text_delivery_accounting
    stats = {
      pages: 2, primitives: 3, edges: 0, text: 2, arcs: 0, layers: [],
      text_renderers: [], requested_text_mode: :labels,
      text_mode: :text3d,
      text_source_span_ids: [
        'text_span:2:0', 'text_span:2:1', 'text_span:2:2'
      ],
      text_attempts: [
        { source_span_id: 'text_span:2:0', delivered_mode: :labels },
        { source_span_id: 'text_span:2:1', delivered_mode: :text3d },
        { source_span_id: 'text_span:2:2', delivered_mode: nil }
      ],
      text_delivery_failures: [
        { source_span_id: 'text_span:2:2', requested: :labels }
      ]
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.
      build_from_stats('page-two.pdf', { text_mode: :labels }, stats)
    accounting = report[:extra].fetch(:text_delivery_accounting)

    assert_equal 'labels', accounting.fetch(:requested_mode)
    assert_equal '3d_text', accounting.fetch(:effective_mode)
    assert_equal 3, accounting.fetch(:source_count)
    assert_equal 2, accounting.fetch(:delivered_count)
    assert_equal 1, accounting.fetch(:failed_count)
    assert_equal 0, accounting.fetch(:unaccounted_count)
    assert_equal true, accounting.fetch(:counts_reconciled)
    assert_equal 1, report[:extra][:text_delivery_failures].length
    assert_includes report[:extra][:diagnostics][:signals],
                    'uncertified_text_spans'
  end

  def test_builds_import_report_schema
    stats = {
      pages: 2,
      primitives: 120,
      edges: 400,
      text: 15,
      arcs: 3,
      layers: ['PDF Import', 'A-Notes'],
      elapsed_seconds: 1.25,
      text_renderers: [
        {
          page: 1, renderer: :pdftocairo, text_source: :external,
          degraded: false,
          solid_cache: {
            definition_builds: 2, instance_placements: 8
          },
          performance: {
            definition_build_ms: 4.5, instance_placement_ms: 1.25
          }
        },
        { page: 2, renderer: :labels, text_source: :internal, degraded: true }
      ],
      geometry_staging: [
        {
          page: 1,
          enabled: true,
          path_count: 5649,
          batch_count: 23,
          explode_count: 23,
          exploded_entity_count: 15134,
          builder_elapsed_ms: 18_250.75,
          explode_ms: 1_234.5
        }
      ],
      pipeline_performance: {
        text3d_render_ms: 31_250.5,
        text3d_transform_ms: 725.25,
        text3d_record_ms: 845.75,
        commit_ms: 312_500.0
      },
      page_text_sources: { 1 => :external, 2 => :internal },
      text_mode: :geometry,
      resolved_scale: {
        factor: 48.0,
        notation: '1/4" = 1\'-0"',
        source: 'titleblock',
        confidence: 0.91
      }
    }
    opts = { import_mode: 'auto' }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('sample.pdf', opts, stats)

    assert_equal 'bcs.import_report/1.1', report[:schema]
    assert_equal 'sketchup', report[:host][:app]
    assert_equal 120, report[:result][:primitives]
    assert_equal 2, report[:result][:layers]
    assert_equal 2, report[:extra][:text_renderers].length
    assert_equal 'pdftocairo', report[:extra][:text_renderers][0]['renderer']
    assert_equal 2,
                 report[:extra][:text_renderers][0]['solid_cache']['definition_builds']
    assert_in_delta 1.25,
                    report[:extra][:text_renderers][0]['performance']['instance_placement_ms'],
                    0.001
    assert_equal 23, report[:extra][:geometry_staging][0]['batch_count']
    assert_equal 15_134,
                 report[:extra][:geometry_staging][0]['exploded_entity_count']
    assert_in_delta 18_250.75,
                    report[:extra][:geometry_staging][0]['builder_elapsed_ms'],
                    0.001
    assert_in_delta 312_500.0,
                    report[:extra][:pipeline_performance]['commit_ms'],
                    0.001
    assert_in_delta 48.0, report[:extra][:resolved_scale]['factor'], 0.01
    assert_equal 'high', report[:extra][:diagnostics][:quality_level]
    assert_includes report[:extra][:diagnostics][:signals], 'good_vector_content'
    assert_includes report[:extra][:diagnostics][:signals], 'pdf_layers_preserved'
    assert_includes report[:extra][:diagnostics][:signals], 'text_mode_geometry'
    assert report[:extra][:human_summary].to_s.include?('Imported')
    assert report[:extra][:human_summary].to_s.include?('sample.pdf')
    refute_match(/\. in [0-9.]+s\./, report[:extra][:human_summary])
  end

  # PH1-SU-2 (P1-3 fleet parity): the report must be attributable evidence.
  # BOTH surfaces are asserted — the JSON importer.version value must be the
  # real extension version (never 'unknown' when metadata is loaded, which is
  # the shipped-runtime arrangement), and the human summary must carry the
  # same version substring the other hosts' summaries carry.
  def test_report_attributes_importer_version_in_json_and_human_summary
    stats = { pages: 1, primitives: 3, edges: 3, text: 1, layers: [], elapsed_seconds: 0.2 }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('sample.pdf', {}, stats)

    expected = BlueCollarSystems::PDFVectorImporter::VERSION

    json_version = report[:importer][:version].to_s
    refute_empty json_version, 'JSON importer.version must be present'
    refute_equal 'unknown', json_version,
                 'JSON importer.version must resolve the real extension version'
    assert_equal expected, json_version

    summary = report[:extra][:human_summary].to_s
    assert_includes summary, "Importer v#{expected}",
                    'human summary must attribute the importer version'
    refute_includes summary, 'Importer vunknown'
  end

  def test_records_text_degradation_in_fallback_block
    stats = {
      pages: 1,
      primitives: 1,
      edges: 1,
      text: 1,
      layers: [],
      elapsed_seconds: 0.5,
      svg_renderer_missing: true,
      text_renderers: [
        { page: 1, renderer: :labels, degraded: true, note: 'Poppler/MuPDF not found' }
      ]
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('x.pdf', {}, stats)
    assert_equal true, report[:fallback][:used]
    assert_equal 'text_degraded_missing_svg_renderer', report[:fallback][:reason]
    assert_equal ['Poppler/MuPDF not found'], report[:fallback][:notes]
    assert_equal true, report[:extra][:svg_renderer_missing]
  end

  def test_records_requested_and_delivered_text_modes_in_fallback_block
    stats = {
      pages: 1,
      primitives: 1,
      edges: 1,
      text: 1,
      layers: [],
      elapsed_seconds: 0.5,
      text_renderers: [
        {
          page: 1,
          renderer: :labels,
          mode: :labels,
          requested_mode: :text3d,
          degraded: true,
          reason: 'text3d_mesh_unavailable',
          count: 1
        }
      ]
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('x.pdf', {}, stats)

    assert_equal true, report[:fallback][:used]
    assert_equal '3d_text', report[:fallback][:text][:requested]
    assert_equal 'labels', report[:fallback][:text][:delivered]
    assert_equal 'text3d_mesh_unavailable', report[:fallback][:text][:reason]
    assert_equal 1, report[:fallback][:text][:count]
    assert_includes report[:extra][:diagnostics][:signals], 'text_mode_fallback'
  end

  def test_aggregates_matching_text_mode_fallback_counts
    stats = {
      pages: 1,
      primitives: 1,
      edges: 1,
      text: 2,
      layers: [],
      text_renderers: [
        { requested_mode: :text3d, mode: :labels, degraded: true,
          reason: 'text3d_mesh_unavailable', count: 1 },
        { requested_mode: :text3d, mode: :labels, degraded: true,
          reason: 'text3d_mesh_unavailable', count: 1 }
      ]
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('x.pdf', {}, stats)
    assert_equal 2, report[:fallback][:text][:count]
  end

  def test_writes_json_file
    stats = { pages: 1, primitives: 1, edges: 1, text: 0, layers: [], text_renderers: [] }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('x.pdf', {}, stats)
    path = File.join(Dir.tmpdir, "qa_report_test_#{Process.pid}.json")
    begin
      written = BlueCollarSystems::PDFVectorImporter::QAReport.write_json(report, path)
      assert_equal path, written
      loaded = JSON.parse(File.read(path))
      assert_equal 'bcs.import_report/1.1', loaded['schema']
    ensure
      File.delete(path) if File.exist?(path)
    end
  end

  def test_flags_interactive_pdf_actions_without_executing_them
    path = File.join(Dir.tmpdir, "qa_report_interactive_#{Process.pid}.pdf")
    File.binwrite(path, "%PDF-1.7\n1 0 obj\n<< /OpenAction 2 0 R /AA <<>> /JS (app.alert) >>\nendobj\n")
    stats = { pages: 1, primitives: 1, edges: 1, text: 0, layers: [], text_renderers: [] }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(path, {}, stats)
    flags = report[:extra][:pdf_interactive_flags]

    assert_includes flags, 'JavaScript'
    assert_includes flags, 'OpenAction'
    assert_includes flags, 'AdditionalActions'
    assert_includes report[:extra][:pdf_interactive_note], 'never executes'
  ensure
    File.delete(path) if path && File.exist?(path)
  end

  def test_records_actionable_diagnostics_for_dense_degraded_text
    stats = {
      pages: 1,
      primitives: 0,
      edges: 0,
      text: 0,
      layers: [],
      elapsed_seconds: 0.5,
      text_mode: :glyphs,
      text_source_spans: 14,
      text_glyph_estimate: 1200,
      raster_fallback_used: true,
      text_renderers: [
        { page: 1, renderer: :labels, degraded: true, note: 'Poppler/MuPDF not found' }
      ]
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('scan.pdf', {}, stats)
    diagnostics = report[:extra][:diagnostics]
    assert_equal 'empty', diagnostics[:quality_level]
    assert_includes diagnostics[:signals], 'fallback_used'
    assert_includes diagnostics[:signals], 'source_text_seen_but_no_text_entities_created'
    assert_includes diagnostics[:signals], 'dense_text_glyph_workload'
    assert diagnostics[:recommended_actions].any? { |action| action.include?('Vector or Hybrid') }
  end

  def test_clean_scale_crosscheck_is_present_for_delivery_gate
    report = {
      report_meta: { build_stamp: 'fixture-build' },
      result: { text_entities: 0 },
      extra: {
        resolved_scale: { factor: 16, source: 'titleblock', confidence: 0.98 },
        representation_fidelity: { ready: true }
      }
    }
    qa = BlueCollarSystems::PDFVectorImporter::QAReport
    qa.enrich_report_extras!(report)
    check = report[:extra][:scale_crosscheck]
    assert_equal 'ok', check['level']
    assert_empty check['reasons']
    assert_empty check['messages']
    assert_nil check['banner']
    assert_equal true, report[:extra][:import_contract_ready][:ready]

    report[:extra].delete(:scale_crosscheck)
    assert_equal false, qa.build_import_contract_ready(report)[:ready]
  end

  def test_scale_crosscheck_low_confidence
    stats = {
      pages: 1,
      primitives: 40,
      edges: 40,
      text: 0,
      layers: [],
      elapsed_seconds: 0.5,
      text_renderers: [],
      resolved_scale: {
        factor: 48.0,
        notation: '1/4" = 1\'-0"',
        source: 'titleblock',
        confidence: 0.55
      },
      generic: { title_block: true, dimensions: 4 }
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('scale.pdf', {}, stats)
    crosscheck = report[:extra][:scale_crosscheck]
    refute_nil crosscheck
    assert_includes crosscheck['reasons'], 'low_confidence'
    assert report[:extra][:human_summary].to_s.include?('Scale note:')
  end

  def test_report_parity_floor_extras
    stats = {
      pages: 1,
      primitives: 50_001,
      edges: 50_001,
      text: 10,
      layers: [],
      elapsed_seconds: 2.0,
      text_renderers: [],
      text_mode: :labels,
      font_substitution_note: 'Non-embedded PDF fonts detected.',
      resolved_scale: {
        factor: 48.0,
        notation: '1/4" = 1\'-0"',
        source: 'titleblock',
        confidence: 0.50
      },
      generic: { title_block: true, dimensions: 4 }
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('large.pdf', {}, stats)
    extra = report[:extra]
    assert extra[:human_summary].to_s.include?('large.pdf')
    assert extra[:performance_hint].to_s.include?('one page at a time')
    assert_equal 'Non-embedded PDF fonts detected.', extra[:font_substitution_note]
    refute_nil extra[:scale_crosscheck]
  end

  def test_records_heavy_page_recognition_skip
    stats = {
      pages: 1,
      primitives: 25_000,
      edges: 25_000,
      text: 4,
      layers: [],
      elapsed_seconds: 3.0,
      text_renderers: [],
      recognition_skipped_pages: [
        { page: 1, reason: 'heavy_page', primitives: 25_000, paths: 13_000, stream_mb: 31.2 }
      ]
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('heavy.pdf', {}, stats)
    extra = report[:extra]
    assert_equal 1, extra[:recognition_skipped_pages].length
    assert_equal 'heavy_page', extra[:recognition_skipped_pages][0]['reason']
    assert_includes extra[:diagnostics][:signals], 'semantic_recognition_skipped_for_speed'
  end

  def test_does_not_fabricate_actual_text_entity_types_from_requested_mode
    stats = {
      pages: 1,
      primitives: 40,
      edges: 40,
      text: 12,
      layers: [],
      elapsed_seconds: 0.8,
      text_renderers: [],
      text_mode: :labels
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('text.pdf', {}, stats)
    extra = report[:extra]
    entity = extra[:actual_text_entity_types]
    assert_nil entity
    assert_equal false,
                 extra[:import_contract_ready][:checks][:actual_text_entity_types]
    refute_nil report[:report_meta]
    assert_includes report[:report_meta][:build_stamp].to_s, 'sketchup'
  end

  def test_extraction_only_report_never_claims_host_entity_delivery
    stats = {
      pages: 1, primitives: 12, edges: 0, text: 0, layers: [],
      execution_scope: :extraction_only, extracted_text_items: 2,
      text_mode: :text3d, text_renderers: [],
      text_source_span_ids: ['text_span:1:0', 'text_span:1:1']
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'extract-only.pdf', { text_mode: :text3d }, stats
    )
    extra = report[:extra]
    assert_equal 'extraction_only', extra[:execution_scope]
    assert_equal 2, extra[:extracted_text_items]
    assert_equal 0, report[:result][:text_entities]
    assert_nil extra[:actual_text_entity_types]
    assert_equal false, extra[:representation_fidelity][:ready]
    assert_equal true, extra[:representation_fidelity][:not_applicable]
    assert_includes extra[:representation_fidelity][:errors],
                    'host_representation_delivery_not_performed'
    contract = extra[:import_contract_ready]
    assert_equal false, contract[:ready]
    assert_equal false, contract[:checks][:host_entity_delivery]
  end

  def qa_transition(source_id, from_mode, to_mode)
    {
      source_span_id: source_id,
      importer_id: 'sketchup_pdf_vector_importer',
      page_number: source_id.split(':')[1].to_i,
      scope: :item,
      category: :exact_representation_impossible,
      affirmative_impossibility: true,
      generic_failure: false,
      from_mode: from_mode,
      to_mode: to_mode,
      reason_code: :source_item_identity_unavailable,
      attempted_renderer: "#{from_mode}_source_renderer",
      created_entity_ids: [],
      cleaned_entity_ids: [],
      cleanup_outcome: :not_required,
      evidence: { fresh_inventory_evaluation: true }
    }
  end

  def qa_page_mode_stats(requested_mode, delivered_mode, page_number)
    source_id = "text_span:#{page_number}:0"
    entity_id = 'persistent_id:811'
    {
      pages: 1, selected_pages: [page_number], primitives: 1, edges: 1,
      text: 1, layers: [], text_mode: requested_mode,
      requested_text_mode: requested_mode,
      text_source_span_ids: [source_id], source_provenance_objects: [],
      fallback_transitions: [], terminal_text_delivery_records: [],
      raster_delivery_records: [], source_glyph_physical_deliveries: [],
      text_attempts: [{
        page: page_number, source_span_ids: [source_id],
        requested_mode: delivered_mode, delivered_mode: delivered_mode,
        resulting_entity_ids: [entity_id], visual_fidelity_verified: true,
        attempt_history: [{
          mode: delivered_mode, outcome: :complete,
          resulting_entity_ids: [entity_id], visual_fidelity_verified: true,
          cleanup_outcome: :not_required
        }]
      }],
      page_text_delivery_records: [{
        page: page_number, source_span_ids: [source_id],
        requested_mode: delivered_mode, delivered_mode: delivered_mode,
        resulting_entity_ids: [entity_id],
        created_entity_type: delivered_mode == :geometry ?
          'page_path_geometry' : 'glyph_outline',
        visual_fidelity_verified: true
      }]
    }
  end

  def test_representation_fidelity_rejects_record_requested_mode_spoof
    stats = qa_page_mode_stats(:labels, :geometry, 1)

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'spoof.pdf', { text_mode: :labels, pages: [1] }, stats
    )
    fidelity = report[:extra][:representation_fidelity]

    assert_equal false, fidelity[:ready]
    assert fidelity[:errors].any? { |error| error.include?('requested_mode') },
           fidelity[:errors].join(', ')
  end

  def test_representation_fidelity_rejects_span_evidence_outside_selected_pages
    stats = qa_page_mode_stats(:geometry, :geometry, 2)
    stats[:selected_pages] = [1]

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'wrong-page.pdf', { text_mode: :geometry, pages: [1] }, stats
    )
    fidelity = report[:extra][:representation_fidelity]

    assert_equal false, fidelity[:ready]
    assert fidelity[:errors].any? { |error| error.include?('selected_page') },
           fidelity[:errors].join(', ')
  end

  def test_requested_raster_rejects_self_declared_non_raster_delivery
    entity_id = 'persistent_id:812'
    record = {
      page: 1, source_span_ids: [], requested_mode: :labels,
      delivered_mode: :raster, resulting_entity_ids: [entity_id],
      created_entity_type: 'Group', real_raster_verified: true,
      visual_fidelity_verified: true, cleanup_outcome: :not_required,
      delivery_scope: :page_raster,
      delivery_basis: :explicit_full_page_raster,
      full_page_raster_request: true, semantic_text_evaluated: false
    }
    stats = {
      pages: 1, selected_pages: [1], primitives: 1, edges: 0, text: 0,
      layers: [], text_mode: :raster, requested_text_mode: :raster,
      normalized_input_sha256: 'c' * 64,
      text_source_span_ids: [], text_attempts: [],
      source_provenance_objects: [], page_text_delivery_records: [],
      terminal_text_delivery_records: [record], raster_delivery_records: [record],
      fallback_transitions: [], source_glyph_physical_deliveries: []
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'raster.pdf', { text_mode: :raster, pages: [1] }, stats
    )
    fidelity = report[:extra][:representation_fidelity]

    assert_equal false, fidelity[:ready]
    assert fidelity[:errors].any? { |error| error.include?('raster_delivery') },
           fidelity[:errors].join(', ')

    record[:requested_mode] = :raster
    record[:created_entity_type] = 'raster_image'
    record[:artifact_evidence] = {
      page_number: 1, pixel_width: 1200, pixel_height: 1600,
      png_signature_verified: true, page_binding_verified: true,
      box_binding_verified: true, content_sha256: 'b' * 64,
      content_byte_size: 48_000, source_pdf_sha256: 'c' * 64,
      source_pdf_binding_verified: true
    }
    accepted = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'raster.pdf', { text_mode: :raster, pages: [1] }, stats
    )[:extra][:representation_fidelity]
    assert_equal true, accepted[:ready], accepted[:errors].join(', ')

    record[:no_semantic_text] = true
    mislabeled = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'raster.pdf', { text_mode: :raster, pages: [1] }, stats
    )[:extra][:representation_fidelity]
    assert_equal false, mislabeled[:ready]
    assert mislabeled[:errors].any? { |error| error.include?('raster') },
           mislabeled[:errors].join(', ')
  end

  def test_source_glyph_3d_text_requires_and_accepts_complete_host_evidence
    id = 'text_span:1:0'
    entity_id = 'persistent_id:101'
    evidence = {
      placement_verified: true, rotation_verified: true,
      width_verified: true, height_verified: true,
      entity_type_verified: true, visual_fidelity_verified: true,
      source_glyph_identity_verified: true,
      positive_z_depth_verified: true
    }
    stats = {
      pages: 1, primitives: 1, edges: 0, text: 1, layers: [],
      text_mode: :text3d, text_source_span_ids: [id],
      source_provenance_objects: [{
        span_id: id, source_kind: 'text_span',
        created_entity_type: 'source_glyph_3d_text',
        resulting_entity_ids: [entity_id]
      }.merge(evidence)],
      text_attempts: [{
        source_span_id: id, requested_mode: :text3d,
        delivered_mode: :text3d, resulting_entity_ids: [entity_id],
        attempt_history: [{
          mode: :text3d, outcome: :complete,
          resulting_entity_ids: [entity_id], cleanup_outcome: :not_required
        }.merge(evidence)]
      }.merge(evidence)]
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'text3d.pdf', { text_mode: :text3d }, stats
    )
    fidelity = report[:extra][:representation_fidelity]
    assert_equal true, fidelity[:ready], fidelity[:errors].join(', ')
    assert_equal '3d_text',
                 report[:extra][:actual_text_entity_types]['entity_type']

    stats[:text_attempts][0].delete(:rotation_verified)
    failed = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'text3d.pdf', { text_mode: :text3d }, stats
    )
    assert_equal false, failed[:extra][:representation_fidelity][:ready]
  end

  def test_item_raster_fallback_requires_exact_adjacent_transition_ledger
    id = 'text_span:1:0'
    entity_id = 'persistent_id:901'
    transitions = [
      qa_transition(id, :text3d, :glyphs),
      qa_transition(id, :glyphs, :geometry),
      qa_transition(id, :geometry, :raster)
    ]
    history = transitions.map do |transition|
      {
        mode: transition[:from_mode], outcome: :failed,
        reason: transition[:reason_code], transition_proof: transition,
        created_entity_ids: [], cleaned_entity_ids: [],
        resulting_entity_ids: [], cleanup_outcome: :not_required,
        visual_fidelity_verified: false
      }
    end
    history << {
      mode: :raster, outcome: :complete,
      resulting_entity_ids: [entity_id], cleanup_outcome: :not_required,
      real_raster_verified: true, source_crop_binding_verified: true,
      visual_fidelity_verified: true
    }
    source_sha = 'd' * 64
    artifact = {
      source_span_id: id, page_number: 1,
      source_box: [10.0, 20.0, 40.0, 50.0],
      pixel_crop: [20, 40, 60, 60], pixel_width: 60, pixel_height: 60,
      png_signature_verified: true, page_binding_verified: true,
      source_crop_binding_verified: true, aspect_verified: true,
      alpha_channel_verified: true,
      transparent_background_verified: true,
      visible_pixel_verified: true,
      page_render_once_verified: true,
      page_render_content_sha256: 'e' * 64,
      content_sha256: 'f' * 64, content_byte_size: 1024,
      source_pdf_sha256: source_sha, source_pdf_binding_verified: true
    }
    stats = {
      pages: 1, primitives: 1, edges: 0, text: 1, layers: [],
      text_mode: :text3d, text_source_span_ids: [id],
      normalized_input_sha256: source_sha,
      fallback_transitions: transitions,
      source_provenance_objects: [],
      text_attempts: [{
        source_span_id: id, requested_mode: :text3d,
        delivered_mode: :raster, resulting_entity_ids: [entity_id],
        real_raster_verified: true, source_crop_binding_verified: true,
        visual_fidelity_verified: true, attempt_history: history
      }],
      terminal_text_delivery_records: [{
        page: 1, source_span_ids: [id], requested_mode: :text3d,
        delivered_mode: :raster, resulting_entity_ids: [entity_id],
        created_entity_type: 'raster_image',
        real_raster_verified: true, source_crop_binding_verified: true,
        visual_fidelity_verified: true, cleanup_outcome: :not_required,
        delivery_scope: :item_raster,
        artifact_evidence: artifact
      }]
    }
    stats[:raster_delivery_records] = [
      stats[:terminal_text_delivery_records][0].dup
    ]
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'fallback.pdf', { text_mode: :text3d }, stats
    )
    fidelity = report[:extra][:representation_fidelity]
    assert_equal true, fidelity[:ready], fidelity[:errors].join(', ')
    actual = report[:extra][:actual_text_entity_types]
    assert_equal 'raster', actual['entity_type']
    assert_equal 1, actual['raster_image']
    assert_equal 1, actual['count']

    stats[:terminal_text_delivery_records][0][:artifact_evidence][
      :alpha_channel_verified
    ] = false
    stats[:raster_delivery_records][0][:artifact_evidence][
      :alpha_channel_verified
    ] = false
    opaque = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'fallback.pdf', { text_mode: :text3d }, stats
    )[:extra][:representation_fidelity]
    assert_equal false, opaque[:ready]
    stats[:terminal_text_delivery_records][0][:artifact_evidence][
      :alpha_channel_verified
    ] = true
    stats[:raster_delivery_records][0][:artifact_evidence][
      :alpha_channel_verified
    ] = true

    stats[:fallback_transitions] = transitions.values_at(0, 2)
    broken = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'fallback.pdf', { text_mode: :text3d }, stats
    )
    assert_equal false, broken[:extra][:representation_fidelity][:ready]
    assert_includes broken[:extra][:representation_fidelity][:errors],
                    'fallback_transition_ledger_mismatch'
  end

  def test_actual_text_entity_types_follow_delivered_provenance_not_requested_mode
    stats = {
      pages: 1,
      primitives: 40,
      edges: 40,
      text: 2,
      layers: [],
      elapsed_seconds: 0.8,
      text_renderers: [],
      text_mode: :text3d,
      source_provenance_objects: [
        { created_entity_type: 'native_3d_text' },
        { created_entity_type: 'native_label' }
      ]
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('text.pdf', {}, stats)
    entity = report[:extra][:actual_text_entity_types]

    assert_equal 'mixed', entity['entity_type']
    assert_equal 2, entity['count']
    assert_equal 1, entity['native_3d_text']
    assert_equal 1, entity['native_label']
  end

  def test_builds_open_failure_report
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_open_failure(
      'bad.pdf',
      { import_mode: 'auto' },
      'not_a_pdf',
      'This file is not a valid PDF.'
    )

    assert_equal 'bcs.import_report/1.1', report[:schema]
    assert_equal true, report[:fallback][:used]
    assert_equal 'not_a_pdf', report[:fallback][:reason]
    assert_equal ['This file is not a valid PDF.'], report[:fallback][:notes]
    assert_equal 0, report[:result][:primitives]
    assert_equal 1, report[:result][:warnings]
    assert_equal 'not_a_pdf', report[:extra][:open_failure][:reason]
  end

  def test_source_provenance_summary_when_spans_recorded
    stats = {
      pages: 1,
      primitives: 10,
      edges: 20,
      text: 2,
      arcs: 0,
      layers: ['PDF Import'],
      text_renderers: [],
      elapsed_seconds: 1.0,
      text_mode: :labels,
      import_session_id: 'session-su-1',
      source_provenance_objects: [
        {
          object_id: 'text_span:1:0',
          page: 1,
          source_kind: 'text_span',
          created_entity_type: 'native_label'
        }
      ]
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'sample.pdf',
      { import_mode: 'auto', import_text: true, text_mode: :labels },
      stats
    )
    prov = report[:extra][:source_provenance]
    refute_nil prov
    assert_equal 'bcs.source_provenance/1.0', prov[:schema]
    assert_equal 'session-su-1', prov[:import_session_id]
    assert_equal 1, prov[:object_count]
  end

  def test_closed_shape_extrusion_is_disabled_without_blocking_3d_text
    stats = {
      pages: 1,
      primitives: 8,
      edges: 12,
      text: 0,
      layers: [],
      text_renderers: [],
      model_3d: {
        enabled: true,
        supported: true,
        depth_mm: 6.35,
        faces_extruded: 3
      }
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'solid.pdf',
      { import_mode: 'auto', extrude_to_3d: true, extrude_depth_mm: 6.35 },
      stats
    )

    assert_equal false, report[:extra][:model_3d]['enabled']
    assert_equal false, report[:extra][:model_3d]['supported']
    assert_equal 0, report[:extra][:model_3d]['faces_extruded']
    assert_equal 'closed_shape_extrusion_disabled',
                 report[:extra][:model_3d]['skipped_reason']
    refute_match(/3D.text|text/i,
                 report[:extra][:model_3d]['skipped_reason'])
  end

  def test_fallback_transition_proofs_and_terminal_cleanup_are_loud
    stats = {
      pages: 1, primitives: 1, edges: 0, text: 0, layers: [],
      text_renderers: [{
        page: 1, renderer: :pdftocairo_real_raster, mode: :raster,
        requested_mode: :text3d, delivered_mode: :raster,
        degraded: true, reason: 'affirmative item-specific impossibility',
        count: 1, real_raster_verified: true
      }],
      raster_fallback_used: true,
      fallback_transitions: [{
        page: 1, source_span_id: 'text_span:1:0', from_mode: :text3d,
        to_mode: :glyphs, reason_code: :source_item_identity_unavailable,
        importer_id: 'sketchup_pdf_vector_importer', page_number: 1,
        affirmative_impossibility: true, generic_failure: false,
        cleanup_outcome: :not_required
      }],
      terminal_text_delivery_records: [{
        page: 1, source_span_ids: ['text_span:1:0'],
        requested_mode: :text3d, delivered_mode: :raster,
        real_raster_verified: true, visual_fidelity_verified: true,
        cleanup_outcome: :verified, delivery_scope: :page_raster
      }],
      terminal_cleanup_events: [{
        page: 1, cleanup_outcome: :verified,
        terminal_raster_entity_id: 'persistent_id:77'
      }]
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'fallback.pdf', { text_mode: :text3d }, stats
    )

    assert report[:fallback][:used]
    assert_equal '3d_text', report[:fallback][:text][:requested]
    assert_equal 'raster', report[:fallback][:text][:delivered]
    assert_equal 1, report[:extra][:fallback_transitions].length
    assert_equal true,
                 report[:extra][:fallback_transitions][0]['affirmative_impossibility']
    assert_equal 'sketchup_pdf_vector_importer',
                 report[:extra][:fallback_transitions][0]['importer_id']
    assert_equal 1, report[:extra][:fallback_transitions][0]['page_number']
    assert_equal 1, report[:extra][:terminal_text_delivery_records].length
    assert_equal true,
                 report[:extra][:terminal_text_delivery_records][0]['real_raster_verified']
    assert_equal 'verified',
                 report[:extra][:terminal_text_delivery_records][0]['cleanup_outcome']
    assert_equal 'page_raster',
                 report[:extra][:terminal_text_delivery_records][0]['delivery_scope']
    assert_equal 'verified',
                 report[:extra][:terminal_cleanup_events][0]['cleanup_outcome']
  end


  def test_image_only_terminal_raster_is_valid_without_fabricating_text_span_ids
    stats = {
      pages: 1, primitives: 0, edges: 0, text: 0, layers: [],
      source_input_sha256: 'a' * 64,
      normalized_input_sha256: 'b' * 64,
      text_source_span_ids: [], text_attempts: [],
      source_provenance_objects: [],
      terminal_text_delivery_records: [{
        page: 1, source_span_ids: [], no_semantic_text: true,
        delivery_basis: :verified_zero_canonical_text,
        semantic_text_evaluated: true, canonical_text_item_count: 0,
        requested_mode: :text3d, delivered_mode: :raster,
        resulting_entity_ids: ['persistent_id:91'],
        created_entity_type: 'raster_image',
        real_raster_verified: true, visual_fidelity_verified: true,
        cleanup_outcome: :not_required, delivery_scope: :page_raster,
        artifact_evidence: {
          page_number: 1, png_signature_verified: true,
          page_binding_verified: true, box_binding_verified: true
        }
      }],
      empty_page_source_inspections: [{
        page: 1, source_page_number: 1, canonical_text_item_count: 0,
        immutable_pdf_sha256: 'a' * 64, rendered_pdf_sha256: 'b' * 64,
        semantic_text_extraction_complete: true,
        decoded_stream_text_operators: false,
        decoded_form_stream_text_operators: false
      }]
    }
    stats[:raster_delivery_records] = [
      stats[:terminal_text_delivery_records][0].dup
    ]

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'image-only.pdf', { text_mode: :text3d }, stats
    )
    fidelity = report[:extra][:representation_fidelity]

    assert_equal true, fidelity[:ready], fidelity[:errors].join(', ')
    assert_empty fidelity[:errors]
    diagnostics = report[:extra][:diagnostics]
    assert_equal 'image_only', diagnostics[:quality_level]
    assert_includes diagnostics[:signals], 'page_raster_content_created'
    refute_includes diagnostics[:signals], 'no_vector_geometry_created'
    assert_includes report[:extra][:human_summary], '1 full-page image'
    assert_includes report[:extra][:human_summary], 'cannot be edited separately'
    refute_includes report[:extra][:human_summary], 'image_only'
    refute_includes report[:extra][:human_summary], 'Content review: empty'
    assert_equal 0, report[:result][:text_entities]

    stats[:empty_page_source_inspections][0][
      :semantic_text_extraction_complete
    ] = false
    invalid = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'image-only.pdf', { text_mode: :text3d }, stats
    )[:extra]
    assert_equal false, invalid[:representation_fidelity][:ready]
    assert_equal 'empty', invalid[:diagnostics][:quality_level]
    refute_includes invalid[:human_summary], '1 full-page image'
  end

  def test_inline_image_terminal_page_raster_is_a_valid_source_bound_delivery
    source_sha = 'a' * 64
    artifact_sha = 'b' * 64
    lineage = {
      original_pdf_path: 'C:/owner.pdf', original_pdf_sha256: source_sha,
      immutable_pdf_path: 'C:/snapshot.pdf',
      immutable_pdf_sha256: source_sha,
      normalized_pdf_path: 'C:/snapshot.pdf',
      normalized_pdf_sha256: source_sha, salvage_note: nil
    }
    artifact = {
      page_number: 1, png_path: 'C:/page-1.png',
      content_sha256: artifact_sha
    }
    record = {
      page: 1, source_page_number: 1, source_span_ids: [],
      requested_strategy: :auto, effective_strategy: :raster,
      semantic_text_evaluated: false, inline_image_instance_count: 2,
      requested_mode: :labels, delivered_mode: :raster,
      resulting_entity_ids: ['persistent_id:91'],
      created_entity_type: 'raster_image', delivery_scope: :page_raster,
      delivery_basis: :inline_image_paint_order_requires_terminal_page_raster,
      cleanup_outcome: :not_required, explicit_request: false,
      degraded: true, real_raster_verified: true,
      visual_fidelity_verified: true, artifact_path: 'C:/page-1.png',
      artifact_sha256: artifact_sha, artifact_evidence: artifact,
      source_lineage: lineage
    }
    stats = {
      pages: 1, selected_pages: [1], primitives: 0, edges: 0, text: 0,
      layers: [], source_input_sha256: source_sha,
      normalized_input_sha256: source_sha, source_lineage: lineage,
      text_source_span_ids: [], text_attempts: [],
      source_provenance_objects: [], page_text_delivery_records: [],
      terminal_text_delivery_records: [record.dup],
      raster_delivery_records: [record.dup],
      inline_image_page_raster_fallbacks: [record.dup],
      page_representation_fallbacks: [record.merge(
        scope: :page,
        reason_code: :inline_image_paint_order_requires_terminal_page_raster,
        affirmative_impossibility: true
      )],
      fallback_transitions: [], raster_fallback_used: true,
      inline_images_detected: 2,
      text_renderers: [{
        page: 1, requested_mode: :labels, delivered_mode: :raster,
        degraded: true, real_raster_verified: true,
        resulting_entity_ids: ['persistent_id:91']
      }]
    }

    fidelity = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'inline.pdf', { import_mode: 'auto', text_mode: :labels, pages: [1] },
      stats
    )[:extra][:representation_fidelity]
    assert_equal true, fidelity[:ready], fidelity[:errors].join(', ')

    stats[:inline_image_page_raster_fallbacks][0][
      :inline_image_instance_count
    ] = 0
    rejected = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'inline.pdf', { import_mode: 'auto', text_mode: :labels, pages: [1] },
      stats
    )[:extra][:representation_fidelity]
    assert_equal false, rejected[:ready]
  end

  def test_image_only_page_fallback_and_physical_glyph_delivery_are_loud
    stats = {
      pages: 1, primitives: 0, edges: 0, text: 1, layers: [],
      text_renderers: [],
      page_representation_fallbacks: [{
        page: 1, scope: :page,
        reason_code: :visible_nontext_source_only,
        delivered_mode: :raster,
        real_raster_verified: true
      }],
      empty_page_source_inspections: [{
        page: 1, source_glyph_placements: 0,
        source_uses: 1, visible_nontext_source: true
      }],
      representation_ownership_group_forced_pages: [{
        page: 2, requested_text_mode: :text3d,
        requested_group_per_page: false, effective_group_per_page: true,
        reason_code: :representation_entity_ownership_required
      }],
      source_glyph_physical_deliveries: [{
        page: 2,
        source_unit_id: 'svg_glyph_placements:page:2',
        placement_indices: [2027, 3059],
        delivered_mode: :text3d,
        positive_z_depth_verified: true
      }]
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'source-pages.pdf', { text_mode: :text3d }, stats
    )

    assert_equal 'visible_nontext_source_only',
      report[:extra][:page_representation_fallbacks][0]['reason_code']
    assert_equal true,
      report[:extra][:empty_page_source_inspections][0]['visible_nontext_source']
    assert_equal 'representation_entity_ownership_required',
      report[:extra][:representation_ownership_group_forced_pages][0]['reason_code']
    assert_equal [2027, 3059],
      report[:extra][:source_glyph_physical_deliveries][0]['placement_indices']
  end

  def test_physical_source_glyph_delivery_requires_provenance_crosslink
    entity_id = 'persistent_id:701'
    unit_id = 'svg_glyph_placements:page:2:0-3'
    stats = {
      pages: 1, primitives: 1, edges: 0, text: 1, layers: [],
      text_source_span_ids: [], text_attempts: [],
      source_provenance_objects: [{
        object_id: unit_id, span_id: nil, page: 2,
        source_kind: 'svg_glyph_placement', semantic_identity_available: false,
        created_entity_type: 'source_glyph_3d_text',
        resulting_entity_ids: [entity_id], source_placement_indices: [0, 3],
        source_glyph_identity_verified: true,
        positive_z_depth_verified: true
      }],
      source_glyph_physical_deliveries: [{
        page: 2, source_unit_id: unit_id, placement_indices: [0, 3],
        resulting_entity_ids: [entity_id], delivered_mode: :text3d,
        visual_fidelity_verified: true, positive_z_depth_verified: true,
        source_glyph_identity_verified: true
      }]
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'physical.pdf', { text_mode: :text3d }, stats
    )
    fidelity = report[:extra][:representation_fidelity]
    assert_equal true, fidelity[:ready], fidelity[:errors].join(', ')

    stats[:source_glyph_physical_deliveries][0][:resulting_entity_ids] =
      ['persistent_id:702']
    failed = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'physical.pdf', { text_mode: :text3d }, stats
    )
    assert_equal false, failed[:extra][:representation_fidelity][:ready]
    assert_includes failed[:extra][:representation_fidelity][:errors],
                    'physical_glyph_delivery_crosslink_invalid'
  end

  def test_model_3d_intent_is_reported_from_text_evidence
    stats = {
      pages: 1,
      primitives: 8,
      edges: 12,
      text: 3,
      layers: [],
      text_renderers: [],
      text_mode: :labels,
      model_3d_texts: ['p7303 PL5/8"X9 1/2"', 'w7305 W10X22']
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'intent.pdf',
      { import_mode: 'auto', import_text: true, text_mode: :labels },
      stats
    )

    intent = report[:extra][:model_3d_intent]
    assert_equal true, intent['feasible']
    assert_equal 1, intent['plates'].length
    assert_equal 1, intent['members'].length
    assert_equal 'W10X22', intent['members'][0]['designation']
  end

  def test_parts_bootstrap_is_reported_from_page_text_map
    stats = {
      pages: 1,
      primitives: 8,
      edges: 12,
      text: 6,
      layers: [],
      text_renderers: [],
      text_mode: :labels,
      import_session_id: 'session-su-parts',
      page_text_map: {
        1 => [
          QAReportTextItem.new('QUAN', 1, 50.0, 500.0, 'h1'),
          QAReportTextItem.new('MARK', 1, 120.0, 500.0, 'h2'),
          QAReportTextItem.new('DESCRIPTION', 1, 220.0, 500.0, 'h3'),
          QAReportTextItem.new('2', 1, 50.0, 460.0, 'r1a'),
          QAReportTextItem.new('p7303', 1, 120.0, 460.0, 'r1b'),
          QAReportTextItem.new('PL5/8X9 1/2"', 1, 220.0, 460.0, 'r1c')
        ]
      }
    }

    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'parts.pdf',
      { import_mode: 'auto', import_text: true, text_mode: :labels },
      stats
    )

    bootstrap = report[:extra][:parts_bootstrap]
    assert_equal 'bcs.parts_bootstrap/1.0', bootstrap['schema']
    assert_equal 1, bootstrap['row_count']
    row = bootstrap['tables'][0]['rows'][0]
    assert_equal 'p7303', row['piece_mark']
    assert_equal 2, row['quantity']
    assert_equal 'PL', row['profile_hint']
  end

  # Round 20 (R20-1b/R20-2): mesh-text sizing health must reach the report.
  def test_text_height_crosscheck_reports_samples_and_fallbacks
    stats = {
      pages: 1, primitives: 5, edges: 5, text: 3, layers: [],
      elapsed_seconds: 0.2,
      text_height_samples: [0.30, 0.10, 0.20],
      text_height_fallback_count: 2
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('t.pdf', {}, stats)
    cc = report[:extra][:text_height_crosscheck]
    refute_nil cc, 'crosscheck block must be present when samples exist'
    assert_equal 3, cc[:sample_count]
    assert_in_delta 0.10, cc[:min_in], 1e-6
    assert_in_delta 0.20, cc[:median_in], 1e-6
    assert_in_delta 0.30, cc[:max_in], 1e-6
    assert_equal 'nominal_pt_to_inch_x_scale', cc[:policy]
    assert_equal 2, cc[:fallback_count],
                 'Ruby 2.2-floor engagements must be visible in the report (R20-2)'
  end

  def test_text_height_crosscheck_present_when_only_fallbacks_occurred
    stats = {
      pages: 1, primitives: 1, edges: 1, text: 1, layers: [],
      elapsed_seconds: 0.1,
      text_height_samples: [],
      text_height_fallback_count: 4
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('t.pdf', {}, stats)
    cc = report[:extra][:text_height_crosscheck]
    refute_nil cc, 'a fallback-only import must still surface the crosscheck'
    assert_equal 0, cc[:sample_count]
    assert_equal 4, cc[:fallback_count]
  end

  def test_text_height_crosscheck_absent_without_mesh_text
    stats = {
      pages: 1, primitives: 1, edges: 1, text: 0, layers: [],
      elapsed_seconds: 0.1
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('t.pdf', {}, stats)
    assert_nil report[:extra][:text_height_crosscheck],
               'headless/label imports place no mesh text — block stays absent'
  end

  # Round 22: width-fidelity health must reach the report (condensed
  # title-block parity — declared/rendered run-width factors).
  def test_text_width_crosscheck_reports_factors_and_counters
    stats = {
      pages: 1, primitives: 5, edges: 5, text: 3, layers: [],
      elapsed_seconds: 0.2,
      text_width_factor_samples: [1.4365, 0.5864, 0.7996],
      text_width_out_of_bounds_count: 1,
      text_width_skipped_near_1_count: 4,
      text_width_error_count: 0
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('t.pdf', {}, stats)
    cc = report[:extra][:text_width_crosscheck]
    refute_nil cc, 'width crosscheck must be present when factors were applied'
    assert_equal 3, cc[:sample_count]
    assert_in_delta 0.5864, cc[:min_factor], 1e-6
    assert_in_delta 0.7996, cc[:median_factor], 1e-6
    assert_in_delta 1.4365, cc[:max_factor], 1e-6
    assert_equal [0.5864, 0.7996, 1.4365], cc[:samples]
    assert_equal 'declared_span_width_over_rendered_run_width', cc[:policy]
    assert_equal 1, cc[:out_of_bounds_count]
    assert_equal 4, cc[:skipped_near_1_count]
    assert_equal 0, cc[:error_count]
  end

  def test_text_width_crosscheck_present_when_only_counters_occurred
    stats = {
      pages: 1, primitives: 1, edges: 1, text: 1, layers: [],
      elapsed_seconds: 0.1,
      text_width_factor_samples: [],
      text_width_out_of_bounds_count: 2,
      text_width_skipped_near_1_count: 0,
      text_width_error_count: 1
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('t.pdf', {}, stats)
    cc = report[:extra][:text_width_crosscheck]
    refute_nil cc, 'out-of-bounds/error-only imports must still surface the block'
    assert_equal 0, cc[:sample_count]
    assert_equal 2, cc[:out_of_bounds_count]
    assert_equal 1, cc[:error_count],
                 'width-path failures must be visible in the report (R20-2)'
  end

  def test_text_width_crosscheck_absent_without_width_reconciliation
    stats = {
      pages: 1, primitives: 1, edges: 1, text: 0, layers: [],
      elapsed_seconds: 0.1
    }
    report = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats('t.pdf', {}, stats)
    assert_nil report[:extra][:text_width_crosscheck],
               'no width reconciliation happened — block stays absent'
  end
end

# Reporting-only fixtures mirror two independently listed page limitations;
# they do not certify native geometry, source paint order or visual fidelity.
class QAReportTest
  def page_step_warning_rows
    [
      { page: 1, item: 'white_areas', reason_code: 'white_area_check_failed',
        detail: 'Some white areas were left as plain white shapes; text drawn over them may be hidden',
        page_kept: true },
      { page: 1, item: 'final_vector_annotations', reason_code: 'text_inventory_unavailable',
        detail: 'Marks drawn last in the PDF were placed without the text height check',
        page_kept: true }
    ]
  end

  def page_step_warning_stats(rows = page_step_warning_rows)
    { pages: 1, primitives: 31_983, edges: 31_983, text: 286,
      embedded_images: 1, layers: ['PDF'], text_mode: :glyphs,
      peak_mb: 1.0, ownership_bookkeeping: {}, page_step_downs: rows }
  end

  def test_page_step_down_warning_distinct_rows_count_once_without_erasing_raw_history
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    rows = page_step_warning_rows
    repeated = rows + [rows.first.dup]
    original = Marshal.dump(repeated)
    report = q.build_from_stats('fictional-page-warning.pdf', {}, page_step_warning_stats(repeated))
    assert_equal 2, report[:result][:warnings]
    assert_equal 'review', report[:extra][:diagnostics][:quality_level]
    assert_includes report[:extra][:diagnostics][:signals], 'good_vector_content'
    assert_includes report[:extra][:diagnostics][:signals], 'page_items_stepped_down'
    assert_equal original, Marshal.dump(repeated)
    assert_equal JSON.parse(JSON.generate(repeated)), report[:extra][:page_step_downs]
    assert_equal true, report[:fallback][:used]
    assert_equal 'page_items_stepped_down', report[:fallback][:reason]
    assert_equal 3, report[:fallback][:page_step_downs]
    assert_equal 0, report[:fallback][:text_items_not_delivered]
    assert_includes report[:extra][:human_summary], rows.first[:detail]
    assert_includes report[:extra][:human_summary], '2 warnings recorded'
    assert report[:extra][:diagnostics][:recommended_actions].any? { |s| s.include?('extra.page_step_downs') }
  end

  def test_page_step_down_warning_string_key_telemetry_is_supported
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    rows = JSON.parse(JSON.generate(page_step_warning_rows))
    stats = page_step_warning_stats([])
    stats.delete(:page_step_downs)
    stats['page_step_downs'] = rows
    report = q.build_from_stats('fictional-page-warning.pdf', {}, stats)
    assert_equal 2, report[:result][:warnings]
    assert_equal 'review', report[:extra][:diagnostics][:quality_level]
    assert_equal rows, report[:extra][:page_step_downs]
  end

  def test_page_step_down_warning_other_warning_categories_are_not_recounted
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    renderer = { page: 1, renderer: :fictional_metadata, requested_mode: :glyphs,
      delivered_mode: :geometry, degraded: true, reason: 'affirmative item proof' }
    baseline_stats = page_step_warning_stats([]).merge(layer_warning: true, text_renderers: [renderer])
    baseline = q.build_from_stats('fictional-page-warning.pdf', {}, baseline_stats)
    report = q.build_from_stats('fictional-page-warning.pdf', {}, baseline_stats.merge(page_step_downs: page_step_warning_rows))
    assert_equal 2, baseline[:result][:warnings]
    assert_equal 4, report[:result][:warnings]
    assert_equal baseline[:fallback][:text], report[:fallback][:text]
    assert_equal baseline[:fallback][:reason], report[:fallback][:reason]
    assert_equal true, report[:fallback][:used]
  end

  def test_page_step_down_warning_absent_keeps_clean_abundant_vector_classification
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    report = q.build_from_stats('fictional-page-warning.pdf', {}, page_step_warning_stats([]))
    assert_equal 0, report[:result][:warnings]
    assert_equal 'high', report[:extra][:diagnostics][:quality_level]
    assert_includes report[:extra][:diagnostics][:signals], 'good_vector_content'
    refute_includes report[:extra][:diagnostics][:signals], 'page_items_stepped_down'
  end

  def test_page_step_down_warning_does_not_promote_empty_image_only_or_low_content
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    [ ['empty', 0, 0], ['image_only', 0, 1], ['low', 1, 0] ].each do |expected, primitives, images|
      stats = page_step_warning_stats.merge(primitives: primitives, edges: primitives, text: 0, embedded_images: images)
      report = q.build_from_stats('fictional-page-warning.pdf', {}, stats)
      assert_equal 2, report[:result][:warnings]
      assert_equal expected, report[:extra][:diagnostics][:quality_level]
      assert_includes report[:extra][:diagnostics][:signals], 'page_items_stepped_down'
    end
  end
end

# These fixtures exercise image-display reporting only. They do not establish
# source image pixels, native clipping, geometry, or text fallback delivery.
class QAReportTest
  def image_display_warning_rows
    [{ :page => 1, :source_svg_sha256 => 'c' * 64, :qualified_count => 0,
       :unqualified => [{ :image_id => 'persistent_id:42',
         :reason => 'clip is not one four-corner contour' }] }]
  end

  def image_display_warning_stats(rows = image_display_warning_rows)
    { :pages => 1, :primitives => 100, :edges => 100, :text => 1,
      :embedded_images => 1, :layers => ['PDF'], :text_mode => :text3d,
      :peak_mb => 1.0, :ownership_bookkeeping => {},
      :requested_pages => [1], :retained_pages => [1], :result_status => 'success',
      :embedded_image_paint_order => rows }
  end

  def test_embedded_image_display_warning_is_visible_without_inventing_fallback_or_changing_raw_evidence
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    rows = image_display_warning_rows
    before = Marshal.dump(rows)
    report = q.build_from_stats('fictional-picture.pdf', {}, image_display_warning_stats(rows))
    assert_equal 1, report[:result][:warnings]
    assert_equal 'review', report[:extra][:diagnostics][:quality_level]
    assert_includes report[:extra][:diagnostics][:signals], 'embedded_image_display_unqualified'
    assert report[:extra][:diagnostics][:recommended_actions].any? { |text| text.include?('extra.embedded_image_paint_order') }
    assert_includes report[:extra][:human_summary], 'Picture clipping or overlap remains unverified for 1 picture on page 1; compare with the PDF'
    assert_includes report[:extra][:human_summary], 'Content review: review'
    refute_includes report[:extra][:human_summary], 'four-corner'
    refute_includes report[:extra][:human_summary], 'persistent_id:'
    assert_equal false, report[:fallback][:used]
    refute report[:fallback].key?(:text)
    assert_empty report[:extra][:page_step_downs]
    assert_empty report[:extra][:text_step_downs]
    assert_equal 'success', report[:result_status]
    assert_equal before, Marshal.dump(rows)
    assert_equal JSON.parse(JSON.generate(rows)), report[:extra][:embedded_image_paint_order]
    warning = q.embedded_image_display_warnings(image_display_warning_stats).first
    assert_equal 'persistent_id:42', warning[:image_id]
    assert_equal 'clip is not one four-corner contour', warning[:reason]
    assert_equal 'c' * 64, warning[:source_svg_sha256]
  end

  def test_embedded_image_display_warning_deduplicates_same_item_reason_but_preserves_raw_rows
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    rows = image_display_warning_rows
    repeated = rows + Marshal.load(Marshal.dump(rows))
    report = q.build_from_stats('fictional-picture.pdf', {}, image_display_warning_stats(repeated))
    assert_equal 1, report[:result][:warnings]
    assert_equal 2, report[:extra][:embedded_image_paint_order].length
    assert_equal repeated.map { |row| row[:unqualified].length }, [1,1]
    assert_includes report[:extra][:human_summary], '1 picture on page 1'
  end

  def test_picture_display_copy_rows_are_reported_and_an_undisplayed_copy_is_a_warning
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    stats = image_display_warning_stats([])
    stats[:opaque_image_displays] = [{ :page => 3, :source_image => 'persistent_id:41',
      :display_image => 'persistent_id:90', :depth => 0.51, :sha256 => 'e' * 64, :verified_opaque_pixels => 47 }]
    clean = q.build_from_stats('fictional-picture.pdf', {}, stats)
    assert_equal 0, clean[:result][:warnings]
    assert_equal 47, clean[:extra][:opaque_image_displays].first['verified_opaque_pixels']
    assert_empty clean[:extra][:embedded_appearance_warnings]
    refute_includes clean[:extra][:human_summary], 'Picture clipping or overlap'
    row = { :page => 3, :object_number => 9, :image_id => 'persistent_id:41',
            :reason => 'Could not display the source-verified opaque pixels: fictional reason' }
    stats[:embedded_appearance_warnings] = [row, row.dup]
    report = q.build_from_stats('fictional-picture.pdf', {}, stats)
    assert_equal 1, report[:result][:warnings]
    assert_equal 2, report[:extra][:embedded_appearance_warnings].length
    assert_equal 'review', report[:extra][:diagnostics][:quality_level]
    assert report[:extra][:diagnostics][:recommended_actions].any? { |text| text.include?('extra.embedded_appearance_warnings') }
    assert_includes report[:extra][:human_summary], 'Picture clipping or overlap remains unverified for 1 picture on page 3'
    refute_includes report[:extra][:human_summary], 'fictional reason'
  end

  def test_embedded_image_display_warning_accepts_string_keys_and_counts_distinct_images_and_reasons
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    rows = image_display_warning_rows
    rows.first[:unqualified] << { :image_id => 'persistent_id:42', :reason => 'source order is unproven' }
    rows << { :page => 2, :source_svg_sha256 => 'd' * 64, :qualified_count => 1,
      :unqualified => [{ :image_id => 'persistent_id:77', :reason => 'clip contour is unsupported' }] }
    stats = image_display_warning_stats([])
    stats.delete(:embedded_image_paint_order)
    stats['embedded_image_paint_order'] = JSON.parse(JSON.generate(rows))
    report = q.build_from_stats('fictional-picture.pdf', {}, stats)
    assert_equal 3, report[:result][:warnings]
    assert_equal 'review', report[:extra][:diagnostics][:quality_level]
    assert_includes report[:extra][:human_summary], '2 pictures on pages 1, 2'
    assert_equal JSON.parse(JSON.generate(rows)), report[:extra][:embedded_image_paint_order]
  end

  def test_embedded_image_display_warning_absent_or_all_qualified_keeps_clean_classification
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    missing = image_display_warning_stats
    missing.delete(:embedded_image_paint_order)
    qualified = image_display_warning_stats([{ :page => 1, :qualified_count => 2, :unqualified => [] }])
    [missing, image_display_warning_stats([]), qualified].each do |stats|
      report = q.build_from_stats('fictional-picture.pdf', {}, stats)
      assert_equal 0, report[:result][:warnings]
      assert_equal 'high', report[:extra][:diagnostics][:quality_level]
      refute_includes report[:extra][:diagnostics][:signals], 'embedded_image_display_unqualified'
      refute_includes report[:extra][:human_summary], 'Picture clipping or overlap remains unverified'
      assert_equal false, report[:fallback][:used]
    end
  end

  def test_embedded_image_display_warning_does_not_promote_lower_content_severity
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    [['empty',0,0],['image_only',0,1],['low',1,0],['review',10,0]].each do |quality, primitives, images|
      stats = image_display_warning_stats.merge(:primitives=>primitives,:edges=>primitives,:text=>0,:embedded_images=>images)
      report = q.build_from_stats('fictional-picture.pdf', {}, stats)
      assert_equal 1, report[:result][:warnings]
      assert_equal quality, report[:extra][:diagnostics][:quality_level]
      assert_includes report[:extra][:diagnostics][:signals], 'embedded_image_display_unqualified'
    end
  end

  def test_embedded_image_display_warning_adds_only_its_own_count_to_existing_page_warning
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    stats = image_display_warning_stats([]).merge(:page_step_downs => [
      { :page=>1,:item=>'white_areas',:reason_code=>'white_area_check_failed',
        :detail=>'A source fill was retained',:page_kept=>true }])
    baseline = q.build_from_stats('fictional-picture.pdf', {}, stats)
    report = q.build_from_stats('fictional-picture.pdf', {}, stats.merge(:embedded_image_paint_order=>image_display_warning_rows))
    assert_equal 1, baseline[:result][:warnings]
    assert_equal 2, report[:result][:warnings]
    assert_equal baseline[:fallback], report[:fallback]
    assert_equal baseline[:extra][:page_step_downs], report[:extra][:page_step_downs]
    assert_equal baseline[:extra][:text_step_downs], report[:extra][:text_step_downs]
  end

  def test_embedded_image_display_warning_does_not_change_independent_delivery_contract
    q = BlueCollarSystems::PDFVectorImporter::QAReport
    baseline = q.build_from_stats('fictional-picture.pdf', {}, image_display_warning_stats([]))
    report = q.build_from_stats('fictional-picture.pdf', {}, image_display_warning_stats)
    assert_equal baseline[:result_status], report[:result_status]
    assert_equal baseline[:fallback], report[:fallback]
    assert_equal baseline[:extra][:representation_fidelity], report[:extra][:representation_fidelity]
    assert_equal baseline[:extra][:import_contract_ready], report[:extra][:import_contract_ready]
    assert_equal baseline[:extra][:text_delivery_accounting], report[:extra][:text_delivery_accounting]
  end
end
