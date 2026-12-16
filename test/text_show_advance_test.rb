require 'minitest/autorun'
require 'tmpdir'
require_relative 'support/synthetic_pdf_builder'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/pdf_parser'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/text_parser'

class TextShowAdvanceTest < Minitest::Test
  Importer = BlueCollarSystems::PDFVectorImporter

  def parse(streams, maps = {}, opts = {})
    Importer::TextParser.new(Array(streams), maps, opts).parse
  end

  def with_pdf(content, font, extra = [])
    Dir.mktmpdir('text-shows') do |dir|
      pdf = SyntheticPdfBuilder.write(File.join(dir, 'shows.pdf'), [
        '<< /Type /Catalog /Pages 2 0 R >>',
        '<< /Type /Pages /Count 1 /Kids [3 0 R] >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>',
        SyntheticPdfBuilder.stream_object('', content),
        "<< /Type /Font #{font} >>"
      ] + extra)
      parser = Importer::PDFParser.new(pdf)
      parser.parse
      yield parser.page_data(1)[:content_streams], parser.page_font_maps(1)
    end
  end

  def test_each_quantity_and_mark_survives_both_density_thresholds
    [60, 105].each do |count|
      expected = []
      rows = (1..count).map do |i|
        y = 744 - ((i - 1) % 60 + 1) * 12
        x = i > 60 ? 105 : 5
        expected << ['2', x, y] << ["B#{i}", x + 30, y]
        "1 0 0 1 #{x} #{y} Tm (2) Tj 1 0 0 1 #{x + 30} #{y} Tm (B#{i}) Tj"
      end
      stream = "BT /F1 10 Tf #{rows.join(' ')} ET"
      [{}, { :merge_text_runs => false }, { :strict_text_fidelity => true }].each do |opts|
        items = parse(stream, {}, opts)
        assert_equal 2 * count, items.size
        assert_equal expected, items.map { |it| [it.text, it.x, it.y] }
        assert_equal items.size, items.map(&:source_paint_order).uniq.size
      end
    end
  end

  def test_distinct_operations_survive_even_at_exactly_the_same_position
    stream = 'BT /F1 10 Tf 10 20 Td 0 Tz (1) Tj (1) Tj (X31) Tj 0 0 Td (1234567890) Tj ET'
    [false, true].each do |strict|
      items = parse(stream, {}, :strict_text_fidelity => strict)
      assert_equal %w[1 1 X31 1234567890], items.map(&:text)
      assert_equal [10] * 4, items.map(&:x)
      assert_equal 4, items.map(&:source_paint_order).uniq.size
    end
  end

  def test_adjacent_helvetica_runs_and_repeated_digits_without_to_unicode
    content = 'BT /F1 10 Tf 10 20 Td (W8) Tj (X31) Tj 0 12 Td (1) Tj <31> Tj ET'
    with_pdf(content, '/Subtype /Type1 /BaseFont /Helvetica') do |streams, maps|
      [false, true].each do |strict|
        items = parse(streams, maps, :strict_text_fidelity => strict)
        assert_equal %w[W8 X31 1 1], items.map(&:text)
        assert_equal [20, 20, 32, 32], items.map(&:y)
        [10, 25, 10, 15.56].each_with_index do |x, i|
          assert_in_delta x, items[i].x, 1e-7
          assert_equal items[i].x, items[i].source_text_matrix[4]
          assert items[i].source_decode_complete
        end
      end
    end
  end

  def test_widths_spacing_and_adjustments_move_only_text_matrix_across_streams
    content = %q{q 2 0 0 3 4 5 cm BT /F1 10 Tf 0 1 -1 0 10 20 Tm 12 TL -50 Tz 3 1 (A ) " [(A) 100 <42> -50] TJ}
    widths = [250] + [500] * 32 + [800, 700]
    with_pdf(content, '/Subtype /TrueType /FirstChar 32 /LastChar 66 /Widths 6 0 R',
             ["[#{widths.join(' ')}]"]) do |streams, maps|
      streams << %q{[-200] TJ (B) Tj T* (A) Tj (B) Tj ET Q}
      items = parse(streams, maps, :strict_text_fidelity => true)
      assert_equal ['A ', 'AB', 'B', 'A', 'B'], items.map(&:text)
      # In text space: -(8 + 2.5 + 2 + 3)/2, -(8 + 7 + 2 - 1 + 0.5)/2, -2/2.
      assert_equal [48, 48, 48, 72, 72], items.map(&:x)
      assert_equal [65, 41.75, 14, 65, 51.5], items.map(&:y)
      assert_equal [0, 0, 1, 1, 1], items.map { |it| it.source_paint_order.first }
    end
  end

  def test_unknown_font_preserves_adjacent_runs_and_follows_spacing
    stream = 'BT /F1 10 Tf 10 20 Td (W8) Tj (X31) Tj 0 10 Td (1) Tj (1) Tj ET'
    [false, true].each do |strict|
      items = parse(stream, {}, :strict_text_fidelity => strict, :merge_text_runs => false)
      assert_equal %w[W8 X31 1 1], items.map(&:text)
      assert_equal [10, 20, 10, 15], items.map(&:x)
    end
  end

  def test_font_change_and_quote_use_current_size_and_preserve_the_line_origin
    stream = %q{BT /F1 10 Tf 10 50 Td 12 TL (A) Tj /F1 20 Tf (B) Tj (C) Tj (D) ' (E) Tj ET}
    with_pdf(stream, '/Subtype /Type1 /BaseFont /Courier') do |streams, maps|
      items = parse(streams, maps)
      assert_equal [10, 16, 28, 10, 22], items.map(&:x)
      assert_equal [50, 50, 50, 38, 38], items.map(&:y)
    end
  end

  def test_split_fraction_slash_and_quotes_are_not_noise
    stream = %q{BT /F1 10 Tf (2'-6 ) Tj (1) Tj [(/)] TJ (2) Tj (") Tj ET}
    [false, true].each do |strict|
      items = parse(stream, {}, :strict_text_fidelity => strict)
      assert_equal %q{2'-6 1/2"}, items.map(&:text).join
      assert_equal 5, items.size
    end
  end

  def test_tj_space_sized_adjustment_preserves_measurement_and_raw_codes
    stream = %q{BT /F1 10 Tf 0 1 -1 0 10 20 Tm [(2'-6) -278 (1) -20 (/) 20 (2")] TJ (X) Tj ET}
    with_pdf(stream, '/Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding') do |streams, maps|
      [false, true].each do |strict|
        items = parse(streams, maps, :strict_text_fidelity => strict)
        assert_equal [%q{2'-6 1/2"}, 'X'], items.map(&:text)
        assert_equal [{:raw_hex=>'32272d36'}, {:adjustment=>-278}, {:raw_hex=>'31'},
          {:adjustment=>-20}, {:raw_hex=>'2f'}, {:adjustment=>20}, {:raw_hex=>'3222'}],
          items.first.source_code_tokens
        # No additional width for the inferred space.
        assert_in_delta 20 + (4*556 + 191 + 333 + 278 + 278 + 355) * 0.01, items.last.y, 1e-6
      end
    end
  end

  def test_adjustments_do_not_create_leading_trailing_or_duplicate_spaces
    stream = 'BT /F1 10 Tf [-300 (A ) -278 (B) -278 ( C) -80 (D) -300] TJ ET'
    assert_equal ['A B CD'], parse(stream).map(&:text)
  end

  def test_high_bytes_follow_the_declared_simple_encoding
    stream = %q{BT /F1 10 Tf (10'-6\275") Tj <929496> Tj ET}
    { 'WinAnsi' => [%q{10'-6½"}, '’”–'], 'MacRoman' => [%q{10'-6Ω"}, 'íîñ'] }.each do |name, expected|
      with_pdf(stream, "/Subtype /Type1 /BaseFont /Helvetica /Encoding /#{name}Encoding") do |streams, maps|
        [false, true].each do |strict|
          items = parse(streams, maps, :strict_text_fidelity => strict)
          assert_equal expected, items.map(&:text)
          assert_equal [{:raw_hex=>'3130272d36bd22'}], items.first.source_code_tokens
        end
      end
    end
  end

  def test_undefined_standard_encoding_code_cannot_silently_shorten_a_measurement
    with_pdf('BT /F1 10 Tf <369237bd> Tj ET', '/Subtype /Type1 /BaseFont /Helvetica') do |streams, maps|
      item = parse(streams, maps).first
      assert_equal "6\uFFFD7‰", item.text
      refute item.source_decode_complete
      assert_equal [{:raw_hex=>'369237bd'}], item.source_code_tokens
    end
  end

  def test_differences_override_base_encoding_and_to_unicode_has_priority
    content = 'BT /F1 10 Tf <bdbe> Tj ET'
    font = '/Subtype /TrueType /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [189 /onequarter] >>'
    with_pdf(content, font) do |streams, maps|
      assert_equal ['¼¾'], parse(streams, maps).map(&:text)
    end
    with_pdf(content, font + ' /ToUnicode 6 0 R',
             [SyntheticPdfBuilder.stream_object('', "2 beginbfchar\n<bd> <0041>\n<be> <0042>\nendbfchar")]) do |streams, maps|
      assert_equal ['AB'], parse(streams, maps).map(&:text)
    end
  end

  def test_repaint_is_one_item_but_adjacent_digits_and_nearby_quantities_survive
    stream = 'BT /F1 10 Tf 10 20 Td (1) Tj (1) Tj 0 0 Td (1) Tj (1) Tj ' \
             '1 0 0 1 10.1 20 Tm (1) Tj 0 0 Td (2) Tj 0 0 Td (2) Tj ET'
    [false, true].each do |strict|
      items = parse(stream, {}, :strict_text_fidelity => strict)
      assert_equal %w[1 1 1 2], items.map(&:text)
      assert_equal [10, 15, 10.1, 10.1], items.map(&:x)
    end
  end

  def test_identity_widths_use_two_byte_cids_not_decoded_character_count
    content = 'BT /F1 10 Tf 10 20 Td 1 Tc 8 Tw <00200041> Tj <0042> Tj <0043> Tj ET'
    font = '/Subtype /Type0 /BaseFont /Fixture /Encoding /Identity-H /DescendantFonts [6 0 R] /ToUnicode 7 0 R'
    cmap = "3 beginbfchar\n<0020> <0020>\n<0041> <00410041>\n<0042> <0042>\nendbfchar"
    with_pdf(content, font, [
      '<< /Type /Font /Subtype /CIDFontType2 /W [32 [300] 65 65 700] /DW 900 >>',
      SyntheticPdfBuilder.stream_object('', cmap)
    ]) do |streams, maps|
      items = parse(streams, maps, :strict_text_fidelity => true)
      assert_equal [' AA', 'B', 'C'], items.map(&:text)
      assert_equal [10, 22, 32], items.map(&:x)
    end
  end
end
