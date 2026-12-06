#!/usr/bin/env ruby

require 'minitest/autorun'
require 'minitest/mock'
require 'tmpdir'
require 'zlib'

REPO_ROOT = File.expand_path('..', __dir__)
SRC_ROOT = File.join(REPO_ROOT, 'extracted', 'sketchup_ext')
$LOAD_PATH.unshift(SRC_ROOT)

require 'bc_pdf_vector_importer/logger'
require 'bc_pdf_vector_importer/embedded_image_extractor'
require 'bc_pdf_vector_importer/pdf_parser'
require_relative 'support/synthetic_pdf_builder'

BlueCollarSystems::PDFVectorImporter::Logger.debug = false

class FakeImagePDF
  JPEG_BYTES = [0xFF, 0xD8, 0xFF, 0xD9].pack('C*')

  def initialize(root_stream, root_resources, objects, streams = {})
    @root_stream = root_stream
    @root_resources = root_resources
    @objects = objects
    @streams = streams
  end

  def page_data(_page_num)
    { content_streams: [@root_stream] }
  end

  def page_resources(_page_num)
    @root_resources
  end

  def resolve_object(ref)
    @objects[ref] || ref
  end

  def get_stream_data(obj_num)
    @streams[obj_num]
  end

  def get_raw_object(obj_num)
    bytes = JPEG_BYTES
    "3 0 obj\n<< /Length #{bytes.bytesize} /Filter /DCTDecode >>\nstream\n#{bytes}endstream\nendobj"
  end

  def parse_stream_length(raw)
    raw[/\/Length\s+(\d+)/, 1].to_i
  end

  def extract_stream_filters(_raw, _dict)
    ['/DCTDecode']
  end

  def to_dict(obj)
    obj.is_a?(Hash) ? obj : nil
  end
end

class FakeRawImagePDF < FakeImagePDF
  RGB_BYTES = [
    255, 0, 0,
    0, 255, 0
  ].pack('C*')

  def get_raw_object(_obj_num)
    bytes = RGB_BYTES
    "3 0 obj\n<< /Length #{bytes.bytesize} >>\nstream\n#{bytes}endstream\nendobj"
  end

  def extract_stream_filters(_raw, _dict)
    []
  end
end

class FakeSoftMaskImagePDF < FakeImagePDF
  BASE_BYTES = [0, 0].pack('C*')
  MASK_BYTES = [0, 255].pack('C*')

  def get_raw_object(obj_num)
    bytes = obj_num == 4 ? MASK_BYTES : BASE_BYTES
    "#{obj_num} 0 obj\n<< /Length #{bytes.bytesize} >>\n" \
      "stream\n#{bytes}endstream\nendobj"
  end

  def extract_stream_filters(_raw, _dict)
    []
  end
end

class FakeCmykSoftMaskPDF < FakeImagePDF
  BASE_BYTES = [
    255, 0, 0, 0,
    0, 255, 255, 0
  ].pack('C*')
  MASK_BYTES = [255, 255].pack('C*')

  def get_raw_object(obj_num)
    bytes = obj_num == 4 ? MASK_BYTES : BASE_BYTES
    "#{obj_num} 0 obj\n<< /Length #{bytes.bytesize} >>\n" \
      "stream\n#{bytes}endstream\nendobj"
  end

  def extract_stream_filters(_raw, _dict)
    []
  end
end

class FakeIndexedCmykSoftMaskPDF < FakeImagePDF
  BASE_BYTES = [0, 1].pack('C*')
  MASK_BYTES = [255, 255].pack('C*')
  LOOKUP_BYTES = [
    255, 0, 0, 0,
    0, 255, 255, 0
  ].pack('C*')

  def get_raw_object(obj_num)
    bytes = case obj_num
            when 4 then MASK_BYTES
            when 6 then LOOKUP_BYTES
            else BASE_BYTES
            end
    "#{obj_num} 0 obj\n<< /Length #{bytes.bytesize} >>\n" \
      "stream\n#{bytes}endstream\nendobj"
  end

  def extract_stream_filters(_raw, _dict)
    []
  end
end

class FakeTransparentSoftMaskPDF < FakeImagePDF
  BASE_BYTES = [0, 0].pack('C*')
  MASK_BYTES = [0, 0].pack('C*')

  def get_raw_object(obj_num)
    bytes = obj_num == 4 ? MASK_BYTES : BASE_BYTES
    "#{obj_num} 0 obj\n<< /Length #{bytes.bytesize} >>\n" \
      "stream\n#{bytes}endstream\nendobj"
  end

  def extract_stream_filters(_raw, _dict)
    []
  end
end

class EmbeddedImageExtractorTest < Minitest::Test
  def test_counts_inline_images_without_treating_inline_bytes_as_operators
    stream = "q 2 0 0 3 11 13 cm BI /W 1 /H 1 /BPC 8 /CS /RGB ID " \
             "abcEIx-not-an-operator\x00payload\nEI Q\n" \
             "q BI /W 1 /H 1 /BPC 8 /CS /G ID z\nEI Q"
    pdf = FakeImagePDF.new(stream, {}, {})
    extractor = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
      .new(pdf, nil)

    assets = extractor.extract_page(1, nil, false)

    assert_empty assets
    assert_equal 2, extractor.inline_image_count
  end

  def test_supported_sketchup_image_extensions
    klass = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
    assert klass.supported_sketchup_image?('page_1_img.png')
    assert klass.supported_sketchup_image?('photo.JPG')
    refute klass.supported_sketchup_image?('notes.txt')
  end

  def test_extracts_direct_image_xobject_to_file_and_metadata
    pdf = FakeImagePDF.new(
      'q 10 0 0 20 30 40 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '2',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceRGB',
          '/Filter' => '/DCTDecode'
        }
      }
    )

    Dir.mktmpdir('su_embedded_img_') do |dir|
      assets = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)

      assert_equal 1, assets.length
      asset = assets.first
      assert_equal 'Im1', asset.name
      assert_equal [30.0, 40.0, 40.0, 60.0], asset.bbox_pts
      assert File.file?(asset.file_path), 'expected extracted image file'
      assert_equal FakeImagePDF::JPEG_BYTES, File.binread(asset.file_path)
      assert File.file?(asset.metadata_path), 'expected metadata sidecar'
    end
  end

  def test_extracts_image_nested_inside_form_xobject
    form_stream = 'q 5 0 0 6 7 8 cm /Im2 Do Q'
    pdf = FakeImagePDF.new(
      'q 2 0 0 3 11 13 cm /Fm1 Do Q',
      { '/XObject' => { '/Fm1' => '2 0 R' } },
      {
        '2 0 R' => {
          '/Subtype' => '/Form',
          '/Resources' => { '/XObject' => { '/Im2' => '3 0 R' } },
          '/Matrix' => [1, 0, 0, 1, 0, 0]
        },
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '1',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceRGB',
          '/Filter' => '/DCTDecode'
        }
      },
      2 => form_stream
    )

    Dir.mktmpdir('su_embedded_form_img_') do |dir|
      assets = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)

      assert_equal 1, assets.length
      assert_equal 'Im2', assets.first.name
      assert File.file?(assets.first.file_path)
    end
  end

  def test_real_parser_keeps_each_forms_private_image_resource_and_soft_mask
    [false, true].each do |root_image|
      Dir.mktmpdir('su_form_image_scope_') do |dir|
        pdf = real_form_image_pdf(dir, root_image)
        expanded = pdf.page_data(1)[:content_streams].join
        refute_includes expanded, '/FmA Do'
        assert_includes expanded, '/Im0 Do'
        assets = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
          .new(pdf, dir).extract_page(1)
        assert_equal(root_image ? [7, 8, 9] : [7, 8], assets.map(&:obj_num))
        assert_equal [33.0, 52.0, 43.0, 70.0], assets[0].bbox_pts
        assert_equal [110.0, 20.0, 112.0, 23.0], assets[1].bbox_pts
        assert_equal [255, 0, 0, 128], decoded_rgba_bytes(assets[0], dir)
        assert_equal [0, 0, 255, 255], decoded_rgba_bytes(assets[1], dir)
        if root_image
          assert_equal [0, 255, 0, 255], decoded_rgba_bytes(assets[2], dir)
        end
      end
    end
  end

  def test_image_graphics_state_continues_between_page_content_streams
    Dir.mktmpdir('su_form_image_streams_') do |dir|
      pdf = real_form_image_pdf(dir, false, true)
      assets = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir).extract_page(1)
      assert_equal [7, 8], assets.map(&:obj_num)
      assert_equal [33.0, 52.0, 43.0, 70.0], assets[0].bbox_pts
      assert_equal [110.0, 20.0, 112.0, 23.0], assets[1].bbox_pts
    end
  end

  def test_converts_decoded_raw_rgb_xobject_to_a_sketchup_png
    pdf = FakeRawImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceRGB'
        }
      },
      3 => FakeRawImagePDF::RGB_BYTES
    )

    Dir.mktmpdir('su_embedded_raw_img_') do |dir|
      assets = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)

      assert_equal 1, assets.length
      asset = assets.first
      assert_equal '.png', File.extname(asset.file_path)
      png_signature = "\x89PNG\r\n\x1a\n".force_encoding(Encoding::BINARY)
      assert_equal png_signature, File.binread(asset.file_path, 8)

      decoded = File.join(dir, 'decoded.rgba')
      prepared = BlueCollarSystems::PDFVectorImporter::PngCropper
        .prepare_rgba!(asset.file_path, decoded, false)
      assert_equal 2, prepared[:pixel_width]
      assert_equal 1, prepared[:pixel_height]
      assert_equal(
        [255, 0, 0, 255, 0, 255, 0, 255],
        File.binread(decoded).bytes
      )
    end
  end

  def test_applies_pdf_soft_mask_alpha_to_decoded_raw_png
    pdf = FakeSoftMaskImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray',
          '/SMask' => '4 0 R'
        },
        '4 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray'
        }
      },
      3 => FakeSoftMaskImagePDF::BASE_BYTES,
      4 => FakeSoftMaskImagePDF::MASK_BYTES
    )

    Dir.mktmpdir('su_embedded_soft_mask_') do |dir|
      assets = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)

      assert_equal 1, assets.length
      assert_equal '.png', File.extname(assets.first.file_path)
      assert_equal 6, File.binread(assets.first.file_path, 26).getbyte(25)

      decoded = File.join(dir, 'decoded.rgba')
      BlueCollarSystems::PDFVectorImporter::PngCropper
        .prepare_rgba!(assets.first.file_path, decoded, false)
      assert_equal(
        [0, 0, 0, 0, 0, 0, 0, 255],
        File.binread(decoded).bytes
      )

      metadata = JSON.parse(File.binread(assets.first.metadata_path))
      assert_equal 4, metadata['soft_mask_object']
    end
  end

  def test_converts_device_cmyk_before_applying_soft_mask
    pdf = FakeCmykSoftMaskPDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceCMYK',
          '/SMask' => '4 0 R'
        },
        '4 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray'
        }
      },
      3 => FakeCmykSoftMaskPDF::BASE_BYTES,
      4 => FakeCmykSoftMaskPDF::MASK_BYTES
    )

    Dir.mktmpdir('su_embedded_cmyk_mask_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first

      decoded = File.join(dir, 'decoded.rgba')
      BlueCollarSystems::PDFVectorImporter::PngCropper
        .prepare_rgba!(asset.file_path, decoded, false)
      assert_equal(
        [0, 255, 255, 255, 255, 0, 0, 255],
        File.binread(decoded).bytes
      )
    end
  end

  def test_resolves_indexed_cmyk_lookup_before_applying_soft_mask
    pdf = FakeIndexedCmykSoftMaskPDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '5 0 R',
          '/SMask' => '4 0 R'
        },
        '4 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray'
        },
        '5 0 R' => ['/Indexed', '/DeviceCMYK', '1', '6 0 R']
      },
      3 => FakeIndexedCmykSoftMaskPDF::BASE_BYTES,
      4 => FakeIndexedCmykSoftMaskPDF::MASK_BYTES,
      6 => FakeIndexedCmykSoftMaskPDF::LOOKUP_BYTES
    )

    Dir.mktmpdir('su_embedded_indexed_cmyk_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first

      decoded = File.join(dir, 'decoded.rgba')
      BlueCollarSystems::PDFVectorImporter::PngCropper
        .prepare_rgba!(asset.file_path, decoded, false)
      assert_equal(
        [0, 255, 255, 255, 255, 0, 0, 255],
        File.binread(decoded).bytes
      )
    end
  end

  def test_marks_fully_transparent_soft_mask_image_as_not_placeable
    pdf = FakeTransparentSoftMaskPDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray',
          '/SMask' => '4 0 R'
        },
        '4 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray'
        }
      },
      3 => FakeTransparentSoftMaskPDF::BASE_BYTES,
      4 => FakeTransparentSoftMaskPDF::MASK_BYTES
    )

    Dir.mktmpdir('su_embedded_transparent_mask_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first
      metadata = JSON.parse(File.binread(asset.metadata_path))

      assert_equal true, metadata['fully_transparent']
      refute(
        BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
          .placeable_sketchup_image?(asset)
      )
    end
  end

  def test_converts_unmasked_device_cmyk_to_rgb
    base = [
      255, 0, 0, 0,
      0, 255, 255, 0
    ].pack('C*')
    pdf = FakeRawImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceCMYK'
        }
      },
      3 => base
    )

    Dir.mktmpdir('su_embedded_unmasked_cmyk_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first

      assert_equal(
        [0, 255, 255, 255, 255, 0, 0, 255],
        decoded_rgba_bytes(asset, dir)
      )
    end
  end

  def test_converts_unmasked_indexed_cmyk_with_literal_lookup
    literal_lookup = '(\\377\\000\\000\\000\\000\\377\\377\\000)'
    pdf = FakeRawImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => [
            '/Indexed', '/DeviceCMYK', '1', literal_lookup
          ]
        }
      },
      3 => [0, 1].pack('C*')
    )

    Dir.mktmpdir('su_embedded_literal_indexed_cmyk_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first

      assert_equal(
        [0, 255, 255, 255, 255, 0, 0, 255],
        decoded_rgba_bytes(asset, dir)
      )
    end
  end

  def test_suppresses_indexed_image_with_truncated_lookup
    pdf = FakeRawImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => [
            '/Indexed', '/DeviceCMYK', '1', '<FF0000>'
          ]
        }
      },
      3 => [0, 1].pack('C*')
    )

    Dir.mktmpdir('su_embedded_bad_indexed_lookup_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first

      refute_placeable_with_error(asset, 'lookup')
    end
  end

  def test_suppresses_raw_image_when_declared_soft_mask_is_invalid
    pdf = FakeRawImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray',
          '/SMask' => '4 0 R'
        },
        '4 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '1',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray'
        }
      },
      3 => [0, 0].pack('C*'),
      4 => [255].pack('C*')
    )

    Dir.mktmpdir('su_embedded_bad_soft_mask_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first

      refute_placeable_with_error(asset, 'soft mask')
    end
  end

  def test_suppresses_encoded_image_when_soft_mask_cannot_be_composited
    pdf = FakeImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceRGB',
          '/Filter' => '/DCTDecode',
          '/SMask' => '4 0 R'
        },
        '4 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray'
        }
      },
      4 => [255, 255].pack('C*')
    )

    Dir.mktmpdir('su_embedded_encoded_soft_mask_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first

      refute_placeable_with_error(asset, 'encoded')
    end
  end

  def test_suppresses_image_that_exceeds_safe_conversion_budget
    limit = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor::
      MAX_IMAGE_PIXELS
    pdf = FakeRawImagePDF.new(
      'q 1 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => (limit + 1).to_s,
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray'
        }
      },
      3 => [0].pack('C*')
    )

    Dir.mktmpdir('su_embedded_budget_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first

      refute_placeable_with_error(asset, 'limit')
    end
  end

  def test_soft_mask_cache_distinguishes_equal_area_dimensions
    pdf = FakeRawImagePDF.new(
      'q /Im1 Do /Im2 Do Q',
      {
        '/XObject' => {
          '/Im1' => '3 0 R',
          '/Im2' => '5 0 R'
        }
      },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray',
          '/SMask' => '4 0 R'
        },
        '5 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '1',
          '/Height' => '2',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray',
          '/SMask' => '4 0 R'
        },
        '4 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray'
        }
      },
      3 => [0, 0].pack('C*'),
      4 => [255, 255].pack('C*'),
      5 => [0, 0].pack('C*')
    )

    Dir.mktmpdir('su_embedded_mask_cache_dimensions_') do |dir|
      assets = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)

      assert_equal 2, assets.length
      assert(
        BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
          .placeable_sketchup_image?(assets[0])
      )
      refute_placeable_with_error(assets[1], 'soft mask')
    end
  end

  def test_suppresses_soft_mask_with_multiple_bytes_per_pixel
    pdf = FakeRawImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray',
          '/SMask' => '4 0 R'
        },
        '4 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray'
        }
      },
      3 => [0, 0].pack('C*'),
      4 => [255, 0, 255, 0].pack('C*')
    )

    Dir.mktmpdir('su_embedded_multichannel_mask_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first

      refute_placeable_with_error(asset, 'soft mask')
    end
  end

  def test_suppresses_packed_non_eight_bit_raw_samples
    pdf = FakeRawImagePDF.new(
      'q 1 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '1',
          '/Height' => '1',
          '/BitsPerComponent' => '4',
          '/ColorSpace' => '/DeviceCMYK'
        }
      },
      3 => [0xF0, 0x00].pack('C*')
    )

    Dir.mktmpdir('su_embedded_packed_samples_') do |dir|
      asset = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
        .new(pdf, dir)
        .extract_page(1)
        .first

      refute_placeable_with_error(asset, '8-bit')
    end
  end

  def test_resets_soft_mask_cache_between_pages
    pdf = FakeSoftMaskImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray',
          '/SMask' => '4 0 R'
        },
        '4 0 R' => {
          '/Subtype' => '/Image',
          '/Width' => '2',
          '/Height' => '1',
          '/BitsPerComponent' => '8',
          '/ColorSpace' => '/DeviceGray'
        }
      },
      3 => FakeSoftMaskImagePDF::BASE_BYTES,
      4 => FakeSoftMaskImagePDF::MASK_BYTES
    )

    Dir.mktmpdir('su_embedded_page_mask_cache_') do |dir|
      extractor =
        BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor.new(
          pdf,
          dir
        )
      extractor.extract_page(1)
      cache = extractor.instance_variable_get(:@soft_mask_cache)
      cache['cross-page-sentinel'] = 'must be cleared'

      extractor.extract_page(2)

      refute cache.key?('cross-page-sentinel')
    end
  end


  # A fictional 4x2 RGB JPEG (quality 100, no chroma subsampling). Decoded
  # samples by libjpeg, row by row: red, green, blue, white / dark,
  # orange, black, grey.
  MASKED_JPEG = (
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB' \
    'AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/2wBDAQEBAQEBAQEBAQEBAQEBAQEBAQEB' \
    'AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAARCAACAAQDAREA' \
    'AhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQA' \
    'AAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3' \
    'ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWm' \
    'p6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEA' \
    'AwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSEx' \
    'BhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElK' \
    'U1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3' \
    'uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwD5q/4J' \
    's/tBfHrwZ8J/Hmn+D/jd8XvClhfeJvglq99Y+G/iV4z0KzvNVuv2Hf2RobrU7q20vWrWG41C5htb' \
    'aKe9mR7maO3gSSVlijC+BwrWrQ4ew+SQq1IZLwxxB4j5Rw1lEako5Xw9lOJ8U+OOIsTleR4BNYTK' \
    'cuxHEGe55ntfBYClh8NVzjOc1zOpSljcxxdet9VxrhsPT4ir5jToUYZhxRlXDHG/E2OhShHGcRca' \
    'cccK5JxZxrxdnuKjFV834n4v4qzjN+JuKM/zCeIzXiDiDNMxznNsXi8xx2JxNX//2Q=='
  ).unpack('m').first
  MASKED_JPEG_RGB = [[254,0,0],[0,255,1],[0,0,254],[255,255,255],
                     [9,19,29],[200,100,50],[0,0,0],[128,128,128]].freeze
  MASK_VALUES = [255,128,0,255,255,255,64,255].freeze

  def available_ghostscript
    bundled = File.join(SRC_ROOT, 'bc_pdf_vector_importer', 'Ghostscript', 'bin', 'gswin64c.exe')
    return bundled if Gem.win_platform? && File.file?(bundled)
    ENV['PATH'].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, 'gs') }.find { |path| File.executable?(path) }
  end

  def masked_jpeg_parser(dir, mask_extra = '')
    builder = SyntheticPdfBuilder
    # The mask is stored with TIFF Predictor 2, as PDF writers commonly do.
    deltas = MASK_VALUES.each_slice(4).flat_map do |row|
      row.each_with_index.map { |value, index| index.zero? ? value : (value - row[index - 1]) & 0xFF }
    end
    mask_stream = Zlib::Deflate.deflate(deltas.pack('C*'))
    objects = [
      '<< /Type /Catalog /Pages 2 0 R >>',
      '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] ' \
        '/Resources << /XObject << /Im0 5 0 R >> >> /Contents 4 0 R >>',
      builder.stream_object('', 'q 40 0 0 20 10 10 cm /Im0 Do Q'),
      builder.stream_object('/Type /XObject /Subtype /Image /Width 4 /Height 2 ' \
        '/BitsPerComponent 8 /ColorSpace /DeviceRGB /Filter /DCTDecode /SMask 6 0 R', MASKED_JPEG),
      builder.stream_object('/Type /XObject /Subtype /Image /Width 4 /Height 2 ' \
        '/BitsPerComponent 8 /ColorSpace /DeviceGray /Filter /FlateDecode ' \
        '/DecodeParms << /Predictor 2 /Colors 1 /Columns 4 /BitsPerComponent 8 >>' + mask_extra,
        mask_stream)
    ]
    path = builder.write(File.join(dir, 'fictional-masked-stamp.pdf'), objects)
    parser = BlueCollarSystems::PDFVectorImporter::PDFParser.new(path)
    parser.parse
    parser
  end

  def extract_masked_jpeg(dir, mask_extra = '')
    gs = available_ghostscript
    skip 'Ghostscript is not available on this machine' unless gs
    extractor = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
      .new(masked_jpeg_parser(dir, mask_extra), dir)
    extractor.ghostscript_executable = gs
    extractor.extract_page(1)
  end

  def test_composites_masked_jpeg_through_ghostscript_and_the_soft_mask
    Dir.mktmpdir('su_masked_jpeg_') do |dir|
      assets = extract_masked_jpeg(dir)
      assert_equal 1, assets.length
      asset = assets.first
      assert_nil asset.placement_error
      assert BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor.placeable_sketchup_image?(asset)
      assert_equal '.png', File.extname(asset.file_path)
      rgba = decoded_rgba_bytes(asset, dir).each_slice(4).to_a
      assert_equal MASK_VALUES, rgba.map(&:last), 'alpha is exactly the decoded soft mask'
      rgba.each_with_index do |pixel, index|
        next if MASK_VALUES[index].zero?
        pixel[0, 3].zip(MASKED_JPEG_RGB[index]).each do |got, want|
          assert_in_delta want, got, 3, "pixel #{index} colour follows the JPEG decode"
        end
      end
      metadata = JSON.parse(File.binread(asset.metadata_path))
      assert_nil metadata['placement_error']
      assert_equal 6, metadata['soft_mask_object']
    end
  end

  def test_soft_mask_matte_is_removed_from_partly_transparent_pixels
    Dir.mktmpdir('su_masked_jpeg_matte_') do |dir|
      plain = decoded_rgba_bytes(extract_masked_jpeg(dir).first, dir).each_slice(4).to_a
      Dir.mktmpdir('su_masked_jpeg_matte_b_') do |dir2|
        matted = decoded_rgba_bytes(extract_masked_jpeg(dir2, ' /Matte [1 1 1]').first, dir2).each_slice(4).to_a
        # Opaque pixels are unchanged; the half-transparent green pixel is
        # un-blended from white: c = 255 + (c' - 255) * 255 / 128.
        assert_equal plain[0], matted[0]
        assert_equal [128,128], [plain[1][3], matted[1][3]]
        expected = plain[1][0, 3].map { |value| [[(255 + (value - 255) * 255.0 / 128).round, 0].max, 255].min }
        assert_equal expected, matted[1][0, 3]
      end
    end
  end

  def test_masked_jpeg_that_ghostscript_cannot_decode_stays_unplaceable_with_the_reason
    gs = available_ghostscript
    skip 'Ghostscript is not available on this machine' unless gs
    pdf = FakeImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => { '/Subtype' => '/Image', '/Width' => '2', '/Height' => '1',
                     '/BitsPerComponent' => '8', '/ColorSpace' => '/DeviceRGB',
                     '/Filter' => '/DCTDecode', '/SMask' => '4 0 R' },
        '4 0 R' => { '/Subtype' => '/Image', '/Width' => '2', '/Height' => '1',
                     '/BitsPerComponent' => '8', '/ColorSpace' => '/DeviceGray' }
      },
      4 => [255, 255].pack('C*')
    )
    Dir.mktmpdir('su_masked_jpeg_broken_') do |dir|
      extractor = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor.new(pdf, dir)
      extractor.ghostscript_executable = gs
      asset = extractor.extract_page(1).first
      refute_placeable_with_error(asset, 'could not be composited')
      assert_equal asset.placement_error, JSON.parse(File.binread(asset.metadata_path))['placement_error']
    end
  end

  def test_masked_jpeg_in_an_unsupported_colour_space_is_refused_before_any_helper_runs
    pdf = FakeImagePDF.new(
      'q 2 0 0 1 0 0 cm /Im1 Do Q',
      { '/XObject' => { '/Im1' => '3 0 R' } },
      {
        '3 0 R' => { '/Subtype' => '/Image', '/Width' => '2', '/Height' => '1',
                     '/BitsPerComponent' => '8', '/ColorSpace' => ['/Separation', '/Spot', '/DeviceCMYK', '5 0 R'],
                     '/Filter' => '/DCTDecode', '/SMask' => '4 0 R' },
        '4 0 R' => { '/Subtype' => '/Image', '/Width' => '2', '/Height' => '1',
                     '/BitsPerComponent' => '8', '/ColorSpace' => '/DeviceGray' }
      },
      4 => [255, 255].pack('C*')
    )
    Dir.mktmpdir('su_masked_jpeg_space_') do |dir|
      extractor = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor.new(pdf, dir)
      # A file that is not a program: it must never be launched.
      extractor.ghostscript_executable = __FILE__
      asset = extractor.extract_page(1).first
      refute_placeable_with_error(asset, 'not supported for soft-mask compositing')
    end
  end

  # A fictional uniform 8x8 RGB JPEG (decodes to 255,97,96).
  DISPLAY_JPEG = (
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB' \
    'AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/2wBDAQEBAQEBAQEBAQEBAQEBAQEBAQEB' \
    'AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAARCAAIAAgDASIA' \
    'AhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAj/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEB' \
    'AQAAAAAAAAAAAAAAAAAACAr/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCgAAnU' \
    '8P/Z'
  ).unpack('m').first
  # Every row: one half-transparent column, one clear column, six opaque.
  DISPLAY_MASK_ROW = [128, 0, 255, 255, 255, 255, 255, 255].freeze

  # Earlier black paint under the picture's top rows, the picture, then
  # later blue paint over one opaque bottom-row pixel.
  def display_stamp_pdf(dir, name, media_box = '0 0 200 100')
    stream = SyntheticPdfBuilder.method(:stream_object)
    image = stream.call('/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceRGB ' \
                        '/BitsPerComponent 8 /Filter /DCTDecode /SMask 6 0 R', DISPLAY_JPEG)
    mask = stream.call('/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceGray ' \
                       '/BitsPerComponent 8', (DISPLAY_MASK_ROW * 8).pack('C*'))
    page = '0 0 0 rg 4 6 2 2 re f q 8 0 0 8 0 0 cm /Pic Do Q 0 0 1 rg 2 0 1 1 re f'
    path = SyntheticPdfBuilder.write_pages(File.join(dir, name), [page], [image, mask], '/Pic 5 0 R', media_box)
    parser = BlueCollarSystems::PDFVectorImporter::PDFParser.new(path)
    parser.parse
    parser
  end

  def extract_display_stamp(parser, dir)
    gs = available_ghostscript
    skip 'Ghostscript is not available on this machine' unless gs
    extractor = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor.new(parser, dir)
    extractor.ghostscript_executable = gs
    extractor.extract_page(1).fetch(0)
  end

  def display_rgba(asset, dir)
    raw = File.join(dir, 'display-check.rgba')
    BlueCollarSystems::PDFVectorImporter::PngCropper.prepare_rgba!(asset.opaque_display[:path], raw, false)
    File.binread(raw).bytes.each_slice(4).to_a
  end

  def test_source_pattern_over_a_masked_picture_survives_the_display_comparison
    stream = SyntheticPdfBuilder.method(:stream_object)
    image = stream.call('/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceRGB ' \
      '/BitsPerComponent 8 /Filter /DCTDecode /SMask 6 0 R', DISPLAY_JPEG)
    mask = stream.call('/Type /XObject /Subtype /Image /Width 8 /Height 8 /ColorSpace /DeviceGray ' \
      '/BitsPerComponent 8', (DISPLAY_MASK_ROW * 8).pack('C*'))
    mark = stream.call('/Type /XObject /Subtype /Form /BBox [3 3 6 6] /Resources << /Pattern << /Shade 8 0 R >> >>',
                       '/Pattern cs /Shade scn 3 3 m 6 3 l 6 6 l 3 5 l h f')
    shade = '<< /Type /Pattern /PatternType 2 /Shading << /ShadingType 2 /ColorSpace /DeviceRGB ' \
      '/Coords [3 3 6 3] /Extend [true true] /Function << /FunctionType 2 /Domain [0 1] ' \
      '/C0 [0 1 0] /C1 [0 1 0] /N 1 >> >> >>'
    page = 'q 8 0 0 8 0 0 cm /Pic Do Q /Mark Do 0 0 1 rg 3 3 1 1 re f'
    Dir.mktmpdir do |dir|
      path = SyntheticPdfBuilder.write_pages(File.join(dir, 'pattern.pdf'), [page],
        [image, mask, mark, shade], '/Pic 5 0 R /Mark 7 0 R')
      parser = BlueCollarSystems::PDFVectorImporter::PDFParser.new(path)
      parser.parse
      asset = extract_display_stamp(parser, dir)
      assert_nil asset.appearance_warning
      pixels = display_rgba(asset, dir)
      assert_equal [0, 255, 0, 255], pixels[3 * 8 + 4]
      edge = pixels[2 * 8 + 4]
      assert_equal 255, edge[3], 'a covered pattern boundary remains opaque'
      assert_operator edge[1], :>, 4
      assert_operator edge[1], :<, 251, 'the registered sloping boundary retains its antialiased paint'
      assert_equal 0, pixels[4 * 8 + 3][3], 'later blue page paint must stay above the display'
      assert_equal 0, pixels[0][3], 'partial image alpha must remain transparent in the display'
    end
  end

  # Design: Codex (a61e131, 82d5d23), adapted to the Ghostscript decode.
  def test_masked_picture_display_copy_keeps_only_pixels_the_page_shows
    Dir.mktmpdir('su_display_copy_') do |dir|
      asset = extract_display_stamp(display_stamp_pdf(dir, 'fictional-stamp.pdf'), dir)
      assert_nil asset.placement_error
      assert_nil asset.appearance_warning
      picture = decoded_rgba_bytes(asset, dir).each_slice(4).to_a
      proof = asset.opaque_display
      # 48 opaque pixels, less the one later blue paint covers.
      assert_equal 47, proof[:verified_opaque_pixels]
      assert_equal Digest::SHA256.file(proof[:path]).hexdigest, proof[:sha256]
      assert_equal Digest::SHA256.file(asset.file_path).hexdigest, proof[:source_image_sha256]
      shown = display_rgba(asset, dir)
      assert_equal 64, shown.length
      assert_equal 255, shown[0 * 8 + 4][3], 'the picture covers earlier paint, so its pixels go on top'
      assert_equal picture[0 * 8 + 4], shown[0 * 8 + 4], 'the copy carries the delivered picture pixels'
      assert_equal 255, shown[4 * 8 + 7][3]
      assert_equal 0, shown[0][3], 'partly transparent pixels stay on the single native picture'
      assert_equal 0, shown[1][3]
      assert_equal 0, shown[7 * 8 + 2][3], 'do not cover later independent paint'
      metadata = JSON.parse(File.binread(asset.metadata_path))
      assert_equal 47, metadata['opaque_display']['verified_opaque_pixels']
      assert_nil metadata['appearance_warning']
    end
  end

  def test_masked_picture_display_copy_respects_the_page_clip
    Dir.mktmpdir('su_display_clip_') do |dir|
      asset = extract_display_stamp(display_stamp_pdf(dir, 'fictional-clip.pdf', '0 0 7 8'), dir)
      assert_nil asset.placement_error
      assert_equal 47 - 8, asset.opaque_display[:verified_opaque_pixels]
      assert_equal 0, display_rgba(asset, dir)[4 * 8 + 7][3], 'apply the implicit original page clip'
    end
  end

  def test_masked_picture_without_a_page_comparison_keeps_the_picture_and_says_why
    Dir.mktmpdir('su_display_refused_') do |dir|
      parser = display_stamp_pdf(dir, 'fictional-annotated.pdf')
      parser.stub(:page_has_annotation_appearances?, true) do
        annotated = extract_display_stamp(parser, dir)
        assert_nil annotated.placement_error
        assert BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor.placeable_sketchup_image?(annotated)
        assert_nil annotated.opaque_display
        assert_match(/separate page annotations/, annotated.appearance_warning)
      end
      parser.stub(:write_image_display_check_copy, proc { |*| raise 'fictional copy failure' }) do
        failed = extract_display_stamp(parser, dir)
        assert_nil failed.placement_error
        assert_nil failed.opaque_display
        assert_match(/fictional copy failure/, failed.appearance_warning)
      end
    end
  end


  private

  def real_form_image_pdf(dir, root_image, split_streams = false)
    builder = SyntheticPdfBuilder
    prefix = 'q 2 0 0 3 11 13 cm '
    body = '/FmA Do Q q 1 0 0 1 100 0 cm /FmB Do Q'.dup
    body += ' q 1 0 0 1 160 80 cm /Im0 Do Q' if root_image
    resources = '/FmA 5 0 R /FmB 6 0 R'
    resources += ' /Im0 9 0 R' if root_image
    image_dict = '/Type /XObject /Subtype /Image /Width 1 /Height 1 ' \
      '/BitsPerComponent 8 /ColorSpace /DeviceRGB'
    contents = split_streams ? '[4 0 R 11 0 R]' : '4 0 R'
    objects = [
      '<< /Type /Catalog /Pages 2 0 R >>',
      '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] ' \
        '/Resources << /XObject << ' + resources + ' >> >> /Contents ' + contents + ' >>',
      builder.stream_object('', split_streams ? prefix : prefix + body),
      builder.stream_object('/Type /XObject /Subtype /Form /BBox [0 0 30 30] ' \
        '/Matrix [1 0 0 1 4 5] /Resources << /XObject << /Im0 7 0 R >> >>',
        'q 5 0 0 6 7 8 cm /Im0 Do Q'),
      builder.stream_object('/Type /XObject /Subtype /Form /BBox [0 0 30 30] ' \
        '/Resources << /XObject << /Im0 8 0 R >> >>',
        'q 2 0 0 3 10 20 cm /Im0 Do Q'),
      builder.stream_object(image_dict + ' /SMask 10 0 R', [255, 0, 0].pack('C*')),
      builder.stream_object(image_dict, [0, 0, 255].pack('C*')),
      builder.stream_object(image_dict, [0, 255, 0].pack('C*')),
      builder.stream_object('/Type /XObject /Subtype /Image /Width 1 /Height 1 ' \
        '/BitsPerComponent 8 /ColorSpace /DeviceGray', [128].pack('C*'))
    ]
    objects << builder.stream_object('', body) if split_streams
    path = builder.write(File.join(dir, 'fictional-image-scopes.pdf'), objects)
    parser = BlueCollarSystems::PDFVectorImporter::PDFParser.new(path)
    parser.parse
    parser
  end

  def decoded_rgba_bytes(asset, dir)
    decoded = File.join(dir, 'decoded.rgba')
    BlueCollarSystems::PDFVectorImporter::PngCropper
      .prepare_rgba!(asset.file_path, decoded, false)
    File.binread(decoded).bytes
  end

  def refute_placeable_with_error(asset, message_fragment)
    klass = BlueCollarSystems::PDFVectorImporter::EmbeddedImageExtractor
    refute klass.placeable_sketchup_image?(asset)
    assert_includes asset.placement_error.to_s.downcase, message_fragment
  end
end
