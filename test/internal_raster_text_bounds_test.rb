require 'minitest/autorun'
require 'tmpdir'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/main'
require_relative 'support/synthetic_pdf_builder'

module Geom
  Point3d = BlueCollarSystems::PDFVectorImporter::CairoGlyphSource::NumericPoint unless const_defined?(:Point3d)
end

class InternalRasterTextBoundsTest < Minitest::Test
  Importer = BlueCollarSystems::PDFVectorImporter
  Bounds = Importer::ItemRasterSourceBounds
  Media = [10, 20, 110, 100].freeze

  # Parse the original PDF text-show operands and font dictionary in Ruby.
  # The SVG observations are supplied in memory; no host or renderer starts.
  def with_page(stream, widths = '/FirstChar 65 /LastChar 66 /Widths [800 700]', font = 'Helvetica')
    Dir.mktmpdir('raster-spans') do |dir|
      pdf = SyntheticPdfBuilder.write(File.join(dir, 'fixture.pdf'), [
        '<< /Type /Catalog /Pages 2 0 R >>',
        '<< /Type /Pages /Count 1 /Kids [3 0 R] >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [10 20 110 100] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>',
        SyntheticPdfBuilder.stream_object('', "BT /F1 10 Tf #{stream} ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /#{font} #{widths} >>"
      ])
      parser = Importer::PDFParser.new(pdf)
      parser.parse
      items = Importer::TextParser.new(parser.page_data(1)[:content_streams],
        parser.page_font_maps(1), :strict_text_fidelity => true).parse
      Importer::TextSourceIdentity.assign!(items, 1)
      yield pdf, items, { :internal_raster_fonts => Bounds.page_font_metrics(parser, 1) }
    end
  end

  def document(origins, view = '100 80')
    uses = origins.map { |x,y| %Q{<use xlink:href="#glyph-0-0" x="#{x}" y="#{y}"/>} }.join
    { :svg => %Q{<svg viewBox="0 0 #{view}"><defs><g id="glyph-0-0"><path d="M -1 0 L 3 0 L 3 -4 L -1 -4 Z"/></g></defs>#{uses}</svg>},
      :missing_fonts => [], :missing_language_packs => [] }
  end

  def bounds(pdf, item, peers, opts, doc, rotation = 0)
    Importer.item_raster_source_bounds!(pdf, 1, item, peers, Media, Media,
      rotation, opts, doc)
  end

  def test_cutlist_rows_follow_pdf_leading_and_retain_hex_quote_operands
    stream = %q{18 TL 1 0 0 1 30 85 Tm (AB) Tj T* (BA) Tj <4141> ' 1 0.5 <4242> "}
    with_page(stream, '/Encoding /WinAnsiEncoding') do |pdf, items, opts|
      # Independent Helvetica pen positions in the displayed MediaBox.
      doc = document([[20,15],[26.67,15], [20,33],[26.67,33],
                      [20,51],[26.67,51], [20,69],[27.17,69]])
      assert_equal %w[AB BA AA BB], items.map(&:text)
      assert_equal [85, 67, 49, 31], items.map(&:y)
      assert_equal ['Tj', 'Tj', "'", '"'], items.map(&:source_show_operator)
      assert_equal ['<4141>', '<4242>'], items.last(2).map(&:source_show_operand)
      assert_equal 1.0, items.last.source_text_state[:word_spacing]
      items.each_with_index do |item, i|
        row = bounds(pdf, item, items, opts, doc)
        assert_equal [2*i, 2*i+1], row[:source_placements].map { |p| p[:placement_index] }
        assert_equal 85 - 18*i, Bounds.validate!(row)[1]
      end
    end
  end

  def test_tj_adjustment_and_overhang_use_observations_not_a_nominal_word_box
    with_page('1 0 0 1 30 40 Tm [(A) 100 (B)] TJ') do |pdf, items, opts|
      item = items.fetch(0)
      assert_nil item.bbox_x0
      row = bounds(pdf, item, items, opts, document([[20, 60], [27, 60]]))
      assert_equal [29, 40, 40, 44], Bounds.validate!(row)
      assert_equal [29, 40, 40, 44], Importer::RepresentationFidelity.strict_source_bbox_pdf(item)
      assert_equal 'internal_show_source_glyphs', row[:canonical_box_basis]
      assert_equal [0, 1], row[:source_placements].map { |p| p[:placement_index] }
    end
  end

  def test_rotated_show_and_rotated_page_keep_one_raw_source_box
    with_page('0 1 -1 0 30 40 Tm (AB) Tj') do |pdf, items, opts|
      # Raw pens (30,40),(30,48) display at x=20,28 on the 90-degree page.
      row = bounds(pdf, items.first, items, opts, document([[20,20],[28,20]], '80 100'), 90)
      assert_equal [26,39,30,51], Bounds.validate!(row)
      crop = Importer.item_raster_crop_geometry(items.first, Media, 90, 72, 0, nil, row)
      assert_equal [19,16,12,4], crop[:pixel_crop]
    end
  end

  def test_partial_run_and_intersecting_foreign_ink_leave_distant_neighbor_intact
    stream = '1 0 0 1 30 40 Tm (AB) Tj 1 0 0 1 60 40 Tm (A) Tj 1 0 0 1 90 40 Tm (B) Tj'
    with_page(stream) do |pdf, items, opts|
      doc = document([[20,60], [50,60], [53,60], [80,60]])
      first, second, good = items
      err = assert_raises(Importer::RepresentationFidelity::ContractError) { bounds(pdf, first, items, opts, doc) }
      assert_includes err.message, 'internal_glyph_run_unverified'
      err = assert_raises(Importer::RepresentationFidelity::ContractError) { bounds(pdf, second, items, opts, doc) }
      assert_includes err.message, 'internal_glyph_crop_overlaps_peer'
      assert_nil first.bbox_x0
      assert_nil second.bbox_x0
      assert_equal [89,40,93,44], Bounds.validate!(bounds(pdf, good, items, opts, doc))
    end
  end

  def test_adjacent_identical_shows_keep_both_crops_when_only_padding_would_hit_a_peer
    with_page('1 0 0 1 30 40 Tm (A) Tj (A) Tj', '/FirstChar 65 /Widths [470]') do |pdf, items, opts|
      assert_equal 2, items.size
      doc = document([[20,60], [24.7,60]])
      crops = items.map do |item|
        row = bounds(pdf, item, items, opts, doc)
        crop = Importer.item_raster_crop_geometry(item, Media, 0, 150, 1.5, nil, row)
        assert_raises(Importer::RepresentationFidelity::ContractError) do
          Bounds.requested_box!(row, Media, 0, 1.5)
        end
        assert_equal row[:source_ink_box], Bounds.validate!(row)
        assert_equal crop[:requested_source_box],
          Bounds.requested_box!(row, Media, 0, crop[:source_crop_padding_points])
        crop[:source_box]
      end
      # First ink ends at 33, second ink begins at 33.7. Include all of
      # each glyph, but no neighbour ink, even after outward pixel rounding.
      assert_operator crops[0][2], :>=, 33
      assert_operator crops[0][2], :<, 33.7
      assert_operator crops[1][0], :<=, 33.7
      assert_operator crops[1][0], :>, 33
    end
  end

  def test_exact_fake_bold_repaint_has_one_item_and_one_physical_glyph
    with_page('30 40 Td (A) Tj 0 0 Td <41> Tj') do |pdf, items, opts|
      assert_equal ['A'], items.map(&:text)
      row = bounds(pdf, items.first, items, opts, document([[20,60], [20,60]]))
      assert_equal [29, 40, 33, 44], Bounds.validate!(row)
      assert_equal 1, row[:source_placements].size
    end
  end

  def test_missing_svg_or_source_width_never_supplies_an_estimated_box
    with_page('1 0 0 1 30 40 Tm (AB) Tj', '', 'TrainingFont') do |pdf, items, opts|
      [{}, document([[20,60],[25,60]])].each do |doc|
        error = assert_raises(Importer::RepresentationFidelity::ContractError) do
          bounds(pdf, items.first, items, opts.dup, doc)
        end
        assert_match(/source_svg_unavailable|internal_glyph_run_unverified/, error.message)
        assert_nil items.first.bbox_x0
      end
    end
  end

  def test_standard_helvetica_without_widths_uses_signed_horizontal_scale_rise_and_tj
    stream = '-50 Tz 2 Ts 1 0 0 1 60 40 Tm [(A) -100 (B)] TJ'
    with_page(stream, '/Encoding /WinAnsiEncoding') do |pdf, items, opts|
      # 10 pt x 0.667 gives 6.67 pt, TJ -100 adds 1 pt. A scale of
      # -50% moves the second glyph 3.835 pt left. Rise lifts both 2 pt.
      origins = Bounds.show_origins(items.first, opts[:internal_raster_fonts])
      assert_equal [60, 42], origins.first.first(2)
      assert_in_delta 56.165, origins.last.first, 0.000001
      wrong = document([[50,58], [53.835,58]])
      assert_raises(Importer::RepresentationFidelity::ContractError) do
        bounds(pdf, items.first, items, opts.dup, wrong)
      end
      row = bounds(pdf, items.first, items, opts, document([[50,58], [46.165,58]]))
      assert_in_delta 55.165, Bounds.validate!(row).first, 0.000001
      assert_equal [42,63,46], Bounds.validate!(row).drop(1)
    end
  end

  def test_mixed_span_needs_an_observed_space_even_with_declared_widths
    widths = ([600] * 34).join(' ')
    with_page('1 0 0 1 30 40 Tm (A A) Tj', "/FirstChar 32 /Widths [#{widths}]",
              'CourierNewPS-BoldMT') do |pdf, items, opts|
      doc = document([[20,60], [32,60]])
      assert_raises(Importer::RepresentationFidelity::ContractError) do
        bounds(pdf, items.first, items, opts.dup, doc)
      end
      doc[:svg] = doc[:svg].sub('</defs>', '<g id="glyph-0-1"></g></defs>').sub(
        '</svg>', '<use xlink:href="#glyph-0-1" x="26" y="60"/></svg>')
      row = bounds(pdf, items.first, items, opts, doc)
      assert_equal [29,40,45,44], Bounds.validate!(row)
      assert_equal 2, row[:source_placements].size
      tampered = row.merge(:canonical_source_box => [29,40,44,44])
      assert_raises(Importer::RepresentationFidelity::ContractError) { Bounds.validate!(tampered) }
    end
  end

  def test_dialog_shows_raster_renderer_and_span_detail_and_distinguishes_total_loss
    stats = { :pages => 1, :text => 0, :edges => 90, :text_mode => :raster,
      :text_delivery_failures => [{'source_span_id'=>'text_span:1:0', 'reason'=>'text_item_failed',
        'detail'=>'no verified source glyph bounds', 'page'=>1}] }
    report = Importer::ReportDialog
    assert_includes report.build_summary(stats), 'text_span:1:0: text_item_failed — no verified source glyph bounds'
    assert_includes report.build_summary(stats), 'all requested Raster text was left out'
    assert_includes report.completion_status(stats), 'No Raster text items were placed.'
    stats[:text] = 1
    stats[:text_renderers] = [{:page=>1, :renderer=>:ghostscript_real_item_raster}]
    summary = report.build_summary(stats)
    assert_includes summary, 'as Raster images'
    assert_includes summary, 'Ghostscript Raster text images'
    refute_includes summary, 'all requested Raster text was left out'
  end
end
