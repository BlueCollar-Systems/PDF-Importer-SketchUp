#!/usr/bin/env ruby

require 'minitest/autorun'
require 'tmpdir'
require 'digest'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/page_selection'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/pdf_salvage'

class ImportRunControlIntegrationTest < Minitest::Test
  MAIN = File.read(File.expand_path(
    '../extracted/sketchup_ext/bc_pdf_vector_importer/main.rb', __dir__
  ))

  def test_main_forwards_controller_to_geometry_and_3d_renderer
    builder = MAIN[/builder = GeometryBuilder\.new.*?builder\.build/m]
    refute_nil builder
    assert_includes builder, 'run_controller: opts[:run_controller]'

    calls = MAIN.scan(/Svg3DTextRenderer\.render_svg\(.*?\n\s*\)/m)
    assert_operator calls.length, :>=, 2
    calls.each do |call|
      assert_includes call, ':run_controller => opts[:run_controller]'
    end
  end

  def test_item_loop_and_verified_commit_have_safe_checkpoints
    item_loop = MAIN[/Array\(text_items\)\.each_with_index.*?item_delivery_ms/m]
    refute_nil item_loop
    assert_includes item_loop, 'run_control_checkpoint!('
    assert_operator item_loop.index('run_control_checkpoint!('), :<,
                    item_loop.index('complete_item_representation_ladder!')

    commit = MAIN[/post_build_commit_started.*?commit_includes_source_binding_verification/m]
    refute_nil commit
    assert_includes commit, "run_control_checkpoint!(opts, :pre_commit"
    assert_operator commit.index('run_control_checkpoint!'), :<,
                    commit.index('verify_cached_source_pdf_bindings!')
    assert_includes commit, ':source_verify_ms'
    assert_includes commit, ':page_certify_ms'
    assert_includes commit, ':commit_operation_ms'
    assert_operator commit.index('model.commit_operation'), :<,
                    commit.index(':commit_operation_ms')
  end

  def test_pipeline_abort_remains_the_partial_page_cleanup_boundary
    pipeline = MAIN[/    def self\.run_pipeline\(.*?(?=    def self\.place_embedded_images)/m]
    refute_nil pipeline
    start = pipeline.rindex('rescue ImportRunControl::ImportCancelled')
    refute_nil start
    rescue_block = pipeline[start, 700]
    refute_nil rescue_block
    assert_includes rescue_block, 'abort_open_operation!'
    assert_includes rescue_block, 'raise'
  end

  def test_public_pipeline_routes_opted_in_editable_runs_through_page_orchestrator
    pipeline_start = MAIN[/def self\.run_pipeline\(model, path, opts\).*?Logger\.reset/m]
    refute_nil pipeline_start
    assert_includes pipeline_start, 'run_resumable_pipeline(model, path, opts)'
    assert_includes pipeline_start, 'opts[:resumable_page_call]'

    resumable = MAIN[/def self\.run_resumable_pipeline.*?def self\.run_pipeline/m]
    refute_nil resumable
    assert_includes resumable, 'ImportRunControl::PageOrchestrator.new'
    assert_includes resumable, 'page_opts[:resumable_page_call] = true'
    assert_includes resumable, ':page_certifier'
  end

  def test_page_offset_and_certification_are_inside_the_page_transaction
    pipeline = MAIN[/def self\.run_pipeline\(model, path, opts\).*\z/m]
    refute_nil pipeline
    # A resumed page keeps the orchestrator's offset; a fresh non-resumable
    # run starts above earlier PDF pages in the model.
    loop_setup = pipeline[
      /running_y_offset = if opts\[:initial_y_offset\]\.nil\?.*?pages\.each_with_index/m
    ]
    refute_nil loop_setup
    assert_includes loop_setup, 'fresh_import_start_offset(model'
    assert_includes loop_setup, 'opts[:initial_y_offset].to_f'
    assert_includes loop_setup, 'page_group_for_certification = nil'
    page_end = pipeline[/running_y_offset \+= page_stack_step.*?model\.commit_operation/m]
    refute_nil page_end
    assert_includes page_end, 'opts[:page_certifier].call'
    certifier_index = page_end.index('opts[:page_certifier].call')
    commit_index = page_end.index('model.commit_operation')
    refute_nil certifier_index
    refute_nil commit_index
    assert_operator certifier_index, :<, commit_index
  end

  def test_interactive_import_uses_resumable_entrypoint_and_reports_cancel
    import_body = MAIN[/def self\.import_pdf\b.*?def self\.import_pdf_safe/m]
    refute_nil import_body
    assert_includes import_body, 'run_resumable_pipeline(model, path, opts)'
    assert_includes import_body, 'ReportDialog.announce_cancelled(stats)'
  end

  def test_exact_page_complexity_is_checked_before_expensive_build
    pipeline = MAIN[/def self\.run_pipeline\(model, path, opts\).*\z/m]
    refute_nil pipeline
    page_work = pipeline[/pipeline_status!\(opts, :analyzing_page.*?page_data = PrimitiveExtractor\.extract/m]
    refute_nil page_work
    assessment = page_work.index('confirm_page_complexity!(')
    build = page_work.index('page_data = PrimitiveExtractor.extract')
    refute_nil assessment
    refute_nil build
    assert_operator assessment, :<, build
    assert_includes pipeline, 'run_control_checkpoint!('
    assert_includes pipeline, ':page_parse'
  end

  def test_resumable_pages_retain_real_normalization_lineage
    with_lineage_pipeline(true) do |rows, source, prepared, note|
      assert_equal 2, rows.length
      rows.each do |stats|
        lineage = stats[:source_lineage]
        assert_equal Digest::SHA256.file(source).hexdigest, lineage[:immutable_pdf_sha256]
        assert_equal Digest::SHA256.file(prepared).hexdigest, lineage[:normalized_pdf_sha256]
        refute_equal lineage[:immutable_pdf_sha256], lineage[:normalized_pdf_sha256]
        assert_equal note, lineage[:salvage_note]
        assert_equal note, stats[:salvage_note]
      end
    end
  end

  def test_resumable_unchanged_source_does_not_invent_a_salvage_note
    with_lineage_pipeline(false) do |rows, source, _prepared, _note|
      assert_equal 2, rows.length
      rows.each do |stats|
        lineage = stats[:source_lineage]
        assert_equal source, lineage[:normalized_pdf_path]
        assert_equal lineage[:immutable_pdf_sha256], lineage[:normalized_pdf_sha256]
        assert_nil lineage[:salvage_note]
        assert_nil stats[:salvage_note]
      end
    end
  end

  # K7: a damaged PDF that salvage had to rebuild reaches every page call and
  # the final import stats, once, with the shared damaged-PDF sentence.
  def test_resumable_damaged_pdf_repair_reaches_pages_and_final_stats
    with_lineage_pipeline(true, true) do |rows, _source, _prepared, _note, result, warnings|
      assert rows.all? { |stats| stats[:observed_pdf_repaired] == true }
      assert_equal true, result[:pdf_repaired]
      assert_equal BlueCollarSystems::PDFVectorImporter::PdfSalvage::DAMAGED_PDF_WARNING,
                   result[:pdf_repair_note]
      assert_equal 1, warnings.count(
        BlueCollarSystems::PDFVectorImporter::PdfSalvage::DAMAGED_PDF_WARNING
      ), 'the import log carries the warning once'
    end
  end

  # An annotation-only or empty-password normalization is not a repair.
  def test_resumable_normalization_without_damage_records_no_repair
    with_lineage_pipeline(true, false) do |rows, _source, _prepared, _note, result, warnings|
      assert rows.all? { |stats| stats[:observed_pdf_repaired] == false }
      refute result.key?(:pdf_repaired)
      refute result.key?(:pdf_repair_note)
      refute_includes warnings,
                      BlueCollarSystems::PDFVectorImporter::PdfSalvage::DAMAGED_PDF_WARNING
    end
  end

  # Execute the real resumable handoff, normalization branch and lineage writer.
  # Geometry/host orchestration is replaced at its boundary; no CAD work is
  # necessary to reproduce the lost note between these production methods.
  # repaired nil keeps the older two-value salvage result.
  def with_lineage_pipeline(normalized, repaired = nil)
    Dir.mktmpdir('resumable-lineage') do |dir|
      source = File.join(dir, 'source.pdf')
      prepared = normalized ? File.join(dir, 'prepared.pdf') : source
      File.binwrite(source, '%PDF-fictional-original')
      File.binwrite(prepared, '%PDF-fictional-normalized') if normalized
      note = normalized ? 'visible annotation appearances normalized as vector page content' : nil
      scope = Module.new
      scope.const_set(:PageSelection, BlueCollarSystems::PDFVectorImporter::PageSelection)
      scope.module_eval(<<-'RUBY')
        module Logger
          def self.reset; end
          def self.info(*); end
          def self.warnings; @warnings ||= []; end
          def self.warn(_context, message); warnings << message; end
          def self.flush_log; end
          def self.log_path; nil; end
        end
        class PDFParser
          def initialize(*); end
          def parse; end
          def page_count; 2; end
          def release; end
        end
        module PdfSalvage
          class << self
            attr_accessor :result
            def prepare_if_needed(*); result; end
            def cleanup(*); end
            def repair_report_fields(repaired)
              BlueCollarSystems::PDFVectorImporter::PdfSalvage.repair_report_fields(repaired)
            end
          end
        end
        module ImportRunControl
          JOURNAL_SCHEMA = 'test'
          def self.identity_for(*); {}; end
          # The window heartbeat is outside this lineage check: behave as
          # an import whose heartbeat is already running.
          def self.active_heartbeat; :outer_import; end
          def self.active_controller=(_controller); end
          def self.heartbeat!(*); false; end
          class Controller
            def initialize(*); end
            def begin_request!; end
          end
          class PageOrchestrator
            def initialize(options); @options = options; end
            def run
              rows = @options[:pages].map do |page|
                @options[:runner].call(page, 0, nil)[:stats]
              end
              {:requested_pages => @options[:pages], :retained_pages => @options[:pages], :result_status => 'success',
               :stats => rows.last.merge(:observed_pages => rows)}
            end
          end
        end
        def self.resumable_import?(*); true; end
        def self.confirm_large_pdf_once!(*); true; end
        def self.report_pipeline_progress(*); end
        def self.finalize_import_diagnostics!(*); end
        def self.fit_retained_pages(_model, _parser, _controller, stats, _opts)
          stats[:observed_final_fit_pages] = stats[:retained_pages].dup
        end
        module BatchHostPolicy
          LARGE_PDF_BYTES = 100 * 1024 * 1024
          class NoninteractiveError < StandardError; end
          def self.confirm_large_pdf!(*); true; end
        end
      RUBY
      scope.const_get(:PdfSalvage).const_set(:DAMAGED_PDF_WARNING,
        BlueCollarSystems::PDFVectorImporter::PdfSalvage::DAMAGED_PDF_WARNING)
      scope.const_get(:PdfSalvage).result =
        repaired.nil? ? [prepared, note] : [prepared, note, repaired]
      outer = MAIN[/    def self\.run_resumable_pipeline.*?(?=    def self\.create_resumable_page_group!)/m]
      lineage = MAIN[/    def self\.record_source_lineage!.*?(?=    def self\.finalize_import_diagnostics!)/m]
      preparation = MAIN[/      salvage_note = nil\n      if opts\[:prepared_parser\].*?(?=      if parser\.page_count == 0)/m]
      guard = MAIN[/    def self\.confirm_large_pdf_once!.*?(?=    def self\.confirm_page_complexity!)/m]
      terminal_guard = MAIN[/    def self\.preserve_terminal_import_error.*?(?=    def self\.import_result_status)/m]
      retained_items = MAIN[/    def self\.text_step_down_present\?.*?(?=    def self\.pages_kept_with_step_downs\?)/m]
      refute_nil outer
      refute_nil lineage
      refute_nil preparation
      refute_nil guard
      refute_nil terminal_guard
      refute_nil retained_items
      page_selection = MAIN[/    def self\.normalized_requested_pages.*?(?=    def self\.normalize_page_gap_ratio)/m]
      refute_nil page_selection
      scope.module_eval(outer + lineage + guard + terminal_guard + retained_items + page_selection, __FILE__, __LINE__)
      scope.module_eval("def self.run_pipeline(model, path, opts)\n" \
        "source_path = path\n" + preparation +
        "stats = {}\nrecord_source_lineage!(stats, source_path, path, salvage_note, opts)\n" \
        "stats[:observed_defer_view_fit] = opts[:defer_view_fit]\n" \
        "stats[:observed_pdf_repaired] = pdf_repaired\n" \
        "stats[:next_y_offset] = 0\nstats\nend", __FILE__, __LINE__)
      result = scope.run_resumable_pipeline(nil, source,
        :pages => [1, 2], :text_mode => :text3d, :group_per_page => true,
        :cancel_probe => lambda { false }, :status_sink => lambda { |_| })
      assert_equal [1, 2], result[:requested_pages]
      assert_equal [1, 2], result[:selected_pages]
      assert_equal 'success', result[:result_status]
      assert_equal [1, 2], result[:observed_final_fit_pages]
      assert result[:observed_pages].all? { |row| row[:observed_defer_view_fit] == true }
      yield result[:observed_pages], source, prepared, note, result,
            scope.const_get(:Logger).warnings
    end
  end
end
