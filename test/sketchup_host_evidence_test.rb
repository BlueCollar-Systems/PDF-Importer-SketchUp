#!/usr/bin/env ruby
require 'minitest/autorun'
require 'tmpdir'
require 'json'
require 'digest'
require 'fileutils'
require 'zlib'
require 'open3'
require 'rbconfig'

module Sketchup; end unless defined?(Sketchup)

REPO_ROOT = File.expand_path('..', __dir__) unless defined?(REPO_ROOT)
EVIDENCE_TOOL = File.join(
  REPO_ROOT, 'tools', 'sketchup_host_evidence.rb'
) unless defined?(EVIDENCE_TOOL)
require File.join(
  REPO_ROOT, 'extracted', 'sketchup_ext', 'bc_pdf_vector_importer', 'qa_report'
)

class SketchupHostEvidenceTest < Minitest::Test
  class FakePoint
    attr_reader :x, :y, :z

    def initialize(x, y, z)
      @x = x
      @y = y
      @z = z
    end
  end

  class FakeBounds
    attr_reader :min, :max

    def initialize(minimum, maximum)
      @min = minimum
      @max = maximum
    end
  end

  class FakeEntity
    attr_reader :entityID, :persistent_id, :typename, :bounds, :transformation

    def initialize(entity_id, typename, options = {})
      @entityID = entity_id
      @persistent_id = options.fetch(:persistent_id, entity_id + 1000)
      @typename = typename
      @valid = options.fetch(:valid, true)
      @deleted = options.fetch(:deleted, false)
      @bounds = options[:bounds]
      @transformation = options[:transformation]
      @attributes = options.fetch(:attributes, {})
    end

    def valid?
      @valid
    end

    def deleted?
      @deleted
    end

    def get_attribute(dictionary, key, default_value = nil)
      @attributes.fetch([dictionary, key], default_value)
    end

    def set_attribute(dictionary, key, value)
      @attributes[[dictionary, key]] = value
    end
  end

  class FakeGroup < FakeEntity
    attr_reader :entities

    def initialize(entity_id, children, options = {})
      super(entity_id, 'Group', options)
      @entities = children
    end
  end

  class CountingBoundsEntity < FakeEntity
    attr_reader :bounds_calls

    def initialize(entity_id, typename, options = {})
      super
      @bounds_calls = 0
    end

    def bounds
      @bounds_calls += 1
      @bounds
    end
  end

  class CountingCanonicalHash < Hash
    attr_reader :keys_calls

    def initialize(values = {})
      super()
      update(values)
      @keys_calls = 0
    end

    def keys
      @keys_calls += 1
      super
    end
  end

  class CountingCollection
    attr_reader :to_a_calls

    def initialize(values)
      @values = values
      @to_a_calls = 0
    end

    def to_a
      @to_a_calls += 1
      @values.dup
    end
  end

  class FakeText < FakeEntity
    attr_reader :text, :point

    def initialize(entity_id, options = {})
      super(entity_id, 'Text', options)
      @text = options.fetch(:text, 'A')
      @point = options.fetch(:point, FakePoint.new(1, 2, 0))
      @leader_visible = options.fetch(:leader_visible, false)
    end

    def display_leader?
      @leader_visible
    end
  end

  class FakeDefinition
    attr_reader :entities

    def initialize(children)
      @entities = children
    end
  end

  class FakeComponent < FakeEntity
    attr_reader :definition

    def initialize(entity_id, children, options = {})
      super(entity_id, 'ComponentInstance', options)
      @definition = options[:definition] || FakeDefinition.new(children)
    end
  end

  class FakeVertex
    attr_reader :position

    def initialize(point)
      @position = point
    end
  end

  class FakeLoop
    attr_reader :vertices

    def initialize(points)
      @vertices = Array(points).map { |point| FakeVertex.new(point) }
    end
  end

  class FakeFace < FakeEntity
    attr_reader :loops

    def initialize(entity_id, loops, options = {})
      super(entity_id, 'Face', options)
      @loops = loops
    end
  end

  class FakeStyledEntity < FakeEntity
    attr_reader :material

    def initialize(entity_id, typename, options = {})
      super
      @hidden = options.fetch(:hidden, false)
      @visible = options.fetch(:visible, true)
      @material = options[:material]
    end

    def hidden?; @hidden; end
    def visible?; @visible; end
    def soft?; false; end
    def smooth?; false; end
  end

  class FakeStyledGroup < FakeStyledEntity
    attr_reader :entities

    def initialize(entity_id, children, options = {})
      super(entity_id, 'Group', options)
      @entities = children
    end
  end

  class CountingBoundsComponent < FakeComponent
    attr_reader :bounds_calls

    def initialize(entity_id, children, options = {})
      super
      @bounds_calls = 0
    end

    def bounds
      @bounds_calls += 1
      @bounds
    end
  end

  class CountingStyleComponent < FakeComponent
    attr_reader :style_calls

    def initialize(entity_id, children, options = {})
      super
      @style_calls = 0
    end

    [:layer, :material, :back_material].each do |method_name|
      define_method(method_name) do
        @style_calls += 1
        nil
      end
    end

    [:casts_shadows?, :receives_shadows?].each do |method_name|
      define_method(method_name) do
        @style_calls += 1
        true
      end
    end
  end

  class FakeImage < FakeEntity
    attr_reader :width, :height, :pixelwidth, :pixelheight

    def initialize(entity_id, options = {})
      super(entity_id, 'Image', options)
      @width = options.fetch(:width, 8.5)
      @height = options.fetch(:height, 11.0)
      @pixelwidth = options.fetch(:pixelwidth, 2)
      @pixelheight = options.fetch(:pixelheight, 1)
      @attributes = options.fetch(:attributes, {})
    end

    def get_attribute(dictionary, key, default_value = nil)
      @attributes.fetch([dictionary, key], default_value)
    end
  end

  class FakeTextureWriter
    attr_accessor :source_path

    def initialize(source_path, options = {})
      @source_path = source_path
      @status = options.fetch(:status, 0)
      @load_result = options.fetch(:load_result, 1)
      @write_file = options.fetch(:write_file, true)
    end

    def load(_entity)
      @load_result
    end

    def write(_entity, destination)
      FileUtils.cp(@source_path, destination) if @write_file
      @status
    end
  end

  def setup
    assert File.file?(EVIDENCE_TOOL),
           'tools/sketchup_host_evidence.rb must exist'
    load EVIDENCE_TOOL unless defined?(SketchupHostEvidence)
  end

  def test_evidence_dependencies_follow_explicit_importer_source_root
    Dir.mktmpdir('su-evidence-source') do |dir|
      plugin_dir = File.join(dir, 'bc_pdf_vector_importer')
      FileUtils.mkdir_p(plugin_dir)
      # Use the selected runtime's complete Ruby dependency set. The host
      # verifier now also loads original-annotation source/geometry validators.
      source_plugin = File.join(REPO_ROOT,'extracted','sketchup_ext','bc_pdf_vector_importer')
      Dir.entries(source_plugin).select { |name| name.end_with?('.rb') }.each do |name|
        FileUtils.cp(
          File.join(
            REPO_ROOT, 'extracted', 'sketchup_ext',
            'bc_pdf_vector_importer', name
          ),
          File.join(plugin_dir, name)
        )
      end
      script = [
        "require #{EVIDENCE_TOOL.dump}",
        'puts SketchupHostEvidence::IMPORTER_SOURCE_ROOT'
      ].join(';')
      stdout, stderr, status = Open3.capture3(
        { 'BC_SKETCHUP_IMPORTER_SOURCE_ROOT' => dir },
        RbConfig.ruby, '-e', script
      )

      assert status.success?, stderr
      assert_equal File.expand_path(dir), stdout.strip
    end
  end

  def with_texture_writer(writer)
    singleton = class << Sketchup; self; end
    original = Sketchup.method(:create_texture_writer) if
      Sketchup.respond_to?(:create_texture_writer)
    singleton.send(:define_method, :create_texture_writer) { writer }
    yield
  ensure
    if original
      singleton.send(:define_method, :create_texture_writer, original)
    elsif singleton && Sketchup.respond_to?(:create_texture_writer)
      singleton.send(:remove_method, :create_texture_writer)
    end
  end

  def png_chunk(type, payload)
    [payload.bytesize].pack('N') + type + payload +
      [Zlib.crc32(type + payload)].pack('N')
  end

  def write_rgba_png(path, width, height, pixels,
                     compression = Zlib::DEFAULT_COMPRESSION)
    rows = ''.dup
    rows.force_encoding(Encoding::BINARY) if rows.respond_to?(:force_encoding)
    height.times do |row|
      rows << "\x00"
      rows << pixels.slice(row * width, width).flatten.pack('C*')
    end
    signature = "\x89PNG\r\n\x1a\n".dup
    signature.force_encoding(Encoding::BINARY) if
      signature.respond_to?(:force_encoding)
    ihdr = [width, height, 8, 6, 0, 0, 0].pack('N2C5')
    File.open(path, 'wb') do |file|
      file.write(signature)
      file.write(png_chunk('IHDR', ihdr))
      file.write(png_chunk('IDAT', Zlib::Deflate.deflate(rows, compression)))
      file.write(png_chunk('IEND', ''.dup))
    end
  end

  def raster_image_with_visual_sha(visual_sha)
    dictionary = 'BC_PDF_Importer'
    FakeImage.new(70, :persistent_id => 7070, :attributes => {
      [dictionary, 'raster_page_number'] => 1,
      [dictionary, 'raster_pixel_width'] => 2,
      [dictionary, 'raster_pixel_height'] => 1,
      [dictionary, 'raster_content_sha256'] => 'a' * 64,
      [dictionary, 'raster_visual_pixel_sha256'] => visual_sha,
      [dictionary, 'raster_content_bytes'] => 100,
      [dictionary, 'raster_source_pdf_sha256'] => 'b' * 64
    })
  end

  def timed_texture_manifest(load_ms, write_ms, proof_ms)
    [{
      'entity_id' => 70,
      'persistent_id' => 7070,
      'typename' => 'Image',
      'valid' => true,
      'deleted' => false,
      'bounds' => nil,
      'transformation' => nil,
      'representation_evidence' => nil,
      'content_evidence' => {
        'image_like' => true,
        'host_texture_export_verified' => true,
        'host_visual_pixel_sha256' => 'a' * 64,
        'host_pixel_width' => 2,
        'host_pixel_height' => 1,
        'host_texture_export_byte_size' => 100,
        'host_texture_load_ms' => load_ms,
        'host_texture_write_ms' => write_ms,
        'host_texture_pixel_proof_ms' => proof_ms,
        'host_texture_proof_temp_bytes' => 0,
        'host_texture_pixel_proof_decoder_backend' => 'native_zlib_stream'
      },
      'geometry_evidence' => nil,
      'style_evidence' => nil,
      'children' => []
    }]
  end

  def with_inline_composite_fixture
    Dir.mktmpdir('bc_inline_physical_') do |directory|
      source = File.join(directory, 'source.png')
      exported = File.join(directory, 'host.png')
      pixels = [[21, 45, 90, 255], [210, 31, 7, 150]]
      write_rgba_png(source, 2, 1, pixels, 0)
      write_rgba_png(exported, 2, 1, pixels, 9)
      artifact = {
        :file_path => source, :sha256 => Digest::SHA256.file(source).hexdigest,
        :pixel_width => 2, :pixel_height => 1, :instance_count => 2175
      }
      stats = {
        :inline_images_detected => 2175,
        :inline_image_page_raster_fallbacks => [],
        :inline_image_vector_retentions => [],
        :inline_image_composites => [{
          :page => 5, :inline_image_instance_count => 2175,
          :vector_path_count => 15014, :delivery => 'inline_images_composited',
          :placed => true, :region_count => 1,
          :resulting_entity_ids => ['persistent_id:7070'], :artifacts => [artifact]
        }]
      }
      matrix = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 2, 3, 0, 1]
      image = FakeImage.new(70, :persistent_id => 7070, :transformation => matrix)
      parent = FakeGroup.new(69, [image])
      writer = FakeTextureWriter.new(exported)
      rows = with_texture_writer(writer) do
        SketchupHostEvidence.snapshot_entities([parent], :compact => true,
          :inline_image_composites => stats[:inline_image_composites])
      end
      yield stats, rows, source, exported, parent, writer
    end
  end

  def inline_physical_proof(stats, rows, options = {})
    SketchupHostEvidence.verify_inline_image_composites!(stats, rows,
      { :require_no_omissions => true, :selected_pages => [5, 6] }.merge(options))
  end

  def test_inline_composite_compact_snapshot_binds_real_pixels_without_text_claims
    with_inline_composite_fixture do |stats, rows, source, exported|
      refute_equal Digest::SHA256.file(source).hexdigest, Digest::SHA256.file(exported).hexdigest
      image = rows.first['children'].first
      assert_equal true, image['inline_composite_image']
      assert_equal true, image['content_evidence']['host_texture_export_verified']
      assert_nil image['representation_evidence']
      proof = inline_physical_proof(stats, rows)
      assert_equal true, proof['verified']
      assert_equal 1, proof['composite_count']
      assert_equal 2175, proof['inline_instance_count']
      assert_equal [5], proof['pages']
      assert_equal 7070, proof['composites'].first['persistent_id']
      assert_equal image['content_evidence']['host_visual_pixel_sha256'],
                   proof['composites'].first['visual_pixel_sha256']
    end
  end

  def test_inline_composite_proof_survives_deleted_source_cache_and_reopened_entity_ids
    with_inline_composite_fixture do |stats, rows, source, _exported, parent, writer|
      proof = inline_physical_proof(stats, rows)
      File.delete(source)
      parent.entities.first.instance_variable_set(:@entityID, 570)
      reopened = with_texture_writer(writer) do
        SketchupHostEvidence.snapshot_entities([parent], :compact => true,
          :inline_image_composites => stats[:inline_image_composites])
      end
      assert_equal proof, inline_physical_proof(stats, reopened, :expected_proof => proof)
      assert SketchupHostEvidence.verify_reopen_continuity!(rows, reopened)
    end
  end

  def test_inline_composite_reopened_changed_physical_pixels_fail
    with_inline_composite_fixture do |stats, rows, _source, exported, parent, writer|
      proof = inline_physical_proof(stats, rows)
      write_rgba_png(exported, 2, 1, [[1, 2, 3, 255], [4, 5, 6, 255]])
      reopened = with_texture_writer(writer) do
        SketchupHostEvidence.snapshot_entities([parent], :compact => true,
          :inline_image_composites => stats[:inline_image_composites])
      end
      error = assert_raises(SketchupHostEvidence::EvidenceError) do
        inline_physical_proof(stats, reopened, :expected_proof => proof)
      end
      assert_match(/native pixels differ/, error.message)
    end
  end

  def test_inline_composite_missing_or_extra_manifest_identity_fails
    with_inline_composite_fixture do |stats, rows|
      proof = inline_physical_proof(stats, rows)
      missing = Marshal.load(Marshal.dump(rows))
      missing.first['children'].clear
      assert_raises(SketchupHostEvidence::EvidenceError) do
        inline_physical_proof(stats, missing, :expected_proof => proof)
      end
      extra = Marshal.load(Marshal.dump(rows))
      duplicate = Marshal.load(Marshal.dump(extra.first['children'].first))
      duplicate['persistent_id'] = 8080
      duplicate['entity_id'] = 80
      extra.first['children'] << duplicate
      assert_raises(SketchupHostEvidence::EvidenceError) { inline_physical_proof(stats, extra) }
    end
  end

  def test_inline_composite_duplicate_or_transient_ledger_identity_fails
    with_inline_composite_fixture do |stats, rows|
      record = stats[:inline_image_composites].first
      record[:resulting_entity_ids] << 'persistent_id:7070'
      assert_raises(SketchupHostEvidence::EvidenceError) { inline_physical_proof(stats, rows) }
      record[:resulting_entity_ids] = ['entity_id:70']
      assert_raises(SketchupHostEvidence::EvidenceError) { inline_physical_proof(stats, rows) }
    end
  end

  def test_inline_composite_group_cannot_stand_in_for_native_image
    with_inline_composite_fixture do |stats, rows|
      rows.first['children'].first['typename'] = 'Group'
      assert_raises(SketchupHostEvidence::EvidenceError) { inline_physical_proof(stats, rows) }
    end
  end

  def test_inline_composite_source_png_bytes_and_dimensions_are_required
    with_inline_composite_fixture do |stats, rows, source|
      artifact = stats[:inline_image_composites].first[:artifacts].first
      artifact[:pixel_width] = 3
      assert_raises(SketchupHostEvidence::EvidenceError) { inline_physical_proof(stats, rows) }
      artifact[:pixel_width] = 2
      File.open(source, 'ab') { |file| file.write('changed') }
      assert_raises(SketchupHostEvidence::EvidenceError) { inline_physical_proof(stats, rows) }
    end
  end

  def test_inline_composite_saved_source_binding_cannot_be_replaced_after_cache_deletion
    with_inline_composite_fixture do |stats, rows, source|
      proof = inline_physical_proof(stats, rows)
      File.delete(source)
      stats[:inline_image_composites].first[:artifacts].first[:sha256] = 'a' * 64
      error = assert_raises(SketchupHostEvidence::EvidenceError) do
        inline_physical_proof(stats, rows, :expected_proof => proof)
      end
      assert_match(/source\/placement proof changed/, error.message)
    end
  end

  def test_inline_composite_native_placement_and_dimensions_must_survive
    with_inline_composite_fixture do |stats, rows|
      proof = inline_physical_proof(stats, rows)
      image = rows.first['children'].first
      image['content_evidence']['host_pixel_height'] = 2
      assert_raises(SketchupHostEvidence::EvidenceError) do
        inline_physical_proof(stats, rows, :expected_proof => proof)
      end
      image['content_evidence']['host_pixel_height'] = 1
      image['transformation'][12] += 1
      assert_raises(SketchupHostEvidence::EvidenceError) do
        inline_physical_proof(stats, rows, :expected_proof => proof)
      end
    end
  end

  def test_inline_composite_acceptance_rejects_recorded_omissions_and_wrong_page_scope
    with_inline_composite_fixture do |stats, rows|
      assert_raises(SketchupHostEvidence::EvidenceError) do
        inline_physical_proof(stats, rows, :selected_pages => [6])
      end
      stats[:inline_images_detected] += 1
      stats[:inline_image_vector_retentions] << {
        :page => 6, :inline_image_instance_count => 1,
        :vector_path_count => 1, :delivery => 'inline_images_omitted'
      }
      assert_raises(SketchupHostEvidence::EvidenceError) { inline_physical_proof(stats, rows) }
      assert inline_physical_proof(stats, rows, :require_no_omissions => false)['verified']
    end
  end

  def test_inline_composite_acceptance_rejects_invalid_or_extra_initial_proof
    with_inline_composite_fixture do |stats, rows|
      proof = inline_physical_proof(stats, rows)
      proof['composites'] << proof['composites'].first.dup
      assert_raises(SketchupHostEvidence::EvidenceError) do
        inline_physical_proof(stats, rows, :expected_proof => proof)
      end
      assert_raises(SketchupHostEvidence::EvidenceError) do
        inline_physical_proof(stats, rows, :expected_proof => { 'verified' => true })
      end
    end
  end

  def test_no_inline_composites_need_no_texture_or_source_cache
    proof = inline_physical_proof({}, [])
    assert_equal 0, proof['composite_count']
    assert_equal [], proof['composites']
  end

  def test_texture_writer_pixels_are_physical_and_survive_reopen_verification
    Dir.mktmpdir('bc_texture_writer_test_') do |directory|
      first_path = File.join(directory, 'first.png')
      second_path = File.join(directory, 'second.png')
      first_pixels = [[255, 0, 0, 255], [0, 255, 0, 255]]
      second_pixels = [[0, 0, 255, 255], [0, 255, 0, 255]]
      write_rgba_png(first_path, 2, 1, first_pixels)
      write_rgba_png(second_path, 2, 1, second_pixels)
      expected_sha = Digest::SHA256.hexdigest(first_pixels.flatten.pack('C*'))
      writer = FakeTextureWriter.new(first_path)
      image = raster_image_with_visual_sha(expected_sha)

      saved = with_texture_writer(writer) do
        SketchupHostEvidence.snapshot_entities([image])
      end
      content = saved.first['content_evidence']
      assert_equal true, content['host_texture_export_verified']
      assert_equal expected_sha, content['host_visual_pixel_sha256']
      assert_equal 2, content['host_pixel_width']
      assert_equal 1, content['host_pixel_height']
      assert_equal 0, content['host_texture_proof_temp_bytes']

      writer.source_path = second_path
      reopened = with_texture_writer(writer) do
        SketchupHostEvidence.snapshot_entities([image])
      end
      error = assert_raises(StandardError) do
        SketchupHostEvidence.verify_reopen_continuity!(saved, reopened)
      end
      assert_match(/content/i, error.message)
    end
  end

  def test_unmarked_nested_embedded_image_has_physical_pixels_and_rejects_reopen_drift
    Dir.mktmpdir('bc_ordinary_image_texture_') do |directory|
      first_path = File.join(directory, 'source.png')
      changed_path = File.join(directory, 'changed.png')
      pixels = [[255, 0, 0, 255], [0, 255, 0, 255]]
      write_rgba_png(first_path, 2, 1, pixels)
      write_rgba_png(changed_path, 2, 1, [[0, 0, 255, 255], pixels.last])
      image = FakeImage.new(70)
      group = FakeGroup.new(71, [image])
      writer = FakeTextureWriter.new(first_path)
      saved = with_texture_writer(writer) do
        SketchupHostEvidence.snapshot_entities([group], :compact => true)
      end
      content = saved.first['children'].first['content_evidence']
      assert_equal true, content['host_texture_export_verified']
      assert_equal Digest::SHA256.hexdigest(pixels.flatten.pack('C*')),
                   content['host_visual_pixel_sha256']
      assert_equal [2, 1], content.values_at('host_pixel_width', 'host_pixel_height')
      assert_nil content['source_span_id']
      assert_nil content['raster_visual_pixel_sha256']
      writer.source_path = changed_path
      changed = with_texture_writer(writer) do
        SketchupHostEvidence.snapshot_entities([group], :compact => true)
      end
      [:verify_host_heal_preservation!, :verify_reopen_continuity!].each do |method|
        error = assert_raises(SketchupHostEvidence::EvidenceError) do
          SketchupHostEvidence.send(method, saved, changed)
        end
        assert_match(/content/i, error.message)
      end
    end
  end

  def test_unmarked_image_cannot_certify_without_a_real_texture_export
    error = assert_raises(SketchupHostEvidence::EvidenceError) do
      SketchupHostEvidence.snapshot_entities([FakeImage.new(70)])
    end
    assert_match(/TextureWriter/, error.message)
  end

  def test_embedded_source_png_pixel_binding_survives_deleted_source_and_rejects_wrong_pixels
    Dir.mktmpdir('bc_bound_embedded_texture_') do |directory|
      source = File.join(directory, 'source.png')
      export = File.join(directory, 'host.png')
      changed = File.join(directory, 'changed.png')
      pixels = [[255, 0, 0, 255], [0, 255, 0, 255]]
      write_rgba_png(source, 2, 1, pixels)
      FileUtils.cp(source, export)
      write_rgba_png(changed, 2, 1, [[0, 0, 255, 255], pixels.last])
      dictionary = 'BC_PDF_Importer'
      image = FakeImage.new(70, :attributes => {
        [dictionary, 'embedded_source_artifact_sha256'] => Digest::SHA256.file(source).hexdigest,
        [dictionary, 'embedded_source_artifact_bytes'] => File.size(source),
        [dictionary, 'embedded_source_pixel_width'] => 2,
        [dictionary, 'embedded_source_pixel_height'] => 1,
        [dictionary, 'embedded_source_visual_pixel_sha256'] => Digest::SHA256.hexdigest(pixels.flatten.pack('C*')),
        [dictionary, 'embedded_source_pdf_sha256'] => 'a' * 64
      })
      saved = with_texture_writer(FakeTextureWriter.new(export)) do
        SketchupHostEvidence.snapshot_entities([image], :compact => true)
      end
      File.delete(source)
      reopened = with_texture_writer(FakeTextureWriter.new(export)) do
        SketchupHostEvidence.snapshot_entities([image], :compact => true)
      end
      assert SketchupHostEvidence.verify_reopen_continuity!(saved, reopened)
      binding = reopened.first['content_evidence']['embedded_source_binding']
      assert_equal 'a' * 64, binding['pdf_sha256']
      error = assert_raises(SketchupHostEvidence::EvidenceError) do
        with_texture_writer(FakeTextureWriter.new(changed)) do
          SketchupHostEvidence.snapshot_entities([image], :compact => true)
        end
      end
      assert_match(/native pixels differ/, error.message)
      image.set_attribute(dictionary, 'embedded_source_pixel_width', 3)
      error = assert_raises(SketchupHostEvidence::EvidenceError) do
        with_texture_writer(FakeTextureWriter.new(export)) do
          SketchupHostEvidence.snapshot_entities([image], :compact => true)
        end
      end
      assert_match(/dimensions differ/, error.message)
    end
  end

  def test_encoded_embedded_source_keeps_native_pixel_proof_without_claiming_source_pixel_decode
    Dir.mktmpdir('bc_encoded_embedded_texture_') do |directory|
      export = File.join(directory, 'native-export.png')
      changed = File.join(directory, 'changed-export.png')
      pixels = [[255, 0, 0, 255], [0, 255, 0, 255]]
      write_rgba_png(export, 2, 1, pixels)
      write_rgba_png(changed, 2, 1, [[0, 0, 255, 255], pixels.last])
      dictionary = 'BC_PDF_Importer'
      image = FakeImage.new(70, :attributes => {
        [dictionary, 'embedded_source_artifact_sha256'] => 'b' * 64,
        [dictionary, 'embedded_source_artifact_bytes'] => 123,
        [dictionary, 'embedded_source_pixel_width'] => 2,
        [dictionary, 'embedded_source_pixel_height'] => 1,
        [dictionary, 'embedded_source_pdf_sha256'] => 'a' * 64
      })
      saved = with_texture_writer(FakeTextureWriter.new(export)) do
        SketchupHostEvidence.snapshot_entities([image], :compact => true)
      end
      content = saved.first['content_evidence']
      assert_equal true, content['host_texture_export_verified']
      assert_nil content['embedded_source_binding']['visual_pixel_sha256']
      assert_equal 'b' * 64, content['embedded_source_binding']['artifact_sha256']
      reopened = with_texture_writer(FakeTextureWriter.new(changed)) do
        SketchupHostEvidence.snapshot_entities([image], :compact => true)
      end
      error = assert_raises(SketchupHostEvidence::EvidenceError) do
        SketchupHostEvidence.verify_reopen_continuity!(saved, reopened)
      end
      assert_match(/content/, error.message)
      image.set_attribute(dictionary, 'embedded_source_artifact_bytes', nil)
      error = assert_raises(SketchupHostEvidence::EvidenceError) do
        with_texture_writer(FakeTextureWriter.new(export)) do
          SketchupHostEvidence.snapshot_entities([image], :compact => true)
        end
      end
      assert_match(/binding is incomplete/, error.message)
    end
  end

  def test_original_annotation_image_is_retained_and_physically_decoded_without_text_raster_claim
    Dir.mktmpdir('bc_annotation_texture_') do |directory|
      png_path = File.join(directory,'original.png')
      pixels = [[255,128,64,255],[40,20,10,255]]
      write_rgba_png(png_path,2,1,pixels)
      dictionary = 'BC_PDF_Importer'
      image = FakeImage.new(72,:attributes=>{
        [dictionary,'annotation_composite_image']=>true,
        [dictionary,'annotation_source_pdf_sha256']=>'a'*64,
        [dictionary,'annotation_page_number']=>1,
        [dictionary,'annotation_ref']=>'7 0 R' })
      parent = FakeStyledGroup.new(71,[image])
      rows = with_texture_writer(FakeTextureWriter.new(png_path)) do
        SketchupHostEvidence.snapshot_entities([parent],:compact=>true)
      end
      row = rows.first['children'].first
      assert_equal true,row['annotation_composite_image']
      assert_equal({'source_pdf_sha256'=>'a'*64,'page'=>1,'annotation_ref'=>'7 0 R'},row['annotation_source_binding'])
      content = row['content_evidence']
      assert_equal true,content['host_texture_export_verified']
      assert_equal Digest::SHA256.hexdigest(pixels.flatten.pack('C*')),content['host_visual_pixel_sha256']
      assert_nil content['source_span_id']
      assert_nil content['raster_visual_pixel_sha256']
    end
  end

  def test_lightweight_image_snapshot_reads_host_dimensions_without_texture_export
    pixels = [[255, 0, 0, 255], [0, 255, 0, 255]]
    visual_sha = Digest::SHA256.hexdigest(pixels.flatten.pack('C*'))
    image = raster_image_with_visual_sha(visual_sha)

    rows = SketchupHostEvidence.snapshot_entities(
      [image], :compact => true, :texture_proof => false
    )
    content = rows.first['content_evidence']

    assert_equal 2, content['host_pixel_width']
    assert_equal 1, content['host_pixel_height']
    assert_equal false, content['host_texture_export_verified']
    assert_nil content['host_visual_pixel_sha256']
    assert_equal 0, content['host_texture_proof_temp_bytes']
  end

  def test_lightweight_reopen_continuity_accepts_only_texture_proof_enrichment
    Dir.mktmpdir('bc_lightweight_reopen_') do |directory|
      png_path = File.join(directory, 'source.png')
      pixels = [[255, 0, 0, 255], [0, 255, 0, 255]]
      write_rgba_png(png_path, 2, 1, pixels)
      visual_sha = Digest::SHA256.hexdigest(pixels.flatten.pack('C*'))
      image = raster_image_with_visual_sha(visual_sha)
      lightweight = SketchupHostEvidence.snapshot_entities(
        [image], :compact => true, :texture_proof => false
      )
      physical = with_texture_writer(FakeTextureWriter.new(png_path)) do
        SketchupHostEvidence.snapshot_entities([image], :compact => true)
      end

      assert SketchupHostEvidence.verify_lightweight_reopen_continuity!(
        lightweight, physical
      )

      changed = Marshal.load(Marshal.dump(physical))
      changed[0]['content_evidence']['display_width'] = 99.0
      error = assert_raises(StandardError) do
        SketchupHostEvidence.verify_lightweight_reopen_continuity!(
          lightweight, changed
        )
      end
      assert_match(/content/i, error.message)
    end
  end

  def test_reopen_continuity_ignores_only_host_texture_timing_variance
    saved = timed_texture_manifest(1.0, 2.0, 3.0)
    reopened = timed_texture_manifest(11.0, 12.0, 13.0)
    reopened[0]['entity_id'] = 99

    assert SketchupHostEvidence.verify_reopen_continuity!(saved, reopened)

    changed = Marshal.load(Marshal.dump(reopened))
    changed[0]['content_evidence']['host_visual_pixel_sha256'] = 'c' * 64
    assert_raises(SketchupHostEvidence::EvidenceError) do
      SketchupHostEvidence.verify_reopen_continuity!(saved, changed)
    end
  end

  def test_host_heal_continuity_ignores_only_host_texture_timing_variance
    source = timed_texture_manifest(1.0, 2.0, 3.0)
    healed = timed_texture_manifest(21.0, 22.0, 23.0)

    assert SketchupHostEvidence.verify_host_heal_preservation!(source, healed)

    changed = Marshal.load(Marshal.dump(healed))
    changed[0]['content_evidence']['host_pixel_width'] = 3
    assert_raises(SketchupHostEvidence::EvidenceError) do
      SketchupHostEvidence.verify_host_heal_preservation!(source, changed)
    end
  end

  def test_texture_continuity_accepts_same_decoded_pixels_with_different_png_sizes
    Dir.mktmpdir('bc_texture_encoding_') do |directory|
      first = File.join(directory, 'compressed.png')
      second = File.join(directory, 'uncompressed.png')
      pixels = [[255, 0, 0, 255], [0, 255, 0, 255]]
      write_rgba_png(first, 2, 1, pixels)
      write_rgba_png(second, 2, 1, pixels, Zlib::NO_COMPRESSION)
      refute_equal File.size(first), File.size(second)
      visual_sha = Digest::SHA256.hexdigest(pixels.flatten.pack('C*'))
      image = raster_image_with_visual_sha(visual_sha)
      snapshots = [first, second].map do |path|
        with_texture_writer(FakeTextureWriter.new(path)) do
          SketchupHostEvidence.snapshot_entities([image])
        end
      end
      snapshots.each do |snapshot|
        content = snapshot.first['content_evidence']
        assert_equal true, content['host_texture_export_verified']
        assert_equal visual_sha, content['host_visual_pixel_sha256']
        assert_equal [2, 1], content.values_at('host_pixel_width', 'host_pixel_height')
        assert_operator content['host_texture_export_byte_size'], :>, 0
      end
      assert SketchupHostEvidence.verify_host_heal_preservation!(*snapshots)
      assert SketchupHostEvidence.verify_reopen_continuity!(*snapshots)
    end
  end

  def test_texture_encoding_normalization_does_not_hide_invalid_exports
    [nil, 0, -1, 100.0, '100'].each do |invalid|
      [:verify_host_heal_preservation!, :verify_reopen_continuity!].each do |method|
        source = timed_texture_manifest(0, 0, 0)
        changed = Marshal.load(Marshal.dump(source))
        changed.first['content_evidence']['host_texture_export_byte_size'] = invalid
        assert_raises(SketchupHostEvidence::EvidenceError) do
          SketchupHostEvidence.send(method, source, changed)
        end
        source.first['content_evidence']['host_texture_export_byte_size'] = invalid
        assert_raises(SketchupHostEvidence::EvidenceError) do
          SketchupHostEvidence.send(method, source, changed)
        end
      end
    end
    source = timed_texture_manifest(0, 0, 0)
    source.first['content_evidence'].delete('host_texture_export_byte_size')
    assert_raises(SketchupHostEvidence::EvidenceError) do
      SketchupHostEvidence.verify_host_heal_preservation!(source, source)
    end
  end

  def test_texture_encoding_normalization_keeps_all_physical_and_source_fields
    original = {
      'host_visual_pixel_sha256' => 'a' * 64,
      'host_pixel_width' => 2, 'host_pixel_height' => 1,
      'display_width' => 8.5, 'display_height' => 11.0,
      'raster_content_sha256' => 'b' * 64,
      'raster_visual_pixel_sha256' => 'a' * 64,
      'raster_content_bytes' => 100,
      'raster_source_pdf_sha256' => 'c' * 64,
      'source_span_id' => 'text_span:1:219', 'raster_page_number' => 1,
      'host_texture_export_verified' => true,
      'host_texture_proof_temp_bytes' => 0,
      'host_texture_pixel_proof_decoder_backend' => 'native_zlib_stream'
    }
    changes = {
      'host_visual_pixel_sha256' => 'd' * 64,
      'host_pixel_width' => 3, 'host_pixel_height' => 2,
      'display_width' => 8.6, 'display_height' => 11.1,
      'raster_content_sha256' => 'd' * 64,
      'raster_visual_pixel_sha256' => 'd' * 64,
      'raster_content_bytes' => 101,
      'raster_source_pdf_sha256' => 'd' * 64,
      'source_span_id' => 'text_span:1:220', 'raster_page_number' => 2,
      'host_texture_export_verified' => false,
      'host_texture_proof_temp_bytes' => 42,
      'host_texture_pixel_proof_decoder_backend' => 'different_decoder'
    }
    changes.each do |key, value|
      [:verify_host_heal_preservation!, :verify_reopen_continuity!].each do |method|
        source = timed_texture_manifest(0, 0, 0)
        source.first['content_evidence'].merge!(original)
        changed = Marshal.load(Marshal.dump(source))
        changed.first['content_evidence']['host_texture_export_byte_size'] = 200
        changed.first['content_evidence'][key] = value
        assert_raises(SketchupHostEvidence::EvidenceError, key) do
          SketchupHostEvidence.send(method, source, changed)
        end
      end
    end
  end

  def test_texture_encoding_normalization_preserves_transform_bounds_and_style
    source = timed_texture_manifest(0, 0, 0)
    source.first['transformation'] = [1.0] * 16
    source.first['bounds'] = { 'min' => [0, 0, 0], 'max' => [2, 1, 0] }
    source.first['style_evidence'] = { 'hidden' => false }
    {
      'transformation' => [2.0] * 16,
      'bounds' => { 'min' => [0, 0, 0], 'max' => [3, 1, 0] },
      'style_evidence' => { 'hidden' => true }
    }.each do |field, value|
      [:verify_host_heal_preservation!, :verify_reopen_continuity!].each do |method|
        changed = Marshal.load(Marshal.dump(source))
        changed.first['content_evidence']['host_texture_export_byte_size'] = 200
        changed.first[field] = value
        assert_raises(SketchupHostEvidence::EvidenceError, field) do
          SketchupHostEvidence.send(method, source, changed)
        end
      end
    end
  end

  def test_preservation_diagnostics_success_has_no_io_or_result_changes
    Dir.mktmpdir('bc_preservation_success_') do |directory|
      result = Object.new
      actual = SketchupHostEvidence.with_preservation_diagnostics!(
        directory, 'host_heal', [], [], {}
      ) { result }
      assert_same result, actual
      assert_equal [], Dir.entries(directory) - ['.', '..']
    end
  end

  def test_preservation_failure_retains_raw_manifests_with_file_and_run_hashes
    Dir.mktmpdir('bc_preservation_failure_') do |directory|
      source = timed_texture_manifest(0, 0, 0)
      changed = Marshal.load(Marshal.dump(source))
      changed.first['content_evidence']['host_visual_pixel_sha256'] = 'b' * 64
      source_json, changed_json = JSON.generate(source), JSON.generate(changed)
      model = File.join(directory, 'fixture.skp')
      pdf = File.join(directory, 'fixture.pdf')
      File.binwrite(model, 'fixture model bytes')
      File.binwrite(pdf, 'fixture source bytes')
      context = { 'job_id' => 'job-1', 'job_sha256' => 'c' * 64,
                  'source_tree_sha256_after_import' => 'd' * 64,
                  'model_path' => model, 'source_pdf_path' => pdf }
      error = assert_raises(SketchupHostEvidence::EvidenceError) do
        SketchupHostEvidence.with_preservation_diagnostics!(
          directory, 'host_heal', source, changed, context
        ) { SketchupHostEvidence.verify_host_heal_preservation!(source, changed) }
      end
      paths = Dir.glob(File.join(directory, 'host_heal_preservation_failure_*', 'receipt.json'))
      assert_equal 1, paths.length
      receipt = JSON.parse(File.read(paths.first))
      assert_equal context['job_sha256'], receipt['job_sha256']
      assert_equal context['source_tree_sha256_after_import'], receipt['source_tree_sha256_after_import']
      assert_equal Digest::SHA256.file(model).hexdigest, receipt['model_sha256']
      assert_equal Digest::SHA256.file(pdf).hexdigest, receipt['source_pdf_sha256']
      assert_equal error.message, receipt['error']
      assert_equal error.backtrace, receipt['backtrace']
      { 'before' => source, 'after' => changed }.each do |key, manifest|
        record = receipt['manifests'][key]
        assert_equal manifest, JSON.parse(File.read(record['path']))
        assert_equal Digest::SHA256.file(record['path']).hexdigest, record['sha256']
        assert_equal File.size(record['path']), record['byte_size']
      end
      assert_equal source_json, JSON.generate(source)
      assert_equal changed_json, JSON.generate(changed)
    end
  end

  def test_preservation_diagnostic_io_failure_keeps_original_verifier_error
    Dir.mktmpdir('bc_preservation_io_') do |directory|
      original = SketchupHostEvidence::EvidenceError.new('original pixel mismatch')
      _stdout, stderr = capture_io do
        error = assert_raises(SketchupHostEvidence::EvidenceError) do
          SketchupHostEvidence.stub(:atomic_write_json, lambda { |*_args| raise IOError, 'disk full' }) do
            SketchupHostEvidence.with_preservation_diagnostics!(
              directory, 'host_heal', [], [], {}
            ) { raise original }
          end
        end
        assert_same original, error
      end
      assert_match(/disk full/, stderr)
      assert_match(/original pixel mismatch/, stderr)
    end
  end

  def test_texture_proof_timings_are_external_snapshot_telemetry
    Dir.mktmpdir('bc_texture_timing_telemetry_') do |directory|
      png_path = File.join(directory, 'source.png')
      pixels = [[255, 0, 0, 255], [0, 255, 0, 255]]
      write_rgba_png(png_path, 2, 1, pixels)
      visual_sha = Digest::SHA256.hexdigest(pixels.flatten.pack('C*'))
      image = raster_image_with_visual_sha(visual_sha)
      telemetry = {}

      rows = with_texture_writer(FakeTextureWriter.new(png_path)) do
        SketchupHostEvidence.snapshot_entities(
          [image], :compact => true, :performance_telemetry => telemetry
        )
      end
      content = rows.first['content_evidence']

      refute content.key?('host_texture_load_ms')
      refute content.key?('host_texture_write_ms')
      refute content.key?('host_texture_pixel_proof_ms')
      assert_equal 1, telemetry['host_texture_proof_count']
      assert_operator telemetry['host_texture_load_ms'], :>=, 0.0
      assert_operator telemetry['host_texture_write_ms'], :>=, 0.0
      assert_operator telemetry['host_texture_pixel_proof_ms'], :>=, 0.0
    end
  end

  def test_texture_writer_nonzero_status_fails_closed
    Dir.mktmpdir('bc_texture_writer_test_') do |directory|
      png_path = File.join(directory, 'source.png')
      pixels = [[255, 0, 0, 255], [0, 255, 0, 255]]
      write_rgba_png(png_path, 2, 1, pixels)
      image = raster_image_with_visual_sha(
        Digest::SHA256.hexdigest(pixels.flatten.pack('C*'))
      )
      error = assert_raises(StandardError) do
        with_texture_writer(FakeTextureWriter.new(png_path, :status => 7)) do
          SketchupHostEvidence.snapshot_entities([image])
        end
      end
      assert_match(/status 7/, error.message)
    end
  end

  def test_texture_writer_missing_output_fails_closed
    image = raster_image_with_visual_sha('c' * 64)
    writer = FakeTextureWriter.new('unused.png', :write_file => false)
    error = assert_raises(StandardError) do
      with_texture_writer(writer) do
        SketchupHostEvidence.snapshot_entities([image])
      end
    end
    assert_match(/without an output file/, error.message)
  end

  def test_texture_writer_decoder_rejection_fails_closed
    Dir.mktmpdir('bc_texture_writer_test_') do |directory|
      invalid_path = File.join(directory, 'invalid.png')
      File.open(invalid_path, 'wb') { |file| file.write('not a PNG') }
      error = assert_raises(StandardError) do
        with_texture_writer(FakeTextureWriter.new(invalid_path)) do
          SketchupHostEvidence.snapshot_entities([
            raster_image_with_visual_sha('d' * 64)
          ])
        end
      end
      assert_match(/PNG|texture pixel evidence/i, error.message)
    end
  end

  def test_source_location_must_be_genuinely_below_expected_root
    expected = 'C:/work/sketchup_ext'
    inside = 'c:\\WORK\\SKETCHUP_EXT\\bc_pdf_vector_importer\\main.rb'
    sibling = 'C:/work/sketchup_ext-old/bc_pdf_vector_importer/main.rb'

    assert SketchupHostEvidence.verify_source_locations!(
      expected,
      'run_pipeline' => [inside, 42]
    )
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_source_locations!(
        expected,
        'run_pipeline' => [sibling, 42]
      )
    end
    assert_match(/outside expected source root/, error.message)
  end

  def test_missing_source_location_fails_closed
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_source_locations!(
        'C:/work/sketchup_ext', 'renderer' => nil
      )
    end
    assert_match(/source location/, error.message)

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_source_locations!(
        'C:/work/sketchup_ext',
        'renderer' => ['C:/work/sketchup_ext/renderer.rb', 4.5]
      )
    end
    assert_match(/source location|Integer|line/i, error.message)
  end

  def test_nested_groups_and_components_produce_recursive_manifest_rows
    bounds = FakeBounds.new(
      FakePoint.new(1, 2, 3), FakePoint.new(4, 5, 6)
    )
    matrix = (0..15).to_a
    edge = FakeEntity.new(11, 'Edge', :bounds => bounds)
    face = FakeEntity.new(13, 'Face', :valid => false, :deleted => true)
    component = FakeComponent.new(12, [face])
    group = FakeGroup.new(
      10, [edge, component],
      :bounds => bounds, :transformation => matrix
    )

    manifest = SketchupHostEvidence.snapshot_entities([group])
    root = manifest.first
    assert_equal 10, root['entity_id']
    assert_equal 'Group', root['typename']
    assert_equal true, root['valid']
    assert_equal false, root['deleted']
    assert_equal({
      'min' => [1.0, 2.0, 3.0],
      'max' => [4.0, 5.0, 6.0]
    }, root['bounds'])
    assert_equal matrix.map { |value| value.to_f }, root['transformation']
    assert_equal [11, 12],
                 root['children'].map { |row| row['entity_id'] }
    nested = root['children'].last['children'].first
    assert_equal 13, nested['entity_id']
    assert_equal false, nested['valid']
    assert_equal true, nested['deleted']
    assert_equal [10, 11, 12, 13],
                 SketchupHostEvidence.manifest_entity_ids(manifest).sort
  end

  def test_snapshot_enumerates_each_nested_collection_once
    leaf = FakeEntity.new(31, 'Edge')
    nested_entities = CountingCollection.new([leaf])
    nested = FakeGroup.new(30, nested_entities)
    root_entities = CountingCollection.new([nested])
    root = FakeGroup.new(29, root_entities)

    manifest = SketchupHostEvidence.snapshot_entities([root])

    assert_equal [29, 30, 31],
                 SketchupHostEvidence.manifest_entity_ids(manifest)
    assert_equal 1, root_entities.to_a_calls,
                 'root host children must be enumerated once per snapshot'
    assert_equal 1, nested_entities.to_a_calls,
                 'nested host children must be enumerated once per snapshot'
  end

  def test_snapshot_preserves_native_matrix_precision_without_changing_geometry_digest
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    matrix = [1.0, 0, 0, 0, 0, 1.0, 0, 0,
              0, 0, 1.0, 0, 10.216722276475694, 4.2384694417317705, 0.021, 1.0]
    group = FakeGroup.new(29, [], :transformation => matrix)
    expected_geometry = fidelity.physical_evidence([group])[:physical_geometry_sha256]

    [false, true].each do |compact|
      row = SketchupHostEvidence.snapshot_entities([group], :compact => compact).first
      assert_equal matrix, row['transformation'], 'native placement evidence must not round coordinates'
      assert_equal expected_geometry, row['geometry_evidence']['sha256']
      rounded = fidelity.entity_transformation_payload(group)
      refute_equal matrix, rounded
      assert BlueCollarSystems::PDFVectorImporter::EmbeddedImagePlacement.same_matrix?(row['transformation'], matrix)
      refute BlueCollarSystems::PDFVectorImporter::EmbeddedImagePlacement.same_matrix?(rounded, matrix)
    end
  end

  def test_compact_snapshot_reuses_shared_component_definition_tree
    dictionary = 'BC_PDF_Importer'
    definition_entities = CountingCollection.new([
      FakeEntity.new(35, 'Face'),
      FakeEntity.new(36, 'Edge')
    ])
    definition = FakeDefinition.new(definition_entities)
    first = FakeComponent.new(
      37, [], :definition => definition,
      :transformation => [1, 0, 0, 0, 0, 1, 0, 0,
                          0, 0, 1, 0, 10, 20, 0, 1]
    )
    second = FakeComponent.new(
      38, [], :definition => definition,
      :transformation => [1, 0, 0, 0, 0, 1, 0, 0,
                          0, 0, 1, 0, 30, 40, 0, 1]
    )
    claim = FakeGroup.new(
      34, [first, second],
      :attributes => {
        [dictionary, 'source_span_id'] => 'text_span:1:0',
        [dictionary, 'source_kind'] => 'text_span',
        [dictionary, 'representation'] => 'text3d',
        [dictionary, 'renderer'] => 'svg_source_3d_text',
        [dictionary, 'source_claim_root'] => true
      }
    )

    row = SketchupHostEvidence.snapshot_entities(
      [claim], :compact => true
    ).first

    assert_equal 1, definition_entities.to_a_calls,
                 'a shared definition must be read once per compact snapshot'
    topology = row['geometry_evidence']['topology']
    assert_equal ['ComponentInstance', 'ComponentInstance'],
                 topology['direct_child_types']
    assert_equal 2, topology['descendant_type_counts']['ComponentInstance']
    assert_equal 2, topology['descendant_type_counts']['Face']
    assert_equal 2, topology['descendant_type_counts']['Edge']
    assert_empty row['children']
  end

  def test_physical_evidence_cache_reuses_definition_but_keeps_instance_transform
    definition_entities = CountingCollection.new([
      FakeEntity.new(135, 'Face'),
      FakeEntity.new(136, 'Edge')
    ])
    definition = FakeDefinition.new(definition_entities)
    first = FakeComponent.new(
      137, [], :definition => definition,
      :transformation => [1, 0, 0, 0, 0, 1, 0, 0,
                          0, 0, 1, 0, 10, 20, 0, 1]
    )
    second = FakeComponent.new(
      138, [], :definition => definition,
      :transformation => [1, 0, 0, 0, 0, 1, 0, 0,
                          0, 0, 1, 0, 30, 40, 0, 1]
    )
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    cache = {}
    canonical_json_cache = {}

    first_physical = fidelity.physical_evidence(
      [first], cache, canonical_json_cache
    )
    second_physical = fidelity.physical_evidence(
      [second], cache, canonical_json_cache
    )

    assert_equal 1, definition_entities.to_a_calls,
                 'shared immutable definition must be enumerated once'
    assert_equal fidelity.physical_evidence([first]), first_physical,
                 'caching must preserve the exact physical evidence contract'
    refute_equal first_physical[:physical_geometry_sha256],
                 second_physical[:physical_geometry_sha256],
                 'each component instance transform remains independently hashed'
    assert_equal 1, cache.length
    assert_equal 2, canonical_json_cache.length,
                 'only reusable definition child fragments belong in memory'
  end

  def test_component_physical_evidence_uses_definition_and_transform_not_redundant_bounds
    definition = FakeDefinition.new([
      FakeEntity.new(145, 'Face'),
      FakeEntity.new(146, 'Edge')
    ])
    bounds = FakeBounds.new(
      FakePoint.new(10, 20, 0), FakePoint.new(12, 24, 1)
    )
    first = CountingBoundsComponent.new(
      147, [], :definition => definition, :bounds => bounds,
      :transformation => [1, 0, 0, 0, 0, 1, 0, 0,
                          0, 0, 1, 0, 10, 20, 0, 1]
    )
    second = CountingBoundsComponent.new(
      148, [], :definition => definition, :bounds => bounds,
      :transformation => [1, 0, 0, 0, 0, 1, 0, 0,
                          0, 0, 1, 0, 30, 40, 0, 1]
    )
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    definition_cache = {}

    first_physical = fidelity.physical_evidence(
      [first], definition_cache, {}
    )
    second_physical = fidelity.physical_evidence(
      [second], definition_cache, {}
    )

    assert_equal 0, first.bounds_calls,
                 'component bounds are derivable from verified definition and transform'
    assert_equal 0, second.bounds_calls,
                 'reused component placement must not force redundant host bounds'
    refute_equal first_physical[:physical_geometry_sha256],
                 second_physical[:physical_geometry_sha256],
                 'each exact component placement remains transform-bound'
    assert_equal 1, definition_cache.length,
                 'shared physical definition must still be verified exactly once'
  end

  def test_physical_evidence_cache_reuses_definition_topology_summary
    definition_entities = CountingCollection.new([
      FakeEntity.new(235, 'Face'),
      FakeEntity.new(236, 'Edge')
    ])
    definition = FakeDefinition.new(definition_entities)
    first = FakeComponent.new(237, [], :definition => definition)
    second = FakeComponent.new(238, [], :definition => definition)
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    cache = {}

    fidelity.physical_evidence([first], cache, {})
    entry = cache.fetch(definition.object_id)

    assert entry[:topology_children_summary],
           'shared definitions must cache their immutable topology aggregate'
    entry[:trees].each do |tree|
      tree[:topology].define_singleton_method(:[]) do |_key|
        raise 'cached definition topology was traversed again'
      end
    end

    cached = fidelity.physical_evidence([second], cache, {})
    assert_equal fidelity.physical_evidence([second]), cached
  end

  def test_cached_canonical_json_is_byte_identical_to_contract_encoding
    shared = {
      :zeta => [1.2345678914, :symbol, nil],
      :alpha => { :visible => true, :name => 'A"B' }
    }
    value = {
      :second => [shared, shared],
      :first => { :negative_zero => -0.0, :disabled => false }
    }
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    expected = JSON.generate(fidelity.canonical_value(value))
    cache = {}

    actual = fidelity.canonical_json(value, cache)

    assert_equal expected, actual
    assert_equal fidelity.canonical_sha256(value),
                 Digest::SHA256.hexdigest(actual)
    assert_operator cache.length, :>=, 3
  end

  def test_canonical_json_string_tokens_are_interned_and_byte_identical
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    expected = JSON.generate(['type'])
    expected = expected[1, expected.length - 2]

    first = fidelity.canonical_json_scalar('type')
    second = fidelity.canonical_json_scalar('type')

    assert_equal expected, first
    assert_same first, second,
                'repeated JSON object keys must reuse the interned token'
  end

  def test_canonical_json_numeric_tokens_match_json_generate_without_wrapping
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    samples = [
      0.0, 1.0, 12.0, 1.234567891, 1.0 / 72.0, 1.0e-9,
      fidelity.canonical_number(1.2345678914)
    ]
    json_calls = 0
    json_singleton = class << JSON; self; end
    json_singleton.class_eval do
      alias_method :generate_before_numeric_token_count, :generate
    end
    json_singleton.send(:define_method, :generate) do |*args|
      json_calls += 1
      generate_before_numeric_token_count(*args)
    end

    samples.each do |value|
      expected = JSON.generate([value])
      expected = expected[1, expected.length - 2]
      json_calls = 0
      actual = fidelity.canonical_json_scalar(value)
      assert_equal expected, actual
      assert_equal 0, json_calls,
                   "numeric JSON token must not wrap #{value.inspect} in JSON.generate"
    end
  ensure
    if json_singleton
      json_singleton.class_eval do
        if method_defined?(:generate_before_numeric_token_count)
          alias_method :generate, :generate_before_numeric_token_count
          remove_method :generate_before_numeric_token_count
        end
      end
    end
  end

  def test_definition_face_loops_are_canonicalized_once_through_the_json_cache
    loop_points = [
      FakePoint.new(0.0, 0.0, 0.0),
      FakePoint.new(1.0, 0.0, 0.0),
      FakePoint.new(1.0, 1.0, 0.0),
      FakePoint.new(0.0, 1.0, 0.0)
    ]
    bounds = FakeBounds.new(
      FakePoint.new(0.0, 0.0, 0.0), FakePoint.new(1.0, 1.0, 0.0)
    )
    face = FakeFace.new(801, [FakeLoop.new(loop_points)], :bounds => bounds)
    component = FakeComponent.new(
      802, [],
      :definition => FakeDefinition.new([face]),
      :transformation => [1, 0, 0, 0, 0, 1, 0, 0,
                          0, 0, 1, 0, 10, 20, 0, 1]
    )
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    json_cache = {}
    uncached_loop_encodes = 0
    singleton = class << fidelity; self; end
    singleton.class_eval do
      alias_method :canonical_json_before_loop_count, :canonical_json
    end
    singleton.send(:define_method, :canonical_json) do |value, cache = nil, write_cache = true|
      if cache.nil? && value.is_a?(Array) && !value.empty? &&
         value.first.is_a?(Array)
        uncached_loop_encodes += 1
      end
      canonical_json_before_loop_count(value, cache, write_cache)
    end

    first = fidelity.physical_evidence([component], {}, json_cache)
    assert_equal 0, uncached_loop_encodes,
                 'face loop sort must use the definition JSON cache; an uncached ' \
                 'contour encoding is thrown away and paid for again while hashing'
    second = fidelity.physical_evidence([component], {}, json_cache)
    assert_equal 0, uncached_loop_encodes
    assert_equal first[:physical_geometry_sha256], second[:physical_geometry_sha256]
    assert_equal first, fidelity.physical_evidence([component])
  ensure
    if singleton
      singleton.class_eval do
        if method_defined?(:canonical_json_before_loop_count)
          alias_method :canonical_json, :canonical_json_before_loop_count
          remove_method :canonical_json_before_loop_count
        end
      end
    end
  end

  def test_physical_evidence_serializes_each_root_payload_once
    geometry = CountingCanonicalHash.new(
      :type => 'Group',
      :children => [{ :type => 'Face', :children => [] }]
    )
    style = CountingCanonicalHash.new(
      :type => 'Group',
      :children => [{ :type => 'Face', :children => [] }]
    )
    tree = {
      :geometry_payload => geometry,
      :style_payload => style,
      :physical_entity_count => 2
    }
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity

    evidence = fidelity.physical_evidence_from_trees([tree], {})

    assert_match(/\A[0-9a-f]{64}\z/, evidence[:physical_geometry_sha256])
    assert_match(/\A[0-9a-f]{64}\z/, evidence[:physical_style_sha256])
    assert_equal 1, geometry.keys_calls,
                 'geometry must not be serialized once for sorting and again for hashing'
    assert_equal 1, style.keys_calls,
                 'style must not be serialized once for sorting and again for hashing'
  end

  def test_canonical_json_cmp_matches_joined_byte_order_including_number_prefixes
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    samples = [
      { 'n' => 1 },
      { 'n' => 1.0 },
      { 'n' => 12 },
      { 'n' => 1, 'z' => 0 },
      { 'children' => [1, 2], 'type' => 'A' },
      { 'children' => [1, 20], 'type' => 'A' },
      { :bounds => nil, :children => [{ :type => 'Face' }],
        :transformation => [1.0, 0.0], :type => 'ComponentInstance' },
      { :bounds => nil, :children => [{ :type => 'Face' }],
        :transformation => [1.0, 1.0], :type => 'ComponentInstance' }
    ]
    cache = {}
    samples.each do |left|
      samples.each do |right|
        joined = fidelity.canonical_json(left) <=> fidelity.canonical_json(right)
        streamed = fidelity.canonical_json_cmp(left, right, cache, false)
        assert_equal joined, streamed,
                     'streamed JSON order must match joined contract bytes ' \
                     "(#{left.inspect} vs #{right.inspect})"
      end
    end
  end

  def test_physical_hash_feeds_cached_definition_children_to_digest
    loop_points = [
      FakePoint.new(0.0, 0.0, 0.0),
      FakePoint.new(1.0, 0.0, 0.0),
      FakePoint.new(1.0, 1.0, 0.0),
      FakePoint.new(0.0, 1.0, 0.0)
    ]
    bounds = FakeBounds.new(
      FakePoint.new(0.0, 0.0, 0.0), FakePoint.new(1.0, 1.0, 0.0)
    )
    face = FakeFace.new(901, [FakeLoop.new(loop_points)], :bounds => bounds)
    definition = FakeDefinition.new([face])
    first = FakeComponent.new(
      902, [],
      :definition => definition,
      :transformation => [1, 0, 0, 0, 0, 1, 0, 0,
                          0, 0, 1, 0, 10, 20, 0, 1]
    )
    second = FakeComponent.new(
      903, [],
      :definition => definition,
      :transformation => [1, 0, 0, 0, 0, 1, 0, 0,
                          0, 0, 1, 0, 30, 40, 0, 1]
    )
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    definition_cache = {}
    json_cache = {}

    uncached = fidelity.physical_evidence([first])
    first_physical = fidelity.physical_evidence(
      [first], definition_cache, json_cache
    )
    assert_equal uncached, first_physical

    children_json = json_cache.values.map { |pair| pair[1] }.find do |encoded|
      encoded.is_a?(String) && encoded.start_with?('[') &&
        encoded.include?('"type":"Face"')
    end
    refute_nil children_json,
               'definition capture must intern the shared children JSON'
    refute_operator children_json.length, :<, 32

    updates = []
    original = Digest::SHA256.instance_method(:update)
    Digest::SHA256.send(:define_method, :update) do |data|
      updates << data
      original.bind(self).call(data)
    end

    second_physical = fidelity.physical_evidence(
      [second], definition_cache, json_cache
    )
    cached_updates = updates.dup

    assert cached_updates.any? { |chunk| chunk.equal?(children_json) },
           'SHA-256 must consume the interned definition children JSON ' \
           'directly; joining it into a new parent string recopies every ' \
           'repeated glyph solid'
    refute cached_updates.any? { |chunk|
      chunk.is_a?(String) && chunk.object_id != children_json.object_id &&
        chunk.include?(children_json) && chunk.include?('ComponentInstance')
    }, 'instance/group encodings must not recopy cached glyph JSON'
    assert_equal fidelity.physical_evidence([second]), second_physical
  ensure
    if original
      Digest::SHA256.send(:define_method, :update) do |data|
        original.bind(self).call(data)
      end
    end
  end

  def test_definition_capture_reuses_canonical_child_fragments
    children = 24.times.map do |index|
      FakeEntity.new(500 + index, 'Edge')
    end
    definition = FakeDefinition.new(children)
    component = FakeComponent.new(
      600, [], :definition => definition,
      :transformation => [1, 0, 0, 0, 0, 1, 0, 0,
                          0, 0, 1, 0, 10, 20, 0, 1]
    )
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    singleton = class << fidelity; self; end
    canonical_value_calls = 0
    singleton.class_eval do
      alias_method :canonical_value_before_fragment_count,
                   :canonical_value
    end
    singleton.send(:define_method, :canonical_value) do |value|
      canonical_value_calls += 1
      canonical_value_before_fragment_count(value)
    end

    fidelity.physical_evidence([component], {}, {})

    assert_equal 0, canonical_value_calls,
                 'cached definition capture must never re-canonicalize a ' \
                 'complete child payload graph'
  ensure
    if singleton
      singleton.class_eval do
        if method_defined?(:canonical_value_before_fragment_count)
          alias_method :canonical_value,
                       :canonical_value_before_fragment_count
          remove_method :canonical_value_before_fragment_count
        end
      end
    end
  end

  def test_import_cache_reuses_identical_component_instance_style
    definition = FakeDefinition.new([
      FakeEntity.new(139, 'Edge')
    ])
    first = CountingStyleComponent.new(140, [], :definition => definition)
    second = CountingStyleComponent.new(141, [], :definition => definition)
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    definition_cache = {}
    canonical_cache = {}
    verified_style_keys = { definition.object_id => true }

    fidelity.physical_evidence(
      [first], definition_cache, canonical_cache, verified_style_keys
    )
    cached_second = fidelity.physical_evidence(
      [second], definition_cache, canonical_cache, verified_style_keys
    )

    assert_operator first.style_calls, :>, 0
    assert_equal 0, second.style_calls
    assert_equal fidelity.physical_evidence([second]), cached_second
  end

  def test_import_cache_does_not_assume_generic_component_instance_style
    definition = FakeDefinition.new([
      FakeEntity.new(142, 'Edge')
    ])
    first = CountingStyleComponent.new(143, [], :definition => definition)
    second = CountingStyleComponent.new(144, [], :definition => definition)
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    definition_cache = {}
    canonical_cache = {}

    fidelity.physical_evidence([first], definition_cache, canonical_cache)
    cached_second = fidelity.physical_evidence(
      [second], definition_cache, canonical_cache
    )
    cached_style_calls = second.style_calls

    assert_operator first.style_calls, :>, 0
    assert_operator cached_style_calls, :>, 0
    assert_equal fidelity.physical_evidence([second]), cached_second
  end

  def test_snapshot_reads_each_entity_bounds_once
    bounds = FakeBounds.new(
      FakePoint.new(1, 2, 3), FakePoint.new(4, 5, 6)
    )
    entity = CountingBoundsEntity.new(32, 'Face', :bounds => bounds)

    row = SketchupHostEvidence.snapshot_entities([entity]).first

    assert_equal({
      'min' => [1.0, 2.0, 3.0],
      'max' => [4.0, 5.0, 6.0]
    }, row['bounds'])
    assert_equal 1, entity.bounds_calls,
                 'physical evidence and manifest must share one bounds read'
  end

  def test_compact_snapshot_partitions_raw_geometry_under_claim_roots
    dictionary = 'BC_PDF_Importer'
    claim = FakeGroup.new(
      42, [FakeEntity.new(43, 'Face')],
      :attributes => {
        [dictionary, 'source_span_id'] => 'text_span:1:0',
        [dictionary, 'source_kind'] => 'text_span',
        [dictionary, 'representation'] => 'text3d',
        [dictionary, 'renderer'] => 'svg_source_3d_text',
        [dictionary, 'source_claim_root'] => true
      }
    )
    page = FakeGroup.new(40, [FakeEntity.new(41, 'Edge'), claim])

    manifest = SketchupHostEvidence.snapshot_entities(
      [page], :compact => true
    )

    assert_equal [40, 42],
                 SketchupHostEvidence.manifest_entity_ids(manifest).sort
    assert_equal [42], manifest.first['children'].map { |row| row['entity_id'] }
    assert_empty manifest.first['children'].first['children']
    assert_equal 2,
                 manifest.first['geometry_evidence']['physical_entity_count']
    assert_equal 2,
                 manifest.first['children'].first['geometry_evidence'][
                   'physical_entity_count'
                 ]
    assert_equal({
      'root_type' => 'Group',
      'direct_child_types' => ['Face'],
      'descendant_type_counts' => { 'Face' => 1 },
      'descendant_entity_count' => 1,
      'live_entity_count' => 2
    }, manifest.first['children'].first['geometry_evidence']['topology'])
    refute manifest.first['geometry_evidence'].key?('payload')
  end

  def test_compact_snapshot_reads_persisted_contour_and_filled_face_style
    material = Struct.new(:name, :color, :alpha).new('PDF Text Ink', nil, 1.0)
    root = FakeStyledGroup.new(
      150,
      [
        FakeStyledEntity.new(151, 'Face'),
        FakeStyledEntity.new(152, 'Edge', :hidden => true),
        FakeStyledEntity.new(153, 'Edge', :hidden => true)
      ],
      :material => material,
      :attributes => {
        ['BC_PDF_Importer', 'source_span_id'] => 'text_span:1:0',
        ['BC_PDF_Importer', 'source_kind'] => 'text_span',
        ['BC_PDF_Importer', 'source_claim_root'] => true,
        ['BC_PDF_Importer', 'representation'] => 'text3d',
        ['BC_PDF_Importer', 'renderer'] => 'svg_source_3d_text',
        ['BC_PDF_Importer', 'contour_edge_policy'] => 'persisted_hidden',
        ['BC_PDF_Importer', 'contour_edges_hidden_verified'] => true,
        ['BC_PDF_Importer', 'fixed_frame_style_policy'] =>
          'source_outline_filled_faces_with_hidden_contour_edges'
      }
    )

    row = SketchupHostEvidence.snapshot_entities(
      [root], :compact => true
    ).first
    identity = row['representation_evidence']
    readback = row['style_evidence']['visual_readback']

    assert_equal 'persisted_hidden', identity['contour_edge_policy']
    assert_equal true, identity['contour_edges_hidden_verified']
    assert_equal 2, readback['edge_count']
    assert_equal 2, readback['hidden_edge_count']
    assert_equal 0, readback['visible_edge_count']
    assert_equal true, readback['all_contour_edges_hidden']
    assert_equal 1, readback['face_count']
    assert_equal 1, readback['visible_face_count']
    assert_equal 1, readback['materialized_visible_face_count']
  end

  def test_compact_snapshot_keeps_native_face_and_edge_claim_roots_expanded
    dictionary = 'BC_PDF_Importer'
    attributes = {
      [dictionary, 'source_span_id'] => 'text_span:1:0',
      [dictionary, 'source_kind'] => 'text_span',
      [dictionary, 'representation'] => 'text3d',
      [dictionary, 'renderer'] => 'sketchup_native_3d_text',
      [dictionary, 'source_claim_root'] => true
    }
    bounds = FakeBounds.new(
      FakePoint.new(0, 0, 0), FakePoint.new(1, 1, 0.1)
    )
    face = FakeEntity.new(
      44, 'Face', :attributes => attributes.dup, :bounds => bounds
    )
    edge = FakeEntity.new(
      45, 'Edge', :attributes => attributes.dup, :bounds => bounds
    )

    manifest = SketchupHostEvidence.snapshot_entities(
      [face, edge], :compact => true
    )

    assert_equal [44, 45], manifest.map { |row| row['entity_id'] }
    manifest.each do |row|
      refute_equal 'bcs.host_physical_partition/1.0',
                   row['geometry_evidence']['schema']
      assert row['geometry_evidence']['payload'].is_a?(Array)
      assert row['style_evidence']['payload'].is_a?(Array)
    end
  end

  def test_nested_item_raster_claim_survives_compact_snapshot_and_binding
    dictionary = 'BC_PDF_Importer'
    sha256 = 'a' * 64
    source_sha256 = 'b' * 64
    image = FakeImage.new(52, :attributes => {
      [dictionary, 'source_claim_root'] => true,
      [dictionary, 'source_span_id'] => 'text_span:1:0',
      [dictionary, 'source_kind'] => 'text_span',
      [dictionary, 'representation'] => 'raster',
      [dictionary, 'renderer'] => 'pdftocairo_transparent_page_crop',
      [dictionary, 'raster_page_number'] => 1,
      [dictionary, 'raster_pixel_width'] => 120,
      [dictionary, 'raster_pixel_height'] => 40,
      [dictionary, 'raster_content_sha256'] => sha256,
      [dictionary, 'raster_content_bytes'] => 4800,
      [dictionary, 'raster_source_pdf_sha256'] => source_sha256,
      [dictionary, 'raster_alpha_verified'] => true,
      [dictionary, 'raster_transparent_background_verified'] => true,
      [dictionary, 'raster_visible_pixel_verified'] => true,
      [dictionary, 'raster_page_render_once_verified'] => true,
      [dictionary, 'raster_page_render_sha256'] => sha256
    })
    page = FakeGroup.new(50, [image])
    # This fixture tests source claims; physical pixels have separate real
    # TextureWriter regressions above and are not asserted by this fake.
    manifest = SketchupHostEvidence.snapshot_entities(
      [page], :compact => true, :texture_proof => false
    )
    row = manifest.first['children'].first
    record = {
      :page => 1, :source_span_id => 'text_span:1:0',
      :requested_mode => :labels, :delivered_mode => :raster,
      :created_entity_type => 'raster_image',
      :real_raster_verified => true, :visual_fidelity_verified => true,
      :source_crop_binding_verified => true,
      :delivery_scope => :item_raster, :cleanup_outcome => :not_required,
      :artifact_evidence => {
        :source_span_id => 'text_span:1:0', :page_number => 1,
        :png_signature_verified => true, :page_binding_verified => true,
        :source_crop_binding_verified => true,
        :source_pdf_path => 'C:/fixtures/source.pdf',
        :source_pdf_sha256 => source_sha256,
        :source_pdf_binding_verified => true,
        :source_box => [10.0, 20.0, 40.0, 30.0],
        :pixel_crop => [100, 200, 120, 40],
        :pixel_width => 120, :pixel_height => 40,
        :alpha_channel_verified => true,
        :transparent_background_verified => true,
        :visible_pixel_verified => true,
        :page_render_once_verified => true,
        :page_render_content_sha256 => sha256,
        :content_sha256 => sha256, :content_byte_size => 4800
      }
    }

    assert_equal true,
                 row['representation_evidence']['source_claim_root']
    assert_equal 'raster', row['representation_evidence']['representation']
    assert_equal 'pdftocairo_transparent_page_crop',
                 row['representation_evidence']['renderer']
    assert SketchupHostEvidence.send(
      :verify_raster_artifact_binding!, record, row, 'entity_id:52', [1],
      { :normalized_input_sha256 => source_sha256 }
    )
  end

  # A whole-page terminal raster delivered inside a resumable "PDF Page N"
  # group is no longer top-level. The compact snapshot keeps a nested row
  # only for claim roots, so the page raster must carry source_claim_root
  # (main.rb import_page_as_raster now sets it) or the batch harness fails
  # with "terminal_text_delivery_records[i] identities are absent from
  # manifest" - measured on a six-page shop file whose pages 5-6 were
  # delivered as verified page rasters (2026-09-25).
  def test_nested_page_raster_claim_root_is_present_in_compact_owned_manifest
    dictionary = 'BC_PDF_Importer'
    sha256 = 'c' * 64
    build = lambda do |claim_root|
      attributes = {
        [dictionary, 'source_kind'] => 'page_raster',
        [dictionary, 'representation'] => 'raster',
        [dictionary, 'raster_page_number'] => 5,
        [dictionary, 'raster_page_rotation'] => 0,
        [dictionary, 'raster_pixel_width'] => 12600,
        [dictionary, 'raster_pixel_height'] => 9000,
        [dictionary, 'raster_content_sha256'] => sha256,
        [dictionary, 'raster_visual_pixel_sha256'] => sha256,
        [dictionary, 'raster_content_bytes'] => 4800,
        [dictionary, 'raster_source_pdf_sha256'] => sha256
      }
      attributes[[dictionary, 'source_claim_root']] = true if claim_root
      image = FakeImage.new(61, :attributes => attributes)
      page = FakeGroup.new(60, [image], :attributes => {
        ['BC_PDF_Importer_Resume', 'page_number'] => 5,
        ['BC_PDF_Importer_Resume', 'certified'] => true
      })
      [image, page]
    end

    image, page = build.call(true)
    manifest = SketchupHostEvidence.snapshot_entities([page], :compact => true, :texture_proof => false)
    owned = SketchupHostEvidence.owned_manifest([], manifest)
    identities = SketchupHostEvidence.manifest_identity_sets(owned)
    assert_includes identities['persistent_id'], image.persistent_id
    row = manifest.first['children'].first
    assert_equal 'Image', row['typename']
    assert_equal true, row['representation_evidence']['source_claim_root']
    record = {
      :page => 5, :source_page_number => 5, :requested_strategy => :auto,
      :effective_strategy => :raster, :semantic_text_evaluated => false,
      :resulting_entity_ids => ["persistent_id:#{image.persistent_id}"]
    }
    # Raises EvidenceError when the identity is missing; silent otherwise.
    SketchupHostEvidence.send(
      :verify_delivery_record!, 'terminal_text_delivery_records', 6, record,
      identities
    )

    # All Images now retain a row, including an unflagged page Image. Source
    # claim certification remains a separate gate from physical inventory.
    image, page = build.call(false)
    manifest = SketchupHostEvidence.snapshot_entities([page], :compact => true, :texture_proof => false)
    identities = SketchupHostEvidence.manifest_identity_sets(
      SketchupHostEvidence.owned_manifest([], manifest)
    )
    assert_includes identities['persistent_id'], image.persistent_id
    row = manifest.first['children'].first
    assert_equal false, row['content_evidence']['host_texture_export_verified']
    refute_equal true, row['representation_evidence']['source_claim_root']
  end

  def test_source_evidence_is_attached_to_owned_root_not_every_face
    child = FakeEntity.new(51, 'Face')
    root = FakeGroup.new(50, [child])
    evidence = {
      :schema => 'bcs.source_expected/1.0',
      :source_span_id => 'text_span:1:0',
      :representation => :text3d,
      :source_text_sha256 => 'a' * 64,
      :physical_geometry_sha256 => 'b' * 64,
      :physical_style_sha256 => 'c' * 64,
      :evidence_sha256 => 'd' * 64
    }
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity

    assert fidelity.attach_source_evidence!([root], evidence, 'fixture')

    assert_equal true,
                 root.get_attribute('BC_PDF_Importer', 'source_claim_root')
    assert_equal 'text_span:1:0',
                 root.get_attribute('BC_PDF_Importer', 'source_span_id')
    assert_nil child.get_attribute('BC_PDF_Importer', 'source_span_id')
  end

  def source_unit_claim_fixture(mode)
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    depth = mode == :text3d ? 0.1 : 0.0
    matrix = [1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1]
    bounds = FakeBounds.new(FakePoint.new(0,0,0),FakePoint.new(1,1,depth))
    children = [FakeEntity.new(52,'Edge'),FakeEntity.new(53,'Face')]
    children = [FakeGroup.new(51,children)] if mode == :glyphs
    group = FakeGroup.new(50,children,:bounds=>bounds,:transformation=>matrix)
    expected = fidelity.source_unit_expected_evidence('svg_glyph_placements:page:1',mode,
      :source_identity=>{:svg_sha256=>'a'*64,:placement_indices=>[7],
        :glyph_ids=>['glyph-0-0'],:source_extent=>[0.0,0.0,1.0,1.0]},
      :entities=>[group], :expected_width=>1.0,:expected_height=>1.0,
      :expected_depth=>depth,:expected_bounds=>{:min=>[0.0,0.0,0.0],:max=>[1.0,1.0,depth]},
      :expected_transformation=>matrix)
    fidelity.attach_source_unit_evidence!([group],expected,'source-unit-fixture')
    page = FakeGroup.new(49,[group])
    rows = SketchupHostEvidence.snapshot_entities([page],:compact=>true).first['children']
    record = { :source_unit_id=>'svg_glyph_placements:page:1',:placement_indices=>[7],
      :source_kind=>'svg_glyph_placement',:delivered_mode=>mode,
      :resulting_entity_ids=>['persistent_id:1050'],:expected_evidence=>expected }
    [record,rows]
  end

  def test_compact_source_only_claim_survives_and_verifies_each_requested_vector_mode
    [:text3d,:glyphs,:geometry].each do |mode|
      record,rows = source_unit_claim_fixture(mode)
      assert_equal [1050],rows.map { |row| row['persistent_id'] }
      assert_nil rows[0]['representation_evidence']['source_span_id']
      assert SketchupHostEvidence.send(:verify_host_representation!,
        :source_glyph_physical_deliveries,0,record,rows)
    end
  end

  def test_source_only_claim_rejects_mutated_geometry_identity_and_source_extent
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    [:geometry,:identity,:extent,:semantic,:bounds].each do |fault|
      record,rows = source_unit_claim_fixture(:geometry)
      case fault
      when :geometry
        rows[0]['geometry_evidence']['sha256'] = 'f'*64
      when :identity
        rows[0]['representation_evidence']['source_placement_indices'] = [8]
      when :semantic
        rows[0]['representation_evidence']['source_span_id'] = 'text_span:1:0'
      when :bounds
        rows[0]['bounds']['max'][0] += 0.25
      when :extent
        expected = record[:expected_evidence]
        expected[:source_identity][:source_extent] = [0,0,0,0]
        expected[:source_identity_sha256] = fidelity.canonical_sha256(expected[:source_identity])
        expected[:evidence_sha256] = fidelity.canonical_sha256(expected.reject { |key,_| key == :evidence_sha256 })
        rows[0]['representation_evidence']['source_evidence_sha256'] = expected[:evidence_sha256]
      end
      assert_raises(SketchupHostEvidence::EvidenceError,fault.to_s) do
        SketchupHostEvidence.send(:verify_host_representation!,
          :source_glyph_physical_deliveries,0,record,rows)
      end
    end
  end

  def test_snapshot_preserves_representation_identity_attributes
    entity = FakeGroup.new(20, [FakeEntity.new(21, 'Edge')],
      :attributes => {
        ['BC_PDF_Importer', 'source_span_id'] => 'text_span:1:0',
        ['BC_PDF_Importer', 'source_kind'] => 'text_span',
        ['BC_PDF_Importer', 'representation'] => 'geometry',
        ['BC_PDF_Importer', 'renderer'] => 'svg_item_flat_geometry_renderer'
      })

    row = SketchupHostEvidence.snapshot_entities([entity]).first
    assert_equal({
      'source_span_id' => 'text_span:1:0',
      'source_unit_id' => nil,
      'source_kind' => 'text_span',
      'representation' => 'geometry',
      'renderer' => 'svg_item_flat_geometry_renderer'
    }, row['representation_evidence'])
  end

  def test_duplicate_manifest_identities_fail_even_when_typenames_match
    duplicate_entity_id = [{
      'entity_id' => 10, 'persistent_id' => 1010, 'typename' => 'Group',
      'children' => [{
        'entity_id' => 10, 'persistent_id' => 1011, 'typename' => 'Group',
        'children' => []
      }]
    }]
    duplicate_persistent_id = [{
      'entity_id' => 10, 'persistent_id' => 1010, 'typename' => 'Group',
      'children' => [{
        'entity_id' => 11, 'persistent_id' => 1010, 'typename' => 'Group',
        'children' => []
      }]
    }]

    [duplicate_entity_id, duplicate_persistent_id].each do |rows|
      error = assert_raises(StandardError) do
        SketchupHostEvidence.manifest_identity_sets(rows)
      end
      assert_match(/duplicate/i, error.message)
    end
  end

  def test_delivery_ids_are_cross_checked_against_nested_manifest
    stats = ready_stats(
      :terminal_text_delivery_records => [{
        :resulting_entity_ids => [13]
      }]
    )
    assert SketchupHostEvidence.verify_delivery_evidence!(stats, manifest)
  end

  def test_tagged_entity_id_delivery_is_cross_checked_against_manifest
    stats = ready_stats(
      :terminal_text_delivery_records => [{
        :resulting_entity_ids => ['entity_id:13']
      }]
    )
    assert SketchupHostEvidence.verify_delivery_evidence!(stats, manifest)
  end

  def test_persistent_id_delivery_does_not_substitute_for_entity_id
    stats = ready_stats(
      :terminal_text_delivery_records => [{
        :resulting_entity_ids => ['persistent_id:13']
      }]
    )
    assert SketchupHostEvidence.verify_delivery_evidence!(stats, manifest)
  end

  def test_manifest_records_both_identity_namespaces_and_checks_each_claim
    rows = SketchupHostEvidence.snapshot_entities([
      FakeText.new(13, :persistent_id => 7013)
    ])
    assert_equal 13, rows[0]['entity_id']
    assert_equal 7013, rows[0]['persistent_id']
    decorate_fixture_manifest!(rows, :labels, 'text_span:1:0', 'A')

    valid = ready_stats(:terminal_text_delivery_records => [{
        :resulting_entity_ids => ['persistent_id:7013'],
        :source_span_ids => ['text_span:1:0'],
        :source_text_sha256 => Digest::SHA256.hexdigest('A'),
        :requested_mode => :labels, :delivered_mode => :labels
      }])
    valid[:text_attempts][0][:resulting_entity_ids] = ['persistent_id:7013']
    valid[:text_attempts][0][:attempt_history][0][:resulting_entity_ids] =
      ['persistent_id:7013']
    valid[:source_provenance_objects][0][:resulting_entity_ids] =
      ['persistent_id:7013']
    assert SketchupHostEvidence.verify_delivery_evidence!(
      valid,
      rows,
      :labels,
      [1]
    )
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        ready_stats(:terminal_text_delivery_records => [{
          :resulting_entity_ids => ['persistent_id:13'],
          :source_span_ids => ['text_span:1:0'],
          :source_text_sha256 => Digest::SHA256.hexdigest('A'),
          :requested_mode => :labels, :delivered_mode => :labels
        }]),
        rows,
        :labels,
        [1]
      )
    end
    assert_match(/persistent_id/, error.message)
  end

  def test_reopen_continuity_uses_persistent_id_not_changed_entity_id
    before = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(10, [
        FakeEntity.new(11, 'Face', :persistent_id => 7011)
      ], :persistent_id => 7010)
    ])
    reopened = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(90, [
        FakeEntity.new(91, 'Face', :persistent_id => 7011)
      ], :persistent_id => 7010)
    ])

    assert SketchupHostEvidence.verify_reopen_continuity!(before, reopened)
  end

  def test_host_heal_preservation_rejects_unproven_geometry_digest_drift
    before = compact_heal_manifest('a' * 64)
    healed = Marshal.load(Marshal.dump(before))
    before[0]['geometry_evidence'].delete('topology')
    healed[0]['geometry_evidence'].delete('topology')
    healed[0]['entity_id'] = 90
    healed[0]['geometry_evidence']['sha256'] = 'b' * 64

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_host_heal_preservation!(before, healed)
    end
    assert_match(/geometry/i, error.message)
  end

  def test_first_heal_only_accepts_exact_face_bounds_predicted_by_source_vertices
    bounds = FakeBounds.new(FakePoint.new(0,0,0), FakePoint.new(1,1,0))
    snapshot = lambda do |cached_max_y, middle|
      points = [[0,0,0], [1,0,0], [1,1,0], [middle,0.5,0], [0,1,0]].map { |v| FakePoint.new(*v) }
      face_bounds = FakeBounds.new(FakePoint.new(0,0,0), FakePoint.new(1,cached_max_y,0))
      face = FakeFace.new(14, [FakeLoop.new(points)], :bounds => face_bounds)
      SketchupHostEvidence.snapshot_entities([FakeGroup.new(13, [face], :bounds => bounds)], :compact => true)
    end
    source = snapshot.call(1.0014, 0.25)
    healed = snapshot.call(1, 0.25)
    raw = source.first.fetch('geometry_evidence')
    actual = healed.first.fetch('geometry_evidence')
    refute_equal raw['sha256'], actual['sha256']
    assert_equal raw.fetch('vertex_derived_face_bounds_sha256'), actual['sha256']
    assert_equal raw.fetch('boundary_sha256'), actual.fetch('boundary_sha256')
    assert SketchupHostEvidence.verify_host_heal_preservation!(source, healed)
    assert SketchupHostEvidence.verify_reopen_continuity!(healed, snapshot.call(1, 0.25))
    [snapshot.call(1.0001, 0.25), snapshot.call(1, 0.75)].each do |different|
      assert_raises(SketchupHostEvidence::EvidenceError) do
        SketchupHostEvidence.verify_host_heal_preservation!(source, different)
      end
    end
    assert_raises(SketchupHostEvidence::EvidenceError) do
      SketchupHostEvidence.verify_reopen_continuity!(source, healed)
    end
    raw.delete('sha256')
    assert_raises(SketchupHostEvidence::EvidenceError) do
      SketchupHostEvidence.verify_host_heal_preservation!(source, healed)
    end
  end

  def test_host_heal_preservation_rejects_digest_drift_even_with_equal_compact_topology
    before = compact_heal_manifest('a' * 64)
    healed = Marshal.load(Marshal.dump(before))
    healed[0]['entity_id'] = 90
    healed[0]['geometry_evidence']['sha256'] = 'b' * 64

    error = assert_raises(SketchupHostEvidence::EvidenceError) do
      SketchupHostEvidence.verify_host_heal_preservation!(before, healed)
    end
    assert_match(/geometry/, error.message)
  end

  def test_host_heal_preservation_rejects_changed_concave_face_inside_same_bounds
    bounds = FakeBounds.new(FakePoint.new(0, 0, 0), FakePoint.new(1, 1, 0))
    build = lambda do |middle|
      points = [[0,0,0], [1,0,0], [1,1,0], [middle,0.5,0], [0,1,0]].map do |point|
        FakePoint.new(*point)
      end
      face = FakeFace.new(14, [FakeLoop.new(points)], :bounds => bounds)
      SketchupHostEvidence.snapshot_entities([
        FakeGroup.new(13, [face], :bounds => bounds)
      ], :compact => true)
    end
    before, changed = build.call(0.25), build.call(0.75)
    assert_equal before.first['bounds'], changed.first['bounds']
    assert_equal before.first['geometry_evidence']['topology'], changed.first['geometry_evidence']['topology']
    refute_equal before.first['geometry_evidence']['sha256'], changed.first['geometry_evidence']['sha256']
    assert SketchupHostEvidence.verify_host_heal_preservation!(before, build.call(0.25))
    error = assert_raises(SketchupHostEvidence::EvidenceError) do
      SketchupHostEvidence.verify_host_heal_preservation!(before, changed)
    end
    assert_match(/geometry/, error.message)
  end

  def test_native_face_boundary_preserves_adjacency_with_cyclic_and_direction_normalization
    points = [[0,0,0], [2,0,0], [2,2,0], [1,0.5,0], [0,2,0]].map do |point|
      FakePoint.new(*point)
    end
    snapshot = lambda do |order|
      face = FakeFace.new(14, [FakeLoop.new(order.map { |i| points[i] })])
      SketchupHostEvidence.snapshot_entities([FakeGroup.new(13, [face])], :compact => true)
    end
    before = snapshot.call([0,1,2,3,4])
    changed = snapshot.call([0,1,3,2,4])
    # The former coordinate-set digest cannot see changed adjacency.
    assert_equal before.first['geometry_evidence']['sha256'], changed.first['geometry_evidence']['sha256']
    refute_equal before.first['geometry_evidence']['boundary_sha256'], changed.first['geometry_evidence']['boundary_sha256']
    [:verify_host_heal_preservation!, :verify_reopen_continuity!].each do |method|
      error = assert_raises(SketchupHostEvidence::EvidenceError) do
        SketchupHostEvidence.send(method, before, changed)
      end
      assert_match(/geometry/, error.message)
      assert SketchupHostEvidence.send(method, before, snapshot.call([2,3,4,0,1]))
      assert SketchupHostEvidence.send(method, before, snapshot.call([4,3,2,1,0]))
    end
  end

  def test_host_heal_preservation_rejects_compact_topology_change
    before = compact_heal_manifest('a' * 64)
    healed = Marshal.load(Marshal.dump(before))
    geometry = healed[0]['geometry_evidence']
    geometry['sha256'] = 'b' * 64
    geometry['topology']['direct_child_types'] = ['Edge']
    geometry['topology']['descendant_type_counts'].delete('ComponentInstance')
    geometry['topology']['descendant_type_counts']['Edge'] = 1

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_host_heal_preservation!(before, healed)
    end
    assert_match(/geometry|topology/i, error.message)
  end

  def test_reopen_continuity_remains_strict_after_compact_host_heal
    stabilized = compact_heal_manifest('b' * 64)
    reopened = Marshal.load(Marshal.dump(stabilized))
    reopened[0]['entity_id'] = 90
    reopened[0]['geometry_evidence']['sha256'] = 'c' * 64

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_reopen_continuity!(stabilized, reopened)
    end
    assert_match(/geometry/i, error.message)
  end

  def test_export_only_report_rejects_ready_false_even_when_checks_are_true
    Dir.mktmpdir('su-export-report-binding') do |dir|
      pdf = File.join(dir, 'source.pdf')
      File.binwrite(pdf, "%PDF-1.4\n%%EOF\n")
      source = File.join(dir, 'production.json')
      destination = File.join(dir, 'copy.json')
      report = bound_report(pdf)
      report['extra']['representation_fidelity'] = {
        'ready' => false, 'checks' => { 'delivery' => true }, 'errors' => []
      }
      File.write(source, JSON.generate(report))

      expectations = {
        :pdf_path => pdf,
        :requested_mode => :labels,
        :schema => 'bcs.import_report/1.1',
        :worktree_version => '3.7.98',
        :loaded_version => '3.7.98',
        :host_version => '17.3.116',
        :import_session_id => 'session-1',
        :skp_export_only => true
      }

      error = assert_raises(StandardError) do
        SketchupHostEvidence.copy_verified_report!(
          source, destination, expectations
        )
      end
      assert_match(/readiness/i, error.message)
    end
  end

  def test_host_heal_preservation_rejects_visual_or_structural_drift
    before = compact_heal_manifest('a' * 64)
    healed = Marshal.load(Marshal.dump(before))
    healed[0]['bounds']['max'][0] = 2.0

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_host_heal_preservation!(before, healed)
    end
    assert_match(/bounds/i, error.message)
  end

  def test_reopen_continuity_rejects_changed_transform_for_same_persistent_id
    before = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(10, [],
                    :persistent_id => 7010,
                    :transformation => (0..15).to_a)
    ])
    reopened = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(90, [],
                    :persistent_id => 7010,
                    :transformation => (1..16).to_a)
    ])
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_reopen_continuity!(before, reopened)
    end
    assert_match(/transformation/, error.message)
  end

  def test_reopen_continuity_rejects_deleted_rows_and_changed_parentage
    saved = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(10, [
        FakeEntity.new(11, 'Edge', :persistent_id => 7011)
      ], :persistent_id => 7010)
    ])
    deleted = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(90, [
        FakeEntity.new(91, 'Edge', :persistent_id => 7011,
                       :valid => false, :deleted => true)
      ], :persistent_id => 7010)
    ])
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_reopen_continuity!(saved, deleted)
    end
    assert_match(/live|deleted|valid/i, error.message)

    reparented = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(90, [], :persistent_id => 7010),
      FakeEntity.new(91, 'Edge', :persistent_id => 7011)
    ])
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_reopen_continuity!(saved, reparented)
    end
    assert_match(/child|parent|structure/i, error.message)
  end

  def test_owned_reopen_continuity_ignores_preexisting_template_entities
    owned = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(10, [], :persistent_id => 7010)
    ])
    reopened = SketchupHostEvidence.snapshot_entities([
      FakeEntity.new(50, 'Edge', :persistent_id => 5000),
      FakeGroup.new(90, [], :persistent_id => 7010)
    ])

    assert SketchupHostEvidence.verify_owned_reopen_continuity!(
      owned, reopened
    )
  end

  def test_recursive_ownership_rejects_preexisting_nested_entities
    before = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(1, [FakeEntity.new(2, 'Edge')])
    ])
    after = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(1, [FakeEntity.new(2, 'Edge')]),
      FakeGroup.new(10, [FakeEntity.new(11, 'Face')])
    ])
    owned = SketchupHostEvidence.owned_manifest(before, after)
    assert_equal [10, 11],
                 SketchupHostEvidence.manifest_entity_ids(owned).sort
  end

  def test_physical_source_claim_roots_cannot_be_nested_under_claim_roots
    rows = Marshal.load(Marshal.dump(text3d_manifest))
    root = rows.fetch(0)
    child = root.fetch('children').fetch(0)
    root['representation_evidence']['source_claim_root'] = true
    child['representation_evidence'] = {
      'source_claim_root' => true,
      'source_span_id' => 'text_span:1:1',
      'source_kind' => 'text_span',
      'representation' => 'text3d',
      'renderer' => 'svg_source_3d_text'
    }
    gates_only = {
      :representation_fidelity => { :ready => true },
      :import_contract_ready => { :ready => true }
    }

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(gates_only, rows)
    end
    assert_match(/nested|ancestor|claim root/i, error.message)
  end

  def test_missing_ledger_is_not_coerced_to_empty
    stats = ready_stats
    stats.delete(:text_source_span_ids)
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(stats, label_manifest, :labels, [1])
    end
    assert_match(/text_source_span_ids.*missing/, error.message)
  end

  def test_empty_text_ledger_requires_decoded_stream_no_text_proof
    immutable_sha = 'a' * 64
    rendered_sha = 'b' * 64
    stats = ready_stats(
      :text_source_span_ids => [],
      :text_attempts => [],
      :source_provenance_objects => [],
      :empty_page_source_inspections => [],
      :source_input_sha256 => immutable_sha,
      :normalized_input_sha256 => rendered_sha
    )
    error = assert_raises(StandardError) do
        SketchupHostEvidence.verify_delivery_evidence!(stats, label_manifest, :labels, [1])
    end
    assert_match(/decoded-stream no-text proof/, error.message)

    stats[:empty_page_source_inspections] = [{
      :page => 1,
      :source_page_number => 1,
      :canonical_text_item_count => 0,
      :immutable_pdf_sha256 => immutable_sha,
      :rendered_pdf_sha256 => rendered_sha,
      :semantic_text_extraction_complete => true,
      :decoded_stream_text_operators => false,
      :decoded_form_stream_text_operators => false
    }]
    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, label_manifest, :labels, [1]
    )

    terminal_schema = Marshal.load(Marshal.dump(stats))
    terminal_schema[:immutable_pdf_sha256] =
      terminal_schema.delete(:source_input_sha256)
    terminal_schema[:normalized_pdf_sha256] =
      terminal_schema.delete(:normalized_input_sha256)
    assert SketchupHostEvidence.verify_delivery_evidence!(
      terminal_schema, label_manifest, :labels, [1]
    )

    conflicting_schema = Marshal.load(Marshal.dump(stats))
    conflicting_schema[:immutable_pdf_sha256] = 'c' * 64
    conflicting_schema[:normalized_pdf_sha256] = 'd' * 64
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        conflicting_schema, label_manifest, :labels, [1]
      )
    end
    assert_match(/source|sha|conflict/i, error.message)

    mutations = {
      :source_page_number => 2,
      :canonical_text_item_count => 1,
      :immutable_pdf_sha256 => 'c' * 64,
      :rendered_pdf_sha256 => 'd' * 64
    }
    mutations.each do |field, value|
      invalid = Marshal.load(Marshal.dump(stats))
      invalid[:empty_page_source_inspections][0][field] = value
      error = assert_raises(StandardError, "#{field} must be source-bound") do
        SketchupHostEvidence.verify_delivery_evidence!(
          invalid, label_manifest, :labels, [1]
        )
      end
      assert_match(/empty|source|page|canonical|sha/i, error.message)
    end
  end

  def test_source_span_attempt_and_delivery_sets_must_be_equal
    stats = ready_stats(
      :text_source_span_ids => ['text_span:1:0', 'text_span:1:1'],
      :text_attempts => [{
        :source_span_id => 'text_span:1:0',
        :requested_mode => :labels,
        :resulting_entity_ids => ['entity_id:13']
      }],
      :source_provenance_objects => [{
        :span_id => 'text_span:1:0',
        :resulting_entity_ids => ['entity_id:13']
      }]
    )
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(stats, label_manifest, :labels, [1])
    end
    assert_match(/source.*set mismatch/, error.message)
  end

  def test_geometry_and_glyph_ledgers_reject_count_only_plural_source_span_ids
    [:geometry, :glyphs].each do |mode|
      stats = ready_stats(
        :requested_text_mode => mode,
        :text_source_span_ids => ['text_span:1:0', 'text_span:1:1'],
        :text_attempts => [{
          :page => 1,
          :source_span_ids => ['text_span:1:0', 'text_span:1:1'],
          :requested_mode => mode, :delivered_mode => mode,
          :resulting_entity_ids => ['entity_id:13'],
          :visual_fidelity_verified => true,
          :attempt_history => [{
            :mode => mode, :outcome => :complete,
            :resulting_entity_ids => ['entity_id:13'],
            :visual_fidelity_verified => true,
            :cleanup_outcome => :not_required
          }]
        }],
        :source_provenance_objects => [],
        :page_text_delivery_records => [{
          :page => 1,
          :source_span_ids => ['text_span:1:0', 'text_span:1:1'],
          :requested_mode => mode, :delivered_mode => mode,
          :created_entity_type => mode == :geometry ?
            'page_path_geometry' : 'glyph_outline',
          :visual_fidelity_verified => true,
          :resulting_entity_ids => ['entity_id:13']
        }]
      )

      error = assert_raises(StandardError) do
        SketchupHostEvidence.verify_delivery_evidence!(
          stats, mode == :geometry ? geometry_manifest : glyph_manifest,
          mode, [1]
        )
      end
      assert_match(/independently owned source item|one.*source/i, error.message)
    end
  end

  def test_strict_evidence_rejects_self_declared_geometry_for_labels_job
    stats = strict_page_mode_stats(:labels, :geometry, 1)

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, label_manifest, :labels, [1]
      )
    end
    assert_match(/requested.*mode/i, error.message)
  end

  def test_strict_evidence_rejects_span_evidence_outside_selected_pages
    stats = strict_page_mode_stats(:labels, :labels, 2)

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, label_manifest, :labels, [1]
      )
    end
    assert_match(/selected page/i, error.message)
  end

  def test_strict_page_identities_reject_lossy_numeric_coercion
    stats = strict_page_mode_stats(:labels, :labels, 1)
    stats[:text_attempts][0][:page] = 1.5
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, label_manifest, :labels, [1]
      )
    end
    assert_match(/page/i, error.message)

    stats = strict_page_mode_stats(:labels, :labels, 1)
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, label_manifest, :labels, [1.5]
      )
    end
    assert_match(/page/i, error.message)

    stats = strict_item_fallback_stats
    proof = stats[:text_attempts][0][:attempt_history][0][:transition_proof]
    proof[:page_number] = 1.5
    stats[:fallback_transitions] = [proof.dup]
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, text3d_manifest, :labels, [1]
      )
    end
    assert_match(/proof|page|transition/i, error.message)
  end

  def test_nonraster_delivery_must_match_actual_host_representation
    labels = strict_page_mode_stats(:labels, :labels, 1)
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        labels, geometry_manifest, :labels, [1]
      )
    end
    assert_match(/Labels|Text|representation|typename/i, error.message)

    text3d = strict_text3d_stats
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        text3d, geometry_manifest, :text3d, [1]
      )
    end
    assert_match(/3D|representation|depth|identity/i, error.message)

    geometry = strict_page_mode_stats(:geometry, :geometry, 1)
    glyphs = strict_page_mode_stats(:glyphs, :glyphs, 1)
    assert SketchupHostEvidence.verify_delivery_evidence!(
      geometry, geometry_manifest, :geometry, [1]
    )
    assert SketchupHostEvidence.verify_delivery_evidence!(
      glyphs, glyph_manifest, :glyphs, [1]
    )
    assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        geometry, glyph_manifest, :geometry, [1]
      )
    end
    assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        glyphs, geometry_manifest, :glyphs, [1]
      )
    end
  end

  def test_label_delivery_is_bound_to_the_saved_text_content
    stats = ready_stats
    stats[:text_attempts][0][:source_text_sha256] =
      Digest::SHA256.hexdigest('A')
    wrong = Marshal.load(Marshal.dump(label_manifest))
    wrong[0]['content_evidence']['text'] = 'B'

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, wrong, :labels, [1]
      )
    end
    assert_match(/content|digest|text/i, error.message)
  end

  def test_duplicate_source_identity_inside_one_delivery_record_fails
    stats = strict_page_mode_stats(:geometry, :geometry, 1)
    stats[:text_attempts][0][:source_span_ids] = [
      'text_span:1:0', 'text_span:1:0'
    ]

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, geometry_manifest, :geometry, [1]
      )
    end
    assert_match(/duplicate|source span/i, error.message)
  end

  def test_two_item_sources_cannot_claim_the_same_host_entity
    first = 'text_span:1:0'
    second = 'text_span:1:1'
    entity_id = 'entity_id:13'
    completed = lambda do |source_id|
      {
        :source_span_id => source_id, :page => 1,
        :source_text_sha256 => Digest::SHA256.hexdigest('A'),
        :requested_mode => :labels, :delivered_mode => :labels,
        :resulting_entity_ids => [entity_id],
        :visual_fidelity_verified => true,
        :attempt_history => [{
          :mode => :labels, :outcome => :complete,
          :resulting_entity_ids => [entity_id],
          :visual_fidelity_verified => true,
          :cleanup_outcome => :not_required
        }]
      }
    end
    stats = ready_stats(
      :text_source_span_ids => [first, second],
      :text_attempts => [completed.call(first), completed.call(second)],
      :source_provenance_objects => [
        { :span_id => first, :page => 1,
          :resulting_entity_ids => [entity_id] },
        { :span_id => second, :page => 1,
          :resulting_entity_ids => [entity_id] }
      ]
    )

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, label_manifest, :labels, [1]
      )
    end
    assert_match(/alias|duplicate|ownership|same host entity/i, error.message)

    stats[:text_attempts][1][:resulting_entity_ids] = ['persistent_id:1013']
    stats[:text_attempts][1][:attempt_history][0][:resulting_entity_ids] =
      ['persistent_id:1013']
    stats[:source_provenance_objects][1][:resulting_entity_ids] =
      ['persistent_id:1013']
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, label_manifest, :labels, [1]
      )
    end
    assert_match(/alias|duplicate|ownership|same host entity/i, error.message)
  end

  def test_delivery_rejects_deleted_or_invalid_nested_physical_entities
    stats = strict_page_mode_stats(:geometry, :geometry, 1)
    rows = Marshal.load(Marshal.dump(geometry_manifest))
    rows[0]['children'][0]['valid'] = false
    rows[0]['children'][0]['deleted'] = true

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, rows, :geometry, [1]
      )
    end
    assert_match(/live|deleted|physical/i, error.message)
  end

  def test_requested_raster_requires_real_image_manifest_content_binding
    sha256 = 'a' * 64
    source_sha256 = 'b' * 64
    artifact = {
      :page_number => 1, :pixel_width => 1200, :pixel_height => 1600,
      :png_signature_verified => true, :page_binding_verified => true,
      :box_binding_verified => true, :content_sha256 => sha256,
      :content_byte_size => 48_000,
      :source_pdf_sha256 => source_sha256,
      :source_pdf_binding_verified => true
    }
    record = {
      :page => 1, :source_span_ids => [], :requested_mode => :raster,
      :delivered_mode => :raster, :resulting_entity_ids => ['entity_id:13'],
      :created_entity_type => 'raster_image', :real_raster_verified => true,
      :visual_fidelity_verified => true, :cleanup_outcome => :not_required,
      :delivery_scope => :page_raster,
      :delivery_basis => :explicit_full_page_raster,
      :full_page_raster_request => true,
      :semantic_text_evaluated => false,
      :artifact_evidence => artifact
    }
    stats = ready_stats(
      :requested_text_mode => :raster, :text_source_span_ids => [],
      :text_attempts => [], :source_provenance_objects => [],
      :source_input_sha256 => source_sha256,
      :normalized_input_sha256 => source_sha256,
      :terminal_text_delivery_records => [record],
      :raster_delivery_records => [record]
    )
    group_manifest = SketchupHostEvidence.snapshot_entities([
      FakeGroup.new(13, [])
    ])

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, group_manifest, :raster, [1]
      )
    end
    assert_match(/image/i, error.message)

    image_manifest = SketchupHostEvidence.snapshot_entities([
      FakeImage.new(13, :attributes => {
        ['BC_PDF_Importer', 'raster_page_number'] => 1,
        ['BC_PDF_Importer', 'raster_pixel_width'] => 1200,
        ['BC_PDF_Importer', 'raster_pixel_height'] => 1600,
        ['BC_PDF_Importer', 'raster_content_sha256'] => sha256,
        ['BC_PDF_Importer', 'raster_content_bytes'] => 48_000,
        ['BC_PDF_Importer', 'raster_source_pdf_sha256'] => source_sha256
      })
    ], :texture_proof => false)
    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, image_manifest, :raster, [1]
    )

    false_zero_text_claim = Marshal.load(Marshal.dump(stats))
    false_zero_text_claim[:terminal_text_delivery_records][0].merge!(
      :delivery_basis => :verified_zero_canonical_text,
      :full_page_raster_request => false,
      :semantic_text_evaluated => true,
      :no_semantic_text => true,
      :canonical_text_item_count => 0
    )
    false_zero_text_claim[:raster_delivery_records][0] =
      Marshal.load(Marshal.dump(
        false_zero_text_claim[:terminal_text_delivery_records][0]
      ))
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        false_zero_text_claim, image_manifest, :raster, [1]
      )
    end
    assert_match(/zero|semantic|source|inspection|basis/i, error.message)

    terminal_schema = Marshal.load(Marshal.dump(stats))
    terminal_schema[:immutable_pdf_sha256] =
      terminal_schema.delete(:source_input_sha256)
    terminal_schema[:normalized_pdf_sha256] =
      terminal_schema.delete(:normalized_input_sha256)
    assert SketchupHostEvidence.verify_delivery_evidence!(
      terminal_schema, image_manifest, :raster, [1]
    )

    artifact[:source_pdf_sha256] = 'c' * 64
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, image_manifest, :raster, [1]
      )
    end
    assert_match(/source|sha|raster/i, error.message)
    artifact[:source_pdf_sha256] = source_sha256

    record[:page] = 1.5
    artifact[:page_number] = 1.5
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, image_manifest, :raster, [1]
      )
    end
    assert_match(/page|integer/i, error.message)

    record[:page] = 1
    artifact[:page_number] = 1
    string_dimensions = Marshal.load(Marshal.dump(image_manifest))
    string_dimensions[0]['content_evidence']['display_width'] = '8.5'
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, string_dimensions, :raster, [1]
      )
    end
    assert_match(/content|display|raster/i, error.message)
  end

  def test_requested_raster_accepts_exact_item_crops_without_fallback_relabeling
    stats, image_manifest = strict_requested_item_raster_fixture

    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, image_manifest, :raster, [1]
    )

    error = assert_raises(SketchupHostEvidence::EvidenceError) do
      SketchupHostEvidence.verify_delivery_evidence!(stats, image_manifest, :raster, [1], true)
    end
    assert_match(/display-placement ledger is missing/, error.message)

    fallback = Marshal.load(Marshal.dump(stats))
    fallback[:raster_fallback_used] = true
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        fallback, image_manifest, :raster, [1]
      )
    end
    assert_match(/fallback|Raster/i, error.message)

    wrong_source = Marshal.load(Marshal.dump(stats))
    artifact = wrong_source[:text_attempts][0][:artifact_evidence]
    artifact[:source_pdf_sha256] = 'c' * 64
    wrong_source[:text_attempts][0][:attempt_history][0][
      :artifact_evidence
    ] = artifact
    wrong_source[:terminal_text_delivery_records][0][
      :artifact_evidence
    ] = artifact
    wrong_source[:raster_delivery_records][0][:artifact_evidence] = artifact
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        wrong_source, image_manifest, :raster, [1]
      )
    end
    assert_match(/source|sha|PDF|raster/i, error.message)

    opaque = Marshal.load(Marshal.dump(stats))
    opaque_artifact = opaque[:text_attempts][0][:artifact_evidence]
    opaque_artifact[:transparent_background_verified] = false
    opaque[:text_attempts][0][:attempt_history][0][:artifact_evidence] =
      opaque_artifact
    opaque[:terminal_text_delivery_records][0][:artifact_evidence] =
      opaque_artifact
    opaque[:raster_delivery_records][0][:artifact_evidence] = opaque_artifact
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        opaque, image_manifest, :raster, [1]
      )
    end
    assert_match(/alpha|transparent|raster/i, error.message)
  end

  def test_terminal_item_raster_accepts_only_a_complete_finite_fallback_chain
    stats, image_manifest = strict_terminal_item_raster_fallback_fixture

    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, image_manifest, :labels, [1]
    )

    missing_transition = Marshal.load(Marshal.dump(stats))
    missing_transition[:fallback_transitions].pop
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        missing_transition, image_manifest, :labels, [1]
      )
    end
    assert_match(/fallback|transition|ledger/i, error.message)

    direct_stats, direct_manifest = strict_requested_item_raster_fixture
    direct_stats[:terminal_text_delivery_records][0][:explicit_request] = false
    direct_stats[:raster_delivery_records][0][:explicit_request] = false
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        direct_stats, direct_manifest, :raster, [1]
      )
    end
    assert_match(/explicit|fallback|Raster/i, error.message)
  end

  def test_requested_text_rebinds_capability_proof_and_global_ledger_to_source
    stats = strict_flat_text_to_text3d_stats
    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, text3d_manifest, :text, [1]
    )

    serialized_float_noise = Marshal.load(Marshal.dump(stats))
    noisy_bbox = serialized_float_noise[:text_attempts][0][:source_bbox_pdf].dup
    noisy_bbox[2] += 5.0e-7
    serialized_float_noise[:text_attempts][0][:source_bbox_pdf] = noisy_bbox
    assert SketchupHostEvidence.verify_delivery_evidence!(
      serialized_float_noise, text3d_manifest, :text, [1]
    ), 'sub-micro-point serialization noise must not invalidate an exact source binding'
    qa_fidelity = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'serialized-float-noise.pdf', { :text_mode => :text, :pages => [1] },
      serialized_float_noise
    )[:extra][:representation_fidelity]
    assert_equal true, qa_fidelity[:ready], qa_fidelity[:errors].join(', ')

    geometric_mismatch = Marshal.load(Marshal.dump(stats))
    mismatched_bbox = geometric_mismatch[:text_attempts][0][:source_bbox_pdf].dup
    mismatched_bbox[2] += 1.0e-3
    geometric_mismatch[:text_attempts][0][:source_bbox_pdf] = mismatched_bbox
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        geometric_mismatch, text3d_manifest, :text, [1]
      )
    end
    assert_match(/source|bbox|Text|capability|transition/i, error.message)

    source_mismatch = Marshal.load(Marshal.dump(stats))
    local = source_mismatch[:text_attempts][0][:attempt_history][0][
      :transition_proof
    ]
    local[:evidence][:source_text_sha256] = 'c' * 64
    unsigned = local[:evidence].dup
    unsigned.delete(:evidence_sha256)
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    local[:evidence][:evidence_sha256] = fidelity.canonical_sha256(unsigned)
    source_mismatch[:fallback_transitions] = [Marshal.load(Marshal.dump(local))]
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        source_mismatch, text3d_manifest, :text, [1]
      )
    end
    assert_match(/source|Text|capability|transition/i, error.message)

    ledger_mismatch = Marshal.load(Marshal.dump(stats))
    global = ledger_mismatch[:fallback_transitions][0]
    global[:evidence][:source_text_sha256] = 'd' * 64
    unsigned = global[:evidence].dup
    unsigned.delete(:evidence_sha256)
    global[:evidence][:evidence_sha256] = fidelity.canonical_sha256(unsigned)
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        ledger_mismatch, text3d_manifest, :text, [1]
      )
    end
    assert_match(/ledger|transition|source/i, error.message)
  end

  def test_empty_semantic_page_raster_requires_affirmative_source_bound_fallback
    stats, image_manifest = strict_empty_page_raster_fixture
    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, image_manifest, :text3d, [1]
    )

    mutations = {
      :affirmative_impossibility => false,
      :reason_code => :helper_failed,
      :canonical_text_item_count => 1,
      :source_page_number => 2,
      :immutable_pdf_sha256 => 'c' * 64,
      :rendered_pdf_sha256 => 'd' * 64,
      :embedded_image_placed_count => 1
    }
    mutations.each do |field, value|
      invalid = Marshal.load(Marshal.dump(stats))
      invalid[:page_representation_fallbacks][0][field] = value
      error = assert_raises(StandardError, "#{field} must be enforced") do
        SketchupHostEvidence.verify_delivery_evidence!(
          invalid, image_manifest, :text3d, [1]
        )
      end
      assert_match(/fallback|source|page|raster|impossib/i, error.message)
    end

    invalid = Marshal.load(Marshal.dump(stats))
    invalid[:page_representation_fallbacks][0][:source_summary][
      :source_glyph_placements
    ] = 1
    assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        invalid, image_manifest, :text3d, [1]
      )
    end

    missing = Marshal.load(Marshal.dump(stats))
    missing[:page_representation_fallbacks] = []
    assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        missing, image_manifest, :text3d, [1]
      )
    end
  end

  def test_inline_image_page_raster_passes_the_complete_strict_host_contract
    stats, image_manifest = strict_inline_page_raster_fixture
    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, image_manifest, :labels, [1]
    )

    invalid = Marshal.load(Marshal.dump(stats))
    invalid[:inline_image_page_raster_fallbacks][0][
      :inline_image_instance_count
    ] = 0
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        invalid, image_manifest, :labels, [1]
      )
    end
    assert_match(/inline|image|fallback|raster/i, error.message)
  end

  def test_mixed_inline_and_verified_empty_pages_use_exact_coverage_union
    stats, image_manifest = strict_inline_page_raster_fixture
    stats[:selected_pages] = [1, 2]
    source_sha = stats[:source_input_sha256]
    stats[:empty_page_source_inspections] = [{
      :page => 2, :source_page_number => 2,
      :canonical_text_item_count => 0,
      :immutable_pdf_sha256 => source_sha,
      :rendered_pdf_sha256 => source_sha,
      :semantic_text_extraction_complete => true,
      :decoded_stream_text_operators => false,
      :decoded_form_stream_text_operators => false
    }]
    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, image_manifest, :labels, [1, 2]
    )

    missing_inline = Marshal.load(Marshal.dump(stats))
    missing_inline[:inline_image_page_raster_fallbacks] = []
    assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        missing_inline, image_manifest, :labels, [1, 2]
      )
    end
  end

  def test_fallback_requires_adjacent_item_bound_proof_and_owned_cleanup
    mutations = [
      proc do |proof|
        proof[:to_mode] = :geometry
      end,
      proc do |proof|
        proof[:source_span_id] = 'text_span:1:99'
      end,
      proc do |proof|
        proof[:created_entity_ids] = ['entity_id:99']
        proof[:cleaned_entity_ids] = []
        proof[:cleanup_outcome] = :verified
      end
    ]
    mutations.each do |mutate|
      stats = strict_item_fallback_stats
      proof = stats[:text_attempts][0][:attempt_history][0][:transition_proof]
      mutate.call(proof)
      stats[:fallback_transitions] = [proof.dup]

      error = assert_raises(StandardError) do
        SketchupHostEvidence.verify_delivery_evidence!(
          stats, text3d_manifest, :labels, [1]
        )
      end
      assert_match(/fallback|transition|source item/i, error.message)
    end
  end

  def test_general_labels_verifier_binds_reason_subtype_and_full_global_payload
    stats = strict_item_fallback_stats
    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, text3d_manifest, :labels, [1]
    )
    qa = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'labels.pdf', { :text_mode => :labels }, stats
    )[:extra][:representation_fidelity]
    assert_equal true, qa[:ready], qa[:errors].join(', ')

    mismatched_reason = Marshal.load(Marshal.dump(stats))
    mismatched_reason[:text_attempts][0][:attempt_history][0][:reason] =
      'label_rotation_unsupported_by_host'
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        mismatched_reason, text3d_manifest, :labels, [1]
      )
    end
    assert_match(/reason|subtype|rotation|size/i, error.message)
    qa = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'labels.pdf', { :text_mode => :labels }, mismatched_reason
    )[:extra][:representation_fidelity]
    assert_equal false, qa[:ready]
    assert qa[:errors].any? { |message|
      message =~ /transition|reason|subtype|fallback/i
    }, qa[:errors].join(', ')

    global_only = Marshal.load(Marshal.dump(stats))
    global = global_only[:fallback_transitions][0]
    global[:evidence][:source_anchor][0] += 1.0
    resign_labels_capability_proof!(global)
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        global_only, text3d_manifest, :labels, [1]
      )
    end
    assert_match(/ledger|transition|payload|attempt/i, error.message)
    qa = BlueCollarSystems::PDFVectorImporter::QAReport.build_from_stats(
      'labels.pdf', { :text_mode => :labels }, global_only
    )[:extra][:representation_fidelity]
    assert_equal false, qa[:ready]
    assert qa[:errors].any? { |message|
      message =~ /transition|ledger|fallback|digest/i
    }, qa[:errors].join(', ')
  end

  def test_report_copy_is_parsed_bound_and_atomic
    Dir.mktmpdir('su-report-binding') do |dir|
      pdf = File.join(dir, 'source.pdf')
      File.binwrite(pdf, "%PDF-1.4\n%%EOF\n")
      source = File.join(dir, 'production.json')
      destination = File.join(dir, 'evidence', 'import_report.json')
      report = bound_report(pdf)
      File.write(source, JSON.generate(report))

      copied = SketchupHostEvidence.copy_verified_report!(
        source,
        destination,
        :pdf_path => pdf,
        :requested_mode => :labels,
        :schema => 'bcs.import_report/1.1',
        :worktree_version => '3.7.98',
        :loaded_version => '3.7.98',
        :host_version => '17.3.116',
        :import_session_id => 'session-1'
      )
      assert_equal destination, copied
      assert_equal File.binread(source), File.binread(destination)
    end
  end

  def test_stale_corrupt_and_concurrently_replaced_reports_fail_closed
    Dir.mktmpdir('su-report-binding') do |dir|
      pdf = File.join(dir, 'source.pdf')
      File.binwrite(pdf, "%PDF-1.4\n%%EOF\n")
      source = File.join(dir, 'production.json')
      destination = File.join(dir, 'copy.json')
      expectations = {
        :pdf_path => pdf,
        :requested_mode => :labels,
        :schema => 'bcs.import_report/1.1',
        :worktree_version => '3.7.98',
        :loaded_version => '3.7.98',
        :host_version => '17.3.116',
        :import_session_id => 'session-1'
      }

      stale = bound_report(pdf)
      stale['extra']['import_session_id'] = 'old-session'
      stale['extra']['source_provenance']['import_session_id'] = 'old-session'
      File.write(source, JSON.generate(stale))
      assert_raises(StandardError) do
        SketchupHostEvidence.copy_verified_report!(source, destination, expectations)
      end

      File.write(source, '{broken')
      assert_raises(StandardError) do
        SketchupHostEvidence.copy_verified_report!(source, destination, expectations)
      end

      File.write(source, JSON.generate(bound_report(pdf)))
      assert_raises(StandardError) do
        SketchupHostEvidence.copy_verified_report!(source, destination, expectations) do
          File.write(source, JSON.generate(bound_report(pdf).merge('schema' => 'replaced')))
        end
      end
    end
  end

  def test_every_delivery_collection_is_cross_checked
    [
      :text_attempts,
      :page_text_delivery_records,
      :terminal_text_delivery_records,
      :page_representation_fallbacks,
      :raster_delivery_records,
      :inline_image_page_raster_fallbacks,
      :source_glyph_physical_deliveries
    ].each do |collection|
      stats = ready_stats(collection => [{
        'resulting_entity_ids' => [13]
      }])
      assert SketchupHostEvidence.verify_delivery_evidence!(stats, manifest)

      error = assert_raises(StandardError) do
        SketchupHostEvidence.verify_delivery_evidence!(
          ready_stats(collection => [{
            'resulting_entity_ids' => [999]
          }]),
          manifest
        )
      end
      assert_match(/manifest/, error.message)
    end
  end

  def test_inline_image_page_fallback_proof_is_strategy_and_lineage_bound
    lineage = {
      'original_pdf_path' => 'C:/owner.pdf',
      'original_pdf_sha256' => 'a' * 64,
      'immutable_pdf_path' => 'C:/snapshot.pdf',
      'immutable_pdf_sha256' => 'a' * 64,
      'normalized_pdf_path' => 'C:/snapshot.pdf',
      'normalized_pdf_sha256' => 'a' * 64,
      'salvage_note' => nil
    }
    artifact_sha = 'b' * 64
    record = {
      :page => 1,
      :source_page_number => 1,
      :requested_strategy => 'auto',
      :effective_strategy => 'raster',
      :semantic_text_evaluated => false,
      :inline_image_instance_count => 1,
      :source_span_ids => [],
      :requested_mode => :labels,
      :delivered_mode => :raster,
      :resulting_entity_ids => ['entity_id:13'],
      :created_entity_type => 'raster_image',
      :delivery_scope => :page_raster,
      :delivery_basis =>
        :inline_image_paint_order_requires_terminal_page_raster,
      :cleanup_outcome => :not_required,
      :explicit_request => false,
      :degraded => true,
      :real_raster_verified => true,
      :visual_fidelity_verified => true,
      :artifact_path => 'C:/already-embedded-and-deleted.png',
      :artifact_sha256 => artifact_sha,
      :artifact_evidence => {
        :png_path => 'C:/already-embedded-and-deleted.png',
        :content_sha256 => artifact_sha
      },
      :source_lineage => lineage
    }
    stats = {
      :original_pdf_path => lineage['original_pdf_path'],
      :original_pdf_sha256 => lineage['original_pdf_sha256'],
      :immutable_pdf_path => lineage['immutable_pdf_path'],
      :immutable_pdf_sha256 => lineage['immutable_pdf_sha256'],
      :normalized_pdf_path => lineage['normalized_pdf_path'],
      :normalized_pdf_sha256 => lineage['normalized_pdf_sha256'],
      :salvage_note => nil,
      :inline_images_detected => 1,
      :inline_image_page_raster_fallbacks => [record]
    }

    assert SketchupHostEvidence.send(
      :verify_inline_image_page_raster_fallbacks!, stats
    )

    invalid = Marshal.load(Marshal.dump(stats))
    invalid[:inline_image_page_raster_fallbacks][0][
      :requested_strategy
    ] = 'vector'
    error = assert_raises(StandardError) do
      SketchupHostEvidence.send(
        :verify_inline_image_page_raster_fallbacks!, invalid
      )
    end
    assert_match(/Auto|Hybrid|strategy/i, error.message)

    invalid = Marshal.load(Marshal.dump(stats))
    invalid[:inline_image_page_raster_fallbacks][0][
      :semantic_text_evaluated
    ] = true
    assert_raises(StandardError) do
      SketchupHostEvidence.send(
        :verify_inline_image_page_raster_fallbacks!, invalid
      )
    end
  end

  def test_missing_empty_nonpositive_or_unknown_delivery_ids_fail_closed
    invalid_claims = [
      {},
      { :resulting_entity_ids => [] },
      { :resulting_entity_ids => [0] },
      { :resulting_entity_ids => [-1] },
      { :resulting_entity_ids => [999] }
    ]
    invalid_claims.each do |record|
      error = assert_raises(StandardError) do
        SketchupHostEvidence.verify_delivery_evidence!(
          ready_stats(:terminal_text_delivery_records => [record]),
          manifest
        )
      end
      assert_match(/entity IDs|manifest/, error.message)
    end
  end

  def test_empty_manifest_fails_closed
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(ready_stats, [])
    end
    assert_match(/manifest/, error.message)
  end

  def test_representation_and_import_contract_gates_must_be_ready
    [:representation_fidelity, :import_contract_ready].each do |gate|
      [nil, {}, { :ready => false }, { 'ready' => false }].each do |value|
        stats = ready_stats(gate => value)
        error = assert_raises(StandardError) do
          SketchupHostEvidence.verify_delivery_evidence!(stats, manifest)
        end
        assert_match(/#{gate}/, error.message)
      end
    end
  end

  def test_not_ready_gate_reports_its_exact_diagnostic_errors
    stats = ready_stats(
      :representation_fidelity => {
        :ready => false,
        :errors => ['diagnostics_error:NoMethodError:undefined method']
      }
    )

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(stats, manifest)
    end

    assert_includes error.message,
                    'diagnostics_error:NoMethodError:undefined method'
  end

  def test_compact_claim_root_hashes_verify_without_face_rows
    rows = text3d_manifest
    stats = strict_text3d_stats
    expected = stats[:text_attempts].first[:expected_evidence]
    root = rows.first
    root['children'] = []
    root['representation_evidence']['source_claim_root'] = true
    schema = 'bcs.host_physical_partition/1.0'
    root['geometry_evidence'] = {
      'schema' => schema,
      'sha256' => expected[:physical_geometry_sha256],
      'physical_entity_count' => expected[:physical_entity_count],
      'topology' => {
        'root_type' => 'Group',
        'direct_child_types' => ['Edge', 'Face'],
        'descendant_type_counts' => { 'Edge' => 1, 'Face' => 1 },
        'descendant_entity_count' => 2,
        'live_entity_count' => 3
      }
    }
    root['style_evidence'] = {
      'schema' => schema,
      'sha256' => expected[:physical_style_sha256],
      'physical_entity_count' => expected[:physical_entity_count]
    }

    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, rows, :text3d, [1]
    )

    root['geometry_evidence']['sha256'] = '0' * 64
    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, rows, :text3d, [1]
      )
    end
    assert_match(/physical geometry differs/, error.message)
  end

  def test_compact_text3d_rejects_flat_or_edge_only_topology
    rows, stats = compact_fixture(:text3d)
    topology = rows.first['geometry_evidence']['topology']
    topology['direct_child_types'] = ['Edge', 'Edge']
    topology['descendant_type_counts'] = { 'Edge' => 2 }

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, rows, :text3d, [1]
      )
    end
    assert_match(/3D Text|topology|Face/i, error.message)
  end

  def test_compact_text3d_accepts_tolerance_safe_nested_group
    rows = text3d_manifest
    root = rows.first
    raw_children = root['children']
    root['children'] = [{
      'entity_id' => 16, 'persistent_id' => 1016,
      'typename' => 'Group', 'valid' => true, 'deleted' => false,
      'children' => raw_children
    }]
    expected = decorate_fixture_manifest!(
      rows, :text3d, 'text_span:1:0', 'A'
    )
    stats = strict_text3d_stats
    attempt = stats[:text_attempts].first
    attempt[:expected_evidence] = expected
    attempt[:attempt_history].last[:expected_evidence] = expected
    root['children'] = []
    root['representation_evidence']['source_claim_root'] = true
    schema = 'bcs.host_physical_partition/1.0'
    root['geometry_evidence'] = {
      'schema' => schema,
      'sha256' => expected[:physical_geometry_sha256],
      'physical_entity_count' => expected[:physical_entity_count],
      'topology' => {
        'root_type' => 'Group',
        'direct_child_types' => ['Group'],
        'descendant_type_counts' => {
          'Edge' => 1, 'Face' => 1, 'Group' => 1
        },
        'descendant_entity_count' => 3,
        'live_entity_count' => 4
      }
    }
    root['style_evidence'] = {
      'schema' => schema,
      'sha256' => expected[:physical_style_sha256],
      'physical_entity_count' => expected[:physical_entity_count]
    }

    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, rows, :text3d, [1]
    )
  end

  def test_compact_text3d_accepts_exact_component_instance_topology
    rows = text3d_manifest
    root = rows.first
    raw_children = root['children']
    root['children'] = [{
      'entity_id' => 16, 'persistent_id' => 1016,
      'typename' => 'ComponentInstance', 'valid' => true, 'deleted' => false,
      'children' => raw_children
    }]
    expected = decorate_fixture_manifest!(
      rows, :text3d, 'text_span:1:0', 'A'
    )
    stats = strict_text3d_stats
    attempt = stats[:text_attempts].first
    attempt[:expected_evidence] = expected
    attempt[:attempt_history].last[:expected_evidence] = expected
    root['children'] = []
    root['representation_evidence']['source_claim_root'] = true
    schema = 'bcs.host_physical_partition/1.0'
    root['geometry_evidence'] = {
      'schema' => schema,
      'sha256' => expected[:physical_geometry_sha256],
      'physical_entity_count' => expected[:physical_entity_count],
      'topology' => {
        'root_type' => 'Group',
        'direct_child_types' => ['ComponentInstance'],
        'descendant_type_counts' => {
          'ComponentInstance' => 1, 'Face' => 1, 'Edge' => 1
        },
        'descendant_entity_count' => 3,
        'live_entity_count' => 4
      }
    }
    root['style_evidence'] = {
      'schema' => schema,
      'sha256' => expected[:physical_style_sha256],
      'physical_entity_count' => expected[:physical_entity_count]
    }

    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, rows, :text3d, [1]
    )
  end

  def test_compact_geometry_rejects_face_or_nested_container_topology
    rows, stats = compact_fixture(:geometry)
    topology = rows.first['geometry_evidence']['topology']
    topology['direct_child_types'] = ['Face']
    topology['descendant_type_counts'] = { 'Face' => 1 }

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, rows, :geometry, [1]
      )
    end
    assert_match(/Geometry|topology|edge/i, error.message)
  end

  # Glyphs / Geometry deliver filled glyph faces beside the exact outline
  # edges (visual oracle 1011, 2026-08-16: edge-only text rendered hollow).
  # The host evidence gate must accept Face members as long as the raw edges
  # are still present and nothing else lives inside the owned unit.
  def test_geometry_rows_accept_filled_glyph_faces_beside_edges
    rows = filled_geometry_manifest
    stats = strict_page_mode_stats(:geometry, :geometry, 1)
    expected = decorate_fixture_manifest!(rows, :geometry, 'text_span:1:0', 'A')
    attempt = stats[:text_attempts].first
    attempt[:expected_evidence] = expected
    attempt[:attempt_history].last[:expected_evidence] = expected

    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, rows, :geometry, [1]
    )
  end

  def test_glyph_rows_accept_filled_glyph_faces_inside_glyph_units
    rows = filled_glyph_manifest
    stats = strict_page_mode_stats(:glyphs, :glyphs, 1)
    expected = decorate_fixture_manifest!(rows, :glyphs, 'text_span:1:0', 'A')
    attempt = stats[:text_attempts].first
    attempt[:expected_evidence] = expected
    attempt[:attempt_history].last[:expected_evidence] = expected

    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, rows, :glyphs, [1]
    )
  end

  def test_compact_geometry_accepts_edge_and_face_topology
    rows, stats = compact_fixture(:geometry, filled_geometry_manifest)
    topology = rows.first['geometry_evidence']['topology']
    assert_equal ['Edge', 'Face'], topology['direct_child_types']
    assert_equal({ 'Edge' => 1, 'Face' => 1 },
                 topology['descendant_type_counts'])

    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, rows, :geometry, [1]
    )
  end

  def test_compact_glyphs_accepts_face_descendants_inside_glyph_units
    rows, stats = compact_fixture(:glyphs, filled_glyph_manifest)
    topology = rows.first['geometry_evidence']['topology']
    assert_equal ['ComponentInstance'], topology['direct_child_types']
    assert_equal({ 'ComponentInstance' => 1, 'Edge' => 1, 'Face' => 1 },
                 topology['descendant_type_counts'])

    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, rows, :glyphs, [1]
    )
  end

  def test_compact_glyphs_rejects_direct_edge_without_glyph_container
    rows, stats = compact_fixture(:glyphs)
    topology = rows.first['geometry_evidence']['topology']
    topology['direct_child_types'] = ['Edge']
    topology['descendant_type_counts'] = { 'Edge' => 2 }

    error = assert_raises(StandardError) do
      SketchupHostEvidence.verify_delivery_evidence!(
        stats, rows, :glyphs, [1]
      )
    end
    assert_match(/Glyphs|topology|hierarchy|container/i, error.message)
  end

  def test_multiple_native_3d_text_claim_roots_verify_as_one_source_partition
    rows = Marshal.load(Marshal.dump(text3d_manifest.first['children']))
    rows[0]['bounds'] = {
      'min' => [0.0, 0.0, 0.0], 'max' => [1.0, 1.0, 0.1]
    }
    rows[1]['bounds'] = {
      'min' => [0.0, 0.0, 0.0], 'max' => [1.0, 1.0, 0.1]
    }
    identity = [
      1.0, 0.0, 0.0, 0.0,
      0.0, 1.0, 0.0, 0.0,
      0.0, 0.0, 1.0, 0.0,
      0.0, 0.0, 0.0, 1.0
    ]
    rows.each { |row| row['transformation'] = identity }
    expected = decorate_fixture_manifest!(
      rows, :text3d, 'text_span:1:0', 'A'
    )
    stats = strict_text3d_stats
    claim_ids = rows.map { |row| "entity_id:#{row['entity_id']}" }
    attempt = stats[:text_attempts].first
    attempt[:resulting_entity_ids] = claim_ids
    attempt[:expected_evidence] = expected
    attempt[:attempt_history].last[:resulting_entity_ids] = claim_ids
    attempt[:attempt_history].last[:expected_evidence] = expected
    stats[:source_provenance_objects].first[:resulting_entity_ids] = claim_ids
    stats[:source_provenance_objects].first[:created_entity_type] =
      'native_3d_text'
    stats[:source_provenance_objects].first[:renderer] =
      'sketchup_native_3d_text'

    assert SketchupHostEvidence.verify_delivery_evidence!(
      stats, rows, :text3d, [1]
    )
  end

  def test_native_label_verifier_preserves_exact_whitespace_content
    row = label_manifest.first
    text = '   '
    digest = Digest::SHA256.hexdigest(text)
    row['content_evidence']['text'] = text
    row['content_evidence']['text_sha256'] = digest
    record = {
      :source_text_sha256 => digest,
      :expected_evidence => {
        :source_anchor => row['content_evidence']['anchor'],
        :source_rotation_radians => 0.0
      }
    }

    assert SketchupHostEvidence.send(
      :verify_native_labels!, [row], record, 'whitespace label'
    )
  end

  private

  def compact_heal_manifest(geometry_sha)
    [{
      'entity_id' => 13, 'persistent_id' => 7013,
      'typename' => 'Group', 'valid' => true, 'deleted' => false,
      'bounds' => {
        'min' => [0.0, 0.0, 0.0], 'max' => [1.0, 1.0, 0.1]
      },
      'transformation' => (0..15).map(&:to_f),
      'representation_evidence' => {
        'source_span_id' => 'text_span:1:0',
        'representation' => 'text3d'
      },
      'content_evidence' => nil,
      'geometry_evidence' => {
        'schema' => 'bcs.host_physical_partition/1.0',
        'sha256' => geometry_sha,
        'physical_entity_count' => 3,
        'topology' => {
          'root_type' => 'Group',
          'direct_child_types' => ['ComponentInstance'],
          'descendant_type_counts' => {
            'ComponentInstance' => 1, 'Face' => 1
          },
          'descendant_entity_count' => 2,
          'live_entity_count' => 3
        }
      },
      'style_evidence' => {
        'schema' => 'bcs.host_physical_partition/1.0',
        'sha256' => 'c' * 64,
        'physical_entity_count' => 3
      },
      'children' => []
    }]
  end

  def compact_fixture(mode, rows = nil)
    custom_rows = !rows.nil?
    rows ||= case mode
             when :text3d then text3d_manifest
             when :geometry then geometry_manifest
             when :glyphs then glyph_manifest
             else raise ArgumentError, "unsupported compact fixture #{mode}"
             end
    stats = mode == :text3d ? strict_text3d_stats :
      strict_page_mode_stats(mode, mode, 1)
    if custom_rows
      expected = decorate_fixture_manifest!(rows, mode, 'text_span:1:0', 'A')
      attempt = stats[:text_attempts].first
      attempt[:expected_evidence] = expected
      attempt[:attempt_history].last[:expected_evidence] = expected
    end
    expected = stats[:text_attempts].first[:expected_evidence]
    root = rows.first
    child_types = Array(root['children']).map { |child| child['typename'] }.sort
    counts = {}
    fixture_visit_rows(root['children']) do |child|
      type = child['typename'].to_s
      counts[type] = counts.fetch(type, 0) + 1
    end
    root['children'] = []
    root['representation_evidence']['source_claim_root'] = true
    schema = 'bcs.host_physical_partition/1.0'
    root['geometry_evidence'] = {
      'schema' => schema,
      'sha256' => expected[:physical_geometry_sha256],
      'physical_entity_count' => expected[:physical_entity_count],
      'topology' => {
        'root_type' => root['typename'],
        'direct_child_types' => child_types,
        'descendant_type_counts' => counts,
        'descendant_entity_count' => counts.values.inject(0, :+),
        'live_entity_count' => expected[:physical_entity_count]
      }
    }
    root['style_evidence'] = {
      'schema' => schema,
      'sha256' => expected[:physical_style_sha256],
      'physical_entity_count' => expected[:physical_entity_count]
    }
    [rows, stats]
  end

  def manifest
    [{
      'entity_id' => 10,
      'persistent_id' => 10,
      'typename' => 'Group',
      'valid' => true,
      'deleted' => false,
      'children' => [{
        'entity_id' => 13,
        'persistent_id' => 13,
        'typename' => 'Text',
        'valid' => true,
        'deleted' => false,
        'content_evidence' => {
          'text_like' => true, 'text' => 'A',
          'anchor' => [1.0, 2.0, 0.0], 'leader_visible' => false
        },
        'children' => []
      }]
    }]
  end

  def label_manifest
    rows = [{
      'entity_id' => 13, 'persistent_id' => 1013,
      'typename' => 'Text', 'valid' => true, 'deleted' => false,
      'content_evidence' => {
        'text_like' => true, 'text' => 'A',
        'text_sha256' => Digest::SHA256.hexdigest('A'),
        'anchor' => [1.0, 2.0, 0.0], 'leader_visible' => false
      },
      'children' => []
    }]
    decorate_fixture_manifest!(rows, :labels, 'text_span:1:0', 'A')
    rows
  end

  def geometry_manifest
    rows = [{
      'entity_id' => 13, 'persistent_id' => 1013,
      'typename' => 'Group', 'valid' => true, 'deleted' => false,
      'bounds' => { 'min' => [0.0, 0.0, 0.0],
                    'max' => [1.0, 1.0, 0.0] },
      'transformation' => [1.0, 0.0, 0.0, 0.0,
                           0.0, 1.0, 0.0, 0.0,
                           0.0, 0.0, 1.0, 0.0,
                           0.0, 0.0, 0.0, 1.0],
      'representation_evidence' => {
        'source_span_id' => 'text_span:1:0', 'source_unit_id' => nil,
        'source_kind' => 'text_span', 'representation' => 'geometry',
        'renderer' => 'svg_item_flat_geometry_renderer'
      },
      'children' => [{
        'entity_id' => 14, 'persistent_id' => 1014,
        'typename' => 'Edge', 'valid' => true, 'deleted' => false,
        'children' => []
      }]
    }]
    decorate_fixture_manifest!(rows, :geometry, 'text_span:1:0', 'A')
    rows
  end

  def glyph_manifest
    rows = [{
      'entity_id' => 13, 'persistent_id' => 1013,
      'typename' => 'Group', 'valid' => true, 'deleted' => false,
      'bounds' => { 'min' => [0.0, 0.0, 0.0],
                    'max' => [1.0, 1.0, 0.0] },
      'transformation' => [1.0, 0.0, 0.0, 0.0,
                           0.0, 1.0, 0.0, 0.0,
                           0.0, 0.0, 1.0, 0.0,
                           0.0, 0.0, 0.0, 1.0],
      'representation_evidence' => {
        'source_span_id' => 'text_span:1:0', 'source_unit_id' => nil,
        'source_kind' => 'text_span', 'representation' => 'glyphs',
        'renderer' => 'svg_item_glyph_group_renderer'
      },
      'children' => [{
        'entity_id' => 14, 'persistent_id' => 1014,
        'typename' => 'ComponentInstance', 'valid' => true, 'deleted' => false,
        'children' => [{
          'entity_id' => 15, 'persistent_id' => 1015,
          'typename' => 'Edge', 'valid' => true, 'deleted' => false,
          'children' => []
        }]
      }]
    }]
    decorate_fixture_manifest!(rows, :glyphs, 'text_span:1:0', 'A')
    rows
  end

  # Geometry group holding the exact outline edge plus its filled glyph face.
  def filled_geometry_manifest
    rows = geometry_manifest
    rows.first['children'] << {
      'entity_id' => 15, 'persistent_id' => 1015,
      'typename' => 'Face', 'valid' => true, 'deleted' => false,
      'children' => []
    }
    decorate_fixture_manifest!(rows, :geometry, 'text_span:1:0', 'A')
    rows
  end

  # Glyph unit (component instance) holding its outline edge plus filled face.
  def filled_glyph_manifest
    rows = glyph_manifest
    rows.first['children'].first['children'] << {
      'entity_id' => 16, 'persistent_id' => 1016,
      'typename' => 'Face', 'valid' => true, 'deleted' => false,
      'children' => []
    }
    decorate_fixture_manifest!(rows, :glyphs, 'text_span:1:0', 'A')
    rows
  end

  def text3d_manifest
    rows = [{
      'entity_id' => 13, 'persistent_id' => 1013,
      'typename' => 'Group', 'valid' => true, 'deleted' => false,
      'bounds' => { 'min' => [0.0, 0.0, 0.0],
                    'max' => [1.0, 1.0, 0.1] },
      'transformation' => [1.0, 0.0, 0.0, 0.0,
                           0.0, 1.0, 0.0, 0.0,
                           0.0, 0.0, 1.0, 0.0,
                           0.0, 0.0, 0.0, 1.0],
      'representation_evidence' => {
        'source_span_id' => 'text_span:1:0',
        'source_unit_id' => 'text_span:1:0',
        'source_kind' => 'text_span', 'representation' => 'text3d',
        'renderer' => 'svg_source_3d_text'
      },
      'children' => [{
        'entity_id' => 14, 'persistent_id' => 1014,
        'typename' => 'Face', 'valid' => true, 'deleted' => false,
        'children' => []
      }, {
        'entity_id' => 15, 'persistent_id' => 1015,
        'typename' => 'Edge', 'valid' => true, 'deleted' => false,
        'children' => []
      }]
    }]
    decorate_fixture_manifest!(rows, :text3d, 'text_span:1:0', 'A')
    rows
  end

  def ready_stats(overrides = {})
    expected = fixture_expected_evidence(:labels, 'text_span:1:0', 'A')
    {
      :requested_text_mode => :labels,
      :import_session_id => 'test-session',
      :text_source_span_ids => ['text_span:1:0'],
      :text_attempts => [{
        :source_span_id => 'text_span:1:0',
        :source_text_sha256 => Digest::SHA256.hexdigest('A'),
        :requested_mode => :labels, :delivered_mode => :labels,
        :resulting_entity_ids => [13],
        :visual_fidelity_verified => true,
        :placement_verified => true, :rotation_verified => true,
        :content_verified => true, :entity_type_verified => true,
        :leader_verified => true,
        :physical_geometry_verified => true,
        :physical_style_verified => true, :transform_verified => true,
        :expected_evidence => expected,
        :attempt_history => [{
          :mode => :labels, :outcome => :complete,
          :resulting_entity_ids => [13],
          :visual_fidelity_verified => true,
          :placement_verified => true, :rotation_verified => true,
          :content_verified => true, :entity_type_verified => true,
          :leader_verified => true,
          :physical_geometry_verified => true,
          :physical_style_verified => true, :transform_verified => true,
          :expected_evidence => expected,
          :cleanup_outcome => :not_required
        }]
      }],
      :source_provenance_objects => [{
        :span_id => 'text_span:1:0',
        :resulting_entity_ids => [13]
      }],
      :page_text_delivery_records => [],
      :terminal_text_delivery_records => [],
      :page_representation_fallbacks => [],
      :raster_delivery_records => [],
      :inline_image_page_raster_fallbacks => [],
      :inline_images_detected => 0,
      :source_glyph_physical_deliveries => [],
      :fallback_transitions => [],
      :terminal_cleanup_events => [],
      :empty_page_source_inspections => [],
      :representation_fidelity => { :ready => true },
      :import_contract_ready => { :ready => true }
    }.merge(overrides)
  end

  def strict_page_mode_stats(job_mode, record_mode, page_number)
    source_id = "text_span:#{page_number}:0"
    entity_id = 'entity_id:13'
    expected = fixture_expected_evidence(record_mode, source_id, 'A')
    flags = fixture_mode_flags(record_mode)
    ready_stats(
      :requested_text_mode => job_mode,
      :text_source_span_ids => [source_id],
      :text_attempts => [{
        :page => page_number, :source_span_id => source_id,
        :source_text_sha256 => Digest::SHA256.hexdigest('A'),
        :requested_mode => record_mode, :delivered_mode => record_mode,
        :resulting_entity_ids => [entity_id],
        :visual_fidelity_verified => true,
        :expected_evidence => expected,
        :attempt_history => [{
          :mode => record_mode, :outcome => :complete,
          :resulting_entity_ids => [entity_id],
          :visual_fidelity_verified => true,
          :expected_evidence => expected,
          :cleanup_outcome => :not_required
        }.merge(flags)]
      }.merge(flags)],
      :source_provenance_objects => [],
      :page_text_delivery_records => [{
        :page => page_number, :source_span_ids => [source_id],
        :source_text_sha256 => Digest::SHA256.hexdigest('A'),
        :requested_mode => record_mode, :delivered_mode => record_mode,
        :resulting_entity_ids => [entity_id],
         :created_entity_type => case record_mode
                                 when :geometry then 'page_path_geometry'
                                 when :glyphs then 'glyph_outline'
                                 when :text3d then 'source_glyph_3d_text'
                                 else 'native_label'
                                 end,
        :visual_fidelity_verified => true
      }]
    )
  end

  def strict_item_fallback_stats
    source_id = 'text_span:1:0'
    entity_id = 'entity_id:13'
    proof = labels_capability_proof(
      source_id, Digest::SHA256.hexdigest('A'),
      :label_source_size_unsupported_by_host
    )
    expected = fixture_expected_evidence(:text3d, source_id, 'A')
    flags = fixture_mode_flags(:text3d)
    ready_stats(
      :text_attempts => [{
        :source_span_id => source_id, :requested_mode => :labels,
        :delivered_mode => :text3d, :resulting_entity_ids => [entity_id],
        :source_text_sha256 => Digest::SHA256.hexdigest('A'),
        :source_bbox_pdf => [0.0, 0.0, 72.0, 72.0],
        :expected_evidence => expected,
        :attempt_history => [{
          :mode => :labels, :outcome => :failed,
          :reason => 'label_source_size_unsupported_by_host',
          :resulting_entity_ids => [], :transition_proof => proof
        }, {
          :mode => :text3d, :outcome => :complete,
          :resulting_entity_ids => [entity_id],
          :visual_fidelity_verified => true,
          :expected_evidence => expected,
          :cleanup_outcome => :not_required
        }.merge(flags)]
      }.merge(flags)],
      :source_provenance_objects => [{
        :span_id => source_id, :source_kind => 'text_span',
        :created_entity_type => 'source_glyph_3d_text',
        :renderer => 'svg_source_3d_text',
        :requested_mode => :labels, :delivered_mode => :text3d,
        :source_text_sha256 => Digest::SHA256.hexdigest('A'),
        :source_bbox_pdf => [0.0, 0.0, 72.0, 72.0],
        :resulting_entity_ids => [entity_id]
      }],
      :fallback_transitions => [proof.dup]
    )
  end

  def strict_flat_text_to_text3d_stats
    source_id = 'text_span:1:0'
    source_text = 'A'
    source_bbox = [0.0, 0.0, 72.0, 72.0]
    proof = flat_text_capability_proof(source_id, source_text, source_bbox)
    expected = fixture_expected_evidence(:text3d, source_id, source_text)
    flags = fixture_mode_flags(:text3d)
    ready_stats(
      :requested_text_mode => :text,
      :text_source_span_ids => [source_id],
      :text_attempts => [{
        :source_span_id => source_id, :page => 1,
        :source_text_sha256 => Digest::SHA256.hexdigest(source_text),
        :source_bbox_pdf => source_bbox,
        :requested_mode => :text, :delivered_mode => :text3d,
        :resulting_entity_ids => ['entity_id:13'],
        :expected_evidence => expected,
        :attempt_history => [{
          :mode => :text, :outcome => :failed,
          :resulting_entity_ids => [], :created_entity_ids => [],
          :cleaned_entity_ids => [], :cleanup_outcome => :not_required,
          :transition_proof => proof
        }, {
          :mode => :text3d, :outcome => :complete,
          :resulting_entity_ids => ['entity_id:13'],
          :expected_evidence => expected,
          :cleanup_outcome => :not_required
        }.merge(flags)]
      }.merge(flags)],
      :source_provenance_objects => [{
        :span_id => source_id, :page => 1,
        :source_text_sha256 => Digest::SHA256.hexdigest(source_text),
        :created_entity_type => 'source_glyph_3d_text',
        :renderer => 'svg_source_3d_text',
        :resulting_entity_ids => ['entity_id:13']
      }],
      :fallback_transitions => [Marshal.load(Marshal.dump(proof))]
    )
  end

  def flat_text_capability_proof(source_id, source_text, source_bbox)
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    evidence = {
      :schema => fidelity::FLAT_TEXT_CAPABILITY_SCHEMA,
      :source_span_id => source_id,
      :importer_id => fidelity::IMPORTER_ID,
      :page_number => 1, :requested_mode => :text,
      :source_text_sha256 => Digest::SHA256.hexdigest(source_text),
      :source_bbox_pdf => source_bbox,
      :host_product => 'SketchUp', :host_version => '17.3.116',
      :host_major_version => 17,
      :entities_add_text_observed => true,
      :sketchup_text_class_observed => true,
      :sketchup_text_annotation_api_observed => true,
      :observed_entities_text_methods => ['add_3d_text', 'add_text'],
      :observed_sketchup_text_annotation_methods => ['point', 'text', 'vector'],
      :distinct_flat_text_constructor_observed => false,
      :native_flat_editable_text_available => false,
      :capability_observation_only => true,
      :host_api_fact => fidelity::FLAT_TEXT_HOST_API_FACT
    }
    evidence[:evidence_sha256] = fidelity.canonical_sha256(evidence)
    {
      :source_span_id => source_id, :importer_id => fidelity::IMPORTER_ID,
      :page_number => 1, :requested_mode => :text, :scope => :item,
      :category => :exact_representation_impossible,
      :affirmative_impossibility => true, :generic_failure => false,
      :from_mode => :text, :to_mode => :text3d,
      :reason_code => :host_representation_unsupported,
      :attempted_renderer =>
        'sketchup_flat_editable_text_capability_observation',
      :created_entity_ids => [], :cleaned_entity_ids => [],
      :cleanup_outcome => :not_required, :evidence => evidence
    }
  end

  def labels_capability_proof(source_id, source_sha, reason,
                              rotation_degrees = 0.0)
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    rotated = reason.to_s == 'label_rotation_unsupported_by_host'
    rotation_degrees = 90.0 if rotated && rotation_degrees.to_f == 0.0
    evidence = {
      :schema => 'bcs.sketchup_labels_capability/1.0',
      :proof_subtype => rotated ?
        'source_glyph_rotation_unsupported' :
        'finite_bbox_source_size_run_width_unsupported',
      :source_span_id => source_id,
      :requested_mode => :labels,
      :source_text_sha256 => source_sha,
      :source_bbox_pdf => [0.0, 0.0, 72.0, 72.0],
      :source_dimensions_pdf => [72.0, 72.0],
      :source_anchor => [0.0, 0.0, 0.0],
      :source_rotation_degrees => rotation_degrees,
      :source_rotation_radians => rotation_degrees.to_f * Math::PI / 180.0,
      :pdf_point_to_inch => 1.0 / 72.0,
      :import_scale => 1.0,
      :expected_width => 1.0,
      :expected_height => 1.0,
      :host_product => 'SketchUp',
      :host_api_contract => 'SketchUp 2017 Ruby API',
      :host_entity_type => 'Sketchup::Text',
      :host_constructor => 'Sketchup::Entities#add_text',
      :native_label_finite_bbox_control_available => false,
      :native_label_run_width_control_available => false,
      :native_label_glyph_rotation_control_available => false,
      :text_vector_role => 'leader_vector',
      :capability_observation_only => true,
      :host_api_fact => rotated ?
        'Text vector controls the leader and does not rotate label glyphs' :
        'Sketchup::Text exposes neither glyph-size nor source run-width control',
      :verification => rotated ?
        'source rotation is nonzero and native label orientation is unsupported' :
        'native annotation width and height cannot be matched to the source PDF'
    }
    evidence[:evidence_sha256] = fidelity.canonical_sha256(evidence)
    proof = {
      :source_span_id => source_id, :importer_id => fidelity::IMPORTER_ID,
      :page_number => source_id.split(':')[1].to_i,
      :requested_mode => :labels, :scope => :item,
      :category => :exact_representation_impossible,
      :affirmative_impossibility => true, :generic_failure => false,
      :from_mode => :labels, :to_mode => :text3d,
      :reason_code => :host_representation_unsupported,
      :reason_subtype => reason.to_sym,
      :attempted_renderer => 'sketchup_native_text',
      :created_entity_ids => [], :cleaned_entity_ids => [],
      :cleanup_outcome => :not_required, :evidence => evidence
    }
    resign_labels_capability_proof!(proof)
  end

  def resign_labels_capability_proof!(proof)
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    unsigned_evidence = proof[:evidence].dup
    unsigned_evidence.delete(:evidence_sha256)
    proof[:evidence][:evidence_sha256] =
      fidelity.canonical_sha256(unsigned_evidence)
    unsigned = proof.dup
    unsigned.delete(:proof_sha256)
    unsigned.delete(:page)
    proof[:proof_sha256] = fidelity.canonical_sha256(unsigned)
    proof
  end

  def strict_requested_item_raster_fixture
    source_id = 'text_span:1:0'
    source_sha = 'b' * 64
    png_sha = 'a' * 64
    artifact = {
      :source_span_id => source_id, :page_number => 1,
      :source_pdf_path => 'C:/fixtures/source.pdf',
      :source_pdf_sha256 => source_sha,
      :source_pdf_binding_verified => true,
      :source_box => [10.0, 20.0, 40.0, 32.0],
      :display_box => [10.0, 20.0, 40.0, 32.0],
      :pixel_crop => [100, 200, 300, 120],
      :pixel_width => 300, :pixel_height => 120,
      :content_sha256 => png_sha, :content_byte_size => 48_000,
      :png_signature_verified => true, :page_binding_verified => true,
      :source_crop_binding_verified => true, :aspect_verified => true,
      :alpha_channel_verified => true,
      :transparent_background_verified => true,
      :visible_pixel_verified => true,
      :page_render_once_verified => true,
      :page_render_content_sha256 => 'c' * 64
    }
    completed = {
      :mode => :raster, :outcome => :complete,
      :resulting_entity_ids => ['entity_id:13'],
      :cleanup_outcome => :not_required,
      :visual_fidelity_verified => true, :real_raster_verified => true,
      :source_crop_binding_verified => true, :entity_type_verified => true,
      :artifact_evidence => artifact
    }
    attempt = {
      :source_span_id => source_id, :requested_mode => :raster,
      :delivered_mode => :raster, :resulting_entity_ids => ['entity_id:13'],
      :visual_fidelity_verified => true, :real_raster_verified => true,
      :source_crop_binding_verified => true, :entity_type_verified => true,
      :artifact_evidence => artifact, :attempt_history => [completed]
    }
    record = {
      :page => 1, :source_span_ids => [source_id],
      :requested_mode => :raster, :delivered_mode => :raster,
      :created_entity_type => 'raster_image',
      :resulting_entity_ids => ['entity_id:13'],
      :real_raster_verified => true, :visual_fidelity_verified => true,
      :source_crop_binding_verified => true, :artifact_evidence => artifact,
      :cleanup_outcome => :not_required, :delivery_scope => :item_raster,
      :explicit_request => true
    }
    stats = ready_stats(
      :requested_text_mode => :raster,
      :source_input_sha256 => source_sha,
      :normalized_input_sha256 => source_sha,
      :text_source_span_ids => [source_id], :text_attempts => [attempt],
      :source_provenance_objects => [], :page_text_delivery_records => [],
      :terminal_text_delivery_records => [record],
      :raster_delivery_records => [record.dup],
      :raster_fallback_used => false,
      :text_renderers => [{
        :requested_mode => :raster, :delivered_mode => :raster,
        :degraded => false, :resulting_entity_ids => ['entity_id:13']
      }]
    )
    manifest = SketchupHostEvidence.snapshot_entities([
      FakeImage.new(13, :attributes => {
        ['BC_PDF_Importer', 'source_span_id'] => source_id,
        ['BC_PDF_Importer', 'raster_page_number'] => 1,
        ['BC_PDF_Importer', 'raster_pixel_width'] => 300,
        ['BC_PDF_Importer', 'raster_pixel_height'] => 120,
        ['BC_PDF_Importer', 'raster_content_sha256'] => png_sha,
        ['BC_PDF_Importer', 'raster_content_bytes'] => 48_000,
        ['BC_PDF_Importer', 'raster_source_pdf_sha256'] => source_sha,
        ['BC_PDF_Importer', 'raster_alpha_verified'] => true,
        ['BC_PDF_Importer', 'raster_transparent_background_verified'] => true,
        ['BC_PDF_Importer', 'raster_visible_pixel_verified'] => true,
        ['BC_PDF_Importer', 'raster_page_render_once_verified'] => true,
        ['BC_PDF_Importer', 'raster_page_render_sha256'] => 'c' * 64
      })
    ], :texture_proof => false)
    [stats, manifest]
  end

  def strict_terminal_item_raster_fallback_fixture
    stats, manifest = strict_requested_item_raster_fixture
    source_id = 'text_span:1:0'
    artifact = stats[:text_attempts][0][:artifact_evidence]
    entity_ids = ['entity_id:13']
    ladder = [:labels, :text3d, :glyphs, :geometry, :raster]
    proofs = []
    history = ladder.each_with_index.map do |mode, index|
      if mode == :raster
        {
          :mode => :raster, :outcome => :complete,
          :resulting_entity_ids => entity_ids,
          :cleanup_outcome => :not_required,
          :visual_fidelity_verified => true, :real_raster_verified => true,
          :source_crop_binding_verified => true,
          :entity_type_verified => true, :artifact_evidence => artifact
        }
      else
        proof = if mode == :labels
                  labels_capability_proof(
                    source_id, 'b' * 64,
                    :label_source_size_unsupported_by_host
                  )
                else
                  {
                    :source_span_id => source_id,
                    :importer_id => 'sketchup_pdf_vector_importer',
                    :page_number => 1, :scope => :item,
                    :category => :exact_representation_impossible,
                    :affirmative_impossibility => true,
                    :generic_failure => false,
                    :from_mode => mode, :to_mode => ladder[index + 1],
                    :reason_code => :verified_source_representation_impossible,
                    :attempted_renderer => "#{mode}_renderer",
                    :evidence => { :fresh_inventory_evaluation => true },
                    :created_entity_ids => [], :cleaned_entity_ids => [],
                    :cleanup_outcome => :not_required
                  }
                end
        proofs << proof
        {
          :mode => mode, :outcome => :failed,
          :reason => mode == :labels ?
            'label_source_size_unsupported_by_host' :
            'verified_source_representation_impossible',
          :resulting_entity_ids => [], :transition_proof => proof
        }
      end
    end
    attempt = stats[:text_attempts][0]
    attempt[:requested_mode] = :labels
    attempt[:delivered_mode] = :raster
    attempt[:attempt_history] = history
    record = stats[:terminal_text_delivery_records][0]
    record[:requested_mode] = :labels
    record[:explicit_request] = false
    record[:degraded] = true
    stats[:raster_delivery_records] = [Marshal.load(Marshal.dump(record))]
    stats[:requested_text_mode] = :labels
    stats[:fallback_transitions] = Marshal.load(Marshal.dump(proofs))
    stats[:raster_fallback_used] = true
    stats[:text_renderers] = [{
      :requested_mode => :labels, :delivered_mode => :raster,
      :degraded => true, :resulting_entity_ids => entity_ids
    }]
    [stats, manifest]
  end

  def strict_empty_page_raster_fixture
    png_sha = 'a' * 64
    source_sha = 'b' * 64
    entity_id = 'entity_id:13'
    artifact = {
      :page_number => 1, :pixel_width => 1200, :pixel_height => 1600,
      :png_signature_verified => true, :page_binding_verified => true,
      :box_binding_verified => true, :content_sha256 => png_sha,
      :content_byte_size => 48_000, :source_pdf_sha256 => source_sha,
      :source_pdf_binding_verified => true
    }
    record = {
      :page => 1, :source_span_ids => [], :requested_mode => :text3d,
      :delivered_mode => :raster, :resulting_entity_ids => [entity_id],
      :created_entity_type => 'raster_image', :real_raster_verified => true,
      :visual_fidelity_verified => true, :cleanup_outcome => :not_required,
      :delivery_scope => :page_raster, :no_semantic_text => true,
      :delivery_basis => :verified_zero_canonical_text,
      :semantic_text_evaluated => true,
      :canonical_text_item_count => 0, :source_page_number => 1,
      :immutable_pdf_sha256 => source_sha,
      :rendered_pdf_sha256 => source_sha,
      :artifact_evidence => artifact
    }
    fallback = {
      :page => 1, :scope => :page,
      :reason_code => :visible_nontext_source_only,
      :affirmative_impossibility => true,
      :requested_text_mode => :text3d,
      :source_text_items => 0, :canonical_text_item_count => 0,
      :source_page_number => 1, :immutable_pdf_sha256 => source_sha,
      :rendered_pdf_sha256 => source_sha,
      :embedded_image_asset_count => 1,
      :embedded_image_placed_count => 0,
      :source_summary => {
        :source_glyph_placements => 0,
        :visible_nontext_source => true
      },
      :delivered_mode => :raster, :resulting_entity_ids => [entity_id],
      :real_raster_verified => true, :visual_fidelity_verified => true
    }
    inspection = {
      :page => 1, :source_page_number => 1,
      :canonical_text_item_count => 0,
      :immutable_pdf_sha256 => source_sha,
      :rendered_pdf_sha256 => source_sha,
      :semantic_text_extraction_complete => true,
      :decoded_stream_text_operators => false,
      :decoded_form_stream_text_operators => false
    }
    stats = ready_stats(
      :requested_text_mode => :text3d,
      :source_input_sha256 => source_sha,
      :normalized_input_sha256 => source_sha,
      :text_source_span_ids => [], :text_attempts => [],
      :source_provenance_objects => [], :page_text_delivery_records => [],
      :terminal_text_delivery_records => [record],
      :page_representation_fallbacks => [fallback],
      :raster_delivery_records => [record.dup],
      :empty_page_source_inspections => [inspection]
    )
    manifest = SketchupHostEvidence.snapshot_entities([
      FakeImage.new(13, :attributes => {
        ['BC_PDF_Importer', 'raster_page_number'] => 1,
        ['BC_PDF_Importer', 'raster_pixel_width'] => 1200,
        ['BC_PDF_Importer', 'raster_pixel_height'] => 1600,
        ['BC_PDF_Importer', 'raster_content_sha256'] => png_sha,
        ['BC_PDF_Importer', 'raster_content_bytes'] => 48_000,
        ['BC_PDF_Importer', 'raster_source_pdf_sha256'] => source_sha
      })
    ], :texture_proof => false)
    [stats, manifest]
  end

  def strict_inline_page_raster_fixture
    stats, manifest = strict_empty_page_raster_fixture
    source_sha = stats[:source_input_sha256]
    artifact_sha = 'a' * 64
    lineage = {
      :original_pdf_path => 'C:/owner.pdf',
      :original_pdf_sha256 => source_sha,
      :immutable_pdf_path => 'C:/snapshot.pdf',
      :immutable_pdf_sha256 => source_sha,
      :normalized_pdf_path => 'C:/snapshot.pdf',
      :normalized_pdf_sha256 => source_sha,
      :salvage_note => nil
    }
    artifact = stats[:terminal_text_delivery_records][0][
      :artifact_evidence
    ].merge(
      :png_path => 'C:/page-1.png', :content_sha256 => artifact_sha
    )
    record = {
      :page => 1, :source_page_number => 1, :source_span_ids => [],
      :requested_strategy => :auto, :effective_strategy => :raster,
      :semantic_text_evaluated => false, :inline_image_instance_count => 2,
      :requested_mode => :labels, :delivered_mode => :raster,
      :resulting_entity_ids => ['entity_id:13'],
      :created_entity_type => 'raster_image',
      :delivery_scope => :page_raster,
      :delivery_basis =>
        :inline_image_paint_order_requires_terminal_page_raster,
      :cleanup_outcome => :not_required, :explicit_request => false,
      :degraded => true, :real_raster_verified => true,
      :visual_fidelity_verified => true,
      :artifact_path => 'C:/page-1.png',
      :artifact_sha256 => artifact_sha, :artifact_evidence => artifact,
      :source_lineage => lineage
    }
    stats.merge!(
      :requested_text_mode => :labels,
      :source_lineage => lineage,
      :terminal_text_delivery_records => [record.dup],
      :raster_delivery_records => [record.dup],
      :inline_image_page_raster_fallbacks => [record.dup],
      :inline_images_detected => 2,
      :page_representation_fallbacks => [record.merge(
        :scope => :page,
        :reason_code =>
          :inline_image_paint_order_requires_terminal_page_raster,
        :affirmative_impossibility => true
      )],
      :empty_page_source_inspections => [],
      :raster_fallback_used => true,
      :text_renderers => [{
        :page => 1, :requested_mode => :labels,
        :delivered_mode => :raster, :degraded => true,
        :resulting_entity_ids => ['entity_id:13'],
        :real_raster_verified => true,
        :artifact_evidence => artifact
      }]
    )
    [stats, manifest]
  end

  def strict_text3d_stats
    source_id = 'text_span:1:0'
    entity_id = 'entity_id:13'
    expected = fixture_expected_evidence(:text3d, source_id, 'A')
    flags = fixture_mode_flags(:text3d)
    ready_stats(
      :requested_text_mode => :text3d,
      :text_attempts => [{
        :source_span_id => source_id, :page => 1,
        :requested_mode => :text3d, :delivered_mode => :text3d,
        :source_text_sha256 => Digest::SHA256.hexdigest('A'),
        :resulting_entity_ids => [entity_id],
        :visual_fidelity_verified => true,
        :expected_evidence => expected,
        :attempt_history => [{
          :mode => :text3d, :outcome => :complete,
          :resulting_entity_ids => [entity_id],
          :visual_fidelity_verified => true,
          :expected_evidence => expected,
          :cleanup_outcome => :not_required
        }.merge(flags)]
      }.merge(flags)],
      :source_provenance_objects => [{
        :span_id => source_id, :page => 1,
        :created_entity_type => 'source_glyph_3d_text',
        :renderer => 'svg_source_3d_text',
        :resulting_entity_ids => [entity_id]
      }]
    )
  end

  def fixture_mode_flags(mode)
    common = {
      :visual_fidelity_verified => true,
      :placement_verified => true, :rotation_verified => true,
      :content_verified => true, :entity_type_verified => true,
      :physical_geometry_verified => true,
      :physical_style_verified => true, :transform_verified => true
    }
    case mode
    when :labels
      common.merge(:leader_verified => true)
    when :text3d
      common.merge(
        :width_verified => true, :height_verified => true,
        :depth_verified => true, :source_glyph_identity_verified => true,
        :positive_z_depth_verified => true
      )
    when :glyphs, :geometry
      common.merge(
        :width_verified => true, :height_verified => true,
        :identity_verified => true, :visibility_verified => true
      )
    else
      common
    end
  end

  def fixture_expected_evidence(mode, source_id, text)
    rows = case mode
           when :geometry then geometry_manifest
           when :glyphs then glyph_manifest
           when :text3d then text3d_manifest
           else label_manifest
           end
    decorate_fixture_manifest!(rows, mode, source_id, text)
  end

  def decorate_fixture_manifest!(rows, mode, source_id, text)
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    geometry_payload = Array(rows).map do |row|
      fixture_geometry_payload(row)
    end.sort_by { |entry| fidelity.canonical_json(entry) }
    style_payload = Array(rows).map do |row|
      fixture_style_payload(row)
    end.sort_by { |entry| fidelity.canonical_json(entry) }
    root = Array(rows).first || {}
    bounds = root['bounds']
    anchor = if mode == :labels
               hash = root['content_evidence'] || {}
               hash['anchor'] || [1.0, 2.0, 0.0]
             elsif bounds
               bounds['min']
             else
               [0.0, 0.0, 0.0]
             end
    width = bounds ? bounds['max'][0].to_f - bounds['min'][0].to_f : 1.0
    height = bounds ? bounds['max'][1].to_f - bounds['min'][1].to_f : 1.0
    depth = bounds ? bounds['max'][2].to_f - bounds['min'][2].to_f : 0.0
    expected = {
      :schema => 'bcs.source_expected/1.0',
      :source_span_id => source_id,
      :representation => mode,
      :source_text_sha256 => Digest::SHA256.hexdigest(text),
      :source_bbox_pdf => [0.0, 0.0, 72.0, 72.0],
      :source_anchor => anchor,
      :source_rotation_radians => 0.0,
      :source_font_sha256 => fidelity.canonical_sha256(
        :fixture => 'source-font'
      ),
      :expected_width => width.abs > 0.0 ? width.abs : 1.0,
      :expected_height => height.abs > 0.0 ? height.abs : 1.0,
      :expected_depth => mode == :text3d ? depth.abs : 0.0,
      :expected_bounds => [:text3d, :glyphs, :geometry].include?(mode) ?
        bounds : nil,
      :expected_transformation => [:text3d, :glyphs, :geometry].include?(mode) ?
        root['transformation'] : { :kind => 'native_text_anchor', :anchor => anchor },
      :physical_geometry_sha256 => fidelity.canonical_sha256(geometry_payload),
      :physical_style_sha256 => fidelity.canonical_sha256(style_payload),
      :physical_entity_count => Array(rows).inject(0) do |total, row|
        total + fixture_row_count(row)
      end
    }
    expected[:evidence_sha256] = fidelity.canonical_sha256(expected)
    renderer = case mode
               when :geometry then 'svg_item_flat_geometry_renderer'
               when :glyphs then 'svg_item_glyph_group_renderer'
               when :text3d then 'svg_source_3d_text'
               else 'sketchup_native_text'
               end
    fixture_visit_rows(rows) do |row|
      evidence = row['representation_evidence'] || {}
      evidence['source_span_id'] = source_id
      evidence['source_kind'] = 'text_span'
      evidence['representation'] = mode.to_s
      evidence['renderer'] = renderer
      evidence['source_evidence_sha256'] = expected[:evidence_sha256]
      evidence['source_text_sha256'] = expected[:source_text_sha256]
      evidence['physical_geometry_sha256'] =
        expected[:physical_geometry_sha256]
      evidence['physical_style_sha256'] = expected[:physical_style_sha256]
      row['representation_evidence'] = evidence
      geometry = fixture_geometry_payload(row)
      style = fixture_style_payload(row)
      row['geometry_evidence'] = {
        'sha256' => fidelity.canonical_sha256([geometry]),
        'payload' => [geometry]
      }
      row['style_evidence'] = {
        'sha256' => fidelity.canonical_sha256([style]),
        'payload' => [style],
        'layer_name' => style[:layer_name],
        'layer_visible' => style[:layer_visible],
        'entity_visible' => style[:entity_visible],
        'material' => style[:material],
        'back_material' => style[:back_material]
      }
    end
    expected
  end

  def fixture_geometry_payload(row)
    payload = {
      :type => row['typename'].to_s,
      :bounds => row['bounds'],
      :transformation => row['transformation']
    }
    if row['typename'].to_s == 'Text'
      content = row['content_evidence'] || {}
      payload[:anchor] = content['anchor']
      payload[:text_sha256] = Digest::SHA256.hexdigest(content['text'].to_s)
    end
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    payload[:children] = Array(row['children']).map do |child|
      fixture_geometry_payload(child)
    end.sort_by { |entry| fidelity.canonical_json(entry) }
    payload
  end

  def fixture_style_payload(row)
    fidelity = BlueCollarSystems::PDFVectorImporter::RepresentationFidelity
    payload = {
      :type => row['typename'].to_s,
      :entity_visible => true,
      :layer_name => nil, :layer_visible => nil,
      :material => nil, :back_material => nil,
      :casts_shadows => nil, :receives_shadows => nil
    }
    payload[:children] = Array(row['children']).map do |child|
      fixture_style_payload(child)
    end.sort_by { |entry| fidelity.canonical_json(entry) }
    payload
  end

  def fixture_row_count(row)
    1 + Array(row['children']).inject(0) do |total, child|
      total + fixture_row_count(child)
    end
  end

  def fixture_visit_rows(rows, &block)
    Array(rows).each do |row|
      block.call(row)
      fixture_visit_rows(row['children'], &block)
    end
  end

  def bound_report(pdf)
    {
      'schema' => 'bcs.import_report/1.1',
      'host' => { 'app' => 'sketchup', 'version' => '17.3.116' },
      'importer' => { 'version' => '3.7.98' },
      'input' => {
        'file' => pdf,
        'sha256' => Digest::SHA256.file(pdf).hexdigest
      },
      'report_meta' => {
        'host' => 'sketchup',
        'semver' => '3.7.98',
        'build_stamp' => 'sketchup 3.7.98'
      },
      'extra' => {
        'requested_text_mode' => 'labels',
        'import_session_id' => 'session-1',
        'representation_fidelity' => { 'ready' => true },
        'import_contract_ready' => { 'ready' => true },
        'source_provenance' => {
          'schema' => 'bcs.source_provenance/1.0',
          'import_session_id' => 'session-1',
          'object_count' => 0,
          'objects' => []
        }
      }
    }
  end
end
