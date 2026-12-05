require 'minitest/autorun'
require 'tmpdir'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/cli'

class SalvageRefusalReportTest < Minitest::Test
  Importer = BlueCollarSystems::PDFVectorImporter

  def assert_refusal(trailer_entry, expected_reason)
    Dir.mktmpdir('refusal-report') do |dir|
      input = File.join(dir, 'drawing.pdf')
      File.binwrite(input, "%PDF-1.4\ntrailer\n<< /Size 2 #{trailer_entry} >>\nstartxref\n1\n%%EOF\n")
      opts = Importer::CLI.parse_args(['--input', input, '--output-dir', dir])
      message = 'The PDF could not be opened by the test helper.'
      result = Importer::PdfSalvage.stub(:prepare_if_needed, lambda { |_| raise Importer::PdfSalvage::SalvageError, message }) do
        Importer::CLI.run(opts)
      end
      refute result[:ok]
      assert_equal 'refused', result[:summary][:status]
      assert_equal expected_reason, result[:summary][:reason]
      report = JSON.parse(File.read(result[:summary][:report]))
      assert_equal expected_reason, report['extra']['open_failure']['reason']
      assert_equal expected_reason, report['fallback']['reason']
      assert_equal 0, report['result']['primitives']
      assert_equal "Import refused for drawing.pdf. #{message}", report['extra']['human_summary']
    end
  end

  def test_unreadable_file_with_no_encryption_marker
    assert_refusal('', 'unreadable')
  end

  def test_pdf_with_declared_encryption
    assert_refusal('/Encrypt 4 0 R', 'encrypted')
  end
end
