#!/usr/bin/env ruby
# SketchUp -RubyStartup entry for one isolated, fail-closed host job.

require 'json'
require 'digest'
require 'tmpdir'
require File.expand_path('sketchup_host_job', __dir__)
require File.expand_path('sketchup_host_evidence', __dir__)

module SketchupBatchImport
  class RealHostSession
    def initialize
      @model = nil
      @closed = false
    end

    def perform(job, binding)
      requested_mode = effective_requested_mode(job)
      SketchupBatchImport.write_progress!(job, binding, 'host_initializing')
      require_batch_environment!
      host_identity = require_su2017_ruby_identity!
      verify_plugins_disabled!
      install_modal_guard!
      plugin_root = SketchupBatchImport.plugin_root
      source_tree_sha256_before_load =
        SketchupHostEvidence.source_tree_sha256(plugin_root)
      verify_source_tree_sha256!(
        job, source_tree_sha256_before_load, 'before importer load'
      )
      load File.join(plugin_root, 'bc_pdf_vector_importer', 'main.rb')
      importer = BlueCollarSystems::PDFVectorImporter
      expected_root = File.expand_path(plugin_root)
      source_locations = importer_source_locations(importer)
      SketchupHostEvidence.verify_source_locations!(
        expected_root, source_locations
      )
      SketchupBatchImport.write_progress!(job, binding, 'source_verified')

      worktree_version = metadata_version(plugin_root)
      loaded_version = importer::VERSION.to_s
      unless loaded_version == worktree_version
        raise "loaded importer version #{loaded_version} does not match " \
              "worktree metadata version #{worktree_version}"
      end

      gate = importer.handle_open_gate(job[:pdf_path], {}, :show_ui => false)
      raise "open gate refused: #{gate[:reason]}" if gate

      @model = Sketchup.active_model
      SketchupBatchImport.write_progress!(
        job, binding, 'baseline_evidence_snapshot_started'
      )
      before_manifest = SketchupHostEvidence.snapshot_entities(
        @model.active_entities, :compact => true
      )
      SketchupBatchImport.write_progress!(
        job, binding, 'baseline_evidence_snapshot_completed'
      )
      SketchupBatchImport.write_progress!(job, binding, 'import_started')
      pipeline_options = import_options(importer, job, binding)
      stats = with_partition_diagnostics(importer, job, binding) do
        importer.run_pipeline(@model, job[:pdf_path], pipeline_options)
      end
      raise 'run_pipeline returned nil' unless stats.is_a?(Hash)
      SketchupBatchImport.write_progress!(job, binding, 'pipeline_returned')
      source_tree_sha256_after_import =
        SketchupHostEvidence.source_tree_sha256(plugin_root)
      verify_source_tree_sha256!(
        job, source_tree_sha256_after_import, 'after import'
      )
      SketchupBatchImport.write_progress!(job, binding, 'source_tree_verified')
      stats[:source_tree_sha256_before_load] =
        source_tree_sha256_before_load
      stats[:source_tree_sha256_after_import] =
        source_tree_sha256_after_import
      SketchupBatchImport.write_progress!(
        job, binding, 'import_report_refresh_started',
        "text_attempts=#{Array(stats[:text_attempts]).length}"
      )
      refresh_import_report!(importer, job, pipeline_options, stats)
      SketchupBatchImport.write_progress!(job, binding, 'import_report_refreshed')
      source_lineage = verified_source_lineage!(stats, job)
      SketchupBatchImport.write_progress!(job, binding, 'import_completed')

      # Save before the heavy compact entity walk. SketchUp 2017 can
      # native-crash during post-import snapshot on large solid-text models;
      # an early SKP still lets PDF↔model inspection proceed.
      SketchupBatchImport.write_progress!(job, binding, 'model_save_started')
      raise 'model save failed' unless @model.save(job[:model_path])
      raise 'saved model missing' unless File.file?(job[:model_path])
      SketchupBatchImport.write_progress!(job, binding, 'model_saved')

      if job[:skp_export_only]
        return finish_skp_export_only!(
          job, binding, importer, stats, source_lineage,
          worktree_version, loaded_version, expected_root, source_locations,
          host_identity, requested_mode, source_tree_sha256_before_load,
          source_tree_sha256_after_import
        )
      end

      SketchupBatchImport.write_progress!(
        job, binding, 'post_import_evidence_snapshot_started'
      )
      pure_terminal_page_raster = pure_terminal_page_raster?(stats, job)
      begin
        GC.start
      rescue StandardError
      end
      post_import_evidence_performance = {}
      live_after_manifest = SketchupHostEvidence.snapshot_entities(
        @model.active_entities, :compact => true,
        :texture_proof => !pure_terminal_page_raster,
        :inline_image_composites => stats[:inline_image_composites],
        :performance_telemetry => post_import_evidence_performance
      )
      SketchupBatchImport.write_progress!(
        job, binding, 'post_import_evidence_snapshot_completed'
      )
      owned_manifest = SketchupHostEvidence.owned_manifest(
        before_manifest, live_after_manifest
      )
      raise 'no recursively owned imported host entities found' if
        owned_manifest.empty?
      inline_image_composite_physical_proof = {
        'post_import' => SketchupHostEvidence.verify_inline_image_composites!(
          stats, owned_manifest, :require_no_omissions => true,
          :selected_pages => job[:pages]
        ),
        'host_heal' => nil,
        'reopen' => nil
      }
      unless pure_terminal_page_raster
        SketchupHostEvidence.verify_delivery_evidence!(
          stats, owned_manifest, requested_mode, job[:pages], true
        )
      end
      source_delivery_manifest = owned_manifest

      import_session_id = stats[:import_session_id].to_s.strip
      raise 'pipeline import_session_id is missing' if import_session_id.empty?
      provenance = {
        'schema' => 'bcs.source_provenance/1.0',
        'import_session_id' => import_session_id,
        'objects' => Array(stats[:source_provenance_objects])
      }

      # SketchUp 2017 heals nested vector/solid-text edges on the first
      # save/load. A terminal page-raster model has no such nested geometry;
      # defer its only TextureWriter proof to the authoritative final reopen.
      host_heal_required = !pure_terminal_page_raster
      host_heal_evidence_performance = nil
      preservation_context = binding.merge(
        'requested_text_mode' => requested_mode.to_s,
        'model_path' => job[:model_path],
        'source_pdf_path' => job[:pdf_path],
        'source_lineage' => source_lineage,
        'source_tree_sha256_before_load' => source_tree_sha256_before_load,
        'source_tree_sha256_after_import' => source_tree_sha256_after_import,
        'import_session_id' => import_session_id
      )
      if host_heal_required
        SketchupBatchImport.write_progress!(
          job, binding, 'host_heal_stabilize_started'
        )
        stabilize_model = reopen_model!(job[:model_path])
        begin
          GC.start
        rescue StandardError
        end
        host_heal_evidence_performance = {}
        after_manifest = SketchupHostEvidence.snapshot_entities(
          stabilize_model.active_entities, :compact => true,
          :inline_image_composites => stats[:inline_image_composites],
          :performance_telemetry => host_heal_evidence_performance
        )
        stabilized_owned_manifest = SketchupHostEvidence.owned_manifest(
          before_manifest, after_manifest
        )
        SketchupHostEvidence.with_preservation_diagnostics!(
          job[:output_dir], 'host_heal', source_delivery_manifest,
          stabilized_owned_manifest, preservation_context
        ) do
          raise 'no recursively owned imported host entities found after heal' if
            stabilized_owned_manifest.empty?
          SketchupHostEvidence.verify_host_heal_preservation!(
            source_delivery_manifest, stabilized_owned_manifest
          )
        end
        inline_image_composite_physical_proof['host_heal'] =
          SketchupHostEvidence.verify_inline_image_composites!(
            stats, stabilized_owned_manifest, :require_no_omissions => true,
            :selected_pages => job[:pages],
            :expected_proof => inline_image_composite_physical_proof['post_import']
          )
        raise 'stabilized model save failed' unless
          stabilize_model.save(job[:model_path])
        SketchupBatchImport.write_progress!(
          job, binding, 'host_heal_stabilize_completed'
        )
      else
        after_manifest = live_after_manifest
        stabilized_owned_manifest = source_delivery_manifest
        SketchupBatchImport.write_progress!(
          job, binding, 'host_heal_not_required_for_terminal_page_raster'
        )
      end

      SketchupHostEvidence.verify_item_raster_display!(
        stats, stabilized_owned_manifest, true
      )

      report_source = stats[:import_report_path]
      report_copy = File.join(job[:output_dir], 'import_report.json')
      SketchupHostEvidence.copy_verified_report!(
        report_source,
        report_copy,
        :pdf_path => job[:pdf_path],
        :requested_mode => requested_mode,
        :schema => importer::QAReport::SCHEMA,
        :worktree_version => worktree_version,
        :loaded_version => loaded_version,
        :host_version => Sketchup.version.to_s,
        :import_session_id => import_session_id,
        :source_provenance_objects =>
          Array(stats[:source_provenance_objects]),
        :representation_fidelity => stats[:representation_fidelity],
        :import_contract_ready => stats[:import_contract_ready],
        :source_lineage => source_lineage,
        :source_tree_sha256_before_load => source_tree_sha256_before_load,
        :source_tree_sha256_after_import => source_tree_sha256_after_import
      )

      manifest_path = File.join(job[:output_dir], 'entity_manifest.json')
      evidence_performance = {
        'post_import_snapshot' => post_import_evidence_performance,
        'host_heal_snapshot' => host_heal_evidence_performance,
        'reopen_snapshot' => nil
      }
      manifest_payload = binding.merge(
        'requested_text_mode' => requested_mode.to_s,
        'source_pdf_path' => job[:pdf_path],
        'source_pdf_sha256' => Digest::SHA256.file(job[:pdf_path]).hexdigest,
        'source_lineage' => source_lineage,
        'source_tree_sha256_before_load' => source_tree_sha256_before_load,
        'source_tree_sha256_after_import' => source_tree_sha256_after_import,
        'import_session_id' => import_session_id,
        'source_provenance' => provenance,
        'same_session_entities' => source_delivery_manifest,
        'stabilized_owned_entities' => stabilized_owned_manifest,
        'post_import_entities' => after_manifest,
        'post_import_entities_pre_heal' => live_after_manifest,
        'inline_image_composite_physical_proof' =>
          inline_image_composite_physical_proof,
        'evidence_performance' => evidence_performance,
        'host_heal_required' => host_heal_required,
        'host_heal_preservation_verified' => true
      )
      SketchupHostEvidence.atomic_write_json(manifest_path, manifest_payload)

      SketchupBatchImport.write_progress!(job, binding, 'reopen_started')
      reopened_model = reopen_model!(job[:model_path])
      SketchupBatchImport.write_progress!(
        job, binding, 'reopen_evidence_snapshot_started'
      )
      begin
        GC.start
      rescue StandardError
      end
      reopen_evidence_performance = {}
      reopened_manifest = SketchupHostEvidence.snapshot_entities(
        reopened_model.active_entities, :compact => true,
        :inline_image_composites => stats[:inline_image_composites],
        :performance_telemetry => reopen_evidence_performance
      )
      evidence_performance['reopen_snapshot'] =
        reopen_evidence_performance
      SketchupBatchImport.write_progress!(
        job, binding, 'reopen_evidence_snapshot_completed'
      )
      labels_visual_equivalent_census = nil
      begin
        reopened_owned_manifest = SketchupHostEvidence.owned_manifest(
          before_manifest, reopened_manifest
        )
        SketchupHostEvidence.with_preservation_diagnostics!(
          job[:output_dir], 'reopen', after_manifest, reopened_manifest,
          preservation_context
        ) do
          raise 'no recursively owned imported host entities found after reopen' if
            reopened_owned_manifest.empty?
          if pure_terminal_page_raster
            SketchupHostEvidence.verify_lightweight_reopen_continuity!(
              after_manifest, reopened_manifest
            )
            SketchupHostEvidence.verify_delivery_evidence!(
              stats, reopened_owned_manifest, requested_mode, job[:pages], true
            )
          else
            SketchupHostEvidence.verify_reopen_continuity!(
              after_manifest, reopened_manifest
            )
          end
        end
        SketchupHostEvidence.verify_item_raster_display!(
          stats, reopened_owned_manifest, true
        )
        inline_image_composite_physical_proof['reopen'] =
          SketchupHostEvidence.verify_inline_image_composites!(
            stats, reopened_owned_manifest, :require_no_omissions => true,
            :selected_pages => job[:pages],
            :expected_proof => inline_image_composite_physical_proof['post_import']
          )
        labels_visual_equivalent_census =
          verify_labels_visual_equivalent_profile!(
            job, stats, reopened_owned_manifest
          )
      rescue SketchupHostEvidence::EvidenceError => error
        # Persist both sides so a reopen RED can be diagnosed without
        # another full import (previous runs lost the reopened snapshot).
        manifest_payload['reopened_entities'] = reopened_manifest
        manifest_payload['reopen_persistent_id_verified'] = false
        manifest_payload['reopen_continuity_error'] = error.message.to_s
        begin
          SketchupHostEvidence.atomic_write_json(manifest_path, manifest_payload)
        rescue StandardError => diagnostic_error
          warn "Reopen failure manifest could not be retained: #{diagnostic_error.message}"
        end
        raise
      end
      manifest_payload['reopened_entities'] = reopened_manifest
      manifest_payload['reopened_owned_entities'] = reopened_owned_manifest
      if labels_visual_equivalent_census
        manifest_payload['labels_visual_equivalent_acceptance'] = true
        manifest_payload['labels_visual_equivalent_census'] =
          labels_visual_equivalent_census
      end
      manifest_payload['reopen_persistent_id_verified'] = true
      manifest_payload['final_texture_proof_verified'] =
        pure_terminal_page_raster
      SketchupHostEvidence.atomic_write_json(manifest_path, manifest_payload)
      SketchupBatchImport.write_progress!(job, binding, 'reopen_verified')

      {
        # Emitted on BOTH completion paths. finish_skp_export_only! records
        # 'skp_export_only' => true, but this path recorded nothing, and
        # sketchup_full_corpus_sweep.rb::resumable_result asserts
        #   acceptance['skp_export_only'] == @skp_export_only
        # In full-acceptance mode that compared nil == false, which is false, so
        # every cell failed strict recertification through a silent `return nil`
        # -- reported as "strict release/canonical recertification failed" with an
        # EMPTY certification_errors list. Export-only mode passed because its
        # branch did emit the key. Absence was never evidence of false; it has to
        # be stated.
        'skp_export_only' => false,
        'plugins_disabled_verified' => true,
        'source_root_verified' => true,
        'source_root' => expected_root,
        'source_locations' => source_locations,
        'pipeline_source_location' => source_locations['run_pipeline'],
        'worktree_metadata_version' => worktree_version,
        'loaded_importer_version' => loaded_version,
        'report_schema' => importer::QAReport::SCHEMA,
        'host_version' => Sketchup.version.to_s,
        'ruby_gate_identity' => host_identity,
        'requested_text_mode' => requested_mode.to_s,
        'source_tree_sha256_before_load' => source_tree_sha256_before_load,
        'source_tree_sha256_after_import' => source_tree_sha256_after_import,
        'source_pdf_path' => job[:pdf_path],
        'source_pdf_sha256' => Digest::SHA256.file(job[:pdf_path]).hexdigest,
        'original_pdf_path' => job[:original_pdf_path],
        'original_pdf_sha256' => job[:original_pdf_sha256],
        'immutable_pdf_path' => job[:immutable_pdf_path],
        'immutable_pdf_sha256' => job[:immutable_pdf_sha256],
        'normalized_pdf_path' => source_lineage['normalized_pdf_path'],
        'normalized_pdf_sha256' => source_lineage['normalized_pdf_sha256'],
        'salvage_note' => source_lineage['salvage_note'],
        'delivery_summary_mode' => stats[:text_mode].to_s,
        'pages' => stats[:pages].to_i,
        'selected_pages' => Array(stats[:selected_pages]).map(&:to_i),
        'import_session_id' => import_session_id,
        'model_path' => job[:model_path],
        'model_sha256' => Digest::SHA256.file(job[:model_path]).hexdigest,
        'import_report_path' => report_copy,
        'import_report_sha256' => Digest::SHA256.file(report_copy).hexdigest,
        'entity_manifest_path' => manifest_path,
        'entity_manifest_sha256' => Digest::SHA256.file(manifest_path).hexdigest,
        'evidence_performance' => evidence_performance,
        'host_heal_required' => host_heal_required,
        'host_heal_preservation_verified' => true,
        'reopen_persistent_id_verified' => true,
        'final_texture_proof_verified' => pure_terminal_page_raster,
        'text_entities' => stats[:text].to_i,
        'text_renderers' => Array(stats[:text_renderers]),
        'text_source_span_ids' => Array(stats[:text_source_span_ids]),
        'zero_ink_text_deliveries' => Array(stats[:zero_ink_text_deliveries]),
        'text_attempts' => Array(stats[:text_attempts]),
        'raster_fallback_used' => stats[:raster_fallback_used] == true,
        'source_provenance' => provenance,
        'page_text_delivery_records' =>
          Array(stats[:page_text_delivery_records]),
        'terminal_text_delivery_records' =>
          Array(stats[:terminal_text_delivery_records]),
        'terminal_cleanup_events' => Array(stats[:terminal_cleanup_events]),
        'fallback_transitions' => Array(stats[:fallback_transitions]),
        'page_representation_fallbacks' =>
          Array(stats[:page_representation_fallbacks]),
        'raster_delivery_records' => Array(stats[:raster_delivery_records]),
        'item_raster_display_placements' => Array(stats[:item_raster_display_placements]),
        'decorative_display_placements' => Array(stats[:decorative_display_placements]),
          'embedded_image_paint_order' => Array(stats[:embedded_image_paint_order]),
          'original_annotation_ink' => Array(stats[:original_annotation_ink]),
          'original_annotation_placements' => Array(stats[:original_annotation_placements]),
        'item_raster_display_verified' => true,
        'inline_image_page_raster_fallbacks' =>
          Array(stats[:inline_image_page_raster_fallbacks]),
        'inline_image_vector_retentions' =>
          Array(stats[:inline_image_vector_retentions]),
        'inline_image_composites' =>
          Array(stats[:inline_image_composites]),
        'inline_image_composite_physical_proof' =>
          inline_image_composite_physical_proof,
        'inline_images_detected' => stats[:inline_images_detected].to_i,
        'empty_page_source_inspections' =>
          Array(stats[:empty_page_source_inspections]),
        'source_glyph_physical_deliveries' =>
          Array(stats[:source_glyph_physical_deliveries]),
        'labels_visual_equivalent_acceptance' =>
          job[:labels_visual_equivalent_acceptance] == true,
        'labels_visual_equivalent_census' =>
          labels_visual_equivalent_census,
        'representation_fidelity' => stats[:representation_fidelity],
        'import_contract_ready' => stats[:import_contract_ready]
      }.merge(release_identity_payload(job, source_locations))
    end

    def require_su2017_ruby_identity!
      host_version = Sketchup.version.to_s
      host_major = host_version.split('.').first.to_i
      raise "guarded host must be SketchUp 2017 (major 17), got #{host_version}" unless
        host_major == 17
      engine = defined?(RUBY_ENGINE) ? RUBY_ENGINE.to_s : 'ruby'
      version = RUBY_VERSION.to_s
      patchlevel = defined?(RUBY_PATCHLEVEL) ? RUBY_PATCHLEVEL.to_i : -1
      verified = engine == 'ruby' && version == '2.2.4' && patchlevel == 230
      identity = {
        'engine' => engine,
        'version' => version,
        'patchlevel' => patchlevel,
        'target' => 'sketchup-2017-ruby-2.2.4-p230',
        'verified' => verified
      }
      unless verified
        raise "guarded Ruby identity must be ruby 2.2.4-p230, got " \
              "#{engine} #{version}-p#{patchlevel}"
      end
      identity
    end

    def discard!
      model = @model
      model = Sketchup.active_model if !model && defined?(Sketchup)
      return true unless model
      begin
        model.abort_operation if model.respond_to?(:abort_operation)
      rescue StandardError
        # The production pipeline may already have aborted/committed.
      end
      if model.respond_to?(:close)
        model.close(true)
        @closed = true
      end
      true
    rescue StandardError => error
      raise "failed to discard batch model: #{error.message}"
    end

    def quit!
      return true unless defined?(UI) && defined?(Sketchup)
      UI.start_timer(0.1, false) { Sketchup.quit }
      true
    end

    private

    def require_batch_environment!
      unless ENV['BC_PDF_IMPORTER_BATCH_NONINTERACTIVE'].to_s == '1'
        raise 'noninteractive batch environment is not enabled'
      end
    end

    def verify_plugins_disabled!
      unless defined?(Sketchup) && Sketchup.respond_to?(:plugins_disabled?) &&
             Sketchup.plugins_disabled? == true
        raise 'SketchUp did not confirm plugins_disabled? for this process'
      end
      true
    end

    def install_modal_guard!
      return unless defined?(UI)
      singleton = class << UI; self; end
      singleton.send(:define_method, :messagebox) do |*_arguments|
        raise RuntimeError,
              'modal UI is forbidden during noninteractive host acceptance'
      end
    end

    def metadata_version(plugin_root)
      path = File.join(plugin_root, 'bc_pdf_vector_importer', 'metadata.rb')
      source = File.read(path, :encoding => 'UTF-8')
      version = source[/^\s*VERSION\s*=\s*['"]([^'"]+)['"]/, 1]
      raise 'worktree metadata version is missing' if version.to_s.empty?
      version
    end

    # Capture the existing failure-only hook while this isolated host runs.
    # The product method, its arguments and every acceptance gate stay intact;
    # restore the original method even when import fails or is cancelled.
    def with_partition_diagnostics(importer, job, binding)
      partition = importer::PlanarWhiteKnockout
      original = partition.method(:compose!)
      singleton = class << partition; self; end
      sequence = 0
      capture = lambda do |payload|
        begin
          sequence += 1
          path = File.join(job[:output_dir],
                           format('planar_partition_failure_%03d.json', sequence))
          diagnostic = binding.merge(
            'requested_pages' => job[:pages],
            'source_pdf_sha256' => job[:immutable_pdf_sha256],
            'source_tree_sha256' => job[:source_tree_sha256],
            'partition' => payload
          )
          SketchupHostEvidence.atomic_write_json(path, diagnostic)
        rescue StandardError => error
          warn "Planar partition diagnostic could not be saved: #{error.message}"
        end
      end
      singleton.send(:define_method, :compose!) do |fills, roots, options = {}|
        prior = options[:partition_diagnostic]
        callback = lambda do |payload|
          capture.call(payload)
          prior.call(payload) if prior.respond_to?(:call)
        end
        original.call(fills, roots,
                      options.merge(:partition_diagnostic => callback))
      end
      yield
    ensure
      singleton.send(:define_method, :compose!, original) if singleton && original
    end

    def verify_source_tree_sha256!(job, actual, phase)
      expected = job[:source_tree_sha256]
      unless expected.to_s =~ /\A[0-9a-f]{64}\z/
        raise 'controlled host job source tree SHA256 is missing'
      end
      unless actual == expected
        raise "importer source tree SHA256 mismatch #{phase}"
      end
      true
    end

    def refresh_import_report!(importer, job, pipeline_options, stats)
      path = stats[:import_report_path].to_s
      raise 'production import report path is missing' if path.empty?
      report = importer::QAReport.build_from_stats(
        job[:pdf_path], pipeline_options, stats
      )
      written = importer::QAReport.write_json(report, path)
      raise 'source-tree-bound import report write failed' unless
        written && File.file?(written)
      stats[:import_report_path] = written
      written
    end

    def importer_source_locations(importer)
      {
        'run_pipeline' => importer.method(:run_pipeline).source_location,
        'batch_host_policy' =>
          importer::BatchHostPolicy.method(:noninteractive?).source_location,
        'representation_mode_normalizer' =>
          importer::RepresentationFidelity.method(:normalize_mode).source_location,
        'representation_fallback_controller' =>
          importer::RepresentationFidelity::FallbackController.
            instance_method(:advance!).source_location,
        'geometry_text_router' =>
          importer::GeometryBuilder.instance_method(:place_text).source_location,
        'labels_renderer' =>
          importer::GeometryBuilder.
            instance_method(:place_annotation_label).source_location,
        'native_text3d_renderer' =>
          importer::GeometryBuilder.instance_method(:place_mesh_text).source_location,
        'svg_text_source_renderer' =>
          importer::SvgTextRenderer.method(:render).source_location,
        'cairo_glyph_source_renderer' =>
          importer::CairoGlyphSource.method(:render_page_svg).source_location,
        'svg_text3d_renderer' =>
          importer::Svg3DTextRenderer.method(:render_svg).source_location,
        'svg_item_representation_renderer' =>
          importer::SvgItemRepresentationRenderer.method(:render_svg).source_location,
        'raster_renderer' =>
          importer.method(:verified_raster_entity!).source_location,
        'item_raster_renderer' =>
          importer.method(:verified_item_raster_entity!).source_location,
        'metadata_writer' => importer::Metadata.method(:attach).source_location
      }
    end

    def release_identity_payload(job, source_locations)
      module_identities = {}
      source_locations.each do |name, location|
        path = Array(location).first
        unless path && File.file?(path)
          raise "loaded module path is missing for #{name}"
        end
        module_identities[name] = {
          'path' => path,
          'sha256' => Digest::SHA256.file(path).hexdigest
        }
      end
      payload = {
        'release_acceptance' => job[:release_acceptance] == true,
        'requested_pages' => job[:pages],
        'module_identities' => module_identities
      }
      if job[:release_acceptance]
        payload.merge!(
          'repository_root' => job[:repository_root],
          'git_commit' => job[:git_commit],
          'git_tag' => job[:git_tag],
          'package_path' => job[:package_path],
          'package_sha256' => job[:package_sha256],
          'expected_importer_version' => job[:expected_importer_version],
          'lease_evidence' => job[:lease_evidence]
        )
      end
      payload
    end

    def effective_requested_mode(job)
      return :raster if job[:import_mode].to_s == 'raster'
      job[:text_mode]
    end

    def pure_terminal_page_raster?(stats, job)
      return false unless stats.is_a?(Hash) && job.is_a?(Hash) &&
                          job[:import_mode].to_s == 'raster' &&
                          effective_requested_mode(job).to_s == 'raster' &&
                          stats[:text_mode].to_s == 'raster' &&
                          stats[:text].is_a?(Integer) && stats[:text] == 0 &&
                          stats[:raster_fallback_used] == false

      empty_ledgers = [
        :text_source_span_ids, :text_attempts,
        :page_text_delivery_records, :source_glyph_physical_deliveries,
        :fallback_transitions, :page_representation_fallbacks,
        :inline_image_page_raster_fallbacks, :empty_page_source_inspections
      ]
      return false unless empty_ledgers.all? do |name|
        stats[name].is_a?(Array) && stats[name].empty?
      end

      selected = Array(job[:pages]).map(&:to_i).select { |page| page > 0 }.
        uniq.sort
      reported = stats[:selected_pages]
      return false unless !selected.empty? && reported.is_a?(Array) &&
                          reported.map(&:to_i).uniq.sort == selected

      raster_records = stats[:raster_delivery_records]
      terminal_records = stats[:terminal_text_delivery_records]
      return false unless raster_records.is_a?(Array) &&
                          terminal_records.is_a?(Array) &&
                          raster_records.length == selected.length &&
                          terminal_records.length == selected.length

      [raster_records, terminal_records].all? do |records|
        pages = records.map do |record|
          return false unless record.is_a?(Hash) &&
                              record[:source_span_ids].is_a?(Array) &&
                              record[:source_span_ids].empty? &&
                              record[:requested_mode].to_s == 'raster' &&
                              record[:delivered_mode].to_s == 'raster' &&
                              record[:created_entity_type].to_s == 'raster_image' &&
                              record[:delivery_scope].to_s == 'page_raster' &&
                              record[:delivery_basis].to_s ==
                                'explicit_full_page_raster' &&
                              record[:full_page_raster_request] == true &&
                              record[:semantic_text_evaluated] == false &&
                              record[:real_raster_verified] == true &&
                              record[:visual_fidelity_verified] == true &&
                              record[:cleanup_outcome].to_s == 'not_required' &&
                              record[:explicit_request] == true &&
                              record[:degraded] == false &&
                              record[:artifact_evidence].is_a?(Hash) &&
                              record[:resulting_entity_ids].is_a?(Array) &&
                              record[:resulting_entity_ids].length == 1
          record[:page].to_i
        end
        pages.uniq.sort == selected
      end
    end

    def verify_labels_visual_equivalent_profile!(job, stats,
                                                 reopened_owned_manifest)
      return nil unless job[:labels_visual_equivalent_acceptance] == true
      SketchupHostEvidence.verify_labels_visual_equivalent_acceptance!(
        stats, reopened_owned_manifest
      )
    end

    def import_options(importer, job, binding = nil)
      mode_name = job[:import_mode].to_s.capitalize
      opts = importer::ImportConfig.from_mode(mode_name).to_opts
      opts[:pages] = job[:pages]
      opts[:import_mode] = job[:import_mode]
      # text_mode Raster is an item representation: canonical text spans are
      # extracted and cropped independently. Only import_mode=raster requests
      # the separate full-page Raster pipeline.
      full_page_raster = (job[:import_mode].to_s == 'raster')
      opts[:text_mode] = effective_requested_mode(job)
      opts[:force_raster] = full_page_raster
      opts[:import_text] = !full_page_raster
      opts[:use_3d_text] = (opts[:text_mode] == :text3d)
      opts[:group_per_page] = true
      opts[:resumable] = !full_page_raster
      # Unattended run: an Esc pressed anywhere on the machine must not stop it.
      opts[:cancel_probe] = lambda { false }
      opts[:source_lineage] = {
        :original_pdf_path => job[:original_pdf_path],
        :original_pdf_sha256 => job[:original_pdf_sha256],
        :immutable_pdf_path => job[:immutable_pdf_path],
        :immutable_pdf_sha256 => job[:immutable_pdf_sha256]
      }
      if binding
        opts.merge!(
          :progress_callback => lambda do |phase, detail|
            SketchupBatchImport.write_progress!(
              job, binding, "pipeline_#{phase}", detail
            )
          end,
          :status_sink => lambda { |_snapshot| true }
        )
      end
      opts
    end

    def verified_source_lineage!(stats, job)
      raw = stats[:source_lineage]
      raise 'pipeline source_lineage is missing' unless raw.is_a?(Hash)
      lineage = JSON.parse(JSON.generate(raw))
      unless same_path?(lineage['original_pdf_path'], job[:original_pdf_path]) &&
             lineage['original_pdf_sha256'] == job[:original_pdf_sha256] &&
             same_path?(lineage['immutable_pdf_path'], job[:immutable_pdf_path]) &&
             lineage['immutable_pdf_sha256'] == job[:immutable_pdf_sha256]
        raise 'pipeline immutable/original source lineage mismatch'
      end
      unless !lineage['normalized_pdf_path'].to_s.strip.empty? &&
             lineage['normalized_pdf_sha256'].to_s =~ /\A[0-9a-f]{64}\z/ &&
             (lineage['salvage_note'].nil? ||
              lineage['salvage_note'].is_a?(String))
        raise 'pipeline normalized/salvage source lineage is incomplete'
      end
      lineage
    end

    def same_path?(left, right)
      File.expand_path(left.to_s).tr('\\', '/').downcase ==
        File.expand_path(right.to_s).tr('\\', '/').downcase
    end

    def finish_skp_export_only!(job, binding, importer, stats, source_lineage,
                                worktree_version, loaded_version, expected_root,
                                source_locations, host_identity, requested_mode,
                                source_tree_sha256_before_load,
                                source_tree_sha256_after_import)
      import_session_id = stats[:import_session_id].to_s.strip
      raise 'pipeline import_session_id is missing' if import_session_id.empty?
      report_source = stats[:import_report_path]
      report_copy = File.join(job[:output_dir], 'import_report.json')
      begin
        stats_dump = File.join(job[:output_dir], 'pipeline_stats.json')
        payload = {
          'pages' => stats[:pages],
          'selected_pages' => stats[:selected_pages],
          'edges' => stats[:edges],
          'faces' => stats[:faces],
          'text' => stats[:text],
          'text_mode' => stats[:text_mode],
          'elapsed_seconds' => stats[:elapsed_seconds],
          'representation_fidelity' => stats[:representation_fidelity],
          'import_contract_ready' => stats[:import_contract_ready],
          'import_report_path' => stats[:import_report_path],
          'log_path' => stats[:log_path]
        }
        File.open(stats_dump, 'wb') { |io| io.write(JSON.pretty_generate(payload)) }
      rescue StandardError
      end
      SketchupHostEvidence.copy_verified_report!(
        report_source,
        report_copy,
        :pdf_path => job[:pdf_path],
        :requested_mode => requested_mode,
        :schema => importer::QAReport::SCHEMA,
        :worktree_version => worktree_version,
        :loaded_version => loaded_version,
        :host_version => Sketchup.version.to_s,
        :import_session_id => import_session_id,
        :source_provenance_objects =>
          Array(stats[:source_provenance_objects]),
        :representation_fidelity => stats[:representation_fidelity],
        :import_contract_ready => stats[:import_contract_ready],
        :source_lineage => source_lineage,
        :source_tree_sha256_before_load => source_tree_sha256_before_load,
        :source_tree_sha256_after_import => source_tree_sha256_after_import,
        :skp_export_only => true
      )
      SketchupBatchImport.write_progress!(job, binding, 'skp_export_completed')
      {
        'skp_export_only' => true,
        'plugins_disabled_verified' => true,
        'source_root_verified' => true,
        'source_root' => expected_root,
        'source_locations' => source_locations,
        'pipeline_source_location' => source_locations['run_pipeline'],
        'worktree_metadata_version' => worktree_version,
        'loaded_importer_version' => loaded_version,
        'report_schema' => importer::QAReport::SCHEMA,
        'host_version' => Sketchup.version.to_s,
        'ruby_gate_identity' => host_identity,
        'requested_text_mode' => requested_mode.to_s,
        'source_tree_sha256_before_load' => source_tree_sha256_before_load,
        'source_tree_sha256_after_import' => source_tree_sha256_after_import,
        'source_pdf_path' => job[:pdf_path],
        'source_pdf_sha256' => Digest::SHA256.file(job[:pdf_path]).hexdigest,
        'original_pdf_path' => job[:original_pdf_path],
        'original_pdf_sha256' => job[:original_pdf_sha256],
        'immutable_pdf_path' => job[:immutable_pdf_path],
        'immutable_pdf_sha256' => job[:immutable_pdf_sha256],
        'normalized_pdf_path' => source_lineage['normalized_pdf_path'],
        'normalized_pdf_sha256' => source_lineage['normalized_pdf_sha256'],
        'salvage_note' => source_lineage['salvage_note'],
        'delivery_summary_mode' => stats[:text_mode].to_s,
        'pages' => stats[:pages].to_i,
        'selected_pages' => Array(stats[:selected_pages]).map(&:to_i),
        'import_session_id' => import_session_id,
        'model_path' => job[:model_path],
        'model_sha256' => Digest::SHA256.file(job[:model_path]).hexdigest,
        'import_report_path' => report_copy,
        'import_report_sha256' => Digest::SHA256.file(report_copy).hexdigest,
        'text_entities' => stats[:text].to_i,
        'text_renderers' => Array(stats[:text_renderers]),
        'representation_fidelity' => stats[:representation_fidelity],
        'import_contract_ready' => stats[:import_contract_ready]
      }.merge(release_identity_payload(job, source_locations))
    end

    def reopen_model!(model_path)
      # SketchUp 2017 can native-crash when open_file keeps the previous
      # solid-text tree live while loading another copy of the same large
      # model (1011 Text→3D Text ≈ 4k glyph instances). Drop the live model
      # and solicit GC before reload.
      release_live_model_for_reopen!
      result = Sketchup.open_file(model_path)
      raise 'saved model reopen failed' if result == false
      model = Sketchup.active_model
      raise 'reopened model is unavailable' unless model
      @model = model
      model
    end

    def release_live_model_for_reopen!
      model = @model
      model = Sketchup.active_model if !model && defined?(Sketchup)
      if model && model.respond_to?(:close)
        begin
          model.close(true)
        rescue StandardError
          # file_new below remains the fail-soft path when close is refused.
        end
      end
      @model = nil
      if defined?(Sketchup) && Sketchup.respond_to?(:file_new)
        begin
          Sketchup.file_new
        rescue StandardError
          # open_file below remains authoritative.
        end
      end
      begin
        GC.start
      rescue StandardError
      end
      true
    end
  end

  module_function

  def plugin_root(environment = ENV)
    configured = environment['BC_SKETCHUP_IMPORTER_SOURCE_ROOT'].to_s.strip
    configured = File.expand_path('../extracted/sketchup_ext', __dir__) if
      configured.empty?
    File.expand_path(configured)
  end

  def write_progress!(job, binding, phase, detail = nil)
    payload = binding.merge(
      'status' => 'RUNNING',
      'phase' => phase.to_s,
      'updated_at_unix' => Time.now.to_f
    )
    payload['detail'] = detail.to_s unless detail.nil?
    SketchupHostEvidence.atomic_write_json(job[:progress_path], payload)
    payload
  end

  def run_argv!(arguments, session = nil, environment = ENV)
    unless arguments.is_a?(Array) && arguments.length == 1
      raise ArgumentError, 'exactly one host job argument is required'
    end
    job = SketchupHostJob.load(arguments[0])
    job_id = environment['BC_HOST_JOB_ID'].to_s.strip
    expected_sha = environment['BC_HOST_JOB_SHA256'].to_s.strip
    unless !job_id.empty? && expected_sha =~ /\A[0-9a-f]{64}\z/ &&
           job[:job_sha256] == expected_sha
      raise ArgumentError, 'host job binding is missing or does not match job bytes'
    end
    unless environment['BC_PDF_IMPORTER_BATCH_NONINTERACTIVE'].to_s == '1'
      raise ArgumentError, 'host job must run in noninteractive batch mode'
    end
    binding = { 'job_id' => job_id, 'job_sha256' => expected_sha }
    SketchupHostEvidence.atomic_write_json(
      job[:result_path], binding.merge('status' => 'STARTED')
    )
    active_session = session || RealHostSession.new
    result = nil
    begin
      payload = active_session.perform(job, binding)
      unless payload.is_a?(Hash)
        raise 'host session returned no result payload'
      end
      result = binding.merge('status' => 'OK').merge(payload)
    rescue Exception => error
      begin
        write_progress!(job, binding, 'failed',
                        "#{error.class}: #{error.message}")
      rescue StandardError
        # The bound terminal result remains authoritative if progress fails.
      end
      discard_error = nil
      begin
        active_session.discard!
      rescue StandardError => cleanup_failure
        discard_error = "#{cleanup_failure.class}: #{cleanup_failure.message}"
      end
      result = binding.merge(
        'status' => 'ERROR',
        'error' => "#{error.class}: #{error.message}",
        'backtrace' => Array(error.backtrace),
        'discard_error' => discard_error
      )
    ensure
      SketchupHostEvidence.atomic_write_json(job[:result_path], result) if result
      begin
        active_session.quit!
      rescue StandardError => quit_error
        if result
          result['status'] = 'ERROR'
          result['quit_error'] = "#{quit_error.class}: #{quit_error.message}"
          SketchupHostEvidence.atomic_write_json(job[:result_path], result)
        end
      end
    end
    result
  end
end

SketchupBatchImport.run_argv!(ARGV) if defined?(Sketchup)
