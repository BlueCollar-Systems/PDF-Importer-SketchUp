#!/usr/bin/env ruby
# test/pdf_salvage_repair_warning_test.rb
#
# K7: when the Poppler salvage path has to rebuild a damaged PDF (a broken
# cross-reference table, trailer or page tree) the import goes ahead, but the
# user is told that parts of the drawing may be missing -- the same sentence
# the FreeCAD, Blender and LibreCAD importers show after PyMuPDF repairs a
# file -- and the import report records pdf_repaired / pdf_repair_note and
# counts it as a warning. An intact PDF, a PDF whose only change was
# annotation normalization, and an empty-password (owner-password-only) PDF
# that Poppler simply decrypts show nothing new.
#
# Helpers are stubbed at their boundary; no Poppler, Ghostscript or SketchUp
# runs. Fictional data only. Ruby 2.2 compatible syntax throughout.

require 'minitest/autorun'
require 'tmpdir'
require 'json'
require 'fileutils'

REPO_ROOT = File.expand_path('..', __dir__) unless defined?(REPO_ROOT)
require File.join(REPO_ROOT, 'test', 'support', 'synthetic_pdf_builder')
require File.join(REPO_ROOT, 'extracted', 'sketchup_ext', 'bc_pdf_vector_importer', 'cli')
require File.join(REPO_ROOT, 'extracted', 'sketchup_ext', 'bc_pdf_vector_importer', 'report_dialog')

BlueCollarSystems::PDFVectorImporter::Logger.debug = false

class PdfSalvageRepairWarningTest < Minitest::Test
  IMP = BlueCollarSystems::PDFVectorImporter
  PS = IMP::PdfSalvage
  CLI = IMP::CLI

  # The exact sentence the other three importers show (pdfcadcore
  # DAMAGED_PDF_WARNING). Spelled out here so a reworded copy fails.
  SENTENCE = 'This PDF was damaged and had to be repaired, so parts of the ' \
             'drawing may be missing. Check the result against the PDF, or ' \
             're-save the PDF from the program that made it.'

  ANNOTATION_NOTE = 'visible annotation appearances normalized as vector page content'

  def setup
    PS.instance_variable_set(:@memo, {})
  end

  def teardown
    PS.cleanup_all
    PS.instance_variable_set(:@memo, {})
  end

  def fictional_pdf(dir, name = 'D042-fictional.pdf')
    SyntheticPdfBuilder.write_pages(File.join(dir, name),
                                    ["0 0 m 150 80 l S\n10 10 m 90 10 l S\n"])
  end

  # Run the real prepare_if_needed / prepare_uncached with the salvage
  # reason and the two helpers replaced at their boundary.
  def prepare_with_reason(reason, dir)
    source = fictional_pdf(dir)
    printed = File.join(dir, 'printing-recovery.pdf')
    screen = File.join(dir, 'screen-normalized.pdf')
    FileUtils.cp(source, printed)
    FileUtils.cp(source, screen)
    PS.temp_salvages << printed
    calls = 0
    normalize = lambda do |_input, _count = nil|
      calls += 1
      screen
    end
    result = nil
    second = nil
    PS.stub(:needs_salvage_reason, reason) do
      PS.stub(:salvage_with_poppler, printed) do
        PS.stub(:normalize_annotation_appearances, normalize) do
          result = PS.prepare_if_needed(source)
          second = PS.prepare_if_needed(source)
        end
      end
    end
    [source, result, second, calls]
  end

  # ---- salvage tells a damage repair apart from every other preparation ----

  def test_damaged_structure_recovery_is_reported_as_a_repair
    ['parse failed: RuntimeError', 'zero pages'].each do |reason|
      Dir.mktmpdir('k7_damaged') do |dir|
        _source, result, second, calls = prepare_with_reason(reason, dir)
        assert_equal 3, result.length, reason
        assert_match(/\Arecovered PDF/, result[1], reason)
        assert_equal true, result[2], "#{reason} must count as a repair"
        assert_equal result, second, 'the memoized result keeps the repair flag'
        assert_equal 1, calls, 'the memo must not run the helper again'
      end
    end
  end

  def test_empty_password_and_blank_first_page_recovery_is_not_a_repair
    ['encrypted', 'no readable content streams'].each do |reason|
      Dir.mktmpdir('k7_not_damaged') do |dir|
        _source, result, second, _calls = prepare_with_reason(reason, dir)
        assert_match(/\Arecovered PDF/, result[1], reason)
        assert_equal false, result[2], "#{reason} must not be called damaged"
        assert_equal false, second[2]
      end
    end
  end

  def test_annotation_only_and_intact_files_are_not_a_repair
    Dir.mktmpdir('k7_annotations') do |dir|
      _source, result, _second, _calls = prepare_with_reason('page annotations', dir)
      assert_equal ANNOTATION_NOTE, result[1]
      assert_equal false, result[2]
    end
    Dir.mktmpdir('k7_intact') do |dir|
      source, result, _second, _calls = prepare_with_reason(nil, dir)
      assert_equal [source, nil, false], result
    end
  end

  def test_report_fields_use_the_shared_sentence
    assert_equal SENTENCE, PS::DAMAGED_PDF_WARNING
    assert_equal({ :pdf_repaired => true, :pdf_repair_note => SENTENCE },
                 PS.repair_report_fields(true))
    assert_equal({}, PS.repair_report_fields(false))
    assert_equal({}, PS.repair_report_fields(nil))
  end

  # ---- import report, Import Health summary and end-of-import status line ----

  def report_stats(extra = {})
    { :pages => 1, :primitives => 12, :edges => 12, :text => 0,
      :layers => [], :text_mode => :none, :text_renderers => [] }.merge(extra)
  end

  def test_import_report_records_and_counts_the_repair
    qa = IMP::QAReport
    clean = qa.build_from_stats('fictional-D042.pdf', {}, report_stats)
    repaired = qa.build_from_stats('fictional-D042.pdf', {},
                                   report_stats(PS.repair_report_fields(true)))
    assert_equal true, repaired[:extra][:pdf_repaired]
    assert_equal SENTENCE, repaired[:extra][:pdf_repair_note]
    assert_equal clean[:result][:warnings] + 1, repaired[:result][:warnings]
    assert_includes repaired[:extra][:human_summary], SENTENCE
    assert_includes repaired[:extra][:diagnostics][:signals], 'warnings_present'
    refute clean[:extra].key?(:pdf_repaired)
    refute clean[:extra].key?(:pdf_repair_note)
    refute_includes clean[:extra][:human_summary], 'damaged'
  end

  def test_string_keyed_stats_are_recorded_too
    stats = report_stats('pdf_repaired' => true, 'pdf_repair_note' => SENTENCE)
    report = IMP::QAReport.build_from_stats('fictional-D042.pdf', {}, stats)
    assert_equal true, report[:extra][:pdf_repaired]
    assert_equal 1, report[:result][:warnings]
  end

  def test_end_of_import_status_line_shows_the_sentence_only_for_a_repair
    clean = IMP::ReportDialog.completion_status(report_stats)
    repaired = IMP::ReportDialog.completion_status(
      report_stats(PS.repair_report_fields(true))
    )
    assert_match(/\APDF import complete/, clean)
    refute_includes clean, 'damaged'
    assert_match(/\APDF import finished with problems/, repaired)
    assert_includes repaired, SENTENCE
    assert_includes repaired, 'Import Health'
  end

  # ---- standalone CLI (cli.rb / tools/su_pdf_cli.rb) ----

  def run_cli(dir, prepared)
    source = fictional_pdf(dir)
    read_copy = File.join(dir, 'prepared-copy.pdf')
    FileUtils.cp(source, read_copy)
    returned = prepared.call(source, read_copy)
    report_path = File.join(dir, 'report.json')
    cli_opts = CLI.parse_args(['--input', source, '--no-text',
                               '--no-primitives-json', '--no-extract-images',
                               '--output-dir', File.join(dir, 'out'),
                               '--report', report_path])
    result = nil
    PS.stub(:prepare_if_needed, lambda { |_path| returned }) do
      result = CLI.run(cli_opts)
    end
    assert result[:ok], result.inspect
    [result[:summary], JSON.parse(File.read(report_path)), source, read_copy]
  end

  def test_cli_reports_a_repaired_pdf_with_its_lineage
    Dir.mktmpdir('k7_cli_repaired') do |dir|
      note = 'recovered PDF with screen-visible annotation appearances (zero pages)'
      summary, report, source, read_copy = run_cli(dir, lambda { |_src, copy| [copy, note, true] })
      extra = report['extra']
      assert_equal true, extra['pdf_repaired']
      assert_equal SENTENCE, extra['pdf_repair_note']
      assert_operator report['result']['warnings'], :>=, 1
      assert_includes extra['human_summary'], SENTENCE
      assert_equal true, summary[:pdf_repaired]
      assert_equal SENTENCE, summary[:pdf_repair_note]
      lineage = extra['source_lineage']
      refute_nil lineage, 'the CLI report must keep the salvage lineage'
      assert_equal note, lineage['salvage_note']
      assert_equal File.expand_path(source), lineage['original_pdf_path']
      assert_equal File.expand_path(read_copy), lineage['normalized_pdf_path']
      assert_match(/\A[0-9a-f]{64}\z/, lineage['original_pdf_sha256'])
    end
  end

  def test_cli_clean_annotation_and_password_cases_show_no_repair
    cases = {
      'clean' => lambda { |src, _copy| [src, nil, false] },
      'annotations' => lambda { |_src, copy| [copy, ANNOTATION_NOTE, false] },
      'empty password' => lambda { |_src, copy|
        [copy, 'recovered PDF with screen-visible annotation appearances (encrypted)', false]
      },
      'older two-value result' => lambda { |src, _copy| [src, nil] }
    }
    cases.each do |label, prepared|
      Dir.mktmpdir('k7_cli_quiet') do |dir|
        summary, report, _source, _copy = run_cli(dir, prepared)
        refute report['extra'].key?('pdf_repaired'), label
        refute report['extra'].key?('pdf_repair_note'), label
        refute_includes report['extra']['human_summary'].to_s, 'damaged', label
        assert_equal false, summary[:pdf_repaired], label
        refute summary.key?(:pdf_repair_note), label
      end
    end
  end

  def test_cli_lineage_keeps_the_annotation_note
    Dir.mktmpdir('k7_cli_annotations') do |dir|
      _summary, report, _source, _copy = run_cli(dir, lambda { |_src, copy| [copy, ANNOTATION_NOTE, false] })
      assert_equal ANNOTATION_NOTE, report['extra']['source_lineage']['salvage_note']
    end
  end

  def test_cli_main_prints_the_warning_on_stderr_only_for_a_repair
    Dir.mktmpdir('k7_cli_main') do |dir|
      source = fictional_pdf(dir)
      copy = File.join(dir, 'prepared-copy.pdf')
      FileUtils.cp(source, copy)
      argv = ['--input', source, '--no-text', '--no-primitives-json',
              '--no-extract-images', '--output-dir', File.join(dir, 'out')]
      outputs = {}
      { true => [copy, 'recovered PDF (zero pages)', true],
        false => [source, nil, false] }.each do |repaired, returned|
        status = nil
        out, err = capture_io do
          PS.stub(:prepare_if_needed, lambda { |_path| returned }) do
            status = CLI.main(argv.dup)
          end
        end
        assert_equal 0, status, err
        outputs[repaired] = [JSON.parse(out), err]
      end
      assert_includes outputs[true][1], 'WARNING: ' + SENTENCE
      assert_equal true, outputs[true][0]['pdf_repaired']
      refute_includes outputs[false][1], 'damaged'
      assert_equal false, outputs[false][0]['pdf_repaired']
    end
  end

  # Real bundled pdftocairo + Ghostscript (Windows checkout only; skipped
  # visibly elsewhere). A file with 2000 bytes after %%EOF puts startxref
  # outside the last 1024 bytes, where the internal parser, Poppler and
  # MuPDF all look, so it has to be rebuilt; Ghostscript still reads the
  # original cleanly, so salvage succeeds. An intact file and a blank first
  # page also go through the real path and must not be called damaged.
  def test_real_bundled_helpers_flag_only_the_rebuilt_file
    ext = File.join(REPO_ROOT, 'extracted', 'sketchup_ext')
    cairo = IMP::DependencyResolver.find_pdftocairo.to_s
    gs = IMP::DependencyResolver.find_ghostscript.to_s
    bundled = lambda { |exe| !exe.empty? && File.expand_path(exe).downcase.start_with?(File.expand_path(ext).downcase) }
    unless bundled.call(cairo) && bundled.call(gs)
      skip 'bundled pdftocairo/Ghostscript not found in this checkout (Windows only)'
    end
    Dir.mktmpdir('k7_real') do |dir|
      line = "1 w 10 10 m 190 90 l S\n"
      intact = SyntheticPdfBuilder.write_pages(File.join(dir, 'D042-intact.pdf'), [line])
      blank = SyntheticPdfBuilder.write_pages(File.join(dir, 'D042-blank.pdf'), [''])
      rebuilt = File.join(dir, 'D042-trailing-bytes.pdf')
      File.binwrite(rebuilt, File.binread(intact) + (('%' + 'x' * 78 + "\n") * 25))
      assert_equal false, PS.prepare_if_needed(intact)[2]
      blank_result = PS.prepare_if_needed(blank)
      assert_match(/no readable content streams/, blank_result[1].to_s)
      assert_equal false, blank_result[2]
      rebuilt_result = PS.prepare_if_needed(rebuilt)
      assert_match(/parse failed/, rebuilt_result[1].to_s)
      assert_equal true, rebuilt_result[2]
    end
  end

  def test_cli_reaches_the_repair_through_the_real_salvage_classifier
    Dir.mktmpdir('k7_cli_chain') do |dir|
      printed = File.join(dir, 'printing-recovery.pdf')
      screen = File.join(dir, 'screen-normalized.pdf')
      source = fictional_pdf(dir)
      FileUtils.cp(source, printed)
      FileUtils.cp(source, screen)
      { 'zero pages' => true, 'encrypted' => false }.each do |reason, expected|
        PS.instance_variable_set(:@memo, {})
        FileUtils.cp(source, printed) unless File.file?(printed)
        PS.temp_salvages << printed
        report_path = File.join(dir, "report-#{expected}.json")
        cli_opts = CLI.parse_args(['--input', source, '--no-text',
                                   '--no-primitives-json', '--no-extract-images',
                                   '--output-dir', File.join(dir, 'out'),
                                   '--report', report_path])
        result = nil
        PS.stub(:needs_salvage_reason, reason) do
          PS.stub(:salvage_with_poppler, printed) do
            PS.stub(:normalize_annotation_appearances, lambda { |_i, _c = nil| screen }) do
              result = CLI.run(cli_opts)
            end
          end
        end
        assert result[:ok], result.inspect
        extra = JSON.parse(File.read(report_path))['extra']
        assert_equal expected, extra['pdf_repaired'] == true, reason
        assert_equal expected, result[:summary][:pdf_repaired], reason
        assert_match(/\(#{reason}\)\z/, extra['source_lineage']['salvage_note'])
      end
    end
  end
end
