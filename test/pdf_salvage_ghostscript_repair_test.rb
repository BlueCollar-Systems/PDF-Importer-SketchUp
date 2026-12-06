#!/usr/bin/env ruby
# test/pdf_salvage_ghostscript_repair_test.rb
#
# K9 (owner ruling 2026-12-06: repair and warn). Salvage re-reads the
# ORIGINAL PDF with Ghostscript -dPDFSTOPONERROR, which refused every file
# Ghostscript has to repair. For a damaged file a strict refusal is now
# retried once with Ghostscript's own repair; when that cannot keep Poppler's
# page count with drawing on it, Poppler's rebuilt copy is imported instead.
# Both go ahead with the K7 "parts may be missing" warning. Only a file
# neither helper can draw is refused. Intact, annotation-only and
# empty-password files behave exactly as before.
#
# Five synthetic damaged PDFs (bad startxref, no xref, shifted offsets,
# leading junk, bad page tree), one hopeless file and an intact control.
# The stubbed tests run everywhere; the real bundled-helper tests run on a
# Windows checkout (required in CI with BC_TEST_REQUIRE_BUNDLED_GS=1) and
# skip visibly elsewhere. Fictional data only. Ruby 2.2 compatible syntax.

require 'minitest/autorun'
require 'minitest/mock'
require 'tmpdir'
require 'json'
require 'fileutils'
require 'digest'

REPO_ROOT = File.expand_path('..', __dir__) unless defined?(REPO_ROOT)
require File.join(REPO_ROOT, 'test', 'support', 'synthetic_pdf_builder')
require File.join(REPO_ROOT, 'extracted', 'sketchup_ext', 'bc_pdf_vector_importer', 'cli')

BlueCollarSystems::PDFVectorImporter::Logger.debug = false

module DamagedPdfFixtures
  module_function

  # Two pages, two lines each: four primitives when fully delivered.
  LINES = "1 w 10 10 m 190 90 l S\n20 80 m 180 20 l S\n".freeze
  CASES = %w(bad_startxref no_xref shifted_offsets leading_junk bad_page_tree).freeze

  def intact(dir, name = 'D042-intact.pdf')
    SyntheticPdfBuilder.write_pages(File.join(dir, name), [LINES, LINES])
  end

  def blank(dir, name, pages = 1)
    SyntheticPdfBuilder.write_pages(File.join(dir, name), Array.new(pages) { "q 0.1 0 0 0.1 0 0 cm\nQ\n" })
  end

  def damaged(dir, name)
    raw = File.binread(intact(dir, 'D042-source-' + name + '.pdf'))
    data = case name
           when 'bad_startxref'
             raw.sub(/startxref\n\d+\n/, "startxref\n999999\n")
           when 'no_xref'
             # Objects and trailer only: the xref table and startxref are gone.
             trailer = raw[/trailer\n<<[^>]*>>\n/]
             raw[0, raw.index("\nxref\n") + 1] + trailer + "%%EOF\n"
           when 'shifted_offsets'
             # 40 bytes inserted after the header; every xref offset is now
             # 40 bytes short of its object.
             head = raw.index("\n", raw.index("\n") + 1) + 1
             raw[0, head] + '%' + ('x' * 38) + "\n" + raw[head..-1]
           when 'leading_junk'
             ('JUNK' * 128) + "\n" + raw
           when 'bad_page_tree'
             # Both page leaves lose /Type /Page (same length, offsets intact).
             raw.gsub('/Type /Page /Parent', '           /Parent')
           else
             raise ArgumentError, name
           end
    path = File.join(dir, 'D042-' + name + '.pdf')
    File.binwrite(path, data)
    path
  end

  # The page tree's /Kids is a dictionary: Poppler rebuilds two BLANK pages
  # and Ghostscript's repair finds none, so nothing can be drawn.
  def hopeless(dir)
    raw = File.binread(intact(dir, 'D042-source-hopeless.pdf'))
    node = raw[/\/Type \/Pages \/Kids \[3 0 R 4 0 R\] \/Count 2/]
    path = File.join(dir, 'D042-hopeless.pdf')
    File.binwrite(path, raw.sub(node, '/Kids << /A 3 0 R >> /Count 2'.ljust(node.length)))
    path
  end
end

class PdfSalvageGhostscriptRepairTest < Minitest::Test
  IMP = BlueCollarSystems::PDFVectorImporter
  PS = IMP::PdfSalvage
  CLI = IMP::CLI
  F = DamagedPdfFixtures

  SENTENCE = 'This PDF was damaged and had to be repaired, so parts of the ' \
             'drawing may be missing. Check the result against the PDF, or ' \
             're-save the PDF from the program that made it.'
  GS_ROUTE = /\Arepaired PDF with Ghostscript after its strict pass refused it; screen-visible annotation appearances kept \(/
  POPPLER_ROUTE = /\Arepaired PDF from Poppler's rebuilt copy after Ghostscript could not read it; annotations follow print visibility \(/

  def setup
    PS.cleanup_all
    PS.instance_variable_set(:@memo, {})
  end

  def teardown
    PS.cleanup_all
    PS.instance_variable_set(:@memo, {})
  end

  # ---- stubbed helpers (all platforms) ----

  # Fake Ghostscript at the CommandRunner boundary. The strict run (with
  # -dPDFSTOPONERROR) and the repair run (without) each copy their fixture
  # PDF to the requested output and report the given result.
  def fake_ghostscript(calls, strict, repair)
    lambda do |args, *rest|
      is_repair = !args.include?('-dPDFSTOPONERROR')
      spec = is_repair ? repair : strict
      calls << { :repair => is_repair, :args => args, :options => rest.first }
      output = args.find { |arg| arg.start_with?('-sOutputFile=') }.split('=', 2).last
      FileUtils.cp(spec[:pdf], output) if spec[:pdf]
      { :ok => spec[:ok] == true, :timed_out => spec[:timed_out] == true,
        :exitstatus => spec[:ok] == true ? 0 : 1, :stdout => spec[:stdout].to_s,
        :stderr => '', :error => nil }
    end
  end

  def with_ghostscript(runner, &block)
    IMP::DependencyResolver.stub(:find_ghostscript, 'fake-gs') do
      if defined?(IMP::CommandRunner)
        IMP::CommandRunner.stub(:run, runner, &block)
      else
        PS.stub(:fallback_run_pdftocairo, runner, &block)
      end
    end
  end

  # Poppler's rebuilt copy, registered the way salvage_with_poppler does.
  def poppler_copy(dir, fixture)
    copy = File.join(dir, 'poppler-rebuilt-' + rand(1_000_000).to_s + '.pdf')
    FileUtils.cp(fixture, copy)
    PS.temp_salvages << copy
    copy
  end

  STRICT_REFUSAL = { :ok => false, :stdout => "Error: /syntaxerror in --runpdf--\n" }.freeze

  def test_the_five_fixtures_are_damage_to_the_real_classifier_and_the_control_is_not
    Dir.mktmpdir('k9_classify') do |dir|
      F::CASES.each do |name|
        reason = PS.send(:needs_salvage_reason, F.damaged(dir, name))
        assert PS.damage_reason?(reason), "#{name} must take the damaged-file path, got #{reason.inspect}"
      end
      assert PS.damage_reason?(PS.send(:needs_salvage_reason, F.hopeless(dir)))
      assert_nil PS.send(:needs_salvage_reason, F.intact(dir))
    end
  end

  def test_strict_refusal_of_a_damaged_file_is_repaired_by_ghostscript
    F::CASES.each do |name|
      Dir.mktmpdir('k9_gs_repair') do |dir|
        source = F.damaged(dir, name)
        before = File.binread(source)
        good = F.intact(dir, 'D042-good-output.pdf')
        copy = poppler_copy(dir, good)
        calls = []
        logged = []
        result = nil
        runner = fake_ghostscript(calls, STRICT_REFUSAL,
          :ok => true, :pdf => good, :stdout => "   **** Warning: File has some garbage before %PDF- .\n")
        PS.stub(:salvage_with_poppler, copy) do
          PS.stub(:log_warn, lambda { |message| logged << message }) do
            with_ghostscript(runner) { result = PS.prepare_if_needed(source) }
          end
        end
        reason = PS.send(:needs_salvage_reason, source)
        refute_equal source, result[0], name
        assert_match GS_ROUTE, result[1], name
        assert result[1].end_with?("(#{reason})"), result[1]
        assert_equal true, result[2], "#{name}: the K7 warning must be shown"
        assert_equal [false, true], calls.map { |call| call[:repair] }, name
        assert_includes calls[0][:args], '-dPDFSTOPONERROR'
        refute_includes calls[1][:args], '-dPDFSTOPONERROR'
        assert_equal calls[0][:args].reject { |arg| arg == '-dPDFSTOPONERROR' || arg.start_with?('-sOutputFile=') },
                     calls[1][:args].reject { |arg| arg.start_with?('-sOutputFile=') },
                     'the repair run is the strict command without -dPDFSTOPONERROR'
        if calls[1][:options]
          assert_equal 'PdfAnnotationNormalization', calls[0][:options][:context]
          assert_equal 'PdfAnnotationRepair', calls[1][:options][:context]
          assert_equal calls[0][:options][:timeout_s], calls[1][:options][:timeout_s], 'same time limit'
        end
        assert logged.any? { |line| line.include?('strict pass refused a damaged PDF') }, logged.inspect
        assert_includes logged, 'Ghostscript repair stdout:    **** Warning: File has some garbage before %PDF- .'
        refute File.exist?(copy), 'Poppler copy is only the page-count oracle on this route'
        assert_equal before, File.binread(source), 'the original is never written'
        PS.cleanup(result[0])
      end
    end
  end

  def test_repair_that_cannot_keep_the_pages_falls_back_to_poppler_copy
    [{ :ok => true, :pdf => :blank }, { :ok => false, :stdout => "Error: /undefined in --runpdf--\n" }].each do |repair|
      Dir.mktmpdir('k9_poppler_route') do |dir|
        source = F.damaged(dir, 'bad_page_tree')
        repair = repair.merge(:pdf => F.blank(dir, 'D042-gs-blank.pdf')) if repair[:pdf] == :blank
        copy = poppler_copy(dir, F.intact(dir, 'D042-good-output.pdf'))
        calls = []
        result = nil
        second = nil
        PS.stub(:salvage_with_poppler, copy) do
          with_ghostscript(fake_ghostscript(calls, STRICT_REFUSAL, repair)) do
            result = PS.prepare_if_needed(source)
            second = PS.prepare_if_needed(source)
          end
        end
        assert_equal copy, result[0], repair.inspect
        assert_match POPPLER_ROUTE, result[1]
        assert result[1].end_with?('(zero pages)'), result[1]
        assert_equal true, result[2]
        assert File.file?(copy), 'the imported Poppler copy must survive preparation'
        assert_includes PS.temp_salvages, copy
        assert_equal result, second, 'memoized'
        assert_equal 2, calls.length, 'the memo must not run Ghostscript again'
        PS.cleanup(result[0])
        refute File.exist?(copy), 'the host cleanup still removes it'
      end
    end
  end

  def test_nothing_drawable_from_either_helper_refuses_cleanly
    Dir.mktmpdir('k9_refuse') do |dir|
      source = F.hopeless(dir)
      before = File.binread(source)
      copy = poppler_copy(dir, F.blank(dir, 'D042-poppler-blank.pdf', 2))
      calls = []
      error = nil
      PS.stub(:salvage_with_poppler, copy) do
        with_ghostscript(fake_ghostscript(calls, STRICT_REFUSAL,
                                          :ok => true, :pdf => F.blank(dir, 'D042-gs-blank.pdf'))) do
          error = assert_raises(PS::SalvageError) { PS.prepare_if_needed(source) }
        end
      end
      assert_match(/\AThis PDF is damaged and could not be repaired\. Ghostscript: repair kept 1 of 2 pages\./, error.message)
      assert_includes error.message, "Poppler's rebuilt copy: no page draws anything."
      assert_includes error.message, 'Re-save the PDF from the program that made it and import again.'
      assert_includes error.message, 'No incomplete import was created.'
      refute File.exist?(copy), 'the rejected Poppler copy is removed'
      assert_empty PS.temp_salvages, 'no rejected output is kept'
      assert_equal before, File.binread(source)
      assert_equal [false, true], calls.map { |call| call[:repair] }
    end
  end

  def test_strict_refusal_stays_final_for_files_that_are_not_damaged
    ['encrypted', 'no readable content streams'].each do |reason|
      Dir.mktmpdir('k9_not_damaged') do |dir|
        source = F.intact(dir)
        copy = poppler_copy(dir, F.intact(dir, 'D042-good-output.pdf'))
        calls = []
        PS.stub(:needs_salvage_reason, reason) do
          PS.stub(:salvage_with_poppler, copy) do
            with_ghostscript(fake_ghostscript(calls, STRICT_REFUSAL, :ok => true, :pdf => copy)) do
              error = assert_raises(PS::SalvageError) { PS.prepare_if_needed(source) }
              assert_equal PS::SalvageError, error.class, 'callers still receive exactly SalvageError'
              assert error.strict_refusal?
              assert_match(/Could not preserve visible PDF annotations/, error.message)
            end
          end
        end
        assert_equal [false], calls.map { |call| call[:repair] }, "#{reason}: no repair attempt"
      end
    end
  end

  def test_annotation_only_refusal_is_unchanged
    Dir.mktmpdir('k9_annotations') do |dir|
      source = F.intact(dir)
      calls = []
      PS.stub(:needs_salvage_reason, 'page annotations') do
        with_ghostscript(fake_ghostscript(calls, STRICT_REFUSAL, :ok => true, :pdf => source)) do
          assert_raises(PS::SalvageError) { PS.prepare_if_needed(source) }
        end
      end
      assert_equal [false], calls.map { |call| call[:repair] }
    end
  end

  def test_time_limit_and_missing_helper_are_never_retried
    Dir.mktmpdir('k9_no_retry') do |dir|
      source = F.damaged(dir, 'leading_junk')
      copy = poppler_copy(dir, F.intact(dir, 'D042-good-output.pdf'))
      calls = []
      PS.stub(:salvage_with_poppler, copy) do
        with_ghostscript(fake_ghostscript(calls, { :ok => false, :timed_out => true }, :ok => true, :pdf => copy)) do
          error = assert_raises(PS::SalvageError) { PS.prepare_if_needed(source) }
          refute error.strict_refusal?, 'a time limit is not a refusal of the file'
          assert_match(/time limit/, error.message)
        end
      end
      assert_equal [false], calls.map { |call| call[:repair] }
      copy = poppler_copy(dir, F.intact(dir, 'D042-good-output.pdf'))
      PS.stub(:salvage_with_poppler, copy) do
        IMP::DependencyResolver.stub(:find_ghostscript, nil) do
          error = assert_raises(PS::SalvageError) { PS.prepare_if_needed(source) }
          assert_match(/bundled Ghostscript/, error.message)
        end
      end
    end
  end

  def test_intact_file_is_untouched
    Dir.mktmpdir('k9_intact') do |dir|
      source = F.intact(dir)
      before = File.binread(source)
      never = lambda { |*_args| flunk 'no helper may run for an intact file' }
      result = nil
      PS.stub(:salvage_with_poppler, never) do
        with_ghostscript(never) { result = PS.prepare_if_needed(source) }
      end
      assert_equal [source, nil, false], result
      assert_equal before, File.binread(source)
    end
  end

  def test_paint_detection_ignores_names_strings_and_bare_state
    paints = lambda { |stream| PS.send(:stream_paints?, stream) }
    refute paints.call("q 0.1 0 0 0.1 0 0 cm\nQ"), 'the blank page Ghostscript writes'
    refute paints.call("/S gs /f cs 1 w q Q"), 'names are not operators'
    refute paints.call("BT (S f B) Td ET"), 'strings are not operators'
    refute paints.call('')
    assert paints.call("10 w\n0 G\n100 100 m\n1900 900 l\nS")
    assert paints.call('0 0 10 10 re f*')
    assert paints.call('q /x5 Do Q')
    assert paints.call('BT /F1 12 Tf (EX12) Tj ET')
    assert paints.call("BT [(A) 120 (B)] TJ ET")
  end

  def test_cli_report_records_the_repair_route_and_the_warning
    Dir.mktmpdir('k9_cli') do |dir|
      source = F.damaged(dir, 'leading_junk')
      good = F.intact(dir, 'D042-good-output.pdf')
      copy = poppler_copy(dir, good)
      report_path = File.join(dir, 'report.json')
      opts = CLI.parse_args(['--input', source, '--no-text', '--no-primitives-json',
                             '--no-extract-images', '--output-dir', File.join(dir, 'out'),
                             '--report', report_path])
      result = nil
      PS.stub(:salvage_with_poppler, copy) do
        with_ghostscript(fake_ghostscript([], STRICT_REFUSAL, :ok => true, :pdf => good)) do
          result = CLI.run(opts)
        end
      end
      assert result[:ok], result.inspect
      assert_equal 4, result[:summary][:primitives]
      report = JSON.parse(File.read(report_path))
      extra = report['extra']
      assert_equal true, extra['pdf_repaired']
      assert_equal SENTENCE, extra['pdf_repair_note']
      assert_equal 1, report['result']['warnings']
      assert_includes extra['human_summary'], SENTENCE
      assert_match GS_ROUTE, extra['source_lineage']['salvage_note']
      assert_equal true, result[:summary][:pdf_repaired]
    end
  end

  # ---- real bundled pdftocairo + Ghostscript (Windows checkout) ----

  def require_bundled_helpers
    ext = File.expand_path(File.join(REPO_ROOT, 'extracted', 'sketchup_ext')).downcase
    found = [IMP::DependencyResolver.find_pdftocairo.to_s, IMP::DependencyResolver.find_ghostscript.to_s]
    bundled = found.all? { |exe| !exe.empty? && File.expand_path(exe).downcase.start_with?(ext) }
    return if bundled
    if ENV['BC_TEST_REQUIRE_BUNDLED_GS'] == '1'
      flunk 'Required bundled pdftocairo and Ghostscript must resolve; no skip or system fallback: ' + found.inspect
    end
    skip 'bundled pdftocairo/Ghostscript not found in this checkout (Windows only)'
  end

  def cli_import(dir, source)
    PS.instance_variable_set(:@memo, {})
    report_path = File.join(dir, File.basename(source, '.pdf') + '-report.json')
    opts = CLI.parse_args(['--input', source, '--no-text', '--no-primitives-json',
                           '--no-extract-images', '--output-dir', File.join(dir, 'out'),
                           '--report', report_path])
    result = CLI.run(opts)
    [result, JSON.parse(File.read(report_path))]
  end

  def test_real_helpers_import_each_damaged_case_with_the_warning
    require_bundled_helpers
    Dir.mktmpdir('k9_real') do |dir|
      clean_result, clean_report = cli_import(dir, F.intact(dir))
      assert clean_result[:ok], clean_result.inspect
      clean_primitives = clean_result[:summary][:primitives]
      assert_equal 4, clean_primitives
      F::CASES.each do |name|
        source = F.damaged(dir, name)
        before = File.binread(source)
        result, report = cli_import(dir, source)
        assert result[:ok], "#{name}: #{result.inspect}"
        assert_equal clean_primitives, result[:summary][:primitives], "#{name}: every line delivered"
        assert_equal 2, result[:summary][:pages], name
        extra = report['extra']
        assert_equal true, extra['pdf_repaired'], name
        assert_equal SENTENCE, extra['pdf_repair_note'], name
        assert_equal clean_report['result']['warnings'] + 1, report['result']['warnings'], name
        route = name == 'bad_page_tree' ? POPPLER_ROUTE : GS_ROUTE
        assert_match route, extra['source_lineage']['salvage_note'], name
        assert_equal before, File.binread(source), "#{name}: the original is never written"
      end
    end
  end

  def test_real_helpers_refuse_a_hopeless_file_cleanly
    require_bundled_helpers
    Dir.mktmpdir('k9_real_hopeless') do |dir|
      source = F.hopeless(dir)
      error = assert_raises(PS::SalvageError) { PS.prepare_if_needed(source) }
      assert_match(/\AThis PDF is damaged and could not be repaired\./, error.message)
      assert_empty PS.temp_salvages, 'no rejected output is kept'
      result, report = cli_import(dir, source)
      refute result[:ok]
      assert_equal 0, report['result']['primitives']
      assert_match(/could not be repaired/, report['extra']['open_failure']['message'])
      refute report['extra'].key?('pdf_repaired')
    end
  end

  def test_real_helpers_leave_an_intact_file_alone
    require_bundled_helpers
    Dir.mktmpdir('k9_real_intact') do |dir|
      source = F.intact(dir)
      assert_equal [source, nil, false], PS.prepare_if_needed(source)
      result, report = cli_import(dir, source)
      assert result[:ok]
      refute report['extra'].key?('pdf_repaired')
      assert_equal 0, report['result']['warnings']
    end
  end
end
