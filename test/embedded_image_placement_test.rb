#!/usr/bin/env ruby

require 'minitest/autorun'
require 'tmpdir'
require 'zlib'

REPO_ROOT = File.expand_path('..', __dir__)
SRC_ROOT = File.join(REPO_ROOT, 'extracted', 'sketchup_ext')
$LOAD_PATH.unshift(SRC_ROOT)

module Geom
  class Point3d
    attr_accessor :x, :y, :z

    def initialize(x = 0, y = 0, z = 0)
      @x = x.to_f
      @y = y.to_f
      @z = z.to_f
    end
  end

  class Vector3d
    attr_accessor :x, :y, :z

    def initialize(x = 0, y = 0, z = 0)
      @x = x.to_f
      @y = y.to_f
      @z = z.to_f
    end
  end

  class Transformation
    IDENTITY = [1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1].freeze
    def initialize(values = IDENTITY); @values = values.map(&:to_f); end
    def to_a; @values.dup; end
    def *(other)
      right = other.to_a
      self.class.new(Array.new(16) do |i|
        row, col = i % 4, i / 4
        (0..3).inject(0.0) { |sum, k| sum + @values[k * 4 + row] * right[col * 4 + k] }
      end)
    end
    def self.rotation(*); new; end
    def self.scaling(*); new; end
    def self.translation(vector)
      x, y, z = vector.to_a
      new([1,0,0,0,0,1,0,0,0,0,1,0,x,y,z,1])
    end
  end
end

ORIGIN = Geom::Point3d.new(0, 0, 0) unless defined?(ORIGIN)
Z_AXIS = Geom::Vector3d.new(0, 0, 1) unless defined?(Z_AXIS)
TextAlignLeft = 0 unless defined?(TextAlignLeft)

class Numeric
  def degrees
    to_f * Math::PI / 180.0
  end
end unless Numeric.method_defined?(:degrees)

require 'bc_pdf_vector_importer/main'

module EmbeddedImagePlacementFixture
  Asset = Struct.new(
    :file_path,
    :fully_transparent,
    :placement_error,
    :name,
    :corners_pts,
    :width,
    :height
  )

  class Image
    attr_accessor :layer, :ignore_transform, :ignore_attributes
    attr_reader :transformation, :erased
    def initialize
      @transformation = Geom::Transformation.new([0.01,0,0,0,0,0.02,0,0,0,0,1,0,0,0,0,1])
      @erased = false
      @attributes = {}
    end
    def transform!(value); @transformation = value * @transformation unless @ignore_transform; end
    def valid?; !@erased; end
    def erase!; @erased = true; end
    def set_attribute(dictionary, key, value); @attributes[[dictionary, key]] = value unless @ignore_attributes; end
    def get_attribute(dictionary, key, default = nil); @attributes.fetch([dictionary, key], default); end
  end

  class Entities
    attr_reader :add_image_calls, :arguments, :image

    def initialize
      @add_image_calls = 0
      @image = Image.new
    end

    def add_image(*args)
      @add_image_calls += 1
      @arguments = args
      @image
    end
  end

  class Layers
    def [](name)
      name
    end

    def add(name)
      name
    end
  end

  class Model
    attr_reader :active_entities, :layers

    def initialize(entities)
      @active_entities = entities
      @layers = Layers.new
    end
  end
end

# Host stand-ins for the source-verified picture display copy (design:
# Codex). Bounds are axis-aligned boxes in page-group coordinates.
module OpaqueDisplayFixture
  Point = Struct.new(:x, :y, :z)
  class Bounds
    attr_reader :min, :max
    def initialize(min, max); @min, @max = Point.new(*min), Point.new(*max); end
    def valid?; true; end
  end
  class Drawn
    attr_reader :bounds
    def initialize(min, max); @bounds = Bounds.new(min, max); end
  end
  class Image
    attr_accessor :layer, :ignore_transform, :ignore_erase
    attr_reader :transformation, :pixelwidth, :pixelheight, :persistent_id, :erased, :attributes
    def initialize(id, transformation, width, height, bounds = nil)
      @persistent_id = id
      @transformation = transformation
      @pixelwidth, @pixelheight = width, height
      @bounds = bounds
      @attributes = {}
      @erased = false
    end
    def bounds; @bounds; end
    def transformation=(value); @transformation = value unless @ignore_transform; end
    def valid?; !@erased; end
    def erase!; @erased = true unless @ignore_erase; end
    def set_attribute(dictionary, key, value); @attributes[[dictionary, key]] = value; end
    def get_attribute(dictionary, key, default = nil); @attributes.fetch([dictionary, key], default); end
  end
  class Entities
    attr_reader :added
    attr_accessor :next_display
    def initialize(items); @items = items; @added = []; end
    def to_a; @items.dup; end
    def add_image(path, *rest)
      image = @next_display || Image.new(900 + @added.length, Geom::Transformation.new, 2, 1)
      @added << [path, rest, image]
      @items << image
      image
    end
  end
  Asset = Struct.new(:page_number, :obj_num, :width, :height, :opaque_display, :appearance_warning)
end

class EmbeddedImagePlacementTest < Minitest::Test
  def with_image
    Dir.mktmpdir('su_affine_image_') do |dir|
      path = File.join(dir, 'asymmetric.png')
      chunk = lambda { |kind, bytes| [bytes.bytesize].pack('N') + kind + bytes + [Zlib.crc32(kind + bytes)].pack('N') }
      pixels = [255,0,0,255,0,255,0,255].pack('C*')
      original = "\x89PNG\r\n\x1a\n".force_encoding(Encoding::BINARY) +
        chunk.call('IHDR', [2,1,8,6,0,0,0].pack('N2C5')) +
        chunk.call('IDAT', Zlib::Deflate.deflate("\x00".force_encoding(Encoding::BINARY) + pixels)) + chunk.call('IEND', ''.force_encoding(Encoding::BINARY))
      File.binwrite(path, original)
      asset = EmbeddedImagePlacementFixture::Asset.new(path, false, nil, 'Im1',
        [[300,200],[444,200],[444,128],[300,128]], 2, 1)
      entities = EmbeddedImagePlacementFixture::Entities.new
      yield asset, entities, EmbeddedImagePlacementFixture::Model.new(entities)
      assert_equal original, File.binread(path)
    end
  end

  def test_png_source_binding_uses_independently_decoded_pixels
    with_image do |asset, entities, model|
      importer = BlueCollarSystems::PDFVectorImporter
      importer.place_embedded_images(model, [asset], [0,0,720,360],
        { :scale => 1.0, :embedded_source_pdf_sha256 => 'a' * 64 }, 0, 0)
      image = entities.image
      assert_equal Digest::SHA256.file(asset.file_path).hexdigest,
        image.get_attribute('BC_PDF_Importer', 'embedded_source_artifact_sha256')
      assert_equal Digest::SHA256.hexdigest([255,0,0,255,0,255,0,255].pack('C*')),
        image.get_attribute('BC_PDF_Importer', 'embedded_source_visual_pixel_sha256')
      assert_equal 2, image.get_attribute('BC_PDF_Importer', 'embedded_source_pixel_width')
      assert_equal 1, image.get_attribute('BC_PDF_Importer', 'embedded_source_pixel_height')
      assert_equal 'a' * 64, image.get_attribute('BC_PDF_Importer', 'embedded_source_pdf_sha256')
    end
  end

  def test_source_binding_readback_failure_erases_partial_image
    with_image do |asset, entities, model|
      entities.image.ignore_attributes = true
      error = assert_raises(BlueCollarSystems::PDFVectorImporter::RepresentationFidelity::ContractError) do
        BlueCollarSystems::PDFVectorImporter.place_embedded_images(
          model, [asset], [0,0,720,360], { :scale => 1.0 }, 0, 0)
      end
      assert_match(/readback/, error.message)
      assert entities.image.erased
    end
  end

  def test_source_asset_change_during_host_load_erases_partial_image
    with_image do |asset, entities, model|
      original_bytes = File.binread(asset.file_path)
      original_add_image = entities.method(:add_image)
      entities.define_singleton_method(:add_image) do |*args|
        image = original_add_image.call(*args)
        File.binwrite(asset.file_path, 'changed while loading')
        image
      end
      error = assert_raises(BlueCollarSystems::PDFVectorImporter::RepresentationFidelity::ContractError) do
        BlueCollarSystems::PDFVectorImporter.place_embedded_images(
          model, [asset], [0,0,720,360], { :scale => 1.0 }, 0, 0)
      end
      assert_match(/changed while the host loaded/, error.message)
      assert entities.image.erased
      # Restore this fictional fixture so with_image still verifies its bytes.
      File.binwrite(asset.file_path, original_bytes)
    end
  end

  def test_jpeg_passes_original_encoded_bytes_to_host_without_claiming_a_pixel_decoder
    Dir.mktmpdir('su_encoded_image_') do |dir|
      path = File.join(dir, 'source.jpg')
      bytes = "\xff\xd8encoded source preserved\xff\xd9".force_encoding(Encoding::BINARY)
      File.binwrite(path, bytes)
      asset = EmbeddedImagePlacementFixture::Asset.new(path, false, nil, 'Im1',
        [[0,0],[72,0],[72,72],[0,72]], 2, 1)
      entities = EmbeddedImagePlacementFixture::Entities.new
      model = EmbeddedImagePlacementFixture::Model.new(entities)
      assert_equal 1, BlueCollarSystems::PDFVectorImporter.place_embedded_images(
        model, [asset], [0,0,720,360], { :scale => 1.0 }, 0, 0)
      assert_equal path, entities.arguments.first
      assert_equal bytes, File.binread(path)
      assert_equal Digest::SHA256.hexdigest(bytes),
        entities.image.get_attribute('BC_PDF_Importer', 'embedded_source_artifact_sha256')
      assert_nil entities.image.get_attribute('BC_PDF_Importer', 'embedded_source_visual_pixel_sha256')
    end
  end

  def test_native_image_keeps_intrinsic_pixel_scale_and_source_reflection
    with_image do |asset, entities, model|
      placed = BlueCollarSystems::PDFVectorImporter.place_embedded_images(
        model, [asset], [0,0,720,360], { :scale => 2.0 }, 7.0, 0)
      assert_equal 1, placed
      assert_equal [1.0,1.0], entities.arguments.last(2)
      actual = entities.image.transformation.to_a
      assert_in_delta 0.04, actual[0], 1.0e-12
      assert_in_delta(-0.04, actual[5], 1.0e-12)
      assert_in_delta 300.0 / 36, actual[12], 1.0e-12
      assert_in_delta 200.0 / 36 + 7, actual[13], 1.0e-12
    end
  end

  def test_host_losing_transform_fails_and_erases_partial_image
    with_image do |asset, entities, model|
      entities.image.ignore_transform = true
      assert_raises(BlueCollarSystems::PDFVectorImporter::RepresentationFidelity::ContractError) do
        BlueCollarSystems::PDFVectorImporter.place_embedded_images(
          model, [asset], [0,0,720,360], { :scale => 1.0 }, 0, 0)
      end
      assert entities.image.erased
    end
  end

  def test_unsafe_image_never_reaches_sketchup_add_image
    Dir.mktmpdir('su_unsafe_image_placement_') do |dir|
      path = File.join(dir, 'unsafe.png')
      File.open(path, 'wb') { |file| file.write('not used') }
      asset = EmbeddedImagePlacementFixture::Asset.new(
        path,
        false,
        'declared PDF soft mask could not be decoded safely',
        'Im1'
      )
      entities = EmbeddedImagePlacementFixture::Entities.new
      model = EmbeddedImagePlacementFixture::Model.new(entities)

      placed = BlueCollarSystems::PDFVectorImporter.place_embedded_images(
        model,
        [asset],
        {},
        { scale: 1.0 },
        0.0,
        0.0
      )

      assert_equal 0, placed
      assert_equal 0, entities.add_image_calls
    end
  end
  def with_display_fixture
    with_image do |picture, _entities, _model|
      importer = BlueCollarSystems::PDFVectorImporter
      sha = Digest::SHA256.file(picture.file_path).hexdigest
      placement = Geom::Transformation.new([5,0,0,0,0,5,0,0,0,0,1,0,1,2,0,1])
      image = OpaqueDisplayFixture::Image.new(41, placement, 2, 1,
        OpaqueDisplayFixture::Bounds.new([1,2,0], [11,7,0]))
      image.layer = 'PDF Images'
      image.set_attribute('BC_PDF_Importer', 'embedded_source_artifact_sha256', 'b' * 64)
      solid_text = OpaqueDisplayFixture::Drawn.new([3,3,0], [6,5,0.5])
      far_away = OpaqueDisplayFixture::Drawn.new([40,40,0], [50,50,9])
      entities = OpaqueDisplayFixture::Entities.new([image, solid_text, far_away])
      proof = { :path => picture.file_path, :sha256 => sha, :verified_opaque_pixels => 2,
                :source_image_sha256 => 'b' * 64 }
      asset = OpaqueDisplayFixture::Asset.new(3, 9, 2, 1, proof, nil)
      yield importer, entities, image, asset, {}
    end
  end

  def test_opaque_display_copy_sits_just_above_overlapping_geometry_with_the_picture_placement
    with_display_fixture do |importer, entities, image, asset, stats|
      importer.apply_opaque_image_display!(entities, image, asset, stats)
      assert_equal 1, entities.added.length
      path, args, display = entities.added.first
      assert_equal asset.opaque_display[:path], path
      assert_equal [1.0, 1.0], args.last(2)
      depth = 0.5 + BlueCollarSystems::PDFVectorImporter::DecorativeDisplay::IMAGE_GAP
      expected = (Geom::Transformation.translation([0, 0, depth]) * image.transformation).to_a
      assert_equal expected, display.transformation.to_a
      assert_equal 'PDF Images', display.layer
      assert_equal 'persistent_id:41', display.get_attribute('BC_PDF_Importer', 'opaque_display_for_image')
      assert_equal asset.opaque_display[:sha256], display.get_attribute('BC_PDF_Importer', 'opaque_display_sha256')
      row = stats[:opaque_image_displays].fetch(0)
      assert_equal [3, 'persistent_id:41', 'persistent_id:900', 2], row.values_at(:page, :source_image, :display_image, :verified_opaque_pixels)
      assert_in_delta depth, row[:depth], 1.0e-12
      assert_nil stats[:embedded_appearance_warnings]
    end
  end

  def test_opaque_display_copy_is_not_made_when_nothing_overlaps_the_picture
    with_display_fixture do |importer, _entities, image, asset, stats|
      alone = OpaqueDisplayFixture::Entities.new([image])
      importer.apply_opaque_image_display!(alone, image, asset, stats)
      assert_empty alone.added
      assert_empty stats
    end
  end

  def test_unverified_picture_under_native_geometry_is_listed_not_hidden
    with_display_fixture do |importer, entities, image, asset, stats|
      asset.opaque_display = nil
      asset.appearance_warning = 'Could not compare the picture with the source page: fictional reason'
      importer.apply_opaque_image_display!(entities, image, asset, stats)
      assert_empty entities.added
      row = stats[:embedded_appearance_warnings].fetch(0)
      assert_equal [3, 9, 'persistent_id:41'], row.values_at(:page, :object_number, :image_id)
      assert_match(/fictional reason/, row[:reason])
    end
  end

  def test_changed_or_foreign_display_pixels_never_reach_the_host
    with_display_fixture do |importer, entities, image, asset, stats|
      asset.opaque_display = asset.opaque_display.merge(:sha256 => 'c' * 64)
      importer.apply_opaque_image_display!(entities, image, asset, stats)
      asset.opaque_display = asset.opaque_display.merge(:sha256 => Digest::SHA256.file(asset.opaque_display[:path]).hexdigest,
                                                        :source_image_sha256 => 'd' * 64)
      importer.apply_opaque_image_display!(entities, image, asset, stats)
      assert_empty entities.added
      reasons = stats[:embedded_appearance_warnings].map { |row| row[:reason] }
      assert_match(/pixels changed/, reasons[0])
      assert_match(/different placed picture/, reasons[1])
    end
  end

  def test_host_losing_the_display_placement_erases_the_copy_and_keeps_the_page
    with_display_fixture do |importer, entities, image, asset, stats|
      entities.next_display = OpaqueDisplayFixture::Image.new(77, Geom::Transformation.new, 2, 1)
      entities.next_display.ignore_transform = true
      importer.apply_opaque_image_display!(entities, image, asset, stats)
      assert entities.added.first.last.erased
      assert_nil stats[:opaque_image_displays]
      assert_match(/lost its source pixels or affine placement/, stats[:embedded_appearance_warnings].fetch(0)[:reason])
    end
  end

  def test_display_copy_that_cannot_be_erased_stops_the_page
    with_display_fixture do |importer, entities, image, asset, stats|
      entities.next_display = OpaqueDisplayFixture::Image.new(78, Geom::Transformation.new, 3, 1)
      entities.next_display.ignore_erase = true
      assert_raises(BlueCollarSystems::PDFVectorImporter::ImportRunControl::RollbackFailure) do
        importer.apply_opaque_image_display!(entities, image, asset, stats)
      end
    end
  end
end
