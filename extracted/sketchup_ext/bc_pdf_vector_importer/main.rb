# bc_pdf_vector_importer/main.rb
# Pipeline: PDF > Primitives > Cleanup > Profile > Generic Recognition
#           > Optional Domain Pack > Validation > Host Build > Report
#
# Copyright 2024-2026 BlueCollar-Systems — BUILT. NOT BOUGHT.

require 'zlib'
require 'digest'
require 'tmpdir'
require 'fileutils'

module BlueCollarSystems
  module PDFVectorImporter

    dir = File.dirname(__FILE__)
    # Core Engine
    require File.join(dir, 'safe_temp')
    require File.join(dir, 'import_config')
    require File.join(dir, 'import_run_control')
    require File.join(dir, 'import_bounds')
    require File.join(dir, 'page_transform')
    require File.join(dir, 'primitives')
    require File.join(dir, 'logger')
    require File.join(dir, 'command_runner')
    require File.join(dir, 'png_cropper')
    require File.join(dir, 'item_raster_page_renderer')
    require File.join(dir, 'item_raster_source_bounds')
    require File.join(dir, 'dependency_resolver')
    require File.join(dir, 'batch_host_policy')
    require File.join(dir, 'pdf_open_gate')
    require File.join(dir, 'pdf_salvage')
    require File.join(dir, 'pdf_parser')
    require File.join(dir, 'content_stream_parser')
    require File.join(dir, 'text_parser')
    require File.join(dir, 'text_source_identity')
    require File.join(dir, 'source_zero_ink')
    require File.join(dir, 'glyph_code_report')
    require File.join(dir, 'glyph_code_join')
    require File.join(dir, 'external_text_extractor')
    require File.join(dir, 'nominal_text_scanner')
    require File.join(dir, 'bezier')
    require File.join(dir, 'arc_fitter')
    require File.join(dir, 'ocg_parser')
    require File.join(dir, 'layer_manager')
    require File.join(dir, 'xobject_parser')
    require File.join(dir, 'embedded_image_extractor')
    require File.join(dir, 'embedded_image_placement')
    require File.join(dir, 'source_provenance')
    require File.join(dir, 'batch_pipeline')
    require File.join(dir, 'primitive_extractor')
    require File.join(dir, 'unit_parser')
    require File.join(dir, 'dimension_parser')
    require File.join(dir, 'resolved_scale')
    require File.join(dir, 'generic_classifier')
    require File.join(dir, 'document_profiler')
    require File.join(dir, 'region_segmenter')
    require File.join(dir, 'generic_recognizer')
    # Pipeline
    require File.join(dir, 'recognizer')
    require File.join(dir, 'validator')
    # Host Builders
    require File.join(dir, 'embedded_image_extractor')
    require File.join(dir, 'extrude_3d')
    require File.join(dir, 'selected_face_extruder')
    require File.join(dir, 'geometry_builder')
    require File.join(dir, 'planar_white_knockout')
    require File.join(dir, 'svg_paint_order')
    require File.join(dir, 'svg_paint_binding')
    require File.join(dir, 'late_pdf_overlays')
    require File.join(dir, 'item_raster_display')
    require File.join(dir, 'source_image_paint_order')
    require File.join(dir, 'decorative_display')
    require File.join(dir, 'annotation_microstroke_display')
    require File.join(dir, 'model_3d_extruder')
    require File.join(dir, 'geometry_cleanup')
    require File.join(dir, 'hatch_detector')
    require File.join(dir, 'poppler_result_validator')
    require File.join(dir, 'poppler_semantic_proof')
    require File.join(dir, 'svg_text_renderer')
    require File.join(dir, 'cairo_glyph_source')
    require File.join(dir, 'svg_3d_text_renderer')
    require File.join(dir, 'svg_item_representation_renderer')
    require File.join(dir, 'metadata')
    # Tools & UI
    require File.join(dir, 'scale_tool')
    require File.join(dir, 'import_dialog')
    require File.join(dir, 'report_dialog')
    require File.join(dir, 'compatibility_report')
    require File.join(dir, 'version_notice')
    require File.join(dir, 'qa_report')
    require File.join(dir, 'import_health')

    # ================================================================
    # SHARED PIPELINE — single source of truth for all import paths
    # ================================================================
    @last_import_layer_names = []
    DEFAULT_AUTO_RECOGNITION_PRIMITIVE_LIMIT = 20_000
    DEFAULT_AUTO_RECOGNITION_PATH_LIMIT = 12_000
    DEFAULT_AUTO_RECOGNITION_STREAM_MB_LIMIT = 24.0
    # Closed-shape page extrusion is intentionally disabled. It is independent
    # from source-glyph 3D text, whose positive depth is always allowed.
    SHAPE_EXTRUSION_ENABLED = false

    def self.env_numeric(name, fallback)
      raw = ENV[name.to_s]
      return fallback if raw.nil? || raw.to_s.strip.empty?
      value = raw.to_f
      value > 0.0 ? value : fallback
    rescue StandardError
      fallback
    end

    def self.heavy_auto_recognition_skip?(page_data, paths, stream_bytes)
      return false if ENV['BC_SU_FORCE_AUTO_RECOGNITION'].to_s.strip.downcase =~ /\A(?:1|true|yes)\z/

      primitive_limit = env_numeric(
        'BC_SU_AUTO_RECOGNITION_MAX_PRIMITIVES',
        DEFAULT_AUTO_RECOGNITION_PRIMITIVE_LIMIT
      ).to_i
      path_limit = env_numeric(
        'BC_SU_AUTO_RECOGNITION_MAX_PATHS',
        DEFAULT_AUTO_RECOGNITION_PATH_LIMIT
      ).to_i
      stream_mb_limit = env_numeric(
        'BC_SU_AUTO_RECOGNITION_MAX_STREAM_MB',
        DEFAULT_AUTO_RECOGNITION_STREAM_MB_LIMIT
      )

      primitive_count = page_data && page_data.primitives ? page_data.primitives.length : 0
      path_count = Array(paths).length
      stream_mb = stream_bytes.to_f / 1_000_000.0
      primitive_count > primitive_limit ||
        path_count > path_limit ||
        stream_mb > stream_mb_limit
    rescue StandardError
      false
    end

    def self.register_import_layer_names(names)
      @last_import_layer_names = Array(names).map(&:to_s)
    end

    def self.last_import_layer_names
      @last_import_layer_names || []
    end

    def self.safe_abort_operation(model, source)
      return false unless model
      return true if model.abort_operation == true
      Logger.warn(source, 'abort_operation did not confirm rollback')
      false
    rescue StandardError => e
      Logger.warn(source, "abort_operation failed: #{e.message}")
      false
    end

    def self.abort_open_operation!(model, operation_open, source)
      return false unless operation_open
      unless safe_abort_operation(model, source)
        raise ImportRunControl::RollbackFailure,
              'SketchUp could not confirm rollback of the failed page. ' \
              'The import stopped because partial geometry may remain; ' \
              'inspect the model before importing again.'
      end
      false
    end

    # Cleanup must not turn cancellation, an invalid resume boundary, or an
    # uncertain rollback into a skippable page exception.
    def self.preserve_terminal_import_error(error)
      yield
    rescue StandardError
      if error.is_a?(ImportRunControl::ResumeMismatch) ||
         error.is_a?(ImportRunControl::ImportCancelled)
        raise error
      end
      raise
    end

    # Temp copies of the user's drawing made for one import (the
    # font-embedded PDF used for glyph rendering) are deleted when that
    # import ends: after success, a failure or Esc. Never raises.
    def self.release_import_temp_copies!
      SvgTextRenderer.release_embedded_font_copies!
    rescue StandardError => e
      begin
        Logger.warn('Pipeline', "temp copy cleanup failed: #{e.message}")
      rescue StandardError
      end
      nil
    end

    # The bundled Ghostscript content check and the Poppler symlink walk are
    # remembered for one import only: opened when the import starts and
    # forgotten when it ends (success, failure or Esc). The next import runs
    # each full check again, so a helper changed between imports is caught.
    # Neither call ever raises.
    def self.open_import_helper_checks!
      DependencyResolver.open_import_checks!
    rescue StandardError
      false
    end

    def self.close_import_helper_checks!(opened)
      DependencyResolver.close_import_checks! if opened
    rescue StandardError
      nil
    end

    def self.import_result_status(stats)
      return 'failed' unless stats
      return 'success' unless stats.is_a?(Hash)
      outcome = stats[:result_status].to_s
      return 'cancelled' if stats[:cancelled] == true || outcome == 'cancelled'
      return 'incomplete' unless Array(stats[:failed_pages]).empty?
      outcome.empty? ? 'success' : outcome
    end

    # Disable viewport updates, but keep the import operation independent.
    # A transparent operation chains to the previous one, so aborting a failed
    # page could otherwise undo an earlier, already certified page as well.
    def self.start_import_operation!(model, name)
      begin
        model.start_operation(name, true, false, false)
      rescue ArgumentError, TypeError
        model.start_operation(name, true)
      end
    end

    def self.report_pipeline_progress(opts, phase, detail = nil)
      ImportRunControl.heartbeat!(:pipeline_step)
      return false unless opts.is_a?(Hash)
      callback = opts[:progress_callback]
      return false unless callback.respond_to?(:call)
      callback.call(phase.to_s, detail)
      true
    rescue ImportRunControl::ImportCancelled
      raise
    rescue StandardError => e
      Logger.warn('Pipeline', "progress callback failed: #{e.message}")
      false
    end

    def self.run_control_checkpoint!(opts, stage, detail = {})
      return false unless opts.is_a?(Hash)
      controller = opts[:run_controller]
      return false unless controller && controller.respond_to?(:checkpoint!)
      controller.checkpoint!(stage, detail)
      true
    end

    # The one operator question an import may ask, and only before anything
    # is built: a very large file. Returns true to continue, false when the
    # operator declined. Noninteractive batch runs keep raising
    # BatchHostPolicy::NoninteractiveError (policy unchanged). An unreadable
    # size is logged and never blocks the import. Only a resumable import
    # keeps completed pages when Esc is pressed; the others roll back.
    def self.confirm_large_pdf_once!(path, file_size_bytes = nil, resumable = true)
      file_size_bytes ||= File.size(path)
      return true unless file_size_bytes.to_i > BatchHostPolicy::LARGE_PDF_BYTES
      size_mb = (file_size_bytes / (1024.0 * 1024.0)).round(1)
      esc_text = if resumable
                   'press Esc during the import to stop after the current ' \
                     'page; completed pages are kept and can be resumed.'
                 else
                   'press Esc during the import to stop; nothing is kept ' \
                     'and the model is left unchanged.'
                 end
      choice = BatchHostPolicy.confirm_large_pdf!(file_size_bytes) do
        if defined?(UI) && UI.respond_to?(:messagebox)
          UI.messagebox(
            "This PDF is very large (#{size_mb} MB). Import may take a " \
            'significant amount of time and use considerable memory. This ' \
            "is the only question this import will ask: #{esc_text}" \
            "\n\nContinue?",
            MB_OKCANCEL
          )
        else
          true
        end
      end
      accepted = choice == true
      accepted ||= defined?(IDOK) && choice == IDOK
      unless accepted
        Logger.info('Pipeline', "Very large PDF (#{size_mb} MB): operator declined before the import started.")
      end
      accepted
    rescue BatchHostPolicy::NoninteractiveError
      raise
    rescue StandardError => e
      Logger.warn('Pipeline', "File size check failed: #{e.message}")
      true
    end

    # Result of an import the operator declined before page 1: nothing was
    # built, nothing to resume. Same shape as PageOrchestrator's cancelled
    # result so ReportDialog.announce_cancelled can show it.
    def self.cancelled_before_start(source_path, reason)
      {
        :cancelled => true,
        :result_status => 'cancelled',
        :cancelled_before_start => true,
        :cancel_reason => reason,
        :retained_pages => [],
        :resumed_pages => [],
        :new_pages => [],
        :next_page => nil,
        :message => "Import of #{File.basename(source_path.to_s)} was not " \
                    "started (#{reason}). The model was not changed.",
        :resume_message => 'Nothing was imported; run the import again to start.'
      }
    end

    # Result of a non-resumable import stopped with Esc: the open SketchUp
    # operation was rolled back, so nothing was kept.
    def self.stopped_without_changes(source_path, reason)
      result = cancelled_before_start(source_path, reason)
      result[:cancelled_before_start] = false
      result[:message] = "Import of #{File.basename(source_path.to_s)} was " \
                         'stopped with Esc. The model was not changed.'
      result[:resume_message] = 'Nothing was kept; run the import again to start over.'
      result
    end

    # Status-bar writes are rate-limited: at most one per this many seconds.
    STATUS_TEXT_MIN_INTERVAL_SECONDS = 2.0
    # SketchUp 2017 can repaint a lot for one status write once a big solid
    # text model exists. A write that took long pushes the next one further
    # out (this many times its own duration), so status writes stay under
    # about 2.5% of the import's time.
    STATUS_TEXT_COST_FACTOR = 40.0
    STATUS_TEXT_MAX_INTERVAL_SECONDS = 60.0

    # Progress on SketchUp's status bar ("Importing page 1 of 1: building
    # text 120 of 557 (about 30 s left), press Esc to cancel"). Batch/host
    # jobs stream progress JSON instead and never touch the status bar.
    def self.import_status_sink(opts)
      return opts[:status_sink] if opts[:status_sink]
      if defined?(BatchHostPolicy) &&
         BatchHostPolicy.respond_to?(:noninteractive?) &&
         BatchHostPolicy.noninteractive?
        return lambda { |_snapshot| true }
      end
      # Every controller checkpoint still publishes and probes Escape. Only
      # expensive GUI writes are limited, using a clock unaffected by wall time.
      last_status_at = nil
      interval = STATUS_TEXT_MIN_INTERVAL_SECONDS
      lambda do |snapshot|
        if defined?(Sketchup) && Sketchup.respond_to?(:status_text=)
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          next true if last_status_at && now - last_status_at < interval
          Sketchup.status_text = ImportDialog.progress_status(snapshot)
          finished = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          heartbeat = ImportRunControl.active_heartbeat
          heartbeat.record_status_write(finished - now) if
            heartbeat.respond_to?(:record_status_write)
          cost = (finished - now) * STATUS_TEXT_COST_FACTOR
          interval = [[STATUS_TEXT_MIN_INTERVAL_SECONDS, cost].max,
                      STATUS_TEXT_MAX_INTERVAL_SECONDS].min
          last_status_at = finished
        end
        true
      end
    end

    # A named step of the page build on the status line (through the run
    # controller, so it shares the sink's rate limit and stays off the
    # status bar in batch jobs). Never reads Esc and never raises.
    def self.pipeline_status!(opts, stage, detail = {})
      controller = opts.is_a?(Hash) ? opts[:run_controller] : nil
      if controller && controller.respond_to?(:progress)
        controller.progress(stage, detail)
      else
        ImportRunControl.heartbeat!(stage)
      end
      true
    rescue StandardError => e
      Logger.warn('Pipeline', "progress status failed: #{e.message}")
      false
    end

    # The window heartbeat's own measurements, for the import report.
    def self.record_ui_responsiveness!(stats)
      return unless stats.is_a?(Hash)
      heartbeat = ImportRunControl.active_heartbeat
      return unless heartbeat && heartbeat.respond_to?(:summary)
      stats[:ui_responsiveness] = heartbeat.summary
    rescue StandardError => e
      Logger.warn('Pipeline', "window heartbeat summary failed: #{e.message}")
    end

    def self.with_import_heartbeat(heartbeat)
      ImportRunControl.with_ui_heartbeat(heartbeat) { yield }
    ensure
      log_ui_responsiveness(heartbeat)
    end

    def self.log_ui_responsiveness(heartbeat)
      return unless heartbeat && heartbeat.respond_to?(:summary)
      data = heartbeat.summary
      slow = Array(data[:slow_gaps]).map do |gap|
        "#{gap[:gap_ms]} ms after #{gap[:after] || 'start'} before " \
          "#{gap[:before] || 'end'} at #{gap[:at_ms]} ms"
      end
      Logger.info(
        'Pipeline',
        "Window heartbeat (#{data[:backend]}): #{data[:pulses]} peeks / " \
          "#{data[:requests]} progress points over #{data[:active_ms]} ms; " \
          "longest gap #{data[:longest_gap_ms]} ms after " \
          "#{data[:longest_gap_after] || 'start'} before " \
          "#{data[:longest_gap_before] || 'end'}; gaps over 1 s: " \
          "#{data[:gaps_over_1s]}, over 5 s: #{data[:gaps_over_5s]}; " \
          "status writes #{data[:status_writes]} (#{data[:status_write_ms]} ms, " \
          "longest #{data[:status_write_max_ms]} ms)" \
          "#{slow.empty? ? '' : "; slow: #{slow.join(' | ')}"}"
      )
      Logger.flush_log
    rescue StandardError
      nil
    end

    # Imports that cannot resume (Import Text = No, Raster, pages not
    # grouped) still stop with Esc: the run controller checks the key at
    # every safe checkpoint and the pipeline rolls its open operation back,
    # so the model is left unchanged.
    def self.run_non_resumable_pipeline(model, source_path, opts)
      inner_opts = opts.dup
      inner_opts[:resumable_page_call] = true
      inner_opts[:non_resumable_request] = true
      requested_mode = opts[:force_raster] ? :raster : opts[:text_mode]
      # Cancellation/progress do not need a retained-page journal. These
      # modes use one transaction, so Esc rolls back the entire import. No
      # model/identity is given to this controller and no resume is claimed.
      inner_opts[:run_controller] ||= ImportRunControl::Controller.new(
        :pages => [],
        :requested_mode => requested_mode,
        :cancel_probe => opts[:cancel_probe] ||
          ImportRunControl::EscapeCancelProbe.new,
        :status_sink => import_status_sink(opts)
      )
      ImportRunControl.active_controller = inner_opts[:run_controller]
      run_pipeline(model, source_path, inner_opts)
    rescue ImportRunControl::ImportCancelled => error
      # The inner pipeline confirms rollback before this result is built.
      # A RollbackFailure remains terminal and is never reported cancelled.
      Logger.info('Pipeline', 'Import stopped with Esc; the open operation was rolled back.')
      result = stopped_without_changes(source_path, 'stopped with Esc; model unchanged')
      result.merge(
        :resume_supported => false,
        :snapshot => error.snapshot,
        :requested_text_mode => requested_mode,
        :text_mode => opts[:text_mode],
        :import_mode => opts[:import_mode]
      )
    end

    def self.confirm_page_complexity!(opts, page_num, path_count, text_count)
      controller = opts.is_a?(Hash) ? opts[:run_controller] : nil
      return nil unless controller && controller.respond_to?(:assess)
      assessment = controller.assess(
        :paths => path_count.to_i,
        :text_items => text_count.to_i
      )
      return assessment if assessment[:class] == :normal

      message = ImportDialog.complexity_confirmation_message(assessment)
      callback = opts[:complexity_confirm]
      # Starting the import is the consent. A large page is logged and built.
      # Esc still cancels through the run controller. An injected callback may
      # still decline; the operator UI does not ask again for each page.
      decision = if callback.respond_to?(:call)
                   callback.call(assessment, message)
                 else
                   Logger.info(
                     'Pipeline',
                     "Page #{page_num}: #{assessment[:class]} workload; " \
                     'continuing without a per-page confirmation. ' \
                     "#{message.gsub(/\s+/, ' ')}"
                   )
                   true
                 end
      accepted = decision == true
      accepted ||= defined?(IDOK) && decision == IDOK
      return assessment if accepted

      snapshot = controller.progress(
        :complexity_confirmation,
        :page => page_num, :completed => 0, :total => 1
      )
      raise ImportRunControl::ImportCancelled.new(
        controller.retained_pages, page_num, snapshot
      )
    end

    # Keep exact per-span representation bookkeeping out of the ordinary page
    # geometry collection. RepresentationFidelity snapshots the collection it
    # receives for every source span; using the page group's entities therefore
    # rescanned every imported edge and face once per span. A dedicated
    # page-owned container preserves coordinates and ownership while making
    # those snapshots proportional to delivered text representations only.
    def self.create_text_representation_container!(parent_entities, page_num,
                                                   mode, layer)
      unless parent_entities && parent_entities.respond_to?(:add_group)
        raise RepresentationFidelity::ContractError,
              "Page #{page_num}: text representation container unavailable"
      end

      container = parent_entities.add_group
      unless container && container.respond_to?(:entities)
        raise RepresentationFidelity::ContractError,
              "Page #{page_num}: text representation container creation failed"
      end

      normalized_mode = normalize_text_renderer_mode(mode)
      label = normalized_mode == :glyphs ? 'Glyphs' : 'Geometry'
      container.name = "PDF #{label} Text Page #{page_num}" \
        if container.respond_to?(:name=)
      container.layer = layer if layer && container.respond_to?(:layer=)
      if container.respond_to?(:set_attribute)
        dict = 'BC_PDF_Importer'
        container.set_attribute(dict, 'representation_container', true)
        container.set_attribute(dict, 'page_number', page_num.to_i)
        container.set_attribute(dict, 'representation', normalized_mode.to_s)
      end
      container
    end

    def self.safe_find_pdftocairo
      SvgTextRenderer.find_pdftocairo
    rescue StandardError => e
      Logger.warn("Raster", "pdftocairo lookup failed: #{e.message}")
      nil
    end

    # A missing SVG helper may block only a page that actually needs it. The
    # old import-wide preflight stopped Geometry/Glyphs/3D Text even when every
    # selected page had no text and already had ordinary vector/image content.
    # That was a false roadblock: there is no requested text artifact to render
    # on such a page. Empty pages still require SVG source inspection so hidden
    # renderer-visible content is never silently omitted.
    def self.svg_renderer_required_for_page?(requested_mode, import_text,
                                             text_items,
                                             source_inspection_required = false)
      return false unless import_text == true
      mode = normalize_text_renderer_mode(requested_mode)
      return false unless [:geometry, :glyphs, :text3d].include?(mode)

      !Array(text_items).empty? || source_inspection_required == true
    end

    SVG_RENDERER_REMEDY =
      'The free PDF text helper (Poppler or MuPDF) could not run, so this ' \
      "page's text was left out; lines, fills and pictures were kept. " \
      'Install Poppler or MuPDF and expose it on PATH, or configure ' \
      'BC_PDFTOCAIRO_PATH / BC_MUTOOL_PATH, then open Extensions > PDF ' \
      'Vector Importer > Compatibility Report to verify detection.'.freeze

    # Owner ruling 2026-10-05 (deliver, step down, report): a missing text
    # helper no longer costs the page. Returns false and flags the stats;
    # the caller turns this page's helper-based text off, keeps its lines,
    # fills and pictures, and lists every text item as not delivered with
    # reason 'renderer_missing'. No modal here: this runs per page.
    def self.enforce_svg_renderer_available!(model, stats, requested_text_mode)
      return true if SvgTextRenderer.svg_renderer_available?

      stats[:svg_renderer_missing] = true if stats.is_a?(Hash)
      requested_label = case normalize_text_renderer_mode(requested_text_mode)
                        when :glyphs then 'Glyphs'
                        when :text3d then '3D Text'
                        else 'Geometry'
                        end
      Logger.warn(
        'Pipeline',
        "#{requested_label} text was requested, but the free Poppler/MuPDF " \
        "SVG renderer is unavailable. #{SVG_RENDERER_REMEDY}"
      )
      false
    end

    def self.record_text_renderer(stats, page_num, attrs)
      stats[:text_renderers] ||= []
      stats[:page_text_sources] ||= {}
      entry = { page: page_num }
      attrs.each { |k, v| entry[k] = v } if attrs.respond_to?(:each)
      if stats[:page_text_sources][page_num] && !entry.key?(:text_source)
        entry[:text_source] = stats[:page_text_sources][page_num]
      end
      stats[:text_renderers] << entry
    end

    def self.merge_text_attempts!(stats, attempts)
      stats[:text_attempts] ||= []
      Array(attempts).each do |attempt|
        raise RepresentationFidelity::ContractError,
              'text attempt is not a Hash' unless attempt.is_a?(Hash)
        stats[:text_attempts] << attempt
      end
      true
    end

    def self.record_fallback_transitions!(stats, page_num, transitions)
      stats[:fallback_transitions] ||= []
      Array(transitions).each do |transition|
        raise RepresentationFidelity::ContractError,
              'fallback transition is not a Hash' unless transition.is_a?(Hash)
        entry = transition.dup
        entry[:page] = page_num.to_i
        stats[:fallback_transitions] << entry
        Logger.warn(
          'RepresentationFidelity',
          "Page #{page_num} #{entry[:source_span_id]}: " \
          "#{entry[:from_mode]} -> #{entry[:to_mode]} " \
          "(#{entry[:reason_code]}; affirmative item proof)"
        )
      end
      true
    end

    def self.normalized_missing_font_names(values)
      Array(values).map { |value| value.to_s.strip }.reject do |value|
        value.empty?
      end
    end

    def self.svg_source_context(svg_document, page_num, failure_info = {})
      document = svg_document.is_a?(Hash) ? svg_document : {}
      failures = []
      reason = failure_info.is_a?(Hash) ? failure_info[:reason].to_s.strip : ''
      unless reason.empty?
        failures << {
          :scope => :page, :page_number => page_num.to_i,
          :reason_code => :renderer_runtime_error, :detail => reason
        }
      end
      missing_fonts = normalized_missing_font_names(document[:missing_fonts])
      missing_languages = normalized_missing_font_names(
        document[:missing_language_packs]
      )
      render_status = document[:svg].to_s.empty? ? :failed : :complete
      # Proven unused startup warnings are classified at the renderer boundary.
      # Remaining missing fonts/language packs cannot certify absence of ink.
      # Named font gaps can still be attributed to individual known fonts by
      # the item renderer; generic language/runtime failures stay page-scoped.
      unless missing_fonts.empty? && missing_languages.empty?
        failures << {
          :scope => :page, :page_number => page_num.to_i,
          :reason_code => :font_inventory_runtime_error,
          :missing_fonts => missing_fonts,
          :missing_language_packs => missing_languages
        }
        Logger.warn(
          'Pipeline',
          "Page #{page_num.to_i}: renderer listed " \
          "missing_fonts=#{missing_fonts.inspect} " \
          "missing_language_packs=#{missing_languages.inspect}; " \
          'spans with source outlines can still certify 3D Text'
        )
      end
      inventory_complete = render_status == :complete && failures.empty?
      {
        :importer_id => RepresentationFidelity::IMPORTER_ID,
        :page_number => page_num.to_i,
        :renderer => document[:renderer],
        :render_status => render_status,
        :font_inventory_status => inventory_complete ? :complete : :failed,
        :missing_fonts => missing_fonts,
        :missing_language_packs => missing_languages,
        :page_failures => failures
      }
    end

    def self.page_level_text_delivery_failures(failures)
      Array(failures).select do |failure|
        next true unless failure.respond_to?(:[])
        source_id = (failure[:source_span_id] || failure['source_span_id']).to_s
        source_id.empty?
      end
    end

    def self.item_level_text_delivery_failures(failures)
      Array(failures) - page_level_text_delivery_failures(failures)
    end

    def self.map_text_renderer_failures(failures)
      Array(failures).map do |failure|
        unless failure.respond_to?(:[])
          next {
            :source_span_id => nil,
            :reason => 'unreported failure',
            :detail => ''
          }
        end
        {
          :source_span_id => failure[:source_span_id] || failure['source_span_id'],
          :reason => (
            failure[:reason] || failure['reason'] ||
            failure[:reason_code] || failure['reason_code']
          ).to_s,
          :detail => (failure[:detail] || failure['detail']).to_s
        }
      end
    end

    def self.record_uncertified_text_spans!(stats, page_num, failures,
                                            log_each = true)
      return true unless stats.is_a?(Hash)
      stats[:text_delivery_failures] ||= []
      map_text_renderer_failures(failures).each do |mapped|
        source_id = mapped[:source_span_id].to_s
        source_id = 'unidentified source span' if source_id.empty?
        reason = mapped[:reason].to_s
        reason = 'unreported failure' if reason.empty?
        detail = mapped[:detail].to_s
        stats[:text_delivery_failures] << {
          :page => page_num.to_i,
          :source_span_id => source_id,
          :reason => reason,
          :detail => detail,
          :certified => false
        }
        next unless log_each
        Logger.warn(
          'Pipeline',
          "Page #{page_num} #{source_id}: requested text was not certified " \
          "(#{reason}#{detail.empty? ? '' : ': ' + detail}); geometry and " \
          'certified text remain; no glyph substitution was used'
        )
      end
      true
    end

    # ── Owner ruling 2026-10-05: deliver, step down, report ──────────────
    # A text problem never costs the page. When a text stage fails, the
    # page's lines, fills and pictures stay; whatever that stage created is
    # erased; and every text item it was delivering is listed as not
    # delivered, with the reason, in the report, Import Health and the
    # end-of-import status line. Stops that must end the import still
    # propagate (Esc, an uncertain rollback, a changed resume journal, a
    # batch-policy stop), and a cleanup that cannot be verified still rolls
    # the page back exactly as before. Geometry-builder and host failures
    # are not wrapped: the page rescue in run_pipeline still rolls them back.
    def self.terminal_import_error?(error)
      return true if error.is_a?(ImportRunControl::ImportCancelled)
      return true if error.is_a?(ImportRunControl::ResumeMismatch)
      error.class.name.to_s =~ /NoninteractiveError\z/ ? true : false
    end

    def self.text_stage_entity_list(entities)
      entities.respond_to?(:to_a) ? entities.to_a : []
    end

    def self.text_stage_entity_count(entities)
      return entities.length if entities.respond_to?(:length)
      text_stage_entity_list(entities).length
    end

    # Array lengths and counters only: a failed stage appends rows and adds
    # to counters, and both are put back so the report never claims an
    # entity the step-down erased. Arrays the failed stage created are
    # dropped; hashes (timings) are left as they are.
    def self.text_stage_stats_snapshot(stats)
      return nil unless stats.is_a?(Hash)
      snapshot = {}
      stats.each do |key, value|
        snapshot[key] = if value.is_a?(Array)
                          [:array, value.length]
                        elsif value.is_a?(Numeric)
                          [:number, value]
                        else
                          [:other]
                        end
      end
      snapshot
    end

    def self.restore_text_stage_stats!(stats, snapshot)
      return stats unless stats.is_a?(Hash) && snapshot.is_a?(Hash)
      stats.keys.each do |key|
        saved = snapshot[key]
        if saved.nil?
          stats.delete(key) if stats[key].is_a?(Array)
          next
        end
        case saved[0]
        when :array
          value = stats[key]
          if value.is_a?(Array) && value.length > saved[1]
            value.slice!(saved[1], value.length - saved[1])
          end
        when :number
          stats[key] = saved[1]
        end
      end
      stats
    end

    def self.safe_text_source_id(item)
      RepresentationFidelity.source_span_id(item)
    rescue StandardError
      nil
    end

    TEXT_STEP_DOWN_REASON_TEXT = {
      'renderer_missing' => 'the free PDF text helper could not run',
      'text_not_read' => 'the text in this PDF could not be read',
      'text_stage_failed' => 'a text step failed',
      'text_item_failed' => 'a text item failed'
    }.freeze

    def self.text_step_down_reason_text(reason_code)
      TEXT_STEP_DOWN_REASON_TEXT[reason_code.to_s] ||
        reason_code.to_s.tr('_', ' ')
    end

    # Lists every item the failed stage was delivering (one row per item; a
    # page-scoped row when the items are not known) and one summary row.
    def self.record_text_step_down!(stats, page_num, mode, items, reason_code,
                                    detail)
      return true unless stats.is_a?(Hash)
      detail = detail.to_s.gsub(/\s+/, ' ').strip[0, 400]
      rows = Array(items).map do |item|
        { :source_span_id => safe_text_source_id(item),
          :reason => reason_code.to_s, :detail => detail }
      end
      if rows.empty?
        rows << { :source_span_id => nil, :reason => reason_code.to_s,
                  :detail => detail }
      end
      record_text_step_down_rows!(stats, page_num, mode, rows, reason_code,
                                  detail)
    end

    # Failure rows that already carry their own reason (for example the
    # builder's per-item failures) plus the one summary row.
    def self.record_text_step_down_rows!(stats, page_num, mode, rows,
                                         reason_code, detail)
      return true unless stats.is_a?(Hash)
      rows = Array(rows)
      detail = detail.to_s.gsub(/\s+/, ' ').strip[0, 400]
      record_uncertified_text_spans!(stats, page_num, rows, rows.length <= 20)
      stats[:text_step_downs] ||= []
      stats[:text_step_downs] << {
        :page => page_num.to_i,
        :requested_mode => normalize_text_renderer_mode(mode) || mode,
        :reason_code => reason_code.to_s,
        :item_count => rows.length,
        :detail => detail,
        :page_kept => true
      }
      Logger.warn(
        'Pipeline',
        "Page #{page_num}: #{rows.length} text item(s) could not be " \
        "delivered (#{text_step_down_reason_text(reason_code)}" \
        "#{detail.empty? ? '' : ': ' + detail}). The rest of the page " \
        'was kept; the items are listed in the import report.'
      )
      true
    end

    # A page item delivered in a lesser form (or left out) while the page
    # itself was kept. Listed in the report and the status line.
    def self.record_page_step_down!(stats, page_num, item, reason_code, detail)
      return true unless stats.is_a?(Hash)
      detail = detail.to_s.gsub(/\s+/, ' ').strip[0, 400]
      stats[:page_step_downs] ||= []
      stats[:page_step_downs] << {
        :page => page_num.to_i,
        :item => item.to_s,
        :reason_code => reason_code.to_s,
        :detail => detail,
        :page_kept => true
      }
      Logger.warn(
        'Pipeline',
        "Page #{page_num}: #{item.to_s.tr('_', ' ')} stepped down " \
        "(#{reason_code}): #{detail}. The rest of the page was kept."
      )
      true
    end

    # A page stage that only refines what is already built (it changes each
    # item completely or leaves it untouched, and undoes an item it cannot
    # finish) steps down instead of costing the page: the page keeps its
    # items in their plainer form and the step-down is listed. Returns true
    # when the stage completed. Terminal stops still propagate.
    def self.keep_page_on_page_stage_failure(stats, page_num, item,
                                             reason_code, detail)
      yield
      true
    rescue StandardError => error
      raise if terminal_import_error?(error)
      record_page_step_down!(
        stats, page_num, item, reason_code,
        "#{detail} (#{error.message.to_s.gsub(/\s+/, ' ')[0, 200]})"
      )
      false
    end

    # A page with nothing left in it after its text stepped down is not
    # kept: the host would purge the empty group at commit and break the
    # resume journal. It fails like before (rolled back, listed, resumable).
    def self.ensure_kept_page_has_content!(page_group, page_num, stats,
                                           failures_before)
      return true unless page_group && page_group.respond_to?(:entities)
      return true unless Array(stats[:text_delivery_failures]).length >
                         failures_before.to_i
      return true unless text_stage_entity_count(page_group.entities) == 0
      raise RepresentationFidelity::ContractError,
            "Page #{page_num}: nothing on this page could be delivered " \
            '(its text was not delivered and it has no lines, fills or ' \
            'pictures).'
    end

    TEXT_STAGE_OWNER_KEYS = %w[
      source_span_id decorative_source_span_id source_unit_id
    ].freeze
    TEXT_STAGE_CONTAINER_KEYS = %w[
      representation_container decorative_text_container source_claim_root
    ].freeze

    # Whether an entity was made by a text stage for this owner: one source
    # item id, a list of ids, or :any_text (every text-owned entity; used
    # only where the page held no text before the stage ran).
    def self.text_stage_owned_by?(entity, owner)
      return false unless entity.respond_to?(:get_attribute)
      dictionary = 'BC_PDF_Importer'
      if owner == :source_unit
        return !entity.get_attribute(dictionary, 'source_unit_id', nil).to_s.empty?
      end
      if owner == :any_text
        return true if TEXT_STAGE_CONTAINER_KEYS.any? do |key|
          entity.get_attribute(dictionary, key, nil) == true
        end
        return TEXT_STAGE_OWNER_KEYS.any? do |key|
          !entity.get_attribute(dictionary, key, nil).to_s.empty?
        end
      end
      ids = Array(owner).map { |value| value.to_s }.reject(&:empty?)
      return false if ids.empty?
      %w[source_span_id decorative_source_span_id].any? do |key|
        ids.include?(entity.get_attribute(dictionary, key, nil).to_s)
      end
    rescue StandardError
      false
    end

    # Runs one text stage. Returns true when it delivered, false when it
    # stepped down (page kept, items listed).
    #   :parent      - the entity collection the stage builds in.
    #   :owner       - who owns what the stage builds there: a source item id,
    #                  a list of ids, :source_unit (the unclaimed source
    #                  glyphs), or :any_text. Only a count is taken up
    #                  front; on failure the owned entities are erased and the
    #                  count must come back exactly, or the page rolls back.
    #   :items       - the text items to list when the stage fails.
    #   :reason_code - why, for the report.
    def self.keep_page_on_text_failure(stats, page_num, mode, options = {})
      parent = options[:parent]
      owner = options[:owner]
      before_count = parent ? text_stage_entity_count(parent) : nil
      snapshot = text_stage_stats_snapshot(stats)
      yield
      true
    rescue StandardError => error
      raise if terminal_import_error?(error)
      begin
        if parent && text_stage_entity_count(parent) != before_count
          owned = text_stage_entity_list(parent).select do |entity|
            text_stage_owned_by?(entity, owner)
          end
          RepresentationFidelity.erase_owned!(parent, owned) unless owned.empty?
          unless text_stage_entity_count(parent) == before_count
            raise RepresentationFidelity::ContractError,
                  'the failed text step left entities it could not identify'
          end
        end
      rescue StandardError => cleanup_error
        raise RepresentationFidelity::ContractError,
              "Page #{page_num}: #{error.message}; the partial text could " \
              "not be removed (#{cleanup_error.message})"
      end
      restore_text_stage_stats!(stats, snapshot)
      record_text_step_down!(
        stats, page_num, mode, options[:items],
        options[:reason_code] || 'text_stage_failed', error.message
      )
      false
    end

    # True when any page kept text items it could not deliver.
    def self.text_step_down_present?(stats)
      return false unless stats.is_a?(Hash)
      !Array(stats[:text_delivery_failures] ||
             stats['text_delivery_failures']).empty?
    end

    def self.retained_item_failures_present?(stats)
      return false unless stats.is_a?(Hash)
      text_step_down_present?(stats) ||
        !Array(stats[:fill_delivery_failures] ||
               stats['fill_delivery_failures']).empty?
    end

    # Pages retained with listed text/fill omissions report 'incomplete' and
    # still count as an imported file. A rolled-back page never uses this path.
    def self.pages_kept_with_step_downs?(stats)
      return false unless stats.is_a?(Hash)
      return false if stats[:cancelled] == true
      return false unless Array(stats[:failed_pages]).empty?
      retained_item_failures_present?(stats)
    end

    def self.failed_item_rung_from_transition(proof)
      raise RepresentationFidelity::ContractError,
            'item fallback transition proof is missing' unless proof.is_a?(Hash)
      {
        :mode => RepresentationFidelity.normalize_mode(proof[:from_mode]),
        :outcome => :failed,
        :reason => (proof[:reason_subtype] || proof[:reason_code]).to_s,
        :created_entity_ids => Array(proof[:created_entity_ids]),
        :cleaned_entity_ids => Array(proof[:cleaned_entity_ids]),
        :resulting_entity_ids => [],
        :cleanup_outcome => proof[:cleanup_outcome],
        :visual_fidelity_verified => false,
        :transition_proof => proof
      }
    end

    def self.append_failed_item_rung!(history, proof)
      rung = failed_item_rung_from_transition(proof)
      mode = rung[:mode]
      raise RepresentationFidelity::ContractError,
            'item fallback transition mode is invalid' unless mode
      existing = Array(history).find do |entry|
        RepresentationFidelity.normalize_mode(entry[:mode]) == mode
      end
      if existing
        unless existing[:outcome].to_s == 'failed'
          raise RepresentationFidelity::ContractError,
                "#{mode} item rung was already completed"
        end
        existing[:transition_proof] ||= proof
        existing[:reason] = rung[:reason] if existing[:reason].to_s.empty?
        existing[:created_entity_ids] ||= rung[:created_entity_ids]
        existing[:cleaned_entity_ids] ||= rung[:cleaned_entity_ids]
        existing[:resulting_entity_ids] = []
        existing[:cleanup_outcome] ||= rung[:cleanup_outcome]
        existing[:visual_fidelity_verified] = false
        return existing
      end
      history << rung
      rung
    end

    def self.prepare_flat_text_fallback_controllers!(text_items)
      prepared = {}
      Array(text_items).each do |item|
        source_id = RepresentationFidelity.source_span_id(item)
        if prepared.key?(source_id)
          raise RepresentationFidelity::ContractError,
                "duplicate flat Text source item #{source_id}"
        end
        proof = RepresentationFidelity.
          flat_editable_text_impossibility_proof(item)
        controller = RepresentationFidelity::FallbackController.new(
          :text, source_id
        )
        controller.advance!(proof)
        prepared[source_id] = {
          :item => item, :proof => proof, :controller => controller
        }
      end
      prepared
    end

    def self.direct_flat_text_3d_attempts!(stats, page_num, text_items, prepared)
      attempts = {}
      Array(text_items).each do |item|
        source_id = RepresentationFidelity.source_span_id(item)
        row = prepared.is_a?(Hash) ? prepared[source_id] : nil
        proof = row.is_a?(Hash) ? row[:proof] : nil
        controller = row.is_a?(Hash) ? row[:controller] : nil
        unless proof.is_a?(Hash) && controller &&
               controller.current_mode == :text3d
          raise RepresentationFidelity::ContractError,
                "#{source_id}: direct Text -> 3D Text proof is unavailable"
        end
        evidence = proof[:evidence]
        unless evidence.is_a?(Hash)
          raise RepresentationFidelity::ContractError,
                "#{source_id}: direct Text capability evidence is unavailable"
        end
        record_fallback_transitions!(
          stats, page_num, controller.transitions
        )
        attempts[source_id] = {
          :source_span_id => source_id,
          :requested_mode => :text,
          :delivered_mode => nil,
          :source_text_sha256 => evidence[:source_text_sha256],
          :source_bbox_pdf => evidence[:source_bbox_pdf],
          :attempt_history => [failed_item_rung_from_transition(proof)]
        }
      end
      attempts
    end

    def self.bind_flat_text_capability_attempt!(attempt, proof)
      unless attempt.is_a?(Hash) && proof.is_a?(Hash)
        raise RepresentationFidelity::ContractError,
              'flat Text attempt/proof binding is unavailable'
      end
      source_id = RepresentationFidelity.source_span_id(
        attempt[:source_span_id]
      )
      controller = RepresentationFidelity::FallbackController.new(
        :text, source_id
      )
      controller.advance!(proof)
      evidence = proof[:evidence]
      mode_ok = RepresentationFidelity.normalize_mode(attempt[:requested_mode]) == :text
      sha_ok = attempt[:source_text_sha256].to_s.downcase ==
               evidence[:source_text_sha256].to_s.downcase
      attempt_bbox = Array(attempt[:source_bbox_pdf])
      evidence_bbox = Array(evidence[:source_bbox_pdf])
      bbox_ok = attempt_bbox.length == 4 && evidence_bbox.length == 4 &&
                (0...4).all? do |idx|
                  RepresentationFidelity.close?(
                    attempt_bbox[idx], evidence_bbox[idx], 1.0e-6
                  )
                end
      unless mode_ok && sha_ok && bbox_ok
        details = {
          :attempt_sha => attempt[:source_text_sha256].to_s,
          :evidence_sha => evidence[:source_text_sha256].to_s,
          :attempt_bbox => attempt_bbox,
          :evidence_bbox => evidence_bbox,
          :mode_ok => mode_ok,
          :sha_ok => sha_ok,
          :bbox_ok => bbox_ok
        }
        raise RepresentationFidelity::ContractError,
              "#{source_id}: flat Text proof conflicts with source attempt: " \
              "#{details.inspect}"
      end
      history = attempt[:attempt_history]
      unless history.is_a?(Array)
        raise RepresentationFidelity::ContractError,
              "#{source_id}: flat Text attempt history is unavailable"
      end
      if history.any? do |entry|
           RepresentationFidelity.normalize_mode(entry[:mode]) == :text
         end
        raise RepresentationFidelity::ContractError,
              "#{source_id}: flat Text capability rung is duplicated"
      end
      history.unshift(failed_item_rung_from_transition(proof))
      true
    end

    def self.bind_flat_text_capability_rows!(attempts, failures, prepared)
      by_id = {}
      Array(attempts).each do |attempt|
        source_id = RepresentationFidelity.source_span_id(
          attempt[:source_span_id]
        )
        row = prepared[source_id]
        raise RepresentationFidelity::ContractError,
              "#{source_id}: flat Text capability proof is missing" unless row
        bind_flat_text_capability_attempt!(attempt, row[:proof])
        by_id[source_id] = attempt
      end
      unless by_id.keys.sort == prepared.keys.sort
        raise RepresentationFidelity::ContractError,
              'flat Text capability attempt set does not equal source set'
      end
      Array(failures).each do |failure|
        source_id = RepresentationFidelity.source_span_id(
          failure[:source_span_id]
        )
        attempt = by_id[source_id]
        raise RepresentationFidelity::ContractError,
              "#{source_id}: flat Text failure has no attempt" unless attempt
        failure[:requested] = :text
        failure[:attempt_history] = attempt[:attempt_history]
      end
      true
    end

    def self.record_source_unit_vector_delivery!(stats, page_num, result)
      mode = result[:mode]
      unless [:glyphs,:geometry].include?(mode) && result[:source_span_id].nil? &&
             result[:source_unit_id].to_s == "svg_glyph_placements:page:#{page_num.to_i}" &&
             [:identity_verified,:placement_verified,:size_verified,:content_verified,
              :physical_geometry_verified,:physical_style_verified,:transform_verified].all? { |key| result[key] == true } &&
             result[:expected_evidence].is_a?(Hash)
        raise RepresentationFidelity::ContractError, 'source-only vector delivery evidence is incomplete'
      end
      ids = [result[:group_entity_id]]
      record = {
        :page => page_num.to_i, :source_unit_id => result[:source_unit_id],
        :placement_indices => result[:placement_indices], :resulting_entity_ids => ids,
        :delivered_mode => mode, :renderer => result[:renderer].to_s,
        :visual_fidelity_verified => true, :source_glyph_identity_verified => true,
        :physical_geometry_verified => true, :physical_style_verified => true,
        :transform_verified => true, :expected_evidence => result[:expected_evidence]
      }
      stats[:source_glyph_physical_deliveries] ||= []
      stats[:source_glyph_physical_deliveries] << record
      stats[:source_provenance_objects] ||= []
      stats[:source_provenance_objects] << record.merge(
        :object_id => result[:source_unit_id], :span_id => nil,
        :source_kind => 'svg_glyph_placement', :semantic_identity_available => false,
        :created_entity_type => mode == :glyphs ? 'glyph_outline' : 'page_path_geometry',
        :source_placement_indices => result[:placement_indices], :source_glyph_ids => result[:glyph_ids])
      record_text_renderer(stats,page_num,
        :renderer => result[:renderer], :mode => mode, :requested_mode => mode,
        :delivered_mode => mode, :count => 1, :source_unit_count => 1,
        :resulting_entity_ids => ids, :degraded => false,
        :unjoined_source_glyph_placement_count => result[:placement_indices].length,
        :visual_fidelity_verified => true)
      stats[:text] = stats[:text].to_i + 1
      stats[:edges] = stats[:edges].to_i + result[:edge_count].to_i
      stats[:faces] = stats[:faces].to_i + result[:face_count].to_i
      record
    end

    def self.record_item_vector_delivery!(stats, page_num, item,
                                          requested_mode, result, history,
                                          transitions)
      source_id = RepresentationFidelity.source_span_id(item)
      delivered_mode = RepresentationFidelity.normalize_mode(result[:mode])
      unless [:glyphs, :geometry].include?(delivered_mode) &&
             result[:source_span_id].to_s == source_id &&
             result[:visual_fidelity_verified] == true &&
             result[:identity_verified] == true &&
             result[:placement_verified] == true &&
             result[:rotation_verified] == true &&
             result[:size_verified] == true &&
             result[:entity_type_verified] == true &&
             result[:visibility_verified] == true &&
             result[:content_verified] == true &&
             result[:physical_geometry_verified] == true &&
             result[:physical_style_verified] == true &&
             result[:transform_verified] == true &&
             result[:expected_evidence].is_a?(Hash)
        raise RepresentationFidelity::ContractError,
              "#{source_id}: item vector delivery evidence is incomplete"
      end
      entity_id = result[:group_entity_id].to_s
      unless RepresentationFidelity.positive_entity_ids([entity_id])
        raise RepresentationFidelity::ContractError,
              "#{source_id}: item vector group identity is invalid"
      end
      completed = {
        :mode => delivered_mode,
        :outcome => :complete,
        :resulting_entity_ids => [entity_id],
        :cleanup_outcome => :not_required,
        :visual_fidelity_verified => true,
        :identity_verified => true,
        :placement_verified => true,
        :rotation_verified => true,
        :width_verified => true,
        :height_verified => true,
        :entity_type_verified => true,
        :visibility_verified => true,
        :content_verified => true,
        :physical_geometry_verified => true,
        :physical_style_verified => true,
        :transform_verified => true,
        :expected_evidence => result[:expected_evidence],
        :physical_entity_ids => Array(result[:physical_entity_ids])
      }
      history << completed
      requested = RepresentationFidelity.normalize_mode(requested_mode)
      source_sha = Digest::SHA256.hexdigest(item.text.to_s)
      expected_sha = RepresentationFidelity.contract_hash_value(
        result[:expected_evidence], :source_text_sha256
      ).to_s.downcase
      unless expected_sha == source_sha
        raise RepresentationFidelity::ContractError,
              "#{source_id}: item vector source text binding conflicts with delivery"
      end
      source_bbox = RepresentationFidelity.strict_source_bbox_pdf(item)
      evidence_bbox = canonical_terminal_text_bbox(
        RepresentationFidelity.contract_hash_value(
          result[:expected_evidence], :source_bbox_pdf
        ), 'item vector delivery'
      )
      unless evidence_bbox && source_bbox == evidence_bbox
        raise RepresentationFidelity::ContractError,
              "#{source_id}: item vector source bbox binding conflicts with delivery"
      end
      attempt = {
        :source_span_id => source_id,
        :requested_mode => requested,
        :delivered_mode => delivered_mode,
        :resulting_entity_ids => [entity_id],
        :visual_fidelity_verified => true,
        :identity_verified => true,
        :placement_verified => true,
        :rotation_verified => true,
        :width_verified => true,
        :height_verified => true,
        :entity_type_verified => true,
        :visibility_verified => true,
        :content_verified => true,
        :physical_geometry_verified => true,
        :physical_style_verified => true,
        :transform_verified => true,
        :source_text_sha256 => source_sha,
        :source_bbox_pdf => source_bbox,
        :source_anchor => result[:expected_evidence][:source_anchor],
        :source_rotation_radians =>
          result[:expected_evidence][:source_rotation_radians],
        :expected_width => result[:expected_evidence][:expected_width],
        :expected_height => result[:expected_evidence][:expected_height],
        :expected_depth => result[:expected_evidence][:expected_depth],
        :source_style_sha256 =>
          result[:expected_evidence][:physical_style_sha256],
        :source_geometry_sha256 =>
          result[:expected_evidence][:physical_geometry_sha256],
        :expected_transform =>
          result[:expected_evidence][:expected_transformation],
        :expected_evidence => result[:expected_evidence],
        :attempt_history => history
      }
      created_type = delivered_mode == :glyphs ? 'glyph_outline' :
        'page_path_geometry'
      renderer = result[:renderer].to_s
      stats[:text_attempts] ||= []
      stats[:text_attempts] << attempt
      stats[:source_provenance_objects] ||= []
      stats[:source_provenance_objects] << {
        :object_id => source_id,
        :span_id => source_id,
        :page => page_num.to_i,
        :source_kind => 'text_span',
        :created_entity_type => created_type,
        :renderer => renderer,
        :resulting_entity_ids => [entity_id],
        :physical_entity_ids => Array(result[:physical_entity_ids]),
        :source_placement_indices => Array(result[:placement_indices]),
        :source_glyph_ids => Array(result[:glyph_ids]),
        # Filled glyph faces + source ink (edges alone rendered hollow).
        :edge_count => result[:edge_count].to_i,
        :face_count => result[:face_count].to_i,
        :hole_count => result[:hole_count].to_i,
        :face_fill_failures => Array(result[:face_fill_failures]),
        :ink_applied => result[:ink_applied] == true,
        :source_ink_material_name => result[:source_ink_material_name],
          :filled_contour_edge_policy => result[:filled_contour_edge_policy],
          :source_fill_only_paint_status => result[:source_fill_only_paint_status],
          :source_fill_only_paint_reason => result[:source_fill_only_paint_reason],
          :source_fill_only_paint_sha256 => result[:source_fill_only_paint_sha256],
          :source_fill_only_original_pdf_sha256 => result[:source_fill_only_original_pdf_sha256],
          :source_fill_only_svg_sha256 => result[:source_fill_only_svg_sha256],
          :source_fill_only_page => result[:source_fill_only_page],
          :hidden_filled_contour_edge_count => result[:hidden_filled_contour_edge_count],
          :hidden_attached_filled_contour_edge_count => result[:hidden_attached_filled_contour_edge_count],
          :hidden_duplicate_filled_contour_edge_count => result[:hidden_duplicate_filled_contour_edge_count],
          :preserved_unqualified_contour_edge_count => result[:preserved_unqualified_contour_edge_count],
          :preserved_unfaced_source_edge_count => result[:preserved_unfaced_source_edge_count],
          :filled_contour_shared_definition_count => result[:filled_contour_shared_definition_count],
        :placement_verified => true,
        :rotation_verified => true,
        :width_verified => true,
        :height_verified => true,
        :entity_type_verified => true,
        :visibility_verified => true,
        :content_verified => true,
        :physical_geometry_verified => true,
        :physical_style_verified => true,
        :transform_verified => true,
        :expected_evidence => result[:expected_evidence],
        :visual_fidelity_verified => true
      }
      record_fallback_transitions!(stats, page_num, transitions)
      record_text_renderer(
        stats, page_num,
        :renderer => result[:renderer],
        :mode => delivered_mode,
        :requested_mode => requested,
        :delivered_mode => delivered_mode,
        :degraded => requested != delivered_mode,
        :reason => requested == delivered_mode ? nil :
          'affirmative item-specific requested-representation impossibility',
        :count => 1,
        :resulting_entity_ids => [entity_id],
        :physical_entity_ids => Array(result[:physical_entity_ids]),
        :edge_count => result[:edge_count].to_i,
        :face_count => result[:face_count].to_i,
        :hole_count => result[:hole_count].to_i,
        :face_fill_failures => Array(result[:face_fill_failures]),
        :ink_applied => result[:ink_applied] == true,
        :source_ink_material_name => result[:source_ink_material_name],
          :filled_contour_edge_policy => result[:filled_contour_edge_policy],
          :source_fill_only_paint_status => result[:source_fill_only_paint_status],
          :source_fill_only_paint_reason => result[:source_fill_only_paint_reason],
          :source_fill_only_paint_sha256 => result[:source_fill_only_paint_sha256],
          :source_fill_only_original_pdf_sha256 => result[:source_fill_only_original_pdf_sha256],
          :source_fill_only_svg_sha256 => result[:source_fill_only_svg_sha256],
          :source_fill_only_page => result[:source_fill_only_page],
          :hidden_filled_contour_edge_count => result[:hidden_filled_contour_edge_count],
          :hidden_attached_filled_contour_edge_count => result[:hidden_attached_filled_contour_edge_count],
          :hidden_duplicate_filled_contour_edge_count => result[:hidden_duplicate_filled_contour_edge_count],
          :preserved_unqualified_contour_edge_count => result[:preserved_unqualified_contour_edge_count],
          :preserved_unfaced_source_edge_count => result[:preserved_unfaced_source_edge_count],
          :filled_contour_shared_definition_count => result[:filled_contour_shared_definition_count],
        :visual_fidelity_verified => true
      )
      stats[:text] = stats[:text].to_i + 1
      stats[:edges] = stats[:edges].to_i + result[:edge_count].to_i
      stats[:faces] = stats[:faces].to_i + result[:face_count].to_i
      true
    end

    def self.record_item_raster_delivery!(stats, page_num, item,
                                          requested_mode, raster, history,
                                          transitions)
      source_id = RepresentationFidelity.source_span_id(item)
      entity_id = raster[:entity_id].to_s
      artifact = raster[:artifact_evidence]
      unless RepresentationFidelity.positive_entity_ids([entity_id]) &&
             raster[:real_raster_verified] == true &&
             raster[:visual_fidelity_verified] == true &&
             artifact.is_a?(Hash) &&
             artifact[:source_span_id].to_s == source_id &&
             artifact[:page_number].to_i == page_num.to_i &&
             artifact[:source_crop_binding_verified] == true &&
             artifact[:page_binding_verified] == true &&
             artifact[:source_pdf_binding_verified] == true &&
             artifact[:source_pdf_sha256].to_s.downcase =~ /\A[0-9a-f]{64}\z/ &&
             artifact[:content_sha256].to_s.downcase =~ /\A[0-9a-f]{64}\z/
        raise RepresentationFidelity::ContractError,
              "#{source_id}: terminal item raster evidence is incomplete"
      end
      completed = {
        :mode => :raster,
        :outcome => :complete,
        :resulting_entity_ids => [entity_id],
        :cleanup_outcome => :not_required,
        :visual_fidelity_verified => true,
        :real_raster_verified => true,
        :source_crop_binding_verified => true,
        :entity_type_verified => true,
        :artifact_evidence => artifact
      }
      history << completed
      requested = RepresentationFidelity.normalize_mode(requested_mode)
      explicit_request = requested == :raster
      source_sha = Digest::SHA256.hexdigest(item.text.to_s)
      source_bbox = RepresentationFidelity.strict_source_bbox_pdf(item)
      attempt = {
        :source_span_id => source_id,
        :requested_mode => requested,
        :delivered_mode => :raster,
        :resulting_entity_ids => [entity_id],
        :visual_fidelity_verified => true,
        :real_raster_verified => true,
        :source_crop_binding_verified => true,
        :entity_type_verified => true,
        :explicit_request => explicit_request,
        :degraded => !explicit_request,
        :source_text_sha256 => source_sha,
        :source_bbox_pdf => source_bbox,
        :artifact_evidence => artifact,
        :attempt_history => history
      }
      record = {
        :page => page_num.to_i,
        :source_span_ids => [source_id],
        :requested_mode => requested,
        :delivered_mode => :raster,
        :created_entity_type => 'raster_image',
        :resulting_entity_ids => [entity_id],
        :real_raster_verified => true,
        :visual_fidelity_verified => true,
        :source_crop_binding_verified => true,
        :explicit_request => explicit_request,
        :degraded => !explicit_request,
        :artifact_evidence => artifact,
        :cleanup_outcome => :not_required,
        :delivery_scope => :item_raster
      }
      stats[:text_attempts] ||= []
      stats[:text_attempts] << attempt
      stats[:terminal_text_delivery_records] ||= []
      stats[:terminal_text_delivery_records] << record
      stats[:raster_delivery_records] ||= []
      stats[:raster_delivery_records] << record.dup
      stats[:raster_fallback_used] = true unless explicit_request
      stats[:text] = stats[:text].to_i + 1
      record_fallback_transitions!(stats, page_num, transitions)
      record_text_renderer(
        stats, page_num,
        :renderer => :ghostscript_real_item_raster,
        :mode => :raster,
        :requested_mode => requested,
        :delivered_mode => :raster,
        :degraded => !explicit_request,
        :reason => explicit_request ?
          'explicit requested item Raster' :
          'affirmative item-specific vector representation impossibility',
        :count => 1,
        :resulting_entity_ids => [entity_id],
        :real_raster_verified => true,
        :source_crop_binding_verified => true,
        :artifact_evidence => artifact
      )
      true
    end

    def self.complete_item_representation_ladder!(
      stats, model, target_entities, pdf_path, page_num, item,
      requested_mode, controller, history, media_box, render_box,
      page_rotation, opts, import_start, y_offset, svg_document,
      text_layer = nil, peer_items = [],
      precomputed_match = nil, precomputed_peer_boxes = nil,
      precomputed_placed = nil, precomputed_pens = nil,
      glyph_component_cache = nil, precomputed_peer_owners = nil
    )
      source_id = RepresentationFidelity.source_span_id(item)
      if opts[:decorative_text_containers] == true &&
         [:glyphs, :geometry].include?(controller.current_mode)
        container = TextDisplayContainer.create!(target_entities, source_id, text_layer)
        begin
          delivery = complete_item_representation_ladder!(
            stats, model, container.entities, pdf_path, page_num, item,
            requested_mode, controller, history, media_box, render_box,
            page_rotation, opts.merge(:decorative_text_containers => false),
            import_start, y_offset, svg_document, text_layer, peer_items,
            precomputed_match, precomputed_peer_boxes, precomputed_placed,
            precomputed_pens, glyph_component_cache, precomputed_peer_owners)
          TextDisplayContainer.verify_claim!(container)
          return delivery
        rescue StandardError
          RepresentationFidelity.erase_owned!(target_entities, [container])
          raise
        end
      end
      context = svg_source_context(svg_document, page_num, {})
      while [:glyphs, :geometry].include?(controller.current_mode)
        mode = controller.current_mode
        paint = source_fill_only_paint_for_page!(stats,opts,page_num,svg_document)
        result = SvgItemRepresentationRenderer.render_svg(
          target_entities, svg_document[:svg], media_box, item, mode,
          :scale => opts[:scale],
          :svg_page_box => render_box,
          :page_rotation => page_rotation,
          :y_offset => 0.0,
          :layer => text_layer,
          :peer_items => peer_items,
           :source_context => context,
           :source_fill_only_paint => paint[:proof],
           :source_fill_only_paint_binding => paint[:binding],
           :precomputed_match => precomputed_match,
           :precomputed_peer_boxes => precomputed_peer_boxes,
           :precomputed_placed => precomputed_placed,
           :precomputed_pens => precomputed_pens,
           :precomputed_peer_owners => precomputed_peer_owners,
           :model => model,
           :glyph_component_cache => glyph_component_cache,
           :progress_callback => opts[:progress_callback],
           :keep_id_names => opts[:keep_id_names] == true
        )
        unless result.is_a?(Hash) && Array(result[:failures]).empty?
          raise RepresentationFidelity::ContractError,
                "#{source_id}: #{mode} item renderer failed generically"
        end
        if result[:ok] == true
          begin
            transformed = apply_and_verify_page_representation_transform(
              result[:group], media_box, opts[:scale], page_rotation, y_offset,
              result
            )
            unless transformed &&
                   SvgItemRepresentationRenderer.verify_transformed_delivery!(
                     result
                   )
              raise RepresentationFidelity::ContractError,
                    "#{source_id}: #{mode} item page transform was not verified"
            end
            SvgItemRepresentationRenderer.finalize_source_evidence!(
              result, item, page_rotation
            )
            return record_item_vector_delivery!(
              stats, page_num, item, requested_mode, result, history,
              controller.transitions
            )
          rescue StandardError => error
            cleanup = RepresentationFidelity.erase_owned!(
              target_entities, [result[:group]]
            )
            raise RepresentationFidelity::ContractError,
                  "#{source_id}: #{mode} item delivery failed after creation: " \
                  "#{error.message}; cleaned #{cleanup.join(', ')}"
          end
        end
        proof = result[:transition_proof]
        controller.advance!(proof)
        append_failed_item_rung!(history, proof)
      end

      unless controller.current_mode == :raster && controller.terminal?
        raise RepresentationFidelity::ContractError,
              "#{source_id}: item representation ladder did not reach Raster"
      end
      source_bounds = item_raster_source_bounds!(
        pdf_path, page_num, item, peer_items, media_box, render_box,
        page_rotation, opts, svg_document
      )
      raster = verified_item_raster_entity!(
        model, target_entities, pdf_path, page_num, item, media_box, opts,
        import_start, y_offset, page_rotation, source_bounds
      )
      begin
        record_item_raster_delivery!(
          stats, page_num, item, requested_mode, raster, history,
          controller.transitions
        )
      rescue StandardError => error
        cleanup = RepresentationFidelity.erase_owned!(
          target_entities, [raster[:entity]]
        )
        raise RepresentationFidelity::ContractError,
              "#{source_id}: terminal item Raster recording failed: " \
              "#{error.message}; cleaned #{cleanup.join(', ')}"
      end
    end

    def self.prepare_item_page_match_and_peer_boxes(
      svg, media_box, text_items, opts, render_box, y_offset = 0.0,
      page_rotation = 0
    )
      base_opts = {
        :scale => opts[:scale],
        :svg_page_box => render_box,
        :page_rotation => page_rotation,
        :y_offset => y_offset.to_f
      }
      placed = CairoGlyphSource.model_space_loops(svg, media_box, base_opts)
      pens = Array(placed).map do |entry|
        CairoGlyphSource.placement_pen_record(entry)
      end
      match = CairoGlyphSource.match_spans(pens, text_items, media_box)

      base_x = media_box.is_a?(Array) ? media_box[0].to_f : 0.0
      base_y = media_box.is_a?(Array) ? media_box[1].to_f : 0.0
      peer_boxes = {}
      Array(text_items).each do |item|
        source_id = RepresentationFidelity.source_span_id(item)
        box = CairoGlyphSource.item_bbox_media_relative(item, base_x, base_y)
        next unless box
        x0, x1 = [box[0].to_f, box[2].to_f].minmax
        y0, y1 = [box[1].to_f, box[3].to_f].minmax
        # Ownership uses the extractor bbox, not the matcher halo. Expanding
        # these boxes by SPAN_MATCH_TOLERANCE_PT double-counted packed shop-
        # drawing neighbors and discarded whole spans for one overlapping pen.
        peer_boxes[source_id] = [x0, y0, x1, y1]
      end

      peer_owners =
        SvgItemRepresentationRenderer.build_placement_peer_owners(
          pens, peer_boxes
        )
      [match, peer_boxes, placed, pens, peer_owners]
    end

    def self.item_raster_crop_geometry(item, media_box, page_rotation, dpi,
                                       padding_points = 1.5, page_pixel_size = nil,
                                       source_bounds = nil)
      unless media_box.is_a?(Array) && media_box.length >= 4
        raise RepresentationFidelity::ContractError,
              'item raster MediaBox is unavailable'
      end
      base_x = media_box[0].to_f
      base_y = media_box[1].to_f
      relative = CairoGlyphSource.item_bbox_media_relative(item, base_x, base_y)
      unless relative && relative.length >= 4
        raise RepresentationFidelity::ContractError,
              'item raster source bbox is unavailable'
      end
      x0 = relative[0].to_f + base_x
      y0 = relative[1].to_f + base_y
      x1 = relative[2].to_f + base_x
      y1 = relative[3].to_f + base_y
      x0, x1 = [x0, x1].minmax
      y0, y1 = [y0, y1].minmax
      pad = [padding_points.to_f, 0.0].max
      min_x, max_x = [media_box[0].to_f, media_box[2].to_f].minmax
      min_y, max_y = [media_box[1].to_f, media_box[3].to_f].minmax
      source_box = [
        [x0 - pad, min_x].max, [y0 - pad, min_y].max,
        [x1 + pad, max_x].min, [y1 + pad, max_y].min
      ]
      if source_bounds
        ItemRasterSourceBounds.validate!(source_bounds,
          :canonical_source_box => [x0, y0, x1, y1],
          :source_span_id => RepresentationFidelity.source_span_id(item),
          :source_text_sha256 => Digest::SHA256.hexdigest(item.text.to_s))
        limit = ItemRasterSourceBounds.value(source_bounds, :max_crop_padding_points)
        pad = [pad, limit].min if limit
        source_box = ItemRasterSourceBounds.requested_box!(
          source_bounds, media_box, page_rotation, pad)
      end
      display_box = PageTransform.transform_bbox(
        source_box[0], source_box[1], source_box[2], source_box[3],
        media_box, page_rotation
      )
      display_width = display_box[2] - display_box[0]
      display_height = display_box[3] - display_box[1]
      unless display_width > 0.0 && display_height > 0.0
        raise RepresentationFidelity::ContractError,
              'item raster source bbox is empty'
      end
      page_width = PageTransform.effective_width(media_box, page_rotation)
      page_height = PageTransform.effective_height(media_box, page_rotation)
      pixels_per_point = dpi.to_f / 72.0
      raise RepresentationFidelity::ContractError,
            'item raster DPI must be positive' unless pixels_per_point > 0.0
      page_pixel_size ||= [
        (page_width * pixels_per_point).round,
        (page_height * pixels_per_point).round
      ]
      unless page_pixel_size.is_a?(Array) && page_pixel_size.length == 2 &&
             page_pixel_size.all? { |value| value.is_a?(Integer) && value > 0 }
        raise RepresentationFidelity::ContractError,
              'item raster rendered page dimensions are invalid'
      end
      pixel_width, pixel_height = page_pixel_size
      pixel_x0 = [(display_box[0] * pixels_per_point).floor, 0].max
      pixel_y0 = [(pixel_height - display_box[3] * pixels_per_point).floor, 0].max
      pixel_x1 = [(display_box[2] * pixels_per_point).ceil, pixel_width].min
      pixel_y1 = [(pixel_height - display_box[1] * pixels_per_point).ceil, pixel_height].min
      unless pixel_x1 > pixel_x0 && pixel_y1 > pixel_y0
        raise RepresentationFidelity::ContractError,
              'item raster source bbox is outside the rendered canvas'
      end

      # The PNG contains whole page pixels. Place those exact pixel boundaries,
      # preserving the renderer's DPI pitch and decoded-height Y origin. Never
      # fit the rounded device canvas back into a fractional-point MediaBox.
      requested_source_box = source_box
      display_box = [pixel_x0 / pixels_per_point,
                     (pixel_height - pixel_y1) / pixels_per_point,
                     pixel_x1 / pixels_per_point,
                     (pixel_height - pixel_y0) / pixels_per_point]
      corners = [[display_box[0], display_box[1]],
                 [display_box[2], display_box[3]]].map do |x, y|
        PageTransform.inverse_transform_point(x, y, media_box, page_rotation)
      end
      xs, ys = corners.map { |point| point[0] }, corners.map { |point| point[1] }
      source_box = [xs.min, ys.min, xs.max, ys.max]
      display_width = display_box[2] - display_box[0]
      display_height = display_box[3] - display_box[1]
      geometry = {
        :source_box => source_box,
        :media_box => media_box.dup,
        :requested_source_box => requested_source_box,
        :page_pixel_size => page_pixel_size.dup,
        :display_box => display_box,
        :display_width => display_width,
        :display_height => display_height,
        :page_rotation => PageTransform.normalize_rotation(page_rotation),
        :dpi => dpi.to_i,
        :pixel_crop => [
          pixel_x0, pixel_y0,
          [pixel_x1 - pixel_x0, 1].max,
          [pixel_y1 - pixel_y0, 1].max
        ]
      }
      if source_bounds
        geometry[:source_bounds_evidence] = source_bounds
        geometry[:source_crop_padding_points] = pad
      end
      geometry
    end

    def self.item_raster_source_bounds!(pdf_path, page_num, item, peers,
                                         media_box, render_box, rotation,
                                         opts, svg_document)
      source_sha = cached_source_pdf_sha256!(opts, pdf_path)
      cache = opts[:item_raster_source_bounds_cache] ||= {}
      key = [source_sha, page_num.to_i, media_box, render_box,
             PageTransform.normalize_rotation(rotation)]
      key << :internal_text if opts[:internal_raster_fonts]
      unless cache.key?(key)
        items = {}
        ([item] + Array(peers)).each do |source|
          sid = RepresentationFidelity.source_span_id(source)
          items[sid] ||= source
        end
        cache[key] = ItemRasterSourceBounds.prepare(
          svg_document, items.values, media_box, render_box, rotation,
          page_num, source_sha, opts[:internal_raster_fonts])
        ImportRunControl.heartbeat!(:page_picture)
      end
      sid = RepresentationFidelity.source_span_id(item)
      evidence = cache[key][sid]
      if opts[:internal_raster_fonts] && !source_text_bbox_complete?(item)
        reason = evidence && evidence[:reason]
        unless evidence && evidence[:canonical_box_basis] == 'internal_show_source_glyphs'
          raise RepresentationFidelity::ContractError,
                "#{sid}: no verified source glyph bounds for internal Raster text (#{reason || 'missing source evidence'})"
        end
        box = ItemRasterSourceBounds.validate!(evidence, :source_span_id => sid,
          :source_text_sha256 => Digest::SHA256.hexdigest(item.text.to_s),
          :source_pdf_sha256 => source_sha, :page_number => page_num.to_i)
        item.bbox_x0, item.bbox_y0, item.bbox_x1, item.bbox_y1 = box
        return evidence
      end
      begin
        ItemRasterSourceBounds.validate!(evidence,
          :canonical_source_box => ItemRasterSourceBounds.canonical_box(item, media_box),
          :source_span_id => sid,
          :source_text_sha256 => Digest::SHA256.hexdigest(item.text.to_s))
        evidence
      rescue RepresentationFidelity::ContractError
        raise if opts[:internal_raster_fonts]
        ItemRasterSourceBounds.base(item, media_box, render_box, rotation,
          page_num, source_sha, 'source_bounds_cache_item_mismatch')
      end
    end

    def self.complete_text3d_item_fallbacks!(
      stats, model, target_entities, pdf_path, page_num, text_items,
      media_box, render_box, page_rotation, opts, import_start, y_offset,
      svg_document, initial_proofs, requested_mode = :text3d,
      prepared_controllers = nil
    )
      items_by_id = {}
      Array(text_items).each do |item|
        items_by_id[RepresentationFidelity.source_span_id(item)] = item
      end
      proofs_by_id = {}
      Array(initial_proofs).each do |proof|
        source_id = RepresentationFidelity.source_span_id(proof[:source_span_id])
        raise RepresentationFidelity::ContractError,
              "duplicate initial fallback proof for #{source_id}" if
          proofs_by_id.key?(source_id)
        proofs_by_id[source_id] = proof
      end

      precomputed_match, precomputed_peer_boxes,
        precomputed_placed, precomputed_pens =
        prepare_item_page_match_and_peer_boxes(
          svg_document[:svg], media_box, text_items, opts, render_box, 0.0,
          page_rotation
        )
      glyph_component_cache = {}

      step_down_index = 0
      proofs_by_id.each do |source_id, initial_proof|
        ImportRunControl.progress!(
          :text_step_down, step_down_index, proofs_by_id.length, page_num
        )
        step_down_index += 1
        item = items_by_id[source_id]
        raise RepresentationFidelity::ContractError,
              "fallback proof has no source item #{source_id}" unless item
        prepared = prepared_controllers.is_a?(Hash) ?
          prepared_controllers[source_id] : nil
        controller = prepared.is_a?(Hash) ? prepared[:controller] : nil
        controller ||= RepresentationFidelity::FallbackController.new(
          requested_mode, source_id
        )
        unless controller.current_mode == :text3d
          raise RepresentationFidelity::ContractError,
                "#{source_id}: controller is not at the 3D Text rung"
        end
        history = []
        if prepared.is_a?(Hash)
          append_failed_item_rung!(history, prepared[:proof])
        end
        controller.advance!(initial_proof)
        append_failed_item_rung!(history, initial_proof)
        complete_item_representation_ladder!(
          stats, model, target_entities, pdf_path, page_num, item,
          requested_mode,
          controller, history, media_box, render_box, page_rotation, opts,
          import_start, y_offset, svg_document, nil,
          Array(text_items).reject do |peer|
            RepresentationFidelity.source_span_id(peer) == source_id
          end,
          precomputed_match, precomputed_peer_boxes,
          precomputed_placed, precomputed_pens, glyph_component_cache
        )
      end
      true
    end

    def self.complete_label_item_fallbacks!(
      stats, model, target_entities, pdf_path, page_num, text_items,
      media_box, render_box, page_rotation, opts, import_start, y_offset,
      svg_document, failures, prior_attempts, text_layer,
      all_page_text_items = nil, requested_mode = :labels,
      prepared_controllers = nil
    )
      items_by_id = {}
      Array(text_items).each do |item|
        source_id = RepresentationFidelity.source_span_id(item)
        if items_by_id.key?(source_id)
          raise RepresentationFidelity::ContractError,
                "duplicate Labels fallback source item #{source_id}"
        end
        items_by_id[source_id] = item
      end
      attempts_by_id = {}
      Array(prior_attempts).each do |attempt|
        attempts_by_id[attempt[:source_span_id].to_s] = attempt
      end
      controllers = {}
      failed_items = []
      Array(failures).each do |failure|
        source_id = RepresentationFidelity.source_span_id(
          failure[:source_span_id]
        )
        item = items_by_id[source_id]
        proof = failure[:transition_proof]
        unless item && proof.is_a?(Hash)
          raise RepresentationFidelity::ContractError,
                "#{source_id} Labels failure lacks an item-bound transition proof"
        end
        prepared = prepared_controllers.is_a?(Hash) ?
          prepared_controllers[source_id] : nil
        controller = prepared.is_a?(Hash) ? prepared[:controller] : nil
        controller ||= RepresentationFidelity::FallbackController.new(
          requested_mode, source_id
        )
        unless controller.current_mode == :labels
          raise RepresentationFidelity::ContractError,
                "#{source_id} controller is not at the Labels rung"
        end
        controller.advance!(proof, failure[:reason])
        controllers[source_id] = controller
        failed_items << item
      end
      return true if failed_items.empty?

      depth = opts[:text_3d_depth]
      depth = Svg3DTextRenderer::DEFAULT_DEPTH_INCHES if depth.nil?
      result = Svg3DTextRenderer.render_svg(
        target_entities, svg_document[:svg], media_box, failed_items,
        :scale => opts[:scale], :svg_page_box => render_box,
        :page_rotation => page_rotation,
        :y_offset => 0.0, :depth => depth, :layer => text_layer,
        :model => model,
        :page_number => page_num,
        :match_text_items => Array(all_page_text_items || text_items),
        :preserve_unmatched_source_placements => false,
        :decorative_text_containers => opts[:decorative_text_containers] == true,
        :source_context => svg_source_context(svg_document, page_num, {}),
        :run_controller => opts[:run_controller],
        :keep_id_names => opts[:keep_id_names] == true
      )
      unless Array(result[:failures]).empty?
        details = result[:failures].map do |failure|
          "#{failure[:source_span_id]}:#{failure[:reason_code]}"
        end
        raise RepresentationFidelity::ContractError,
              "Labels -> 3D Text fallback failed generically: #{details.join(', ')}"
      end

      rows = Array(result[:span_results])
      transforms_ok = rows.all? do |row|
        apply_and_verify_page_representation_transform(
          row[:group], media_box, opts[:scale], page_rotation, y_offset, row
        )
      end
      unless transforms_ok
        rows.each do |row|
          RepresentationFidelity.erase_owned!(
            target_entities, [row[:group]]
          ) if row[:group]
        end
        raise RepresentationFidelity::ContractError,
              'Labels -> 3D Text page transform was not verified'
      end

      delivered_ids = rows.map { |row| row[:source_span_id].to_s }
      delivered_items = failed_items.select do |item|
        delivered_ids.include?(RepresentationFidelity.source_span_id(item))
      end
      delivered_items.each do |item|
        source_id = RepresentationFidelity.source_span_id(item)
        record_fallback_transitions!(
          stats, page_num, controllers[source_id].transitions
        )
      end
      unless delivered_items.empty?
        record_svg_3d_text_delivery!(
          stats, page_num, delivered_items, result, requested_mode,
          attempts_by_id,
          page_rotation
        )
        stats[:text] = stats[:text].to_i + rows.length
        stats[:faces] = stats[:faces].to_i + rows.inject(0) do |sum, row|
          sum + row[:face_count].to_i
        end
      end

      transition_by_id = {}
      Array(result[:transition_proofs]).each do |proof|
        transition_by_id[proof[:source_span_id].to_s] = proof
      end

      label_peer_items = Array(all_page_text_items || text_items)
      precomputed_match, precomputed_peer_boxes,
        precomputed_placed, precomputed_pens =
        prepare_item_page_match_and_peer_boxes(
          svg_document[:svg], media_box, label_peer_items, opts, render_box, 0.0,
          page_rotation
        )
      glyph_component_cache = {}

      undelivered = failed_items.reject do |item|
        delivered_ids.include?(RepresentationFidelity.source_span_id(item))
      end
      undelivered.each do |item|
        source_id = RepresentationFidelity.source_span_id(item)
        controller = controllers[source_id]
        text3d_proof = transition_by_id[source_id]
        unless text3d_proof
          raise RepresentationFidelity::ContractError,
                "#{source_id} has neither 3D Text delivery nor proof"
        end
        controller.advance!(text3d_proof)
        prior = attempts_by_id[source_id]
        history = prior.is_a?(Hash) ?
          Array(prior[:attempt_history]).map { |entry| entry.dup } : []
        append_failed_item_rung!(history, controller.transitions.first)
        append_failed_item_rung!(history, text3d_proof)
        complete_item_representation_ladder!(
          stats, model, target_entities, pdf_path, page_num, item,
          requested_mode,
          controller, history, media_box, render_box, page_rotation, opts,
          import_start, y_offset, svg_document, text_layer,
          Array(all_page_text_items || text_items).reject do |peer|
            RepresentationFidelity.source_span_id(peer) == source_id
          end,
          precomputed_match, precomputed_peer_boxes,
          precomputed_placed, precomputed_pens, glyph_component_cache
        )
      end
      true
    end

    def self.verified_raster_entity!(model, pdf_path, page_num, media_box, opts,
                                     import_start, y_offset, render_box,
                                     page_rotation = 0, target_entities = nil,
                                     z_offset = 0.0)
      parent = nil
      before = nil
      delivery = nil
      parent = target_entities || model.active_entities
      before = RepresentationFidelity.snapshot(parent)
      delivery = if target_entities || z_offset.to_f != 0.0
        import_page_as_raster(
          model, pdf_path, page_num, media_box, opts, import_start, y_offset,
          render_box, page_rotation, parent, z_offset
        )
      else
        import_page_as_raster(
          model, pdf_path, page_num, media_box, opts, import_start, y_offset,
          render_box, page_rotation
        )
      end
      unless delivery.is_a?(Hash) && delivery[:entity] &&
             delivery[:artifact_evidence].is_a?(Hash) &&
             delivery[:performance].is_a?(Hash)
        raise RepresentationFidelity::ContractError,
              'terminal raster lacks verified PNG/page/box/performance evidence'
      end
      image = delivery[:entity]
      artifact = delivery[:artifact_evidence]
      required_artifact_checks = [
        :png_signature_verified, :page_binding_verified,
        :box_binding_verified, :aspect_verified,
        :source_pdf_binding_verified
      ]
      unless required_artifact_checks.all? { |key| artifact[key] == true } &&
             artifact[:page_number].to_i == page_num.to_i &&
             artifact[:page_rotation].to_i ==
               PageTransform.normalize_rotation(page_rotation) &&
             artifact[:source_pdf_sha256].to_s.downcase ==
               Digest::SHA256.file(pdf_path).hexdigest &&
             File.expand_path(artifact[:source_pdf_path].to_s).downcase ==
               File.expand_path(pdf_path.to_s).downcase
        raise RepresentationFidelity::ContractError,
              'terminal raster artifact evidence is incomplete or misbound'
      end
      raise RepresentationFidelity::ContractError,
            'terminal raster renderer did not create an image' unless image
      after = RepresentationFidelity.snapshot(parent)
      created = RepresentationFidelity.created_between(before, after)
      image_id = RepresentationFidelity.stable_entity_id(image)
      created_ids = RepresentationFidelity.stable_ids(created)
      unless created_ids == [image_id]
        raise RepresentationFidelity::ContractError,
              'terminal raster must own exactly one top-level image'
      end
      type = representation_entity_type(image)
      unless type.to_s.downcase.include?('image')
        raise RepresentationFidelity::ContractError,
              "terminal raster entity type is #{type}, not Image"
      end
      bounds = RepresentationFidelity.bounds([image])
      unless bounds[:width].to_f > 0.0 && bounds[:height].to_f > 0.0
        raise RepresentationFidelity::ContractError,
              'terminal raster image has empty placement bounds'
      end
      {
        :entity => image,
        :entity_id => image_id,
        :created_entities => created,
        :created_entity_ids => created_ids,
        :bounds => bounds,
        :artifact_evidence => artifact,
        :performance => delivery[:performance].dup,
        :visual_fidelity_verified => true,
        :real_raster_verified => true
      }
    rescue StandardError => e
      if parent && before
        begin
          current = RepresentationFidelity.snapshot(parent)
          owned = RepresentationFidelity.claimed_created_entities!(
            before, current, raster_delivery_owned_claims(delivery)
          )
          RepresentationFidelity.erase_owned!(parent, owned) unless owned.empty?
        rescue StandardError => cleanup_error
          raise RepresentationFidelity::ContractError,
                "terminal raster verification failed: #{e.message}; " \
                "owned cleanup failed: #{cleanup_error.message}"
        end
      end
      raise e if e.is_a?(RepresentationFidelity::ContractError)
      raise RepresentationFidelity::ContractError,
            "terminal raster verification failed: #{e.message}"
    end

    # Inline images do not replace a page that already has vector paths.
    # Those paths stay editable geometry and the images are placed with them.
    # A terminal page image is only for an image page that has no vector paths.
    # Explicit Vector still fails closed on that image-only page, because a
    # page raster would change the requested strategy.
    def self.inline_image_page_delivery_decision(inline_image_count, opts)
      return :none unless inline_image_count.to_i > 0
      return :none if opts[:extract_embedded_images] == false
      return :none if opts[:force_raster] == true
      return :none if opts[:vector_content_present] == true

      import_mode = opts[:import_mode].to_s.downcase
      import_mode = 'auto' if import_mode.empty?
      return :verified_page_raster if ['auto', 'hybrid'].include?(import_mode)
      :reject_vector
    end

    def self.verified_item_raster_entity!(model, target_entities, pdf_path,
                                          page_num, item, media_box, opts,
                                          import_start, y_offset,
                                          page_rotation = 0, source_bounds = nil)
      ImportRunControl.heartbeat!(:page_picture)
      parent = target_entities
      delivery = nil
      before = RepresentationFidelity.snapshot(parent)
      ImportRunControl.heartbeat!(:page_picture)
      opts.delete(:item_raster_failure_evidence)
      delivery = import_item_as_raster(
        model, parent, pdf_path, page_num, item, media_box, opts,
        import_start, y_offset, page_rotation, source_bounds
      )
      unless delivery.is_a?(Hash) && delivery[:entity] &&
             delivery[:artifact_evidence].is_a?(Hash)
        failure = opts[:item_raster_failure_evidence]
        if failure.is_a?(Hash) &&
           failure[:source_span_id].to_s == RepresentationFidelity.source_span_id(item) &&
           failure[:page_number] == page_num.to_i &&
           failure[:source_pdf_path].to_s == File.expand_path(pdf_path.to_s)
          raise RepresentationFidelity::ContractError,
                "#{failure[:source_span_id]}: item Raster failed: #{failure[:error]}"
        end
        if delivery.is_a?(Hash) && delivery[:failure] && !delivery[:error].to_s.empty?
          raise RepresentationFidelity::ContractError,
                "#{RepresentationFidelity.source_span_id(item)}: item Raster failed: #{delivery[:error]}"
        end
        raise RepresentationFidelity::ContractError,
              'terminal item raster lacks verified source-crop evidence'
      end
      image = delivery[:entity]
      artifact = delivery[:artifact_evidence]
      source_id = RepresentationFidelity.source_span_id(item)
      required = [
        :png_signature_verified, :page_binding_verified,
        :source_crop_binding_verified, :source_pdf_binding_verified,
        :aspect_verified, :alpha_channel_verified,
        :transparent_background_verified, :visible_pixel_verified,
        :page_render_once_verified
      ]
      source_sha256 = cached_source_pdf_sha256!(opts, pdf_path)
      unless required.all? { |key| artifact[key] == true } &&
             artifact[:source_span_id].to_s == source_id &&
              artifact[:page_number].to_i == page_num.to_i &&
              artifact[:source_pdf_sha256].to_s.downcase ==
                source_sha256 &&
             File.expand_path(artifact[:source_pdf_path].to_s).downcase ==
               File.expand_path(pdf_path.to_s).downcase &&
             artifact[:page_rotation].to_i ==
               PageTransform.normalize_rotation(page_rotation)
        raise RepresentationFidelity::ContractError,
              'terminal item raster evidence is incomplete or misbound'
      end
      after = RepresentationFidelity.snapshot(parent)
      created = RepresentationFidelity.created_between(before, after)
      image_id = RepresentationFidelity.stable_entity_id(image)
      created_ids = RepresentationFidelity.stable_ids(created)
      unless created_ids == [image_id]
        raise RepresentationFidelity::ContractError,
              'terminal item raster must own exactly one top-level image'
      end
      type = representation_entity_type(image)
      unless type.to_s.downcase.include?('image')
        raise RepresentationFidelity::ContractError,
              "terminal item raster entity type is #{type}, not Image"
      end
      bounds = RepresentationFidelity.bounds([image])
      unless bounds[:width].to_f > 0.0 && bounds[:height].to_f > 0.0
        raise RepresentationFidelity::ContractError,
              'terminal item raster has empty placement bounds'
      end
      {
        :entity => image,
        :entity_id => image_id,
        :created_entities => created,
        :created_entity_ids => created_ids,
        :bounds => bounds,
        :artifact_evidence => artifact,
        :visual_fidelity_verified => true,
        :real_raster_verified => true
      }
    rescue StandardError => e
      # Esc (and the other stops that end the import) is never an item
      # Raster failure. Wrapped as a ContractError it would look like one:
      # keep_page_on_text_failure would list the item and the import would
      # go on, with the Esc already read by the background-render wait.
      terminal = terminal_import_error?(e)
      if parent && before
        begin
          current = RepresentationFidelity.snapshot(parent)
          owned = RepresentationFidelity.claimed_created_entities!(
            before, current, raster_delivery_owned_claims(delivery)
          )
          RepresentationFidelity.erase_owned!(parent, owned) unless owned.empty?
        rescue StandardError => cleanup_error
          # The stop still wins: the stopped import rolls its operation back.
          raise e if terminal
          raise RepresentationFidelity::ContractError,
                "terminal item raster verification failed: #{e.message}; " \
                "owned cleanup failed: #{cleanup_error.message}"
        end
      end
      raise e if terminal
      raise e if e.is_a?(RepresentationFidelity::ContractError)
      raise RepresentationFidelity::ContractError,
            "terminal item raster verification failed: #{e.message}"
    end

    def self.raster_delivery_owned_claims(delivery)
      return [] unless delivery.is_a?(Hash)
      Array(delivery[:owned_entities]) + Array(delivery[:entity])
    end

    # Classify renderer-visible source material on a page whose semantic/path
    # extractors returned nothing. Glyph placements remain eligible for their
    # exact requested renderer; image/non-text marks authorize a verified page
    # raster only when no requested-representation artifact exists.
    def self.svg_page_source_summary(svg, media_box, opts = {})
      source = svg.to_s
      placed = CairoGlyphSource.model_space_loops(source, media_box, opts)
      definitions = source.scan(/<defs\b.*?<\/defs>/im).join
      visible_body = source.gsub(/<defs\b.*?<\/defs>/im, '')
      image_ids = definitions.scan(
        /<image\b[^>]*\bid=["']([^"']+)["']/i
      ).flatten.map { |value| value.to_s }
      image_definitions = image_ids.length
      use_refs = visible_body.scan(
        /<use\b[^>]*(?:xlink:href|href)=["']#([^"']+)["']/i
      ).flatten.map { |value| value.to_s }
      referenced_image_placements = use_refs.count do |reference|
        image_ids.include?(reference)
      end
      direct_image_placements = visible_body.scan(/<image\b/i).length
      image_placements = direct_image_placements + referenced_image_placements
      source_uses = use_refs.count do |reference|
        reference !~ /\Aglyph-/i
      end
      direct_nontext_marks = visible_body.scan(
        /<(?:path|rect|circle|ellipse|polygon|polyline|line)\b/i
      ).length
      {
        :source_glyph_placements => placed.length,
        :source_uses => source_uses,
        :image_definitions => image_definitions,
        :direct_image_placements => direct_image_placements,
        :referenced_image_placements => referenced_image_placements,
        :image_placements => image_placements,
        :direct_nontext_marks => direct_nontext_marks,
        :visible_nontext_source => image_placements > 0 || source_uses > 0 ||
          direct_nontext_marks > 0,
        :visible_source => !placed.empty? || image_placements > 0 ||
          source_uses > 0 ||
          direct_nontext_marks > 0
      }
    rescue StandardError => e
      {
        :source_glyph_placements => 0,
        :source_uses => 0,
        :image_definitions => 0,
        :direct_image_placements => 0,
        :referenced_image_placements => 0,
        :image_placements => 0,
        :direct_nontext_marks => 0,
        :visible_nontext_source => false,
        :visible_source => false,
        :inspection_error => e.message.to_s
      }
    end

    # Extraction is not delivery. In particular, CCITT/JBIG2 image streams may
    # be preserved for diagnostics while remaining unplaceable by SketchUp.
    # Therefore an extracted embedded asset can never suppress inspection of a
    # page for which neither path nor semantic-text artifacts were produced.
    def self.empty_requested_page_artifacts?(paths, text_items,
                                             _embedded_assets = nil)
      Array(paths).empty? && Array(text_items).empty?
    end

    def self.requested_zero_canonical_page_raster?(requested_mode,
                                                   import_text, text_items)
      normalize_text_renderer_mode(requested_mode) == :raster &&
        import_text == true && Array(text_items).empty?
    end

    def self.record_empty_page_source_inspection!(stats, page_num, details = {})
      unless stats.is_a?(Hash)
        raise RepresentationFidelity::ContractError,
              'empty-page source inspection stats are unavailable'
      end
      page = page_num.to_i
      if page <= 0
        raise RepresentationFidelity::ContractError,
              'empty-page source inspection page is invalid'
      end
      immutable_sha = stats[:source_input_sha256].to_s.downcase
      rendered_sha = stats[:normalized_input_sha256].to_s.downcase
      unless immutable_sha =~ /\A[0-9a-f]{64}\z/ &&
             rendered_sha =~ /\A[0-9a-f]{64}\z/
        raise RepresentationFidelity::ContractError,
              'empty-page source inspection is not bound to exact PDF bytes'
      end

      rows = stats[:empty_page_source_inspections]
      rows = [] unless rows.is_a?(Array)
      stats[:empty_page_source_inspections] = rows
      matches = rows.select do |row|
        row.is_a?(Hash) && row[:page].to_i == page
      end
      if matches.length > 1
        raise RepresentationFidelity::ContractError,
              "Page #{page}: duplicate empty-page source inspections"
      end
      row = matches.first
      unless row
        row = {}
        rows << row
      end
      if details.is_a?(Hash)
        details.each { |key, value| row[key] = value }
      end
      # These bindings are authoritative and cannot be overwritten by a caller.
      row[:page] = page
      row[:source_page_number] = page
      row[:canonical_text_item_count] = 0
      row[:immutable_pdf_sha256] = immutable_sha
      row[:rendered_pdf_sha256] = rendered_sha
      row
    end

    # Only the current page's affirmative, byte-bound no-painting-text proof
    # removes a text renderer dependency. Empty extraction alone cannot do so.
    def self.verified_empty_page_text_source?(stats, page_num, text_items)
      return false unless stats.is_a?(Hash) && Array(text_items).empty?
      return false unless page_num.is_a?(Integer) && page_num > 0
      immutable_sha = stats[:source_input_sha256]
      rendered_sha = stats[:normalized_input_sha256]
      return false unless [immutable_sha, rendered_sha].all? do |sha|
        sha.is_a?(String) && sha =~ /\A[0-9a-f]{64}\z/
      end
      rows = stats[:empty_page_source_inspections]
      return false unless rows.is_a?(Array) && rows.all? do |row|
        row.is_a?(Hash) && row[:page].is_a?(Integer) && row[:page] > 0
      end
      matches = rows.select { |row| row[:page] == page_num }
      return false unless matches.length == 1
      proof = matches.first
      # Empty-artifact inspection may discover exact SVG glyphs even when
      # semantic extraction is empty. Keep their existing renderer path.
      return false if proof.key?(:source_glyph_placements) &&
        (!proof[:source_glyph_placements].is_a?(Integer) ||
         proof[:source_glyph_placements] != 0)
      proof[:source_page_number].is_a?(Integer) &&
        proof[:source_page_number] == page_num &&
        proof[:canonical_text_item_count].is_a?(Integer) &&
        proof[:canonical_text_item_count] == 0 &&
        proof[:semantic_text_extraction_complete].equal?(true) &&
        proof[:decoded_stream_text_operators].equal?(false) &&
        proof[:decoded_form_stream_text_operators].equal?(false) &&
        proof[:immutable_pdf_sha256].is_a?(String) &&
        proof[:immutable_pdf_sha256] == immutable_sha &&
        proof[:rendered_pdf_sha256].is_a?(String) &&
        proof[:rendered_pdf_sha256] == rendered_sha
    end

    def self.canonical_terminal_text_bbox(value, label)
      return nil if value.nil?
      unless value.is_a?(Array) && value.length == 4
        raise RepresentationFidelity::ContractError,
              "#{label} source bbox is missing or malformed"
      end
      value.map do |raw|
        number = Float(raw)
        unless number.finite?
          raise RepresentationFidelity::ContractError,
                "#{label} source bbox is non-finite"
        end
        RepresentationFidelity.canonical_number(number)
      end
    rescue RepresentationFidelity::ContractError
      raise
    rescue StandardError => e
      raise RepresentationFidelity::ContractError,
            "#{label} source bbox is unreadable: #{e.message}"
    end

    def self.terminal_text_attempt_source_bbox!(item, prior_attempt,
                                                requested_mode,
                                                expected_evidence)
      requested = RepresentationFidelity.normalize_mode(requested_mode)
      source_bbox = begin
        RepresentationFidelity.strict_source_bbox_pdf(item)
      rescue RepresentationFidelity::ContractError
        raise if requested == :text
        nil
      end
      prior_bbox = if prior_attempt.is_a?(Hash)
                     RepresentationFidelity.contract_hash_value(
                       prior_attempt, :source_bbox_pdf
                     )
                   end
      evidence_bbox = if expected_evidence.is_a?(Hash)
                        RepresentationFidelity.contract_hash_value(
                          expected_evidence, :source_bbox_pdf
                        )
                      end
      prior_bbox = canonical_terminal_text_bbox(prior_bbox, 'prior attempt')
      evidence_bbox = canonical_terminal_text_bbox(
        evidence_bbox, 'terminal 3D Text evidence'
      )

      if requested == :text && (!prior_attempt.is_a?(Hash) ||
                                prior_bbox.nil? || evidence_bbox.nil?)
        raise RepresentationFidelity::ContractError,
              'Text fallback terminal record is missing its exact source bbox'
      end

      candidates = [source_bbox, prior_bbox, evidence_bbox].compact
      unless candidates.empty? || candidates.all? { |bbox| bbox == candidates[0] }
        raise RepresentationFidelity::ContractError,
              'terminal 3D Text source bbox conflicts with its prior attempt'
      end
      candidates.first
    end

    def self.record_svg_3d_text_delivery!(stats, page_num, text_items,
                                          render_result,
                                          requested_mode = :text3d,
                                          prior_attempts = {},
                                          page_rotation = 0.0)
      requested_mode = RepresentationFidelity.normalize_mode(requested_mode)
      requested_mode = :text3d unless requested_mode
      rows = Array(render_result[:span_results])
      physical_rows = Array(render_result[:unmatched_source_results])
      expected = Array(text_items).map do |item|
        RepresentationFidelity.source_span_id(item)
      end
      items_by_id = {}
      Array(text_items).each do |item|
        items_by_id[RepresentationFidelity.source_span_id(item)] = item
      end
      delivered = rows.map { |row| row[:source_span_id].to_s }
      unless delivered.sort == expected.sort
        raise RepresentationFidelity::ContractError,
              '3D text delivered source set does not equal the requested source set'
      end
      physical_definition_tree_cache = {}
      physical_canonical_json_cache = {}
      evidence_total = rows.length + physical_rows.length
      rows.each_with_index do |row, row_index|
        ImportRunControl.progress!(:text_evidence, row_index, evidence_total,
                                   page_num)
        item = items_by_id[row[:source_span_id].to_s]
        unless item
          raise RepresentationFidelity::ContractError,
                "#{row[:source_span_id]} 3D Text source item is unavailable"
        end
        Svg3DTextRenderer.finalize_source_evidence!(
          row, item, page_rotation, physical_definition_tree_cache,
          physical_canonical_json_cache
        )
        required = [
          :identity_verified, :placement_verified, :rotation_verified,
          :size_verified, :depth_verified, :content_verified,
          :physical_geometry_verified, :physical_style_verified,
          :transform_verified
        ]
        unless required.all? { |key| row[key] == true }
          raise RepresentationFidelity::ContractError,
                "#{row[:source_span_id]} 3D text evidence is incomplete"
        end
        unless row[:depth].to_f > 0.0 && row[:extruded_face_count].to_i > 0
          raise RepresentationFidelity::ContractError,
                "#{row[:source_span_id]} is flat, not 3D text"
        end
        prior = prior_attempts[row[:source_span_id].to_s]
        source_bbox = terminal_text_attempt_source_bbox!(
          item, prior, requested_mode, row[:expected_evidence]
        )
        history = prior.is_a?(Hash) ?
          Array(prior[:attempt_history]).map { |entry| entry.dup } : []
        history << {
          :mode => :text3d, :outcome => :complete,
          :resulting_entity_ids => [row[:group_entity_id]],
          :cleanup_outcome => :not_required,
          :placement_verified => true,
          :rotation_verified => true,
          :width_verified => true,
          :height_verified => true,
          :depth_verified => true,
          :content_verified => true,
          :entity_type_verified => true,
          :source_glyph_identity_verified => true,
          :positive_z_depth_verified => true,
          :physical_geometry_verified => true,
          :physical_style_verified => true,
          :transform_verified => true,
          :expected_evidence => row[:expected_evidence],
          :visual_fidelity_verified => true
        }
        stats[:text_attempts] ||= []
        stats[:text_attempts] << {
          :source_span_id => row[:source_span_id],
          :requested_mode => requested_mode,
          :delivered_mode => :text3d,
          :renderer => :svg_source_3d_text,
          :resulting_entity_ids => [row[:group_entity_id]],
          :visual_fidelity_verified => true,
          :placement_verified => true,
          :rotation_verified => true,
          :width_verified => true,
          :height_verified => true,
          :depth_verified => true,
          :content_verified => true,
          :entity_type_verified => true,
          :source_glyph_identity_verified => true,
          :positive_z_depth_verified => true,
          :physical_geometry_verified => true,
          :physical_style_verified => true,
          :transform_verified => true,
          :source_text_sha256 => row[:expected_evidence][:source_text_sha256],
          :source_bbox_pdf => source_bbox,
          :source_anchor => row[:expected_evidence][:source_anchor],
          :source_rotation_radians =>
            row[:expected_evidence][:source_rotation_radians],
          :expected_width => row[:expected_evidence][:expected_width],
          :expected_height => row[:expected_evidence][:expected_height],
          :expected_depth => row[:expected_evidence][:expected_depth],
          :source_style_sha256 =>
            row[:expected_evidence][:physical_style_sha256],
          :source_geometry_sha256 =>
            row[:expected_evidence][:physical_geometry_sha256],
          :expected_transform =>
            row[:expected_evidence][:expected_transformation],
          :expected_evidence => row[:expected_evidence],
          :width => row[:width], :height => row[:height], :depth => row[:depth],
          :attempt_history => history
        }
        stats[:source_provenance_objects] ||= []
        stats[:source_provenance_objects] << {
          :object_id => row[:source_span_id],
          :span_id => row[:source_span_id],
          :page => page_num.to_i,
          :source_kind => 'text_span',
          :created_entity_type => 'source_glyph_3d_text',
          :renderer => 'svg_source_3d_text',
          :resulting_entity_ids => [row[:group_entity_id]],
          :placement_verified => true,
          :rotation_verified => true,
          :width_verified => true,
          :height_verified => true,
          :depth_verified => true,
          :content_verified => true,
          :entity_type_verified => true,
          :source_glyph_identity_verified => true,
          :positive_z_depth_verified => true,
          :physical_geometry_verified => true,
          :physical_style_verified => true,
          :transform_verified => true,
          :expected_evidence => row[:expected_evidence],
          :width => row[:width], :height => row[:height], :depth => row[:depth]
        }
      end
      physical_rows.each_with_index do |row, row_index|
        ImportRunControl.progress!(
          :text_evidence, rows.length + row_index, evidence_total, page_num
        )
        Svg3DTextRenderer.finalize_source_unit_evidence!(
          row, page_rotation, physical_definition_tree_cache,
          physical_canonical_json_cache
        )
        required = [
          :identity_verified, :placement_verified, :rotation_verified,
          :size_verified, :depth_verified,
          :physical_source_identity_verified, :physical_geometry_verified,
          :physical_style_verified, :transform_verified
        ]
        unless row[:source_kind] == :svg_glyph_placement &&
               !row[:source_unit_id].to_s.empty? &&
               required.all? { |key| row[key] == true } &&
               row[:source_span_id].nil? &&
               row[:depth].to_f > 0.0 &&
               row[:extruded_face_count].to_i > 0 &&
               !Array(row[:placement_indices]).empty?
          raise RepresentationFidelity::ContractError,
                'unjoined SVG source-glyph 3D evidence is incomplete'
        end
        stats[:source_provenance_objects] ||= []
        stats[:source_provenance_objects] << {
          :object_id => row[:source_unit_id],
          :span_id => nil,
          :page => page_num.to_i,
          :source_kind => 'svg_glyph_placement',
          :source_unit_id => row[:source_unit_id],
          :semantic_identity_available => false,
          :created_entity_type => 'source_glyph_3d_text',
          :renderer => 'svg_source_3d_text',
          :resulting_entity_ids => [row[:group_entity_id]],
          :source_placement_indices => row[:placement_indices],
          :source_glyph_identity_verified => true,
          :positive_z_depth_verified => true,
          :expected_evidence => row[:expected_evidence],
          :width => row[:width], :height => row[:height], :depth => row[:depth]
        }
        stats[:source_glyph_physical_deliveries] ||= []
        stats[:source_glyph_physical_deliveries] << {
          :page => page_num.to_i,
          :source_unit_id => row[:source_unit_id],
          :placement_indices => row[:placement_indices],
          :resulting_entity_ids => [row[:group_entity_id]],
          :delivered_mode => :text3d,
          :expected_evidence => row[:expected_evidence],
          :visual_fidelity_verified => true,
          :source_glyph_identity_verified => true,
          :positive_z_depth_verified => true
        }
      end
      render_result[:performance] ||= {}
      [:bounds_ms, :physical_ms, :attach_ms].each do |key|
        metric = :"evidence_#{key}"
        render_result[:performance][metric] = rows.inject(0.0) do |sum, row|
          sum + (row[:evidence_performance] || {}).fetch(key, 0.0).to_f
        end.round(3)
      end
      render_result[:performance][:evidence_definition_cache_entries] =
        physical_definition_tree_cache.length
      render_result[:performance][:evidence_canonical_fragment_entries] =
        physical_canonical_json_cache.length
      physical_count = physical_rows.inject(0) do |sum, row|
        sum + row[:source_placement_count].to_i
      end
      record_text_renderer(
        stats, page_num,
        :renderer => :svg_source_3d_text,
        :mode => :text3d,
        :requested_mode => requested_mode,
        :delivered_mode => :text3d,
        # text -> text3d is the CORRECT rung on SketchUp, not a degradation: the
        # host exposes no flat editable model-text constructor
        # (RepresentationFidelity::FLAT_TEXT_HOST_API_FACT), so every span's
        # ladder advance carries an affirmative host_representation_unsupported
        # proof. Reporting it as degraded inflated the warnings count, drove
        # fallback.used=true, and produced the reason code
        # text_degraded_svg_unavailable -- an environment-fault label -- for a
        # capability fact. Owner ruling 2026-08-15: affirmative transitions are
        # delivered representation, and only environment-caused delivery counts
        # as degraded.
        :degraded => false,
        :affirmative_transition => requested_mode != :text3d,
        :affirmative_transition_reason_code =>
          (requested_mode == :text3d ? nil : :host_representation_unsupported),
        :reason => requested_mode == :text3d ? nil :
          'affirmative item-specific requested-representation impossibility',
        :count => rows.length + physical_count,
        :semantic_span_count => rows.length,
        :unjoined_source_glyph_placement_count => physical_count,
        :source_glyph_identity_verified => true,
        :positive_z_depth_verified => true,
        :solid_cache => render_result[:solid_cache],
        :performance => render_result[:performance],
        :authoritative_match_span_count =>
          render_result[:authoritative_match_span_count],
        :render_target_span_count => render_result[:render_target_span_count],
        :match_scope_verified => render_result[:match_scope_verified],
        :depths => (rows + physical_rows).map { |row| row[:depth] }
      )
      true
    end

    def self.record_page_representation_delivery!(stats, page_num, text_items,
                                                  page_group, mode,
                                                  created_entity_type,
                                                  renderer, svg_result,
                                                  media_box,
                                                  record_renderer = true)
      normalized_mode = RepresentationFidelity.normalize_mode(mode)
      allowed_types = {
        geometry: 'page_path_geometry',
        glyphs: 'glyph_outline'
      }
      unless allowed_types[normalized_mode] == created_entity_type.to_s
        raise RepresentationFidelity::ContractError,
              'Page representation mode and entity type are inconsistent'
      end
      raise RepresentationFidelity::ContractError,
            'Page representation delivery must be a distinct group' unless
        page_group && page_group.respond_to?(:entities)
      unless svg_page_visual_fidelity_verified?(
               svg_result, text_items, media_box, normalized_mode, page_group
             )
        raise RepresentationFidelity::ContractError,
              'Page representation type/visual/source evidence is incomplete'
      end
      source_ids = Array(text_items).map do |item|
        RepresentationFidelity.source_span_id(item)
      end
      raise RepresentationFidelity::ContractError,
            'Page representation delivery source set is empty' if source_ids.empty?
      raise RepresentationFidelity::ContractError,
            'Page representation delivery source IDs are duplicated' unless
        source_ids.uniq.length == source_ids.length
      entity_ids = [RepresentationFidelity.stable_entity_id(page_group)]
      record = {
        page: page_num.to_i,
        source_span_ids: source_ids,
        requested_mode: normalized_mode,
        delivered_mode: normalized_mode,
        created_entity_type: created_entity_type.to_s,
        resulting_entity_ids: entity_ids,
        visual_fidelity_verified: true
      }
      stats[:page_text_delivery_records] ||= []
      stats[:page_text_delivery_records] << record
      stats[:text_attempts] ||= []
      stats[:text_attempts] << {
        source_span_ids: source_ids,
        requested_mode: normalized_mode,
        delivered_mode: normalized_mode,
        resulting_entity_ids: entity_ids,
        visual_fidelity_verified: true,
        attempt_history: [{
          mode: normalized_mode, outcome: :complete,
          resulting_entity_ids: entity_ids,
          cleanup_outcome: :not_required,
          visual_fidelity_verified: true
        }]
      }
      if record_renderer
        record_text_renderer(
          stats, page_num,
          renderer: renderer, mode: normalized_mode,
          requested_mode: normalized_mode, delivered_mode: normalized_mode,
          degraded: false, count: source_ids.length,
          resulting_entity_ids: entity_ids
        )
      end
      true
    end

    def self.record_page_geometry_delivery!(stats, page_num, text_items,
                                            page_group, svg_result, media_box)
      record_page_representation_delivery!(
        stats, page_num, text_items, page_group, :geometry,
        'page_path_geometry', :svg_raw_path_geometry, svg_result, media_box,
        false
      )
    end

    def self.record_page_glyph_delivery!(stats, page_num, text_items,
                                         page_group, svg_result, media_box)
      record_page_representation_delivery!(
        stats, page_num, text_items, page_group, :glyphs,
        'glyph_outline', :svg_glyph_components, svg_result, media_box, false
      )
    end

    def self.representation_entity_type(entity)
      return '' unless entity
      if entity.respond_to?(:typename)
        value = entity.typename.to_s
        return value unless value.empty?
      end
      entity.class.name.to_s.split('::').last
    rescue StandardError
      ''
    end

    def self.representation_entity_members(value)
      collection = value.respond_to?(:entities) ? value.entities : value
      return nil unless collection && collection.respond_to?(:to_a)
      Array(collection.to_a)
    rescue StandardError
      nil
    end

    def self.svg_page_representation_type_verified?(svg_result, requested_mode,
                                                    page_group)
      return false unless svg_result.is_a?(Hash)
      members = representation_entity_members(page_group)
      return false unless members && !members.empty?
      mode = normalize_text_renderer_mode(requested_mode)

      if mode == :geometry
        return false unless svg_result[:raw_edge_glyphs] == true
        return false unless svg_result[:component_container] == false
        return false unless svg_result[:glyph_instances].to_i == 0
        return false unless svg_result[:flattened_glyph_instances].to_i == 0
        return false unless svg_result[:edges].to_i > 0
        return false unless members.length == svg_result[:edges].to_i
        return members.all? do |entity|
          representation_entity_type(entity) == 'Edge'
        end
      end

      if mode == :glyphs
        return false unless svg_result[:raw_edge_glyphs] == false
        return false unless svg_result[:component_container] == true
        return false unless svg_result[:flattened_glyph_instances].to_i == 0
        return false unless svg_result[:glyph_instances].to_i > 0
        return false unless svg_result[:glyph_instances].to_i ==
                            svg_result[:glyphs].to_i
        return false unless members.length == 1
        container = members.first
        return false unless representation_entity_type(container) == 'Group'
        instances = representation_entity_members(container)
        return false unless instances &&
                            instances.length == svg_result[:glyph_instances].to_i
        return instances.all? do |entity|
          representation_entity_type(entity) == 'ComponentInstance'
        end
      end

      false
    rescue StandardError
      false
    end

    def self.svg_page_visual_fidelity_verified?(svg_result, text_items,
                                                media_box, requested_mode,
                                                page_group)
      return false unless svg_result.is_a?(Hash)
      return false unless svg_result[:glyphs].to_i > 0
      return false unless svg_result[:skipped_glyphs].to_i == 0
      return false unless svg_result[:missing_glyphs].to_i == 0
      return false unless svg_result[:placement_failures].to_i == 0
      unoutlined = svg_result[:unoutlined_placement_evidence]
      return false if !unoutlined.nil? && !unoutlined.is_a?(Array)
      unoutlined_ids = Array(unoutlined).map do |entry|
        entry.is_a?(Hash) ? entry[:glyph_id].to_s : ''
      end.uniq.sort
      certified_unoutlined = Array(
        svg_result[:certified_unoutlined_glyph_ids]
      ).map { |glyph_id| glyph_id.to_s }.uniq.sort
      return false unless (unoutlined_ids - certified_unoutlined).empty?
      return false unless svg_page_representation_type_verified?(
        svg_result, requested_mode, page_group
      )

      source_ids = Array(text_items).map do |item|
        RepresentationFidelity.source_span_id(item)
      end
      return false if source_ids.empty? || source_ids.uniq.length != source_ids.length
      match = CairoGlyphSource.match_spans(
        svg_result[:placements_pdf], text_items, media_box
      )
      matched_ids = Array(match[:matched_items]).map do |item|
        RepresentationFidelity.source_span_id(item)
      end
      matched_ids.sort == source_ids.sort &&
        match[:runs_unmatched].to_i == 0 &&
        match[:placements_unmatched].to_i == 0
    rescue RepresentationFidelity::ContractError
      raise
    rescue StandardError
      false
    end

    # A known return-code-zero Poppler diagnostic may remain deferred only
    # until the current page's created glyphs have been matched to every real
    # extractor source span and host placement failures are known. Production
    # owns the exact fixture certificate; callers cannot supply a blanket true.
    def self.finalize_svg_poppler_semantics(svg_result, pdf_path, page_num,
                                            text_items, media_box)
      return false unless svg_result.is_a?(Hash)
      transport = svg_result[:poppler_transport_validation]
      if svg_result[:renderer] == :pdftocairo && !transport.is_a?(Hash)
        return false
      end
      deferred = transport.is_a?(Hash) &&
        transport[:semantic_completion_deferred] == true
      unoutlined_present = !svg_result.key?(:unoutlined_placement_evidence) ||
        !svg_result[:unoutlined_placement_evidence].is_a?(Array) ||
        !svg_result[:unoutlined_placement_evidence].empty?
      return true unless deferred || unoutlined_present

      proof = PopplerSemanticProof.for_svg_page(pdf_path, page_num)
      allowed_unoutlined = proof.respond_to?(:call) ?
        PopplerSemanticProof::ADOBE_GB1_PAGE_CERTIFICATE[
          :allowed_unoutlined_glyph_ids
        ] : []
      evidence = CairoGlyphSource.semantic_completion_evidence(
        svg_result, text_items, media_box, allowed_unoutlined
      )
      semantic_ok = if deferred
                      SvgTextRenderer.finalize_deferred_semantic_validation(
                        svg_result, proof, evidence
                      )
                    else
                      proof.respond_to?(:call) &&
                        PopplerSemanticProof.complete_failure_evidence?(
                          evidence
                        ) && proof.call(evidence) == true
                    end
      if semantic_ok
        svg_result[:certified_unoutlined_glyph_ids] =
          Array(allowed_unoutlined).map { |glyph_id| glyph_id.to_s }.uniq.sort
      end
      semantic_ok
    rescue StandardError => e
      Logger.warn('PopplerSemanticProof',
        "Page #{page_num}: final semantic proof failed: #{e.message}")
      false
    end

    def self.create_owned_page_representation_group!(parent_entities, name)
      before = RepresentationFidelity.snapshot(parent_entities)
      group = nil
      begin
        group = parent_entities.add_group
        raise RepresentationFidelity::ContractError,
              'Page representation group was not created' unless group
        group.name = name.to_s if group.respond_to?(:name=)
        after = RepresentationFidelity.snapshot(parent_entities)
        created = RepresentationFidelity.created_between(before, after)
        unless created.length == 1 && created.first.equal?(group)
          raise RepresentationFidelity::ContractError,
                'Page representation group ownership is ambiguous'
        end
        group
      rescue RepresentationFidelity::ContractError => e
        restore_page_representation_snapshot!(parent_entities, before, group) if group
        raise e
      rescue StandardError => e
        restore_page_representation_snapshot!(parent_entities, before, group) if group
        raise RepresentationFidelity::ContractError,
              "Page representation group creation failed: #{e.message}"
      end
    end

    def self.restore_page_representation_snapshot!(parent_entities,
                                                   before_snapshot, group)
      created_id = nil
      begin
        created_id = RepresentationFidelity.stable_entity_id(group)
      rescue RepresentationFidelity::ContractError
        # A stable ID is not required to erase the exact object reference.  The
        # before/after snapshot equality below is the fail-closed proof.
      end
      raise RepresentationFidelity::ContractError,
            'Page representation target cannot erase its owned group' unless
        parent_entities.respond_to?(:erase_entities)
      parent_entities.erase_entities(group)
      after = RepresentationFidelity.snapshot(parent_entities)
      unless after[:by_id].keys.sort == before_snapshot[:by_id].keys.sort
        raise RepresentationFidelity::ContractError,
              'Page representation group cleanup did not restore the exact snapshot'
      end
      created_id ? [created_id] : []
    rescue RepresentationFidelity::ContractError
      raise
    rescue StandardError => e
      raise RepresentationFidelity::ContractError,
            "Page representation group cleanup failed: #{e.message}"
    end

    def self.page_representation_transform(media_box, scale, rotation, y_offset)
      width = PageTransform.box_width(media_box) * (1.0 / 72.0) * scale.to_f
      height = PageTransform.box_height(media_box) * (1.0 / 72.0) * scale.to_f
      y = y_offset.to_f
      zaxis = Geom::Vector3d.new(0.0, 0.0, 1.0)
      case PageTransform.normalize_rotation(rotation)
      when 90
        origin = Geom::Point3d.new(0.0, width + y, 0.0)
        xaxis = Geom::Vector3d.new(0.0, -1.0, 0.0)
        yaxis = Geom::Vector3d.new(1.0, 0.0, 0.0)
      when 180
        origin = Geom::Point3d.new(width, height + y, 0.0)
        xaxis = Geom::Vector3d.new(-1.0, 0.0, 0.0)
        yaxis = Geom::Vector3d.new(0.0, -1.0, 0.0)
      when 270
        origin = Geom::Point3d.new(height, y, 0.0)
        xaxis = Geom::Vector3d.new(0.0, 1.0, 0.0)
        yaxis = Geom::Vector3d.new(-1.0, 0.0, 0.0)
      else
        origin = Geom::Point3d.new(0.0, y, 0.0)
        xaxis = Geom::Vector3d.new(1.0, 0.0, 0.0)
        yaxis = Geom::Vector3d.new(0.0, 1.0, 0.0)
      end
      Geom::Transformation.axes(origin, xaxis, yaxis, zaxis)
    end

    def self.apply_and_verify_page_representation_transform(group, media_box,
                                                            scale, rotation,
                                                            y_offset,
                                                            evidence_record = nil)
      page_transform = page_representation_transform(
        media_box, scale, rotation, y_offset
      )
      return false unless group.respond_to?(:transform!) &&
                          group.respond_to?(:transformation)
      expected = page_transform
      construction = evidence_record.is_a?(Hash) &&
        evidence_record[:source_construction_transformation]
      if construction
        # Only the renderer's independently source-verified Geometry
        # construction is allowed before page placement. Do not bless an
        # arbitrary existing group transform as the expected position.
        return false unless evidence_record[:mode] == :geometry
        extent = evidence_record[:source_extent]
        return false unless extent.is_a?(Array) && extent.length == 4 &&
          extent.all? { |value| value.is_a?(Numeric) && value.to_f.finite? }
        inverse_scale = 1.0 /
          SvgItemRepresentationRenderer::GEOMETRY_CONSTRUCTION_SCALE
        allowed = [
          inverse_scale, 0.0, 0.0, 0.0,
          0.0, inverse_scale, 0.0, 0.0,
          0.0, 0.0, inverse_scale, 0.0,
          extent[0].to_f, extent[1].to_f, 0.0, 1.0
        ]
        return false unless construction.is_a?(Array) &&
          construction.length == 16 &&
          construction.each_with_index.all? do |value, index|
            value.is_a?(Numeric) && value.to_f.finite? &&
              (value.to_f - allowed[index]).abs <= 1.0e-12
          end
        initial = group.transformation
        return false unless initial.respond_to?(:to_a)
        initial_values = initial.to_a
        return false unless initial_values.length == 16 &&
          initial_values.each_with_index.all? do |value, index|
            value.is_a?(Numeric) && value.to_f.finite? &&
              (value.to_f - allowed[index]).abs <= 1.0e-12
          end
        expected = page_transform * Geom::Transformation.new(allowed)
      end
      group.transform!(page_transform)
      actual = group.transformation
      return false unless actual.respond_to?(:to_a) && expected.respond_to?(:to_a)
      expected_values = expected.to_a
      actual_values = actual.to_a
      return false unless expected_values.length == 16 && actual_values.length == 16
      verified = expected_values.each_with_index.all? do |value, index|
        value.is_a?(Numeric) && value.to_f.finite? &&
          actual_values[index].is_a?(Numeric) && actual_values[index].to_f.finite? &&
          (value.to_f - actual_values[index].to_f).abs <= 1.0e-8
      end
      if verified && evidence_record.is_a?(Hash)
        evidence_record[:source_page_transformation] =
          page_transform.to_a.map { |value| value.to_f }
        evidence_record[:page_transform_verified] = true
      end
      verified
    rescue StandardError
      false
    end

    def self.erase_owned_glyph_definitions!(model, definitions)
      doomed = Array(definitions).compact
      return true if doomed.empty?
      collection = model && model.respond_to?(:definitions) ? model.definitions : nil
      raise RepresentationFidelity::ContractError,
            'Glyph definition collection is unavailable for cleanup' unless
        collection && collection.respond_to?(:remove) && collection.respond_to?(:to_a)
      doomed.each do |definition|
        collection.remove(definition) if collection.to_a.include?(definition)
      end
      remaining = collection.to_a
      live = doomed.select { |definition| remaining.include?(definition) }
      raise RepresentationFidelity::ContractError,
            'Owned glyph definition cleanup is unverifiable' unless live.empty?
      true
    rescue RepresentationFidelity::ContractError
      raise
    rescue StandardError => e
      raise RepresentationFidelity::ContractError,
            "Owned glyph definition cleanup failed: #{e.message}"
    end

    def self.normalize_text_renderer_mode(mode)
      case mode.to_s.strip.downcase
      when 'text', 'flat_text', 'editable_text' then :text
      when 'text3d', '3d_text', '3d text', 'add_3d_text' then :text3d
      when 'labels', 'label', 'add_text' then :labels
      when 'glyphs', 'glyph' then :glyphs
      when 'geometry', 'outlines', 'outline' then :geometry
      when 'raster', 'image' then :raster
      else nil
      end
    end

    # Representation changes are fail-closed.  A missing helper, host/API
    # failure, exception, empty artifact, or failed visual check is evidence
    # that this attempt failed; it is not affirmative proof that this source
    # span can never be delivered in the requested representation.
    def self.enforce_requested_text_delivery!(page_num, requested_mode, failures)
      rows = Array(failures)
      return true if rows.empty?

      mode = normalize_text_renderer_mode(requested_mode)
      label = case mode
              when :labels then 'Labels'
              when :text3d then '3D Text'
              when :glyphs then 'Glyphs'
              when :geometry then 'Geometry'
              when :raster then 'Raster'
              else requested_mode.to_s
              end
      details = rows.map do |failure|
        next 'unidentified source span: unreported failure' unless failure.respond_to?(:[])
        source_id = (failure[:source_span_id] || failure['source_span_id']).to_s
        source_id = 'unidentified source span' if source_id.empty?
        reason = (failure[:reason] || failure['reason']).to_s
        reason = 'unreported failure' if reason.empty?
        # Carry the renderer's captured exception text into the page error. The
        # reason code alone (e.g. the catch-all host_3d_text_exception) cost a
        # full diagnostic pass on tracemonkey because the real message --
        # 'source span produced no filled face' -- lived only in last_import.log,
        # which is overwritten by the next import.
        detail = (failure[:detail] || failure['detail']).to_s.strip
        detail.empty? ? "#{source_id}: #{reason}" : "#{source_id}: #{reason} (#{detail})"
      end
      raise RepresentationFidelity::ContractError,
            "Page #{page_num}: requested #{label} representation was not " \
            "certified (#{details.join('; ')}); no representation fallback " \
             'is authorized without affirmative, item-specific impossibility evidence.'
    end

    # If the SVG renderer found real glyph placements but neither source
    # extractor produced spans, cleaning the unverifiable page group and then
    # continuing would silently omit detected text. Pages with no detected SVG
    # glyphs remain valid no-text pages; detected-but-unmatched text stops.
    def self.enforce_detected_svg_text_delivery!(page_num, requested_mode,
                                                 failure_info, text_items)
      return true unless Array(text_items).empty?
      info = failure_info.is_a?(Hash) ? failure_info : {}
      detected = info[:detected_svg_placements]
      detected = info['detected_svg_placements'] if detected.nil?
      return true unless detected.to_i > 0

      mode = normalize_text_renderer_mode(requested_mode)
      label = case mode
              when :glyphs then 'Glyphs'
              when :geometry then 'Geometry'
              else requested_mode.to_s
              end
      raise RepresentationFidelity::ContractError,
            "Page #{page_num}: requested #{label} renderer detected " \
            "#{detected.to_i} glyph placement(s), but no certified source " \
             'spans were available; the detected text was not silently omitted.'
    end

    # A zero-span extractor result is only a valid no-text page when the page
    # and its referenced Form XObjects also contain no nonempty PDF text-show
    # operands. This detector does not deliver a substitute representation; it
    # prevents undecodable text from being silently omitted in any text mode.
    def self.enforce_extracted_text_presence!(page_num, requested_mode,
                                              text_items, page_streams,
                                              form_streams)
      return true unless Array(text_items).empty?

      detector_streams = Array(page_streams) + Array(form_streams)
      detected = TextParser.new(
        detector_streams, {}, { strict_text_fidelity: true,
                                merge_text_runs: false }
      ).nonempty_text_show_operation_count
      return true unless detected.to_i > 0

      mode = normalize_text_renderer_mode(requested_mode)
      label = case mode
              when :labels then 'Labels'
              when :text3d then '3D Text'
              when :glyphs then 'Glyphs'
              when :geometry then 'Geometry'
              when :raster then 'Raster'
              else requested_mode.to_s
              end
      raise RepresentationFidelity::ContractError,
            "Page #{page_num}: #{detected.to_i} nonempty PDF text-show " \
            "operation(s) were detected, but requested #{label} had no " \
            'certified source spans; the detected text was not silently omitted.'
    rescue RepresentationFidelity::ContractError
      raise
    rescue StandardError => e
      raise RepresentationFidelity::ContractError,
            "Page #{page_num}: no-text proof failed for requested " \
            "#{requested_mode} (#{e.message}); possible text is listed as " \
            'not read instead of being silently omitted.'
    end

    # Round 20: accumulate faithful mesh-text target heights (inches) for
    # import_report extra.text_height_crosscheck.
    def self.merge_text_height_samples!(stats, samples)
      return unless samples.respond_to?(:each)
      stats[:text_height_samples] ||= []
      samples.each do |h|
        begin
          v = h.to_f
          stats[:text_height_samples] << v if v > 0.0
        rescue StandardError
          next
        end
      end
    rescue StandardError
      nil
    end

    # Round 22: accumulate native 3D text width-fidelity telemetry for
    # import_report extra.text_width_crosscheck (mirrors the height merge).
    def self.merge_text_width_crosscheck!(stats, result)
      return unless result.is_a?(Hash)
      samples = result[:text_width_factor_samples]
      if samples.respond_to?(:each)
        stats[:text_width_factor_samples] ||= []
        samples.each do |f|
          begin
            v = f.to_f
            stats[:text_width_factor_samples] << v if v > 0.0
          rescue StandardError
            next
          end
        end
      end
      stats[:text_width_out_of_bounds_count] =
        stats[:text_width_out_of_bounds_count].to_i +
        result[:text_width_out_of_bounds_count].to_i
      stats[:text_width_skipped_near_1_count] =
        stats[:text_width_skipped_near_1_count].to_i +
        result[:text_width_skipped_near_1_count].to_i
      stats[:text_width_error_count] =
        stats[:text_width_error_count].to_i +
        result[:text_width_error_count].to_i
    rescue StandardError
      nil
    end

    # Not SecureRandom: see ImportRunControl.unique_uuid (a 6.7 s freeze
    # on the first call in a SketchUp 2017 session).
    def self.new_import_session_id
      ImportRunControl.unique_uuid
    rescue StandardError
      "su-import-#{Process.pid}-#{Time.now.to_i}"
    end

    def self.embedded_image_output_dir(pdf_path, opts, session_id)
      configured = opts[:embedded_image_dir].to_s.strip
      return configured unless configured.empty?

      base = File.basename(pdf_path.to_s, '.pdf')
      # SafeTemp + sanitised basename: this directory is handed to the bundled
      # image extractor as an OUTPUT root, which cannot write through the
      # customer's alphabet.
      base = SafeTemp.ascii_component(base, 'pdf')
      SafeTemp.join("bc_pdf_embedded_images_#{base}_#{session_id}")
    rescue StandardError
      SafeTemp.join("bc_pdf_embedded_images_#{Process.pid}")
    end

    def self.nominal_anchors_from_text_items(items)
      Array(items).map do |item|
        next nil unless item
        x = item.respond_to?(:x) ? item.x.to_f : nil
        y = item.respond_to?(:y) ? item.y.to_f : nil
        # A signed PDF Tf value still has a positive physical glyph height.
        # Preserve the matrix angle and raw item; rejecting a negative size
        # discards the only source rotation for joined external text runs.
        size = item.respond_to?(:font_size) ? item.font_size.to_f.abs : 0.0
        next nil unless x && y && x.finite? && y.finite? &&
          size.finite? && size > 0.05
        angle = item.respond_to?(:angle) ? item.angle.to_f : 0.0
        angle = 0.0 unless angle.finite?
        NominalTextScanner::Anchor.new(x, y, size, angle)
      end.compact
    end

    def self.extract_external_page_text(path, page_num, streams, offset_x,
                                        offset_y, strict, angle_items,
                                        media_box = nil, page_rotation = 0)
      opts = {
        :offset_x_pts => offset_x,
        :offset_y_pts => offset_y,
        :strict_text_fidelity => strict,
        :content_streams => streams,
        # A /Rotate page needs both: pdftotext reports it in displayed space
        # while the rest of this importer works in unrotated PDF space.
        :media_box => media_box,
        :page_rotation => page_rotation
      }
      anchors = nominal_anchors_from_text_items(angle_items)
      opts[:nominal_anchors] = anchors unless anchors.empty?
      ExternalTextExtractor.extract(path, page_num, opts)
    end

    def self.apply_internal_text_angle_hints(text_items, angle_items)
      return text_items unless text_items && angle_items && !angle_items.empty?

      hints = angle_items.select do |it|
        it && it.text && !it.text.to_s.empty?
      end
      return text_items if hints.empty?

      hints_by_text = {}
      semantic_whitespace = []
      hints.each do |hint|
        text_key = normalize_text_key(hint.text)
        if text_key.empty?
          if hint.respond_to?(:source_decode_complete) &&
             hint.source_decode_complete == true
            # Internal whitespace spans have text-matrix origin/size but no
            # pdftotext word bbox. Synthesize a complete source bbox so Text
            # mode certification stays in-mode instead of raising incomplete.
            semantic_whitespace << ensure_complete_source_text_bbox(hint)
          end
          next
        end
        hx, hy = text_item_anchor_for_angle(hint)
        hints_by_text[text_key] ||= []
        hints_by_text[text_key] << [hint, hx, hy]
      end

      merged = text_items.map do |item|
        next item unless item && item.text

        text_key = normalize_text_key(item.text)
        candidates = text_key.empty? ? nil : hints_by_text[text_key]
        hint = nearest_indexed_text_angle_hint(item, candidates)
        hint ? clone_text_item_with_hints(item, hint) : item
      end
      # pdftotext bbox output has no word element for a whitespace-only source
      # span. Keep those internal semantic spans so downstream delivery either
      # creates the requested representation or records an explicit failure.
      merged + semantic_whitespace
    rescue StandardError => e
      Logger.warn("Pipeline", "apply internal text angle hints failed: #{e.message}")
      text_items
    end

    # The native text inventory is independent of source paint-order binding.
    # Publish it only after the complete source-root and bounds checks succeed.
    def self.collect_page_composition_inventory!(builder, text_items, opts = {})
      return nil unless builder.respond_to?(:fill_only_groups) && builder.page_group
      masks = Array(builder.fill_only_groups)
      masks_by_id = {}
      masks.each do |record|
        group = record[:group]
        masks_by_id[group.entityID] = record if group && group.valid?
      end
      source_ids = {}
      Array(text_items).each do |item|
        source_ids[item.source_span_id.to_s] = true if item.respond_to?(:source_span_id)
      end
      source_units = Array(opts[:source_units])
      source_units_by_id = {}
      source_units.each do |unit|
        id = unit.is_a?(Hash) ? unit[:source_unit_id].to_s : ''
        if id.empty? || source_units_by_id.key?(id)
          raise RepresentationFidelity::ContractError,
                'source-unit identifiers are missing or duplicated before mask composition'
        end
        source_units_by_id[id] = unit
      end
      roots = []
      found_source_units = {}
      scanned_groups = 0
      run_control_checkpoint!(opts, :white_mask_scan,
        :page => opts[:page_number], :completed => 0, :total => 1)
      walk = lambda do |entities, parent_transform|
        entities.to_a.each do |entity|
          kind = entity.respond_to?(:typename) ? entity.typename.to_s : ''
          next unless ['Group', 'ComponentInstance', 'Image'].include?(kind)
          scanned_groups += 1
          if (scanned_groups % 64).zero?
            run_control_checkpoint!(opts, :white_mask_scan,
              :page => opts[:page_number], :completed => 0, :total => 1)
          end
          transform = parent_transform * entity.transformation
          mask = masks_by_id[entity.entityID]
          mask[:transformation] = transform if mask
          source_id = entity.get_attribute('BC_PDF_Importer', 'source_span_id', '').to_s
          unit_id = entity.get_attribute('BC_PDF_Importer', 'source_unit_id', '').to_s
          unit = source_units_by_id[unit_id]
          if source_ids.key?(source_id) || unit
            if unit && found_source_units.key?(unit_id)
              raise RepresentationFidelity::ContractError,
                    'source-unit physical roots are missing or duplicated before mask composition'
            end
            verify_composition_source_unit!(entity, unit) if unit
            found_source_units[unit_id] = true if unit
            roots << { :group => entity, :transformation => transform,
              :parent_transform => parent_transform, :verified_source_unit => !!unit }
          elsif kind != 'Image'
            children = entity.respond_to?(:entities) ? entity.entities : entity.definition.entities
            walk.call(children, transform)
          end
        end
      end
      walk.call(builder.page_group.entities, Geom::Transformation.new)
      run_control_checkpoint!(opts, :white_mask_scan,
        :page => opts[:page_number], :completed => 1, :total => 1)
      unless roots.count { |root| root[:verified_source_unit] } == source_units.length
        raise RepresentationFidelity::ContractError, 'source-unit physical roots are missing or duplicated before mask composition'
      end
      highest_text_z = 0.0
      roots.each do |root|
        bounds = root[:group].bounds
        8.times do |index|
          z = bounds.corner(index).transform(root[:parent_transform]).z.to_f
          unless z.finite?
            raise RepresentationFidelity::ContractError,
                  'native text bounds contain a nonfinite height'
          end
          highest_text_z = z if z > highest_text_z
        end
      end
      { :page_group => builder.page_group, :masks => masks, :roots => roots,
        :highest_text_z => highest_text_z }
    end

    def self.compose_page_white_masks!(builder, text_items, media_box, opts = {})
      opts = opts.merge(:mask_progress => {
        :started_at => PlanarWhiteKnockout.white_mask_progress_clock })
      PlanarWhiteKnockout.log_progress!(opts, :page_started, {}, true)
      context = opts[:composition_inventory] ||
        collect_page_composition_inventory!(builder, text_items, opts)
      return nil unless context
      unless context.is_a?(Hash) && builder.page_group &&
             context[:page_group].equal?(builder.page_group) &&
             context[:masks].is_a?(Array) && context[:roots].is_a?(Array) &&
             context[:roots].all? { |root| root.is_a?(Hash) && root[:group] && root[:group].valid? } &&
             context[:highest_text_z].is_a?(Numeric) &&
             context[:highest_text_z].to_f.finite?
        raise RepresentationFidelity::ContractError,
              'native page composition inventory is incomplete'
      end
      masks, roots = context[:masks], context[:roots]
      highest_text_z = context[:highest_text_z]
      source_units = Array(opts[:source_units])
      inventory = { :white_paths => [], :opaque_paths => [], :glyphs => [] }
      # Solid (positive-depth) text is already in front of every page fill;
      # collect_text_faces drops such a root whole. Leave it out of the face
      # walk. With no flat text left, no fill can be cut whatever its colour,
      # so the page SVG is not parsed again and the fills are not walked.
      ink_roots = roots.reject { |root| PlanarWhiteKnockout.solid_text_root?(root) }
      ink_roots = roots if ink_roots.length == roots.length
      if ink_roots.empty?
        report = PlanarWhiteKnockout.empty_result(0).merge(
          :skipped => 'no_flat_text', :solid_text_roots => roots.length,
          :source_masks => masks.length)
        PlanarWhiteKnockout.log_progress!(opts, :page_completed,
          { :composed_groups => 0, :unchanged_no_ink_groups => 0,
            :failed_groups => 0, :skipped => 'no_flat_text' }, true)
        return { :report => report, :highest_text_z => highest_text_z,
                 :final_page_crops => [] }
      end
      unless ink_roots.all? { |root| root[:group].typename.to_s == 'Image' }
        document = opts[:svg_provider].call
        unless document && !document[:svg].to_s.empty?
          raise RepresentationFidelity::ContractError,
            'source SVG is unavailable for native paint-order verification'
        end
        source_svg_sha256 = Digest::SHA256.hexdigest(document[:svg].to_s)
        source_units.each do |unit|
          expected = unit[:expected_evidence]
          unless expected && expected[:source_identity][:svg_sha256] == source_svg_sha256
            raise RepresentationFidelity::ContractError, 'source-unit paint order uses a different source SVG'
          end
        end
        PlanarWhiteKnockout.log_progress!(opts, :source_inventory_started, {}, true)
        inventory = SvgPaintOrder.build(document[:svg], media_box,
          :scale => opts[:scale], :svg_page_box => opts[:svg_page_box], :y_offset => 0.0,
          :page_rotation => opts[:page_rotation],
          :run_controller => opts[:run_controller], :page_number => opts[:page_number])
        run_control_checkpoint!(opts, :white_mask_inventory,
          :page => opts[:page_number], :completed => 1, :total => 1)
        transform = page_representation_transform(media_box, opts[:scale],
          opts[:page_rotation], opts[:y_offset])
        [:white_paths, :opaque_paths, :glyphs].each do |key|
          inventory[key] = Array(inventory[key]).map do |record|
            copy = record.dup
            copy[:loops] = Array(record[:loops]).map do |loop|
              loop.map do |point|
                local = point.respond_to?(:x) ? point : Geom::Point3d.new(*point)
                local.transform(transform)
              end
            end
            copy
          end
        end
      end
      control_opts = { :run_controller => opts[:run_controller],
                       :page_number => opts[:page_number], :mask_progress => opts[:mask_progress] }
      control_opts[:run_controller] = PlanarWhiteKnockout.progress_controller(
        opts[:run_controller], control_opts)
      PlanarWhiteKnockout.log_progress!(opts, :source_binding_started,
        { :source_masks => masks.length, :text_roots => ink_roots.length }, true)
      bound = SvgPaintBinding.prepare(masks, ink_roots, inventory,
        control_opts.merge(:scale => opts[:scale]))
      PlanarWhiteKnockout.log_progress!(opts, :source_binding_completed,
        { :bound_masks => bound[:masks].length, :ink_faces => bound[:ink_faces].length }, true)
      report = PlanarWhiteKnockout.compose!(bound[:masks], ink_roots,
        control_opts.merge(:ink_faces => bound[:ink_faces], :continue_mask_failures => true))
      report[:solid_text_roots] = roots.length - ink_roots.length
      report[:source_binding] = bound[:binding]
      report[:source_svg_sha256] = source_svg_sha256 if document
      PlanarWhiteKnockout.log_progress!(opts, :page_completed,
        { :composed_groups => report[:composed_groups],
          :unchanged_no_ink_groups => report[:unchanged_no_ink_groups],
          :failed_groups => report[:failed_groups] }, true)
      { :report => report, :highest_text_z => highest_text_z,
        :final_page_crops => bound[:ink_faces].select { |face| face[:final_page_crop] == true } }
    rescue StandardError => error
      PlanarWhiteKnockout.log_progress!(opts, :page_interrupted,
        { :error_class => error.class.name, :detail => error.message }, true)
      raise # Preserve cancellation/rollback/mismatch identity and propagation.
    end

    def self.record_page_white_mask_composition!(stats, page_num, composition)
      report = composition[:report]
      stats[:planar_white_knockout] ||= []
      stats[:planar_white_knockout] << report.merge(:page => page_num)
      failed = report[:failed_groups].to_i
      return report if failed == 0
      detail = "#{failed} source fill(s) were left unchanged; text drawn over them may be hidden. " \
               'Compare these areas with the PDF'
      record_page_step_down!(stats, page_num, 'white_areas',
        'white_area_check_failed', detail)
      report
    end

    def self.late_overlay_composition_context!(composition, inventory, opts = {})
      source = composition || inventory
      unless source.is_a?(Hash) && source[:highest_text_z].is_a?(Numeric) &&
             source[:highest_text_z].to_f.finite?
        raise RepresentationFidelity::ContractError,
              'native text-height inventory is unavailable for final vector annotations'
      end
      crops = if composition
                composition[:final_page_crops]
              else
                unless inventory[:roots].is_a?(Array) && inventory[:roots].all? do |root|
                  root.is_a?(Hash) && root[:group] && root[:group].valid?
                end
                  raise RepresentationFidelity::ContractError,
                        'native text roots are unavailable for final vector annotations'
                end
                # A failed white-mask binding does not invalidate measured text
                # height or independently certified final-page raster crops.
                # Only this failure path repeats the read-only face scan.
                faces = PlanarWhiteKnockout.collect_text_faces(inventory[:roots], opts)
                unless faces.is_a?(Array)
                  raise RepresentationFidelity::ContractError,
                        'native raster-overlap inventory is unavailable for final vector annotations'
                end
                faces.select { |face| face[:final_page_crop] == true }
              end
      unless crops.is_a?(Array)
        raise RepresentationFidelity::ContractError,
              'native raster-overlap inventory is unavailable for final vector annotations'
      end
      { :highest_text_z => source[:highest_text_z], :final_page_crops => crops }
    end

    def self.verify_composition_source_unit!(entity, row)
      expected = row[:expected_evidence]
      dictionary = 'BC_PDF_Importer'
      unless expected.is_a?(Hash) && expected[:schema] == 'bcs.source_unit_expected/1.0' &&
             expected[:source_identity].is_a?(Hash) &&
             expected[:source_unit_id] == row[:source_unit_id] &&
             expected[:evidence_sha256] == RepresentationFidelity.canonical_sha256(
               expected.reject { |key, _value| key == :evidence_sha256 }) &&
             entity.get_attribute(dictionary, 'source_claim_root', false) == true &&
             entity.get_attribute(dictionary, 'source_unit_id', '') == expected[:source_unit_id] &&
             entity.get_attribute(dictionary, 'source_kind', '') == 'svg_glyph_placement' &&
             entity.get_attribute(dictionary, 'representation', '') == expected[:representation].to_s &&
             entity.get_attribute(dictionary, 'source_span_id', '').to_s.empty? &&
             entity.get_attribute(dictionary, 'source_evidence_sha256', '') == expected[:evidence_sha256] &&
             entity.get_attribute(dictionary, 'source_placement_indices', []) == expected[:source_identity][:placement_indices]
        raise RepresentationFidelity::ContractError, 'source-unit paint order lacks certified physical identity'
      end
      physical = RepresentationFidelity.physical_evidence([entity])
      unless [:physical_geometry_sha256, :physical_style_sha256, :physical_entity_count].all? do |key|
        physical[key] == expected[key]
      end
        raise RepresentationFidelity::ContractError, 'source-unit geometry changed before mask composition'
      end
      true
    end

    # True when all four PDF media-space bbox corners are present (may be 0.0).
    def self.source_text_bbox_complete?(item)
      return false unless item
      names = [:bbox_x0, :bbox_y0, :bbox_x1, :bbox_y1]
      return false unless names.all? { |name| item.respond_to?(name) }
      names.none? { |name| item.send(name).nil? }
    rescue StandardError
      false
    end

    # Build an axis-aligned source bbox from the PDF text-matrix origin and
    # nominal font size. Used when Poppler emits no word element (whitespace
    # operands) but the internal parser still recovered a complete decode.
    def self.synthesize_source_text_bbox_pdf(item)
      raise ArgumentError, 'text item is unavailable' unless item
      x = Float(item.x)
      y = Float(item.y)
      fs = Float(item.respond_to?(:font_size) ? item.font_size : 0.0)
      unless x.finite? && y.finite? && fs.finite? && fs > 0.0
        raise ArgumentError, 'text origin/size cannot synthesize a source bbox'
      end
      chars = item.respond_to?(:text) ? item.text.to_s.length : 0
      chars = 1 if chars < 1
      # Half-em per character keeps a positive run width for space operands
      # without inventing a visible glyph extent larger than the nominal size.
      width = fs * 0.5 * chars
      min_width = fs * 0.25
      width = min_width if width < min_width
      angle = item.respond_to?(:angle) ? item.angle.to_f : 0.0
      if angle.abs > 45.0 && angle.abs < 135.0
        [x, y, x + fs, y + width]
      else
        [x, y, x + width, y + fs]
      end
    end

    # Return the item unchanged when its source bbox is already complete;
    # otherwise clone with a synthesized bbox from text-matrix origin/size.
    def self.ensure_complete_source_text_bbox(item)
      return item if source_text_bbox_complete?(item)
      box = synthesize_source_text_bbox_pdf(item)
      clone = TextParser::TextItem.new(
        item.text,
        item.x,
        item.y,
        item.font_size,
        item.respond_to?(:angle) ? item.angle : 0.0,
        item.respond_to?(:font_name) ? item.font_name : nil,
        item.respond_to?(:raw_font_size) ? item.raw_font_size : nil,
        box[0],
        box[1],
        box[2],
        box[3],
        item.respond_to?(:layer_name) ? item.layer_name : nil,
        item.respond_to?(:source_span_id) ? item.source_span_id : nil
      )
      if clone.respond_to?(:source_decode_complete=) &&
         item.respond_to?(:source_decode_complete)
        clone.source_decode_complete = item.source_decode_complete
      end
      clone.source_paint_order = item.source_paint_order if
        item.respond_to?(:source_paint_order) && clone.respond_to?(:source_paint_order=)
      [:source_code_tokens, :source_text_matrix, :source_text_state,
       :source_show_operand, :source_show_operator].each do |name|
        clone.send("#{name}=", item.send(name)) if item.respond_to?(name)
      end
      clone
    end

    def self.nearest_indexed_text_angle_hint(item, candidates)
      return nil if Array(candidates).empty?
      ix, iy = text_item_anchor_for_angle(item)
      fs = [item.font_size.to_f, 1.0].max
      threshold = [fs * 2.5, 24.0].max
      threshold_squared = threshold * threshold
      best = nil

      Array(candidates).each do |candidate|
        hint = candidate[0]
        hx = candidate[1].to_f
        hy = candidate[2].to_f
        dx = hx - ix
        dy = hy - iy
        distance_squared = (dx * dx) + (dy * dy)
        next if distance_squared > threshold_squared
        if best.nil? || distance_squared < best[0]
          best = [distance_squared, hint]
        end
      end

      best ? best[1] : nil
    rescue StandardError
      nil
    end

    def self.nearest_text_angle_hint(item, hints)
      text = normalize_text_key(item.text)
      return nil if text.empty?
      candidates = Array(hints).map do |hint|
        next unless normalize_text_key(hint.text) == text
        hx, hy = text_item_anchor_for_angle(hint)
        [hint, hx, hy]
      end.compact
      nearest_indexed_text_angle_hint(item, candidates)
    rescue StandardError
      nil
    end

    def self.normalize_text_key(text)
      text.to_s.gsub(/\s+/, ' ').strip
    rescue StandardError
      ''
    end

    def self.text_item_anchor_for_angle(item)
      if item.respond_to?(:bbox_x0) && item.bbox_x0 && item.bbox_x1 &&
         item.bbox_y0 && item.bbox_y1
        [
          (item.bbox_x0.to_f + item.bbox_x1.to_f) * 0.5,
          (item.bbox_y0.to_f + item.bbox_y1.to_f) * 0.5
        ]
      else
        [item.x.to_f, item.y.to_f]
      end
    rescue StandardError
      [0.0, 0.0]
    end

    def self.clone_text_item_with_angle(item, angle)
      clone_text_item_with_hints(
        item,
        TextParser::TextItem.new(
          item.text, item.x, item.y, item.font_size, angle,
          item.font_name,
          item.respond_to?(:raw_font_size) ? item.raw_font_size : nil
        )
      )
    rescue StandardError
      item
    end

    # Merge exact internal semantic content, PDF text-matrix origin, nominal
    # size, and angle onto external bbox items. Poppler gives excellent
    # coverage and bboxes; the internal parser keeps the source operand.
    def self.clone_text_item_with_hints(item, hint)
      nominal_size = begin
        v = hint.font_size.to_f
        v > 0.05 ? v : item.font_size
      rescue StandardError
        item.font_size
      end
      clone = TextParser::TextItem.new(
        hint.text,
        hint.x,
        hint.y,
        nominal_size,
        hint.angle.to_f,
        item.font_name,
        hint.respond_to?(:raw_font_size) ? hint.raw_font_size : item.raw_font_size,
        item.respond_to?(:bbox_x0) ? item.bbox_x0 : nil,
        item.respond_to?(:bbox_y0) ? item.bbox_y0 : nil,
        item.respond_to?(:bbox_x1) ? item.bbox_x1 : nil,
        item.respond_to?(:bbox_y1) ? item.bbox_y1 : nil,
        item.respond_to?(:layer_name) ? item.layer_name : nil,
        # Clones keep the source item's span identity (corrective §1).
        item.respond_to?(:source_span_id) ? item.source_span_id : nil
      )
      if clone.respond_to?(:source_decode_complete=)
        complete = hint.respond_to?(:source_decode_complete) ?
          hint.source_decode_complete : nil
        clone.source_decode_complete = complete == true
      end
      clone.source_paint_order = hint.source_paint_order if
        hint.respond_to?(:source_paint_order) && clone.respond_to?(:source_paint_order=)
      clone
    rescue StandardError
      item
    end

    # Auto-mode flood heuristics (mirrors the FreeCAD importer behavior).
    # Catches decorative/map pages that are technically vector paths but are not
    # useful CAD geometry in SketchUp.
    AUTO_FILL_DRAWING_THRESHOLD = 400
    AUTO_FILL_HEAVY_RATIO = 0.60
    AUTO_FILL_STROKE_MAX = 0.22
    AUTO_FILL_PURE_RATIO = 0.95
    AUTO_FILL_PURE_STROKE_MAX = 0.02
    AUTO_FILL_PURE_MIN_GROUPS = 12
    AUTO_FILL_PURE_MIN_ITEMS = 24
    AUTO_FILL_PURE_LARGE_RECT_RATIO = 0.03

    def self.path_bbox(path)
      return nil unless path && path.respond_to?(:subpaths) && path.subpaths
      min_x = nil
      min_y = nil
      max_x = nil
      max_y = nil

      path.subpaths.each do |sp|
        next unless sp && sp.respond_to?(:segments) && sp.segments
        sp.segments.each do |seg|
          next unless seg && seg.respond_to?(:points) && seg.points
          seg.points.each do |pt|
            next unless pt && pt.length >= 2
            x = pt[0].to_f
            y = pt[1].to_f
            min_x = x if min_x.nil? || x < min_x
            min_y = y if min_y.nil? || y < min_y
            max_x = x if max_x.nil? || x > max_x
            max_y = y if max_y.nil? || y > max_y
          end
        end
      end
      return nil if min_x.nil? || min_y.nil? || max_x.nil? || max_y.nil?
      [min_x, min_y, max_x, max_y]
    end

    def self.vector_path_stats(paths, media_box)
      total = paths ? paths.length : 0
      empty = {
        total: 0,
        fill_only_ratio: 0.0,
        stroke_ratio: 0.0,
        fill_only_count: 0,
        stroke_count: 0,
        total_item_count: 0,
        max_rect_ratio: 0.0
      }
      return empty if total <= 0

      page_w = ((media_box[2] || 0).to_f - (media_box[0] || 0).to_f).abs
      page_h = ((media_box[3] || 0).to_f - (media_box[1] || 0).to_f).abs
      page_area = page_w * page_h
      page_area = 0.0 if page_area.nan? || page_area.infinite?

      fill_only = 0
      stroke_count = 0
      total_items = 0
      max_rect_ratio = 0.0

      paths.each do |path|
        has_fill = !!(path && path.fill)
        has_stroke = !!(path && path.stroke)
        fill_only += 1 if has_fill && !has_stroke
        stroke_count += 1 if has_stroke

        if path && path.respond_to?(:subpaths) && path.subpaths
          path.subpaths.each do |sp|
            total_items += sp.segments.length if sp && sp.respond_to?(:segments) && sp.segments
          end
        end

        if page_area > 0.0
          bbox = path_bbox(path)
          if bbox
            w = (bbox[2] - bbox[0]).abs
            h = (bbox[3] - bbox[1]).abs
            ratio = (w * h) / page_area
            max_rect_ratio = ratio if ratio > max_rect_ratio
          end
        end
      end

      {
        total: total,
        fill_only_ratio: fill_only.to_f / total.to_f,
        stroke_ratio: stroke_count.to_f / total.to_f,
        fill_only_count: fill_only,
        stroke_count: stroke_count,
        total_item_count: total_items,
        max_rect_ratio: max_rect_ratio
      }
    end

    def self.looks_like_fill_art_flood?(paths, media_box)
      stats = vector_path_stats(paths, media_box)
      n = stats[:total]
      fill_ratio = stats[:fill_only_ratio]
      stroke_ratio = stats[:stroke_ratio]
      total_items = stats[:total_item_count]
      max_rect_ratio = stats[:max_rect_ratio]

      # Average items per drawing — glyph/fill-art floods have 1-3 items,
      # real drawings (garden plans, floor plans) have many more
      avg_items = n > 0 ? total_items.to_f / n : 0.0

      pure_fill = fill_ratio >= AUTO_FILL_PURE_RATIO &&
                  stroke_ratio <= AUTO_FILL_PURE_STROKE_MAX &&
                  avg_items <= 5.0
      if pure_fill && n >= AUTO_FILL_PURE_MIN_GROUPS
        if total_items >= AUTO_FILL_PURE_MIN_ITEMS ||
           max_rect_ratio >= AUTO_FILL_PURE_LARGE_RECT_RATIO
          return [true, stats]
        end
      end

      if n >= AUTO_FILL_DRAWING_THRESHOLD &&
         fill_ratio >= AUTO_FILL_HEAVY_RATIO &&
         stroke_ratio <= AUTO_FILL_STROKE_MAX &&
         avg_items <= 5.0
        return [true, stats]
      end

      [false, stats]
    end

    def self.fit_ignored_entity?(entity)
      return true unless entity
      return true if defined?(Sketchup::Text) && entity.is_a?(Sketchup::Text)
      return true if defined?(Sketchup::Dimension) && entity.is_a?(Sketchup::Dimension)
      false
    end

    def self.fit_usable_bounds?(bb)
      return false unless bb && bb.valid?
      begin
        dx = (bb.max.x.to_f - bb.min.x.to_f).abs
        dy = (bb.max.y.to_f - bb.min.y.to_f).abs
        dz = (bb.max.z.to_f - bb.min.z.to_f).abs
        (dx + dy + dz) > 1.0e-9
      rescue StandardError
        false
      end
    end

    def self.normalize_page_arrangement(raw)
      key = raw.to_s.strip.downcase
      return :overlay if key.include?("overlay")
      return :touch if key.include?("touch")
      return :compact if key.include?("compact")
      :spread
    end

    def self.normalized_requested_pages(requested, page_count)
      PageSelection.resolve(requested, page_count)
    end

    def self.normalize_page_gap_ratio(raw)
      val = begin
        Float(raw)
      rescue StandardError
        0.20
      end
      val = 0.20 unless val.finite?
      [[val, 0.0].max, 1.0].min
    end

    PAGE_GROUP_DICTIONARY = 'BC_PDF_Importer'.freeze
    PAGE_GROUP_KEY = 'page_group'.freeze
    LEGACY_PAGE_GROUP_NAME = /\APDF Page \d+\z/

    def self.mark_pdf_page_group!(group)
      return group unless group && group.respond_to?(:set_attribute)
      group.set_attribute(PAGE_GROUP_DICTIONARY, PAGE_GROUP_KEY, true)
      group
    rescue StandardError => e
      Logger.warn('Placement', "page group mark failed: #{e.message}")
      group
    end

    # Top-level PDF pages already in the model: marked page groups, resume
    # journal groups, explicit Raster page images and older "PDF Page N"
    # groups. Anything else (a template's person figure, the user's own
    # geometry) is ignored.
    def self.pdf_page_entities(model)
      return [] unless model && model.respond_to?(:active_entities)
      entities = model.active_entities
      return [] unless entities && entities.respond_to?(:to_a)
      entities.to_a.select { |entity| pdf_page_entity?(entity) }
    rescue StandardError => e
      Logger.warn('Placement', "earlier PDF page lookup failed: #{e.message}")
      []
    end

    def self.pdf_page_entity?(entity)
      return false if entity.respond_to?(:valid?) && !entity.valid?
      typename = entity.respond_to?(:typename) ? entity.typename.to_s : ''
      return false unless %w[Group Image].include?(typename)
      if entity.respond_to?(:get_attribute)
        return true if entity.get_attribute(PAGE_GROUP_DICTIONARY, PAGE_GROUP_KEY, nil) == true
        journal = entity.get_attribute(ImportRunControl::JOURNAL_DICTIONARY, 'journal_id', nil)
        return true unless journal.to_s.empty?
        kind = entity.get_attribute(PAGE_GROUP_DICTIONARY, 'source_kind', nil)
        return true if kind.to_s == 'page_raster'
      end
      name = entity.respond_to?(:name) ? entity.name.to_s : ''
      !(name =~ LEGACY_PAGE_GROUP_NAME).nil?
    rescue StandardError
      false
    end

    # Where a new import's first page starts. 0.0 when the model holds no
    # earlier PDF pages, so a first import lands at the origin exactly as
    # before. Otherwise just above the highest earlier page, with the same
    # 20% gap that Spread leaves between pages. first_page_height_in may be
    # a number or a callable; it is only read when earlier pages exist.
    def self.import_base_y_offset(model, first_page_height_in)
      tops = pdf_page_entities(model).map { |entity| entity_top_y(entity) }.compact
      return 0.0 if tops.empty?
      height = first_page_height_in.respond_to?(:call) ? first_page_height_in.call : first_page_height_in
      height = height.to_f
      height = 11.0 unless height.finite? && height > 0.0
      offset = tops.max + height * 0.20
      Logger.info('Placement', "Earlier PDF pages found; this import starts at y=#{offset.round(3)} in.")
      offset
    rescue StandardError => e
      Logger.warn('Placement', "start offset failed, using the origin: #{e.message}")
      0.0
    end

    def self.entity_top_y(entity)
      return nil unless entity.respond_to?(:bounds)
      bounds = entity.bounds
      return nil unless bounds && bounds.respond_to?(:max)
      return nil if bounds.respond_to?(:empty?) && bounds.empty?
      top = bounds.max.y.to_f
      top.finite? ? top : nil
    rescue StandardError
      nil
    end

    # Start of a fresh (not resumed) import: above earlier PDF pages, or the
    # origin in an empty model. The gap uses the first requested page's
    # height, which is read only when earlier pages exist.
    def self.fresh_import_start_offset(model, parser, requested_pages, opts)
      first_requested = Array(requested_pages).first
      import_base_y_offset(model, lambda {
        requested_page_height_in(parser, first_requested, opts[:scale])
      })
    end

    # Height in model inches of the first requested page (crop box when
    # present, rotation-aware, times the import scale).
    def self.requested_page_height_in(parser, page_num, scale)
      raw = parser.page_data(page_num)
      raw = {} unless raw.is_a?(Hash)
      box = raw[:crop_box]
      box = raw[:media_box] unless box.is_a?(Array) && box.length >= 4
      box = [0, 0, 612, 792] unless box.is_a?(Array) && box.length >= 4
      rotation = PageTransform.normalize_rotation(raw[:rotation])
      factor = scale.to_f
      factor = 1.0 unless factor > 0.0
      PageTransform.effective_height(box, rotation).to_f / 72.0 * factor
    rescue StandardError => e
      Logger.warn('Placement', "page height lookup failed: #{e.message}")
      11.0
    end

    def self.page_stack_step(page_height_in, arrangement, gap_ratio)
      h = page_height_in.to_f
      h = 11.0 if h <= 0.0
      case arrangement
      when :overlay
        0.0
      when :touch
        h
      when :compact
        h * (1.0 + gap_ratio.to_f)
      else
        h * 1.2
      end
    end

    # Add a deterministic page-sized fit box in SketchUp model space.
    # This makes "fit all" resilient even when imported entities contain
    # sparse labels, nested groups, or occasional outlier bounds.
    def self.add_page_fit_bounds(target_bb, media_box, render_box, scale, y_offset, page_rotation = 0)
      return unless target_bb
      return unless media_box.is_a?(Array) && media_box.length >= 4
      return unless render_box.is_a?(Array) && render_box.length >= 4

      s = scale.to_f
      s = 1.0 if s <= 0.0
      oy = y_offset.to_f

      rx0 = render_box[0].to_f
      ry0 = render_box[1].to_f
      rx1 = render_box[2].to_f
      ry1 = render_box[3].to_f

      rb = PageTransform.transform_bbox(rx0, ry0, rx1, ry1, media_box, page_rotation)
      x0 = rb[0] * (1.0 / 72.0) * s
      y0 = rb[1] * (1.0 / 72.0) * s + oy
      x1 = rb[2] * (1.0 / 72.0) * s
      y1 = rb[3] * (1.0 / 72.0) * s + oy

      px0, py0, px1, py1 = ImportBounds.padded_fit_corners(x0, y0, x1, y1, s)
      bb = Geom::BoundingBox.new
      bb.add(Geom::Point3d.new(px0, py0, 0.0))
      bb.add(Geom::Point3d.new(px1, py1, 0.0))
      return unless fit_usable_bounds?(bb)

      target_bb.add(bb)
    rescue StandardError => e
      Logger.warn("Pipeline", "add_page_fit_bounds failed: #{e.message}")
    end

    def self.bb_corners(bb)
      mn = bb.min
      mx = bb.max
      [
        Geom::Point3d.new(mn.x, mn.y, mn.z),
        Geom::Point3d.new(mx.x, mn.y, mn.z),
        Geom::Point3d.new(mn.x, mx.y, mn.z),
        Geom::Point3d.new(mx.x, mx.y, mn.z),
        Geom::Point3d.new(mn.x, mn.y, mx.z),
        Geom::Point3d.new(mx.x, mn.y, mx.z),
        Geom::Point3d.new(mn.x, mx.y, mx.z),
        Geom::Point3d.new(mx.x, mx.y, mx.z)
      ]
    end

    def self.add_bounds_with_transform(target_bb, source_bb, transform = nil)
      return unless fit_usable_bounds?(source_bb)
      if transform
        bb_corners(source_bb).each { |pt| target_bb.add(pt.transform(transform)) }
      else
        target_bb.add(source_bb)
      end
    rescue StandardError
      nil
    end

    # Collect bounds recursively while ignoring text/dimension annotations.
    # This prevents a single outlier label from blowing up fit extents.
    def self.collect_fit_bounds(entity, out_bb, parent_transform = nil, depth = 0)
      return if entity.nil? || !entity.valid?
      return if fit_ignored_entity?(entity)
      return if depth > 12

      if defined?(Sketchup::Group) && entity.is_a?(Sketchup::Group)
        world_t = parent_transform ? (parent_transform * entity.transformation) : entity.transformation
        nested = Geom::BoundingBox.new
        entity.entities.each { |child| collect_fit_bounds(child, nested, world_t, depth + 1) }
        if fit_usable_bounds?(nested)
          out_bb.add(nested)
        end
        return
      end

      if defined?(Sketchup::ComponentInstance) && entity.is_a?(Sketchup::ComponentInstance)
        world_t = parent_transform ? (parent_transform * entity.transformation) : entity.transformation
        nested = Geom::BoundingBox.new
        entity.definition.entities.each { |child| collect_fit_bounds(child, nested, world_t, depth + 1) }
        if fit_usable_bounds?(nested)
          out_bb.add(nested)
        end
        return
      end

      add_bounds_with_transform(out_bb, entity.bounds, parent_transform)
    rescue StandardError
      nil
    end


    def self.lock_parallel_projection(view)
      return unless view && view.respond_to?(:camera)
      camera = view.camera
      return unless camera && camera.respond_to?(:perspective=)
      return unless camera.perspective
      camera.perspective = false
      view.camera = camera if view.respond_to?(:camera=)
    rescue StandardError
      nil
    end

    def self.apply_camera_top_ortho(view, bb)
      return unless view && fit_usable_bounds?(bb)
      center = bb.center
      dx = (bb.max.x.to_f - bb.min.x.to_f).abs
      dy = (bb.max.y.to_f - bb.min.y.to_f).abs
      vw = nil
      vh = nil
      begin
        if view.respond_to?(:vpwidth) && view.respond_to?(:vpheight)
          vw = view.vpwidth
          vh = view.vpheight
        end
      rescue StandardError
        vw = nil
        vh = nil
      end
      height = ImportBounds.ortho_view_height(dx, dy, vw, vh)
      eye_z = [1000.0, height * 10.0].max
      eye = Geom::Point3d.new(center.x, center.y, center.z + eye_z)
      target = center
      up = Geom::Vector3d.new(0, 1, 0)
      # Update the view's native camera in place. In SketchUp 2017 assigning a
      # replacement camera can display correctly while save/reopen restores the
      # previous perspective camera. Camera#set also commits the native view.
      camera = view.camera
      camera.perspective = false
      framed = false
      begin
        if camera.respond_to?(:height=)
          camera.height = height
          framed = true
        end
      rescue StandardError
        framed = false
      end
      camera.set(eye, target, up)
      view.invalidate if view.respond_to?(:invalidate)
      framed
    rescue StandardError
      false
    end

    # Zoom to imported geometry only — avoids reframing the whole model.
    def self.zoom_extents_imported_only(model, view, imported_roots)
      roots = Array(imported_roots).select { |e| e && e.valid? }
      return false if roots.empty?

      hidden = []
      begin
        model.active_entities.each do |e|
          next unless e.valid? && e.respond_to?(:visible?)
          next if roots.include?(e)
          next unless e.visible?
          e.visible = false
          hidden << e
        end
        view.zoom_extents
        true
      rescue StandardError
        false
      ensure
        hidden.each do |e|
          begin
            e.visible = true if e.valid?
          rescue StandardError
            next
          end
        end
      end
    end

    def self.apply_pdf_color_display(model)
      return false unless model && model.respond_to?(:rendering_options)
      options = model.rendering_options
      return false unless options
      desired = {
        'EdgeColorMode' => 0, 'DisplayColorByLayer' => false,
        'RenderMode' => 2, 'Texture' => true
      }
      previous = {}
      desired.each_key { |key| previous[key] = options[key] }
      # SketchUp's ordinary viewport lighting brightens planar PDF materials.
      # Use the native flat display recipe; preserve source RGB values and
      # leave geometry/materials untouched. These ShadowInfo keys exist in
      # SketchUp 6+, including Make 2017. Capture every prior value first.
      shadows = model.respond_to?(:shadow_info) ? model.shadow_info : nil
      desired_shadows = shadows ? {
        'UseSunForAllShading' => true, 'Light' => 0,
        'Dark' => 80, 'DisplayShadows' => false
      } : {}
      previous_shadows = {}
      desired_shadows.each_key { |key| previous_shadows[key] = shadows[key] }
      desired.each { |key, value| options[key] = value }
      desired_shadows.each { |key, value| shadows[key] = value }
      unless desired.all? { |key, value| options[key] == value }
        raise 'native PDF color display settings were not retained'
      end
      unless desired_shadows.all? { |key, value| shadows[key] == value }
        raise 'native PDF flat shading settings were not retained'
      end
      true
    rescue StandardError => error
      # Display preference failure does not invalidate stored source geometry.
      # Restore the prior style and report how to reveal the retained colors.
      (previous || {}).each do |key, value|
        begin
          options[key] = value
          unless options[key] == value
            Logger.warn('Pipeline', "Could not restore display option #{key}: native setting was not retained")
          end
        rescue StandardError => restore_error
          Logger.warn('Pipeline', "Could not restore display option #{key}: #{restore_error.message}")
        end
      end
      (previous_shadows || {}).each do |key, value|
        begin
          shadows[key] = value
          unless shadows[key] == value
            Logger.warn('Pipeline', "Could not restore shading option #{key}: native setting was not retained")
          end
        rescue StandardError => restore_error
          Logger.warn('Pipeline', "Could not restore shading option #{key}: #{restore_error.message}")
        end
      end
      Logger.warn('Pipeline', "PDF colors are stored, but native display setup failed: #{error.message}. " \
        'Use Shaded with Textures and edge color By Material to display PDF colors.')
      false
    end

    def self.apply_top_view_fit(model, preferred_bb = nil, imported_entities = nil)
      return unless model
      view = model.active_view
      return unless view
      apply_pdf_color_display(model)

      preferred_valid = fit_usable_bounds?(preferred_bb)
      bb = Geom::BoundingBox.new
      bb.add(preferred_bb) if preferred_valid

      fit_targets = []
      unless fit_usable_bounds?(bb)
        targets = Array(imported_entities)
        if targets.empty?
          begin
            targets = model.active_entities.to_a
          rescue StandardError
            targets = []
          end
        end

        fit_targets = targets.select do |e|
          next false unless e && e.valid? && e.respond_to?(:bounds)
          next false if fit_ignored_entity?(e)
          fit_usable_bounds?(e.bounds)
        end

        # If a page only produced label entities, still fit to what was imported.
        if fit_targets.empty?
          fit_targets = targets.select do |e|
            e && e.valid? && e.respond_to?(:bounds) && fit_usable_bounds?(e.bounds)
          end
        end
        fit_targets.each { |e| collect_fit_bounds(e, bb) }
      end

      fit_entities = Array(imported_entities).select { |e| e && e.valid? }
      if fit_entities.empty?
        fit_entities = fit_targets
      end

      framed = false
      if fit_usable_bounds?(bb)
        framed = apply_camera_top_ortho(view, bb)
        unless framed
          begin
            view.zoom(bb)
            framed = true
          rescue StandardError
            framed = false
          end
        end
      end

      # Entity zoom is a fallback when page/geometry bounds zoom failed.
      # Do not run after a successful bounds zoom — entity bounds ignore
      # annotation text and can reframe to a corner clump of edges only.
      unless framed
        unless preferred_valid || fit_entities.empty?
          begin
            view.zoom(fit_entities)
            framed = true
          rescue StandardError
          end
        end
      end

      unless framed
        framed = zoom_extents_imported_only(model, view, fit_entities)
      end

      # Last resort: model-wide extents when we have no import bounds at all.
      lock_parallel_projection(view)
      view.zoom_extents unless framed
      # zoom_extents can put the navigation camera back into perspective.
      lock_parallel_projection(view)
    rescue StandardError => e
      Logger.warn("Pipeline", "Auto-fit view failed: #{e.message}")
      begin
        if view && zoom_extents_imported_only(model, view, Array(imported_entities))
          return
        end
        view.zoom_extents if view
      rescue StandardError
      end
    end

    # A resumable run builds one page at a time, including pages retained from
    # an earlier run. Fit the complete retained set once; fitting inside each
    # page call leaves the operator looking only at the final page. Journal
    # offsets describe the actual stack (failed pages consume no space).
    def self.fit_retained_pages(model, parser, controller, stats, opts)
      return unless model && parser
      retained = Array(stats[:retained_pages]).map { |page| page.to_i }
      return if retained.empty?
      journal = controller.journal
      return unless journal.is_a?(Hash)
      entries = Array(journal['pages']).select do |entry|
        retained.include?(entry['page_number'].to_i)
      end
      return if entries.empty?
      bounds = Geom::BoundingBox.new
      scale = opts[:scale].to_f
      scale = 1.0 if scale <= 0.0
      arrangement = normalize_page_arrangement(opts[:page_arrangement])
      gap = normalize_page_gap_ratio(opts[:page_gap_ratio])
      entries.each do |entry|
        raw = parser.page_data(entry['page_number'].to_i)
        raise ArgumentError, 'Retained-page source bounds are unavailable' unless raw.is_a?(Hash)
        media = raw[:media_box] || [0, 0, 612, 792]
        render = raw[:crop_box]
        render = media unless render.is_a?(Array) && render.length >= 4
        rotation = PageTransform.normalize_rotation(raw[:rotation])
        height = PageTransform.effective_height(render, rotation) / 72.0 * scale
        height = 11.0 * scale if height <= 0.0
        offset = entry['next_y_offset'].to_f - page_stack_step(height, arrangement, gap)
        add_page_fit_bounds(bounds, media, render, scale, offset, rotation)
      end
      ids = entries.map { |entry| entry['group_persistent_id'].to_i }
      groups = model.active_entities.to_a.select do |entity|
        entity && entity.valid? && entity.respond_to?(:persistent_id) &&
          ids.include?(entity.persistent_id.to_i)
      end
      apply_top_view_fit(model, bounds, groups)
    rescue StandardError => error
      Logger.warn('Pipeline', "Retained-page view fit failed: #{error.message}")
    end

    def self.import_contract_ready?(stats)
      contract = stats[:import_contract_ready]
      return contract if contract == true || contract == false
      return false unless contract.is_a?(Hash)
      contract[:ready] == true || contract['ready'] == true
    end

    def self.record_source_lineage!(stats, source_path, normalized_path,
                                    salvage_note, opts = {})
      raise RepresentationFidelity::ContractError,
            'source-lineage stats are unavailable' unless stats.is_a?(Hash)
      provided = opts.is_a?(Hash) ? opts[:source_lineage] : nil
      provided = {} unless provided.is_a?(Hash)
      lineage = {}
      provided.each do |key, value|
        normalized_key = key.respond_to?(:to_sym) ? key.to_sym : key
        lineage[normalized_key] = value
      end

      immutable_path = File.expand_path(source_path.to_s)
      normalized = File.expand_path(normalized_path.to_s)
      immutable_sha256 = import_file_sha256(opts, immutable_path)
      normalized_sha256 = import_file_sha256(opts, normalized)
      declared_immutable_sha256 = lineage[:immutable_pdf_sha256].to_s
      unless declared_immutable_sha256.empty? ||
             declared_immutable_sha256 == immutable_sha256
        raise RepresentationFidelity::ContractError,
              'immutable source lineage SHA256 differs from imported bytes'
      end

      lineage[:original_pdf_path] ||= immutable_path
      lineage[:original_pdf_sha256] ||= immutable_sha256
      lineage[:immutable_pdf_path] = immutable_path
      lineage[:immutable_pdf_sha256] = immutable_sha256
      lineage[:normalized_pdf_path] = normalized
      lineage[:normalized_pdf_sha256] = normalized_sha256
      lineage[:salvage_note] = salvage_note
      stats[:source_lineage] = lineage
      stats[:source_input_path] = immutable_path
      stats[:source_input_sha256] = immutable_sha256
      stats[:normalized_input_path] = normalized
      stats[:normalized_input_sha256] = normalized_sha256
      stats[:salvage_note] = salvage_note
      lineage
    end

    # K7: Poppler had to rebuild a damaged PDF before import. The drawing is
    # delivered, but part of it may be missing, so the import report, Import
    # Health and the end-of-import status line say so. Nothing is recorded
    # for an intact, annotation-normalized or empty-password PDF.
    def self.record_pdf_repair!(stats, pdf_repaired)
      return stats unless pdf_repaired == true && stats.is_a?(Hash)
      stats.merge!(PdfSalvage.repair_report_fields(true))
    end

    # Audit import (slow self-checks), default off. On: every per-page proof
    # re-reads the whole PDF as before. Off: the PDF is hashed once per
    # import and "it did not change" is trusted from its size and times.
    def self.audit_mode?(opts)
      return true if opts.is_a?(Hash) && opts[:audit] == true
      ENV['BC_PDF_AUDIT'].to_s.strip =~ /\A(?:1|true|yes|on)\z/i ? true : false
    end

    # Full-file SHA-256, at most once per file per import with Audit off
    # (keyed by path, size and times). Audit on, or no import memo: hash.
    def self.import_file_sha256(opts, path)
      source_path = File.expand_path(path.to_s)
      memo = opts.is_a?(Hash) ? opts[:import_digest_memo] : nil
      unless memo.is_a?(Hash) && !audit_mode?(opts)
        return Digest::SHA256.file(source_path).hexdigest
      end
      stat = File.stat(source_path)
      identity = [stat.size.to_i, stat.mtime.to_f, stat.ctime.to_f]
      key = source_path.downcase
      entry = memo[key]
      if entry.is_a?(Hash) && entry[:file_identity] == identity &&
         entry[:sha256].to_s =~ /\A[0-9a-f]{64}\z/
        return entry[:sha256]
      end
      sha256 = Digest::SHA256.file(source_path).hexdigest
      memo[key] = { :file_identity => identity, :sha256 => sha256 }
      sha256
    end

    # Resource names ("/TT1") of the fonts whose codes carry no meaning.
    def self.unmapped_font_resources(font_rows)
      Array(font_rows).select do |row|
        row[:status].to_s == 'unmapped_glyph_codes'
      end.map { |row| row[:resource].to_s }
    end

    # Recover a page's glyph-code text, or leave every item exactly as it was.
    #
    # The evidence is the content-stream parse: it knows which spans came from
    # a font whose codes carry no meaning, what those codes were, and where
    # they were drawn. An item delivered by that same parse carries its codes
    # and needs no binding at all; an item from the external extractor is bound
    # positionally, and only when exactly one span proves it.
    def self.recover_page_glyph_code_text(text_items, angle_items, parser,
                                          page_num, font_rows, stats)
      return text_items if text_items.nil? || Array(text_items).empty?
      return text_items if unmapped_font_resources(font_rows).empty?

      inputs = parser.page_font_recovery_inputs(page_num)
      return text_items if inputs.empty?

      proofs = {}
      inputs.each do |resource, info|
        proof = GlyphCodeRecovery::FontProof.new(
          info[:program], info[:base_font], info[:widths], info[:default_width]
        )
        next unless proof.usable?
        proofs[resource.to_s] = proof
        proofs[resource.to_s.sub(/\A\//, '')] = proof
      end
      return text_items if proofs.empty?

      evidence = Array(angle_items).empty? ? text_items : angle_items
      recovered, records = GlyphCodeJoin.apply(text_items, evidence, proofs)
      return text_items if records.empty?

      stats[:glyph_code_recoveries] ||= []
      records.each do |record|
        stats[:glyph_code_recoveries] << record.merge(:page_number => page_num)
      end
      proven = records.count { |r| r[:status] == 'recovered' }
      Logger.info(
        'Pipeline',
        "Page #{page_num}: recovered #{proven} of #{records.length} text "         'items the PDF delivered as raw glyph codes'
      )
      recovered
    rescue StandardError => e
      Logger.warn('Pipeline',
                  "Page #{page_num}: glyph-code recovery unavailable: #{e.message}")
      text_items
    end

    # One line per import, never one per span. A sheet whose text decodes says
    # nothing at all; a sheet with raw glyph codes on it warns, because the
    # strings a fabricator would read off that sheet are wrong.
    def self.emit_glyph_code_warning(stats, report_path)
      records = Array(stats[:glyph_code_pages])
      return if records.empty?
      block = GlyphCodeReport.delivery_block(records)
      stats[:text_glyph_codes] = block
      see = report_path && !report_path.to_s.empty? ?
        "See text_glyph_codes in #{report_path}." :
        'See text_glyph_codes in the import report.'
      line = GlyphCodeReport.summary_line(block, see)
      return if line.empty?
      Logger.warn('Pipeline', line)
      stats[:text_glyph_code_warning] = line
    rescue StandardError => e
      Logger.warn('Pipeline', "glyph-code warning unavailable: #{e.message}")
    end

    def self.finalize_import_diagnostics!(path, opts, stats)
      record_ui_responsiveness!(stats)
      ImportRunControl.progress!(:import_report)
      report = QAReport.build_from_stats(path, opts, stats)
      report_target = stats[:import_report_path] || QAReport.default_output_path(path)
      parts_payload = report[:extra] && report[:extra][:parts_bootstrap]
      if parts_payload && parts_payload[:row_count].to_i > 0
        sidecar_base = File.join(
          File.dirname(report_target),
          File.basename(report_target, '_import_report.json')
        )
        parts_path = PartsBootstrap.write_sidecar(parts_payload, sidecar_base)
        if parts_path
          parts_payload[:sidecar_path] = parts_path
          report[:extra][:parts_bootstrap] = parts_payload
          stats[:parts_bootstrap_sidecar_path] = parts_path
        end
      end
      extra = report[:extra] || {}
      stats[:human_summary] = extra[:human_summary]
      stats[:scale_crosscheck] = extra[:scale_crosscheck]
      stats[:performance_hint] = extra[:performance_hint]
      stats[:actual_text_entity_types] = extra[:actual_text_entity_types]
      stats[:model_3d_intent] = extra[:model_3d_intent]
      stats[:representation_fidelity] = extra[:representation_fidelity] ||
        extra['representation_fidelity'] || { :ready => false }
      stats[:import_contract_ready] = extra[:import_contract_ready] ||
        extra['import_contract_ready'] || { :ready => false }
      report_path = QAReport.write_json(report, report_target)
      stats[:import_report_path] = report_path if report_path
      emit_glyph_code_warning(stats, report_path)
      sidecar_path = write_source_provenance_sidecar(path, opts, stats, File.dirname(report_target))
      stats[:source_provenance_sidecar_path] = sidecar_path if sidecar_path
      ImportHealth.record!(stats, path)
      stats[:import_contract_ready]
    rescue StandardError => e
      diagnostic_error = "diagnostics_error:#{e.class}:#{e.message}"
      stats[:representation_fidelity] = {
        :ready => false,
        :checks => { :diagnostics_generated => false },
        :errors => [diagnostic_error]
      }
      stats[:import_contract_ready] = {
        :ready => false,
        :checks => { :diagnostics_generated => false },
        :errors => [diagnostic_error]
      }
      Logger.error('Pipeline', "import diagnostics failed: #{e.message}", e)
      stats[:import_contract_ready]
    end

    # Process CPU time (user + system) in milliseconds.
    #
    # Wall-clock stage timings on a contended machine proved too noisy to optimise
    # against: three identical runs of the same page varied 32.5% on text3d_render_ms and
    # 28.2% on text3d_record_ms, so a 10% improvement would have been invisible inside its
    # own measurement error.
    #
    # Process.times is used rather than Process.clock_gettime(CLOCK_PROCESS_CPUTIME_ID),
    # because that constant is NOT defined on Windows Ruby -- verified absent even on 3.4,
    # and SketchUp 2017 ships 2.2. Process.times has existed since Ruby 1.8 and works here.
    # Measured behaviour on this platform: a busy loop reports cpu ~= wall (ratio 0.98),
    # `sleep 1` reports 0.0 ms of CPU, and the tick is ~16 ms -- i.e. 0.06% granularity on a
    # 26-second stage, and useless for the sub-10 ms stages, which do not matter.
    #
    # NOTE this deliberately measures something different from wall time: work spent blocked
    # (host API waits, I/O) does not appear here. That is the point for optimisation
    # targeting, but it means CPU time must never replace the wall figure a user actually
    # experiences. Both are reported, and their ratio reveals whether a stage is CPU-bound
    # at all -- a stage at ratio 0.3 is waiting, and no algorithmic change will help it.
    def self.pipeline_cpu_ms
      times = Process.times
      (times.utime.to_f + times.stime.to_f) * 1000.0
    rescue StandardError
      # Never let instrumentation break an import; absence is reported as absence.
      nil
    end

    def self.record_pipeline_cpu_timing!(stats, key, started_cpu_ms)
      return if started_cpu_ms.nil?
      now = pipeline_cpu_ms
      return if now.nil?
      stats[:pipeline_cpu_performance] ||= {}
      prior = stats[:pipeline_cpu_performance][key].to_f
      stats[:pipeline_cpu_performance][key] = (prior + (now - started_cpu_ms)).round(3)
    end

    def self.record_pipeline_timing!(stats, key, elapsed_ms)
      stats[:pipeline_performance] ||= {}
      prior = stats[:pipeline_performance][key].to_f
      stats[:pipeline_performance][key] = (prior + elapsed_ms.to_f).round(3)
    end

    # Adds the block's wall time to stats[:pipeline_performance][key], also
    # when the block raises, so a host QA report shows where an import spent
    # its time. Returns the block's value.
    def self.time_pipeline_stage!(stats, key)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
    ensure
      if started
        record_pipeline_timing!(stats, key,
          (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0)
      end
    end

    # Ownership-verification counters are accumulated inside RepresentationFidelity
    # rather than passed down the call chain, because snapshots are taken from many
    # call sites. Reset at the start of an import so the figures describe this import,
    # and copy them into stats before the report is built. Failure here is swallowed:
    # instrumentation must never be able to fail an import.
    def self.reset_ownership_bookkeeping!
      RepresentationFidelity.reset_bookkeeping_stats!
      nil
    rescue StandardError
      nil
    end

    def self.collect_ownership_bookkeeping!(stats)
      collected = RepresentationFidelity.bookkeeping_stats
      stats[:ownership_bookkeeping] = collected.dup if collected.is_a?(Hash)
      nil
    rescue StandardError
      nil
    end

    def self.record_raster_performance!(stats, performance)
      metrics = performance || {}
      {
        :render_ms => :raster_render_ms,
        :verify_ms => :raster_verify_ms,
        :add_image_ms => :raster_add_image_ms,
        :cleanup_ms => :raster_cleanup_ms,
        :total_ms => :raster_total_ms,
        :pixel_proof_ms => :raster_pixel_proof_ms
      }.each do |source_key, destination_key|
        record_pipeline_timing!(stats, destination_key, metrics[source_key])
      end

      stats[:pipeline_performance] ||= {}
      {
        :png_temp_bytes => :raster_png_temp_bytes,
        :pixel_proof_temp_bytes => :raster_pixel_proof_temp_bytes
      }.each do |source_key, destination_key|
        prior = stats[:pipeline_performance][destination_key].to_i
        stats[:pipeline_performance][destination_key] =
          prior + metrics[source_key].to_i
      end
    end

    def self.run_forced_raster_pipeline(model, path, opts)
      reset_ownership_bookkeeping!
      dpi = opts[:raster_dpi] || 300
      Logger.info('Pipeline', "Explicit Raster mode at #{dpi} DPI")
      parser = PDFParser.new(path)
      parser.parse
      if parser.page_count.to_i <= 0
        raise RepresentationFidelity::ContractError,
              'PDF parser returned zero pages; Raster delivery is impossible.'
      end

      pages = normalized_requested_pages(opts[:pages], parser.page_count)
      opts = opts.merge(:pages => pages)
      if pages.empty?
        raise RepresentationFidelity::ContractError,
              'No valid selected PDF pages remain for Raster delivery.'
      end

      pre_import_entities = model.active_entities.to_a
      import_start = Time.now
      page_fit_bounds = Geom::BoundingBox.new
      arrangement = normalize_page_arrangement(opts[:page_arrangement])
      gap_ratio = normalize_page_gap_ratio(opts[:page_gap_ratio])
      running_y_offset = if opts[:initial_y_offset].nil?
                           fresh_import_start_offset(model, parser, pages, opts)
                         else
                           opts[:initial_y_offset].to_f
                         end
      operation_open = false
      stats = {
        :pages => 0, :primitives => 0, :edges => 0, :faces => 0,
        :arcs => 0, :text => 0, :components => 0, :layers => [],
        :cleanup => {}, :generic => nil, :mode_used => :raster,
        :xobjects => 0, :embedded_images => 0,
        :embedded_images_placed => 0, :embedded_image_paths => [],
        :embedded_image_dir => nil, :extruded_faces => 0,
        :text_mode => :raster, :requested_text_mode => :raster,
        :selected_pages => pages.dup,
        :match_pdf_layers => false,
        :text_renderers => [], :page_text_sources => {}, :peak_mb => 0.0,
        :model_3d_texts => [], :page_text_map => {},
        :recognition_skipped_pages => [],
        :import_session_id => new_import_session_id,
        :source_provenance_objects => [], :text_source_span_ids => [],
        :text_attempts => [], :page_text_delivery_records => [],
        :terminal_text_delivery_records => [],
        :terminal_cleanup_events => [], :fallback_transitions => [],
        :page_representation_fallbacks => [],
        :empty_page_source_inspections => [],
        :representation_ownership_group_forced_pages => [],
        :source_glyph_physical_deliveries => [],
        :raster_delivery_records => [],
        :inline_image_page_raster_fallbacks => [],
        :inline_images_detected => 0,
        :inline_image_composites => [],
        :raster_fallback_used => false
      }
      record_source_lineage!(stats, path, path, nil, opts)

      start_import_operation!(model, 'Import PDF Raster')
      operation_open = true
      pages.each_with_index do |page_num, index|
        run_control_checkpoint!(
          opts, :page,
          :page => page_num, :page_index => index + 1,
          :page_total => pages.length,
          :completed => index, :total => pages.length
        )
        raw = parser.page_data(page_num)
        unless raw.is_a?(Hash)
          raise RepresentationFidelity::ContractError,
                "Page #{page_num}: parser returned no page data for Raster delivery."
        end
        media_box = raw[:media_box]
        media_box = [0, 0, 612, 792] unless
          media_box.is_a?(Array) && media_box.length >= 4
        crop_box = raw[:crop_box]
        crop_box = nil unless crop_box.is_a?(Array) && crop_box.length >= 4
        render_box = crop_box || media_box
        page_rotation = PageTransform.normalize_rotation(raw[:rotation])
        pct = pages.length > 1 ?
          " (#{((index.to_f / pages.length) * 100).round}%)" : ''
        Sketchup.status_text =
          "PDF Raster Import#{pct} — Page #{page_num}/#{parser.page_count}"

        raster = verified_raster_entity!(
          model, path, page_num, media_box, opts, import_start,
          running_y_offset, render_box, page_rotation
        )
        record_raster_performance!(stats, raster[:performance])
        artifact_evidence = raster[:artifact_evidence]
        record = {
          :page => page_num,
          :source_span_ids => [],
          :requested_mode => :raster,
          :delivered_mode => :raster,
          :resulting_entity_ids => [raster[:entity_id]],
          :created_entity_type => 'raster_image',
          :real_raster_verified => true,
          :visual_fidelity_verified => true,
          :artifact_evidence => artifact_evidence,
          :cleanup_outcome => :not_required,
          :delivery_scope => :page_raster,
          :delivery_basis => :explicit_full_page_raster,
          :full_page_raster_request => true,
          :semantic_text_evaluated => false,
          :explicit_request => true,
          :degraded => false
        }
        stats[:terminal_text_delivery_records] << record
        stats[:raster_delivery_records] << record.dup
        record_text_renderer(
          stats, page_num,
          :renderer => :pdftocairo_real_raster,
          :mode => :raster,
          :requested_mode => :raster,
          :delivered_mode => :raster,
          :degraded => false,
          :count => 1,
          :resulting_entity_ids => [raster[:entity_id]],
          :real_raster_verified => true,
          :artifact_evidence => artifact_evidence
        )
        add_page_fit_bounds(
          page_fit_bounds, media_box, render_box, opts[:scale],
          running_y_offset, page_rotation
        )
        _display_width, display_height = raster_display_dimensions(
          render_box, page_rotation
        )
        scale = opts[:scale].to_f
        scale = 1.0 if scale <= 0.0
        height_in = display_height.to_f * (1.0 / 72.0) * scale
        running_y_offset += page_stack_step(height_in, arrangement, gap_ratio)
        stats[:pages] += 1
        run_control_checkpoint!(
          opts, :page_completed, :page => page_num,
          :page_index => index + 1, :page_total => pages.length,
          :completed => index + 1, :total => pages.length
        )
      end

      # Raster page caches are importer-owned evidence artifacts.  They must be
      # gone before the model transaction becomes durable; an ensure-only
      # cleanup would report a failure after commit, when rollback is too late.
      stats[:pipeline_performance] ||= {}
      source_verify_started = Time.now
      cleanup_item_raster_page_cache!(opts)
      verify_cached_source_pdf_bindings!(opts)
      stats[:pipeline_performance][:source_verify_ms] =
        ((Time.now - source_verify_started) * 1000.0).round(3)
      stats[:pipeline_performance][:page_certify_ms] = 0.0
      run_control_checkpoint!(opts, :pre_commit, :completed => 0, :total => 1)
      commit_operation_started = Time.now
      model.commit_operation
      stats[:pipeline_performance][:commit_operation_ms] =
        ((Time.now - commit_operation_started) * 1000.0).round(3)
      operation_open = false
      stats[:elapsed_seconds] = (Time.now - import_start).round(1)
      stats[:log_path] = Logger.log_path
      imported_entities = model.active_entities.to_a - pre_import_entities
      apply_top_view_fit(model, page_fit_bounds, imported_entities)
      finalize_import_diagnostics!(path, opts, stats)
      ready = import_contract_ready?(stats)
      Sketchup.status_text = if ready
        "PDF Raster Import complete — #{stats[:pages]} page(s) — " \
          "#{stats[:elapsed_seconds]}s"
      else
        "PDF Raster Import finished, but QA contract is NOT READY — " \
          "#{stats[:pages]} page(s)"
      end
      stats
    rescue ImportRunControl::RollbackFailure
      raise
    rescue StandardError => e
      operation_open = abort_open_operation!(model, operation_open, 'Raster Pipeline')
      raise e
    ensure
      preserve_terminal_import_error($!) do
        begin
          parser.release if parser
        rescue StandardError => e
          Logger.warn('Raster Pipeline', "parser.release failed: #{e.message}")
        end
      end
    end

    def self.resumable_import?(opts)
      return false unless opts.is_a?(Hash) && opts[:resumable] == true
      return false unless opts[:group_per_page] == true
      return false unless opts[:import_text] == true
      return false if opts[:force_raster] == true
      [:text, :labels, :text3d, :glyphs, :geometry].include?(
        normalize_text_renderer_mode(opts[:text_mode])
      )
    end

    # Every import keeps SketchUp's window answering Windows while it runs
    # (ImportRunControl::UiHeartbeat), so Windows does not show it as Not
    # Responding. A nested call (batch import of several files) reuses the
    # outer heartbeat.
    def self.run_resumable_pipeline(model, source_path, opts)
      unless ImportRunControl.active_heartbeat
        heartbeat = (opts.is_a?(Hash) && opts[:ui_heartbeat]) ||
                    ImportRunControl::UiHeartbeat.new
        stats = with_import_heartbeat(heartbeat) do
          run_resumable_pipeline(model, source_path, opts)
        end
        return stats
      end
      helper_checks = open_import_helper_checks!
      # Decide once, before anything is built. Every page call below carries
      # :large_pdf_confirmed, so no page can put a question in front of the
      # operator mid-import; Esc (run controller) and resume are the safety net.
      unless opts[:large_pdf_confirmed] ||
             confirm_large_pdf_once!(source_path, nil, resumable_import?(opts))
        return cancelled_before_start(source_path, 'very large PDF declined')
      end
      opts = opts.merge(:large_pdf_confirmed => true)
      # Audit import (slow self-checks), default off: BC_PDF_AUDIT=1 or the
      # saved setting. Resolved once; one digest memo serves every page.
      opts = opts.merge(
        :audit => (opts[:audit] == true ||
                   ENV['BC_PDF_AUDIT'].to_s.strip =~ /\A(?:1|true|yes|on)\z/i ?
                   true : false),
        :import_digest_memo => opts[:import_digest_memo] || {}
      )
      unless resumable_import?(opts)
        return run_non_resumable_pipeline(model, source_path, opts)
      end

      Logger.reset
      prepared_path = source_path
      parser = nil
      original_annotation_cache = {}
      begin
        prepared_path, salvage_note, pdf_repaired =
          PdfSalvage.prepare_if_needed(source_path)
        ImportRunControl.heartbeat!(:reading_pdf)
        Logger.info('Pipeline', salvage_note) if salvage_note
        Logger.warn('Pipeline', PdfSalvage::DAMAGED_PDF_WARNING) if pdf_repaired == true
        parser = PDFParser.new(prepared_path)
        parser.parse
        ImportRunControl.heartbeat!(:reading_pdf)
        if parser.page_count.to_i <= 0
          raise RepresentationFidelity::ContractError,
                'PDF parser returned zero pages; requested representation was not changed.'
        end
        pages = normalized_requested_pages(opts[:pages], parser.page_count)
        opts = opts.merge(:pages => pages)

        # The import plan, stated once. Nothing below asks the operator
        # anything; heavy pages are logged and built, Esc stops after the
        # current page, completed pages are kept and resumable.
        Logger.info(
          'Pipeline',
          "Import plan: #{pages.length} page(s) #{pages.first}-#{pages.last} " \
          "of #{parser.page_count}, text mode #{opts[:text_mode]}, import mode " \
          "#{opts[:import_mode].to_s.empty? ? 'auto' : opts[:import_mode]}. " \
          'No confirmation will be asked during the import; Esc stops after ' \
          'the current page and completed pages are kept and resumable.'
        )

        identity = ImportRunControl.identity_for(
          source_path, opts, File.dirname(__FILE__)
        )
        ImportRunControl.heartbeat!(:reading_pdf)
        status_sink = import_status_sink(opts)
        if defined?(BatchHostPolicy) &&
           BatchHostPolicy.respond_to?(:noninteractive?) &&
           BatchHostPolicy.noninteractive?
          # Batch/host jobs already stream progress JSON. SketchUp 2017 can
          # block for tens of minutes on status_text after huge solid-text
          # models (Alvord Text→3D Text), so never touch the UI status bar.
          status_sink = lambda { |_snapshot| true }
        end
        controller = ImportRunControl::Controller.new(
          :model => model,
          :pages => pages,
          :requested_mode => opts[:text_mode],
          :identity => identity,
          :cancel_probe => opts[:cancel_probe] ||
            ImportRunControl::EscapeCancelProbe.new,
          :status_sink => status_sink,
          :audit => opts[:audit] == true
        )
        ImportRunControl.active_controller = controller
        controller.begin_request!
        runner = lambda do |page, offset, certifier|
          page_opts = opts.dup
          page_opts[:pages] = [page]
          page_opts[:resumable_page_call] = true
          page_opts[:run_controller] = controller
          page_opts[:initial_y_offset] = offset
          page_opts[:page_certifier] = certifier
          page_opts[:prepared_parser] = parser
          page_opts[:prepared_pdf_path] = prepared_path
          page_opts[:prepared_salvage_note] = salvage_note
          page_opts[:prepared_pdf_repaired] = pdf_repaired == true
          page_opts[:preserve_prepared_parser] = true
          page_opts[:original_annotation_cache] = original_annotation_cache
          page_opts[:preserve_logger] = true
          page_opts[:defer_final_diagnostics] = true
          page_opts[:defer_view_fit] = true
          page_opts[:large_pdf_confirmed] = true
          page_stats = run_pipeline(model, source_path, page_opts)
          {
            :stats => page_stats,
            :next_y_offset => page_stats.is_a?(Hash) ? page_stats[:next_y_offset] : nil
          }
        end
        result = ImportRunControl::PageOrchestrator.new(
          :model => model,
          :controller => controller,
          :pages => pages,
          :base_y_offset => lambda {
            fresh_import_start_offset(model, parser, pages, opts)
          },
          :runner => runner,
          :group_per_page => opts[:group_per_page],
          :continue_on_page_error => opts[:stop_on_page_error] != true
        ).run
        stats = result[:stats] || {}
        # Said once for the whole PDF, pages resumed from a journal included.
        record_pdf_repair!(stats, pdf_repaired)
        stats[:requested_pages] = Array(result[:requested_pages]).dup
        stats[:selected_pages] = stats[:requested_pages].dup
        stats[:result_status] = result[:result_status]
        # Every page arrived, but some text items are listed as not
        # delivered: the import is incomplete, never failed.
        if stats[:result_status].to_s == 'success' &&
           retained_item_failures_present?(stats)
          stats[:result_status] = 'incomplete'
        end
        stats[:failed_pages] = Array(result[:failed_pages])
        stats[:fill_delivery_failures] ||= []
        stats[:failed_pages].each do |failure|
          stats[:fill_delivery_failures].concat(
            Array(failure[:fill_delivery_failures] || failure['fill_delivery_failures'])
          )
        end
        stats[:failed_pages].each do |failure|
          Logger.warn(
            'Pipeline',
            "Page #{failure[:page]} failed and was skipped " \
            "(#{failure[:error_class]}): #{failure[:message]}; " \
            'the remaining pages continued.'
          )
        end
        stats[:cancelled] = result[:cancelled] == true
        stats[:retained_pages] = result[:retained_pages]
        stats[:resumed_pages] = result[:resumed_pages]
        stats[:new_pages] = result[:new_pages]
        stats[:next_page] = result[:next_page]
        stats[:resume_message] = result[:message]
        stats[:resume_schema] = ImportRunControl::JOURNAL_SCHEMA
        stats[:resume_supported] = true
        stats[:audit_mode] = opts[:audit] == true
        stats[:pipeline_performance] = {} unless
          stats[:pipeline_performance].is_a?(Hash)
        stats[:pipeline_performance][:audit] = stats[:audit_mode]
        stats[:log_path] = Logger.log_path
        fit_retained_pages(model, parser, controller, stats, opts)
        report_pipeline_progress(
          opts, 'finalize_diagnostics_started',
          "text_attempts=#{Array(stats[:text_attempts]).length}"
        )
        finalize_import_diagnostics!(source_path, opts, stats)
        report_pipeline_progress(opts, 'finalize_diagnostics_completed')
        stats
      ensure
        preserve_terminal_import_error($!) do
          release_original_annotation_cache!(original_annotation_cache)
          begin
            parser.release if parser
          rescue StandardError => e
            Logger.warn('Pipeline', "parser.release failed: #{e.message}")
          end
          Logger.flush_log
          PdfSalvage.cleanup(prepared_path) if defined?(PdfSalvage)
          release_import_temp_copies!
        end
      end
    ensure
      close_import_helper_checks!(helper_checks)
    end

    def self.release_original_annotation_cache!(cache)
      return unless cache.is_a?(Hash)
      cache[:parser].release if cache[:owned] && cache[:parser]
      cache.clear
    end

    def self.original_source_parser_cache!(opts, source_path, prepared_path, prepared_parser)
      cache = opts[:original_annotation_cache] ||= {}
      digest = cached_source_pdf_sha256!(opts,source_path)
      unless cache[:source_path] == source_path && cache[:source_sha256] == digest
        release_original_annotation_cache!(cache)
        cache[:source_path],cache[:source_sha256] = source_path,digest
        if File.expand_path(source_path) == File.expand_path(prepared_path)
          cache[:parser],cache[:owned] = prepared_parser,false
        else
          original = PDFParser.new(source_path)
          begin
            original.parse
            if original.page_count > 0 && original.page_count == prepared_parser.page_count
              cache[:parser],cache[:owned] = original,true
            else
              cache[:source_unavailable] = "Original page count is #{original.page_count} and " \
                "prepared page count is #{prepared_parser.page_count}. Original page mapping is unavailable."
              original.release
            end
          rescue StandardError => error
            original.release
            cache[:source_unavailable] = error.message
          end
        end
      end
      cache
    end

    # Paint qualification is optional and finite. A missing/unsupported source
    # keeps existing contours visible, never changes the requested text mode.
    # Exactly one compact immutable proof is retained per page/SVG document.
    def self.source_fill_only_paint_for_page!(stats, opts, page_number, document)
      page_cache = opts[:source_fill_only_paint_cache] ||= {}
      svg = document.is_a?(Hash) ? document[:svg] : nil
      key = [page_number, document.object_id, svg.object_id]
      return page_cache[key] if page_cache.key?(key)
      context = opts[:source_fill_only_original_context] || {}
      source_path = context[:source_path]
      prepared_path = context[:prepared_path]
      cache = original_source_parser_cache!(opts,source_path,prepared_path,context[:parser])
      original = cache[:parser]
      raw = if original && original.equal?(context[:parser])
              context[:raw]
            elsif original
              original.page_data(page_number)
            end
      proof = SourceFillOnlyPaint.prepare(
        raw.is_a?(Hash) ? raw[:source_content_streams] : nil,
        original ? original.page_font_glyph_code_status(page_number) : nil,
        original ? original.page_has_annotations?(page_number) : nil,
        svg, cache[:source_sha256],page_number)
      binding = { :source_pdf_sha256=>cache[:source_sha256], :page=>page_number,
        :source_svg_sha256=>proof[:source_svg_sha256] }
      page_cache[key] = { :proof=>proof, :binding=>binding }
      stats[:source_fill_only_paint_pages] ||= []
      stats[:source_fill_only_paint_pages] << proof
      page_cache[key]
    rescue StandardError => error
      proof = SourceFillOnlyPaint.finalize({ :schema=>SourceFillOnlyPaint::SCHEMA,
        :status=>SourceFillOnlyPaint::PRESERVED, :reason=>'original_source_paint_unavailable',
        :page=>page_number, :inspection_error=>"#{error.class}: #{error.message}"[0,200] })
      value = { :proof=>proof, :binding=>{} }
      page_cache[key] = value if page_cache && key
      stats[:source_fill_only_paint_pages] ||= []
      stats[:source_fill_only_paint_pages] << proof
      value
    end

    # The prepared PDF remains the normal import input. This optional, bounded
    # repair reads original annotation appearances and never infers their
    # geometry or blend state from a normalized stream.
    def self.apply_original_annotation_microstrokes!(builder, model, stats, opts,
                                                    source_path, prepared_path,
                                                    prepared_parser, page_number,
                                                    y_offset, layer)
      return unless builder.page_group
      cache = original_source_parser_cache!(opts,source_path,prepared_path,prepared_parser)
      digest = cache[:source_sha256]
      original = cache[:parser]
      unless original && original.respond_to?(:page_annotation_entries)
        stats[:original_annotation_ink] ||= []
        stats[:original_annotation_ink] << {
          :schema=>'bcs.original_annotation_delivery/1', :page=>page_number,
          :source_pdf_sha256=>digest, :eligible_geometry_count=>0, :composite_count=>0,
          :composite_status=>'ORIGINAL_SOURCE_UNPROVEN_EXISTING_IMPORT_UNCHANGED',
          :composite_reason=>cache[:source_unavailable] || 'original annotation dictionaries unavailable' }
        return
      end
      return if original.page_annotation_entries(page_number).empty?
      provider = AnnotationCompositeProvider::Page.new(original,page_number,digest,safe_find_pdftocairo)
      stats[:original_annotation_ink] ||= []
      stats[:original_annotation_ink] << provider.report
      begin
        provider.prepare!
        page = original.page_data(page_number)
        dict = SourceRoundAnnotationInk.dictionary(original,original.pages.fetch(page_number-1))
        rotation = SourceRoundAnnotationInk.number(original.send(:find_inherited,dict,'/Rotate') || 0)
        AnnotationMicrostrokeDisplay.apply!(builder.page_group,provider,stats,
          :model=>model, :layer=>layer, :page=>page_number, :source_pdf_sha256=>digest,
          :media_box=>page[:media_box], :page_rotation=>rotation,
          :scale=>opts[:scale], :page_y_offset=>y_offset)
        if provider.report[:composite_status] == 'SOURCE_UNSUPPORTED_GEOMETRY_RETAINED'
          Logger.warn('OriginalAnnotations',provider.report[:composite_reason])
        end
        provider.verify_original_file!
      ensure
        provider.cleanup
      end
    end

    def self.create_resumable_page_group!(model, page_num)
      unless model && model.respond_to?(:active_entities) &&
             model.active_entities.respond_to?(:add_group)
        raise ImportRunControl::ResumeMismatch,
              "page #{page_num} cannot create its atomic retained group"
      end
      group = model.active_entities.add_group
      group.name = "PDF Page #{page_num}" if group.respond_to?(:name=)
      mark_pdf_page_group!(group)
    end

    def self.run_pipeline(model, path, opts)
      unless opts[:resumable_page_call]
        return run_resumable_pipeline(model, path, opts)
      end
      Logger.reset unless opts[:preserve_logger]
      config = RecognitionConfig.default
      source_input_path = path
      operation_open = false

      # ── Explicit Raster request: deliver verified images for every selected
      # page. This is a requested representation, not a fallback. ──
      if opts[:force_raster]
        return run_forced_raster_pipeline(model, path, opts)
      end

      # ── File size warning for very large PDFs: asked ONCE per import ──
      # run_resumable_pipeline asks before page 1 and marks the options, so a
      # per-page call never asks again. Direct (non-resumable) callers still
      # get the single question here.
      unless opts[:large_pdf_confirmed]
        return nil unless confirm_large_pdf_once!(path, nil, false)
      end

      # Round 18: encrypted (empty-password) and damaged-xref files are
      # normalized through poppler before the strict internal parser sees
      # them, so "any PDF type" imports instead of failing or degrading.
      pdf_repaired = false
      salvage_note = nil
      if opts[:prepared_parser]
        parser = opts[:prepared_parser]
        path = opts[:prepared_pdf_path] || path
        salvage_note = opts[:prepared_salvage_note]
        pdf_repaired = opts[:prepared_pdf_repaired] == true
      else
        begin
          path, salvage_note, pdf_repaired = PdfSalvage.prepare_if_needed(path)
        rescue PdfSalvage::SalvageError => e
          BatchHostPolicy.handle_salvage_error!(e) do |failure|
            UI.messagebox(failure.message)
          end
          return nil
        rescue StandardError => e
          Logger.warn("Pipeline", "salvage preflight failed: #{e.message}")
        end
        Logger.info("Pipeline", salvage_note) if salvage_note
        Logger.warn("Pipeline", PdfSalvage::DAMAGED_PDF_WARNING) if pdf_repaired == true
        parser = PDFParser.new(path)
        parser.parse
      end
      if parser.page_count == 0
        Logger.warn(
          'Pipeline',
          'PDF parser returned zero pages; stopping without raster substitution.'
        )
        raise RepresentationFidelity::ContractError,
              'PDF parser returned zero pages; requested representation was not changed.'
      end

      ocg = OCGParser.new(parser)
      ocg.parse
      ImportRunControl.heartbeat!(:reading_pdf)

      pages = normalized_requested_pages(opts[:pages], parser.page_count)
      opts = opts.merge(:pages => pages)

      # Track new entities in the currently active editing context.
      # Using model.entities misses imports done while editing groups/components.
      pre_import_entities = model.active_entities.to_a
      start_import_operation!(model, "Import PDF Vectors")
      operation_open = true

      # Reset ID counter once at the start of a multi-page import
      IDGen.reset

      match_pdf_layers = opts[:match_pdf_layers] != false
      layer_mgr = LayerManager.new(model,
        base_layer_name: opts[:layer_name] || 'PDF Import',
        match_pdf_layers: match_pdf_layers)
      layer_mgr.precreate_pdf_layers(ocg.layer_list)
      layer_mgr.register_imported_names!
      ImportRunControl.heartbeat!(:reading_pdf)

      requested_text_mode = opts[:text_mode]
      requested_text_mode ||= (opts[:use_3d_text] ? :text3d : (opts[:import_text] ? :geometry : :none))
      requested_text_mode = :none unless opts[:import_text]
      initialize_item_raster_import_cache!(opts, opts[:import_text])

      stats = { pages: 0, primitives: 0, edges: 0, faces: 0, arcs: 0,
                text: 0, components: 0, layers: [], cleanup: {},
                generic: nil, mode_used: nil, xobjects: 0, embedded_images: 0,
                embedded_images_placed: 0, embedded_image_paths: [],
                embedded_image_dir: nil, extruded_faces: 0,
                text_mode: requested_text_mode,
                requested_text_mode: requested_text_mode,
                selected_pages: pages.dup,
                match_pdf_layers: match_pdf_layers,
                text_renderers: [], geometry_staging: [],
                pipeline_performance: { :audit => audit_mode?(opts) },
                audit_mode: audit_mode?(opts),
                page_text_sources: {}, peak_mb: 0.0,
                model_3d_texts: [], page_text_map: {},
                recognition_skipped_pages: [],
                import_session_id: new_import_session_id,
                 source_provenance_objects: [], text_source_span_ids: [],
                 text_attempts: [], text_delivery_failures: [],
                 fill_delivery_failures: [],
                 page_text_delivery_records: [],
                 terminal_text_delivery_records: [],
                 terminal_cleanup_events: [], fallback_transitions: [],
                 page_representation_fallbacks: [],
                 empty_page_source_inspections: [],
                 representation_ownership_group_forced_pages: [],
                 source_glyph_physical_deliveries: [],
                raster_delivery_records: [],
                inline_images_detected: 0,
                inline_image_page_raster_fallbacks: [],
                inline_image_vector_retentions: [],
                inline_image_composites: [],
                raster_fallback_used: false }
      stats[:raster_font_substitutions] = opts[:raster_font_substitutions] = []
      record_source_lineage!(
        stats, source_input_path, path, salvage_note, opts
      )
      record_pdf_repair!(stats, pdf_repaired)
      ImportRunControl.heartbeat!(:reading_pdf)

      image_extractor = nil
      inline_image_scanner = nil
      if opts[:extract_embedded_images] != false
        write_embedded_image_assets = opts[:import_mode].to_s != 'vector'
        if write_embedded_image_assets
        stats[:embedded_image_dir] = embedded_image_output_dir(path, opts, stats[:import_session_id])
        image_extractor = EmbeddedImageExtractor.new(parser, stats[:embedded_image_dir])
          inline_image_scanner = image_extractor
        else
          inline_image_scanner = EmbeddedImageExtractor.new(parser, nil)
        end
      end

      page_fit_bounds = Geom::BoundingBox.new
      ImportRunControl.heartbeat!(:reading_pdf)

      import_start = Time.now
      # Counters describe THIS import. Without a reset they would accumulate across
      # successive imports in one SketchUp session and overstate the bookkeeping cost.
      reset_ownership_bookkeeping!
      page_arrangement = normalize_page_arrangement(opts[:page_arrangement])
      page_gap_ratio = normalize_page_gap_ratio(opts[:page_gap_ratio])
      running_y_offset = if opts[:initial_y_offset].nil?
                           fresh_import_start_offset(model, parser, pages, opts)
                         else
                           opts[:initial_y_offset].to_f
                         end
      page_group_for_certification = nil

      pages.each_with_index do |page_num, idx|
       begin
        page_started = Time.now
        page_text_failures_before = Array(stats[:text_delivery_failures]).length

        run_control_checkpoint!(
          opts, :page_parse,
          :page => page_num, :page_index => idx + 1,
          :page_total => pages.length, :completed => 0, :total => 1
        )
        page_data_started = Time.now
        raw = parser.page_data(page_num)
        record_pipeline_timing!(
          stats, :page_data_ms, (Time.now - page_data_started) * 1000.0
        )
        unless raw
          raise RepresentationFidelity::ContractError,
                "Page #{page_num}: parser returned no page data; requested " \
                'representation was not changed.'
        end
        media_box = raw[:media_box] || [0, 0, 612, 792]
        page_rotation = PageTransform.normalize_rotation(raw[:rotation])
        crop_box = raw[:crop_box]
        crop_box = nil unless crop_box.is_a?(Array) && crop_box.length >= 4
        svg_page_box = crop_box || media_box
        text_offset_x = svg_page_box[0].to_f - media_box[0].to_f
        text_offset_y = svg_page_box[1].to_f - media_box[1].to_f
        Logger.info("Pipeline",
          "Page #{page_num}: source=#{File.basename(path.to_s)}, " \
          "text_mode=#{requested_text_mode}, media_box=#{media_box.inspect}, " \
          "crop_box=#{crop_box ? crop_box.inspect : 'nil'}, rotation=#{page_rotation}, " \
          "text_offset_pts=(#{text_offset_x.round(3)},#{text_offset_y.round(3)})")
        stack_box = svg_page_box
        source_svg_document = nil
        page_group_for_certification = nil
        flat_text_fallbacks = {}
        curr_page_height_in = PageTransform.effective_height(stack_box, page_rotation) * (1.0 / 72.0) * opts[:scale].to_f
        curr_page_height_in = 11.0 * opts[:scale].to_f if curr_page_height_in <= 0.0
        page_y_offset = running_y_offset
        streams = raw[:content_streams]
        if streams.nil? || streams.empty?
          raise RepresentationFidelity::ContractError,
                "Page #{page_num}: parser returned no content streams; " \
                'requested representation was not changed.'
        end

        pipeline_status!(opts, :reading_paths, :page => page_num)
        content_parse_started = Time.now
        ocg_map = parser.page_ocg_map(page_num)
        opacity_effects = ContentStreamParser.page_fill_opacity_effects(parser, page_num)
        color_spaces = parser.respond_to?(:page_color_spaces) ? parser.page_color_spaces(page_num) : {}
        cs = ContentStreamParser.new(streams, parser, ocg_map, opacity_effects, color_spaces)
        paths = cs.parse
        record_pipeline_timing!(
          stats, :content_stream_parse_ms,
          (Time.now - content_parse_started) * 1000.0
        )
        force_import_fills_for_page = false

        # Diagnostic only. Content-density heuristics may never substitute a
        # requested representation before its item/page renderer is attempted.
        flood_hit, flood_stats = looks_like_fill_art_flood?(paths, media_box)
        if flood_hit
          fill_pct = (flood_stats[:fill_only_ratio] * 100.0).round
          stroke_pct = (flood_stats[:stroke_ratio] * 100.0).round
          Logger.warn(
            "Pipeline",
            "Page #{page_num}: fill-art density warning — " \
            "#{flood_stats[:total]} groups, fill-only=#{fill_pct}%, " \
            "strokes=#{stroke_pct}% (map/decorative PDF — vectors would be unusable geometry)"
          )
          Logger.warn('Pipeline',
                      "Page #{page_num}: preserving the requested vector/text representation; no heuristic raster substitution was made.")
        end

        xobject_started = Time.now
        xobj = XObjectParser.new(parser)
        xobj.scan_page(page_num)
        xobj.count_references(streams)
        xobj_paths = xobj.expanded_paths(streams)
        if xobj_paths && !xobj_paths.empty?
          paths += xobj_paths
          Logger.info("Pipeline",
            "Page #{page_num}: merged #{xobj_paths.length} transformed XObject path group(s).")
        end
        record_pipeline_timing!(
          stats, :xobject_expand_ms, (Time.now - xobject_started) * 1000.0
        )

        embedded_assets = []
        inline_image_count = 0
        inline_composites = []
        inline_omissions = []
        embedded_scan_started = Time.now
        if inline_image_scanner
          scanned_assets = inline_image_scanner.extract_page(
            page_num,
            image_extractor ? stats[:embedded_image_dir] : nil,
            !image_extractor.nil?
          )
          embedded_assets = scanned_assets if image_extractor
          inline_image_count = inline_image_scanner.inline_image_count.to_i
          if inline_image_scanner.respond_to?(:inline_image_composites)
            inline_composites = Array(inline_image_scanner.inline_image_composites).dup
            inline_omissions = Array(inline_image_scanner.inline_image_omissions).map do |row|
              { :count => row[:count].to_i, :reason => row[:reason].to_s }
            end
          end
          stats[:inline_images_detected] += inline_image_count
          if inline_image_count > 0
            Logger.info(
              'InlineImages',
              "Page #{page_num}: detected #{inline_image_count} inline image " \
              'placement(s); selecting a paint-order-safe page delivery.'
            )
          end
        end
        if image_extractor
          unless embedded_assets.empty?
            stats[:embedded_images] += embedded_assets.length
            stats[:embedded_image_paths].concat(embedded_assets.map { |asset| asset.file_path }.compact)
            Logger.info(
              "EmbeddedImages",
              "Page #{page_num}: extracted #{embedded_assets.length} embedded image placement(s)."
            )
          end
        end
        record_pipeline_timing!(
          stats, :embedded_image_scan_ms,
          (Time.now - embedded_scan_started) * 1000.0
        )

        vector_content_present = !paths.empty?
        inline_delivery = inline_image_page_delivery_decision(
          inline_image_count,
          opts.merge(:vector_content_present => vector_content_present)
        )
        page_inline_accounting = nil
        if inline_delivery == :none && inline_image_count > 0 &&
           vector_content_present
          # The vectors and text stay editable. The inline pictures were
          # composited into native image assets by the extractor (one PNG
          # per touching region, JPEGs as files); they are placed with the
          # page's other embedded images below, and only THEN is the page
          # accounted: every detected instance ends in a placed composite
          # or in a recorded omission with its reason
          # (record_inline_image_delivery!). Nothing is claimed before it
          # exists in the model.
          page_inline_accounting = {
            :count => inline_image_count,
            :composites => inline_composites,
            :omissions => inline_omissions,
            :vector_path_count => paths.length
          }
          Logger.info(
            'InlineImages',
            "Page #{page_num}: #{inline_image_count} inline image " \
            "placement(s) beside #{paths.length} vector paths; " \
            "#{inline_composites.length} composite image(s) prepared, " \
            "#{inline_omissions.inject(0) { |sum, row| sum + row[:count] }} " \
            'instance(s) not compositable. Delivery is accounted after placement.'
          )
        end
        if inline_delivery == :reject_vector
          raise RepresentationFidelity::ContractError,
                "Page #{page_num}: #{inline_image_count} inline image " \
                'placement(s) cannot be composited in exact PDF paint order ' \
                'as native Vector entities. Choose Auto, Hybrid, or Raster; ' \
                'no duplicated or misordered page ink was created.'
        elsif inline_delivery == :verified_page_raster
          requested_strategy = opts[:import_mode].to_s.downcase
          requested_strategy = 'auto' if requested_strategy.empty?
          if opts[:page_certifier].respond_to?(:call)
            page_group_for_certification =
              create_resumable_page_group!(model, page_num)
          end
          raster = verified_raster_entity!(
            model, path, page_num, media_box, opts, import_start,
            page_y_offset, svg_page_box, page_rotation,
            page_group_for_certification &&
              page_group_for_certification.entities
          )
          record_raster_performance!(stats, raster[:performance])
          artifact = raster[:artifact_evidence]
          record = {
            :page => page_num,
            :source_page_number => page_num,
            :requested_strategy => requested_strategy.to_sym,
            :effective_strategy => :raster,
            :semantic_text_evaluated => false,
            :resulting_entity_ids => [raster[:entity_id]],
            :artifact_path => artifact[:png_path],
            :artifact_sha256 => artifact[:content_sha256],
            :source_lineage => stats[:source_lineage].dup,
            :inline_image_instance_count => inline_image_count,
            :source_span_ids => [],
            :requested_mode => requested_text_mode,
            :delivered_mode => :raster,
            :created_entity_type => 'raster_image',
            :delivery_scope => :page_raster,
            :delivery_basis =>
              :inline_image_paint_order_requires_terminal_page_raster,
            :cleanup_outcome => :not_required,
            :explicit_request => false,
            :degraded => true,
            :real_raster_verified => true,
            :visual_fidelity_verified => true,
            :artifact_evidence => artifact
          }
          stats[:inline_image_page_raster_fallbacks] << record.dup
          stats[:page_representation_fallbacks] << record.merge(
            :scope => :page,
            :reason_code =>
              :inline_image_paint_order_requires_terminal_page_raster,
            :affirmative_impossibility => true
          )
          stats[:terminal_text_delivery_records] << record.dup
          stats[:raster_delivery_records] << record.dup
          stats[:raster_fallback_used] = true
          stats[:mode_used] = :raster
          stats[:pages] += 1
          stats[:xobjects] += xobj.form_xobjects.length
          record_text_renderer(
            stats, page_num,
            :renderer => :pdftocairo_real_raster,
            :mode => :raster,
            :requested_mode => requested_text_mode,
            :delivered_mode => :raster,
            :degraded => true,
            :reason =>
              'inline image paint order requires one terminal page image',
            :count => 1,
            :resulting_entity_ids => [raster[:entity_id]],
            :real_raster_verified => true,
            :artifact_evidence => artifact
          )
          add_page_fit_bounds(
            page_fit_bounds, media_box, stack_box, opts[:scale],
            page_y_offset, page_rotation
          )
          running_y_offset += page_stack_step(
            curr_page_height_in, page_arrangement, page_gap_ratio
          )
          Logger.info(
            'InlineImages',
            "Page #{page_num}: delivered one verified page Raster for " \
            "#{inline_image_count} inline image placement(s); native page " \
            'entities were intentionally not built, so source ink is neither ' \
            'duplicated nor reordered.'
          )
          record_pipeline_timing!(
            stats, :page_total_ms, (Time.now - page_started) * 1000.0
          )
          next
        end

        stream_bytes = streams.inject(0) { |sum, s| sum + s.length }
        text_items = []
        page_zero_ink_proofs = []
        if opts[:import_text]
          text_extract_started = Time.now
          pipeline_status!(opts, :reading_text, :page => page_num)
          strict_text_fidelity = !!opts[:strict_text_fidelity]
          text3d_mode = (requested_text_mode == :text3d)
          strict_text_processing = strict_text_fidelity
          # Geometry/Labels/3D Text favor external bbox extraction for maximum visible
          # text coverage and shared placement heuristics. Internal parsing remains
          # for strict modes or when external extraction returns nothing.
          prefer_internal_text = strict_text_processing
          # Guard: skip internal parsing for very large streams (>5MB total).
          # The internal Ruby parser is too slow for monster PDFs like GIS maps.
          # Fall through to external pdftotext which handles them efficiently.
          stream_limit_mb = text3d_mode ? 24.0 : 5.0
          env_limit = ENV['BC_SU_INTERNAL_TEXT_MAX_MB']
          if env_limit && !env_limit.to_s.strip.empty?
            begin
              parsed_limit = env_limit.to_f
              stream_limit_mb = parsed_limit if parsed_limit > 0.0
            rescue StandardError
              # keep default threshold
            end
          end
          stream_limit_bytes = (stream_limit_mb * 1_000_000.0).to_i
          if stream_bytes > stream_limit_bytes
            Logger.warn("Pipeline",
              "Page #{page_num}: #{(stream_bytes / 1_000_000.0).round(1)}MB streams " \
              "(limit #{stream_limit_mb.round(1)}MB) — using external text extractor")
            prefer_internal_text = false
          end
          angle_items = nil
          # Which fonts on this page cannot turn their codes into characters.
          # Read from the PDF's own font dictionaries, never from the shape of
          # the delivered text: the dangerous spans are the ones that read as
          # ordinary text.
          glyph_code_font_rows = parser.page_font_glyph_code_status(page_num)
          # Text groups are named by their words ("PDF Text: EX101") except on
          # a page whose fonts carry raw glyph codes: garbled characters must
          # never become a name, so that page keeps the id names.
          opts[:keep_id_names] =
            !unmapped_font_resources(glyph_code_font_rows).empty?
          glyph_code_text_parser = nil
          if prefer_internal_text
            font_maps = parser.page_font_maps(page_num)
            # Raster binds the original show operation to its source glyphs.
            parser_opts = { strict_text_fidelity: strict_text_processing || requested_text_mode == :raster }
            # For 3D text, preserving native spans avoids accidental
            # concatenation/offset caused by run-merge heuristics.
            parser_opts[:merge_text_runs] = false if requested_text_mode == :text3d
            parser_opts[:unmapped_font_resources] =
              unmapped_font_resources(glyph_code_font_rows)
            glyph_code_text_parser =
              TextParser.new(streams, font_maps, parser_opts, ocg_map)
            text_items = glyph_code_text_parser.parse
            text_source = :internal
            if text_items.nil? || text_items.empty?
              text_items = extract_external_page_text(
                path, page_num, streams, text_offset_x, text_offset_y,
                strict_text_processing, nil, media_box, page_rotation
              )
              text_source = :external
            end
          else
            if stream_bytes <= stream_limit_bytes
              begin
                angle_font_maps = parser.page_font_maps(page_num)
                angle_items = TextParser.new(
                  streams,
                  angle_font_maps,
                  { strict_text_fidelity: true, merge_text_runs: false },
                  ocg_map
                ).parse
              rescue StandardError => e
                Logger.warn(
                  "Pipeline",
                  "Page #{page_num}: internal text angle hints unavailable: #{e.message}"
                )
                angle_items = nil
              end
            end
            text_items = extract_external_page_text(
              path, page_num, streams, text_offset_x, text_offset_y,
              strict_text_processing, angle_items, media_box, page_rotation
            )
            text_source = :external
            if text_items.nil? || text_items.empty?
              font_maps = parser.page_font_maps(page_num)
              parser_opts = { strict_text_fidelity: strict_text_processing || requested_text_mode == :raster }
              parser_opts[:merge_text_runs] = false if requested_text_mode == :text3d
              parser_opts[:unmapped_font_resources] =
                unmapped_font_resources(glyph_code_font_rows)
              glyph_code_text_parser =
                TextParser.new(streams, font_maps, parser_opts, ocg_map)
              text_items = glyph_code_text_parser.parse
              text_source = :internal
            end
          end
          if text_source == :external && text_items && !text_items.empty? &&
             stream_bytes <= stream_limit_bytes
            begin
              if angle_items.nil?
                angle_font_maps = defined?(font_maps) && font_maps ? font_maps : parser.page_font_maps(page_num)
                angle_items = TextParser.new(
                  streams,
                  angle_font_maps,
                  { strict_text_fidelity: true, merge_text_runs: false,
                    unmapped_font_resources:
                      unmapped_font_resources(glyph_code_font_rows) },
                  ocg_map
                ).parse
              end
              text_items = apply_internal_text_angle_hints(text_items, angle_items)
            rescue StandardError => e
              Logger.warn("Pipeline", "Page #{page_num}: internal text angle hints unavailable: #{e.message}")
            end
          end
          # Recover text the PDF delivered as raw glyph codes, where this
          # document proves the characters. Runs after the extractor has been
          # chosen and angle hints applied, and BEFORE source-span identity is
          # assigned, so every downstream consumer sees one set of items.
          text_items = recover_page_glyph_code_text(
            text_items, angle_items, parser, page_num, glyph_code_font_rows, stats
          )
          # Corrective 2026-07-12 §1 (RB-01): assign deterministic source-span
          # identity ONCE per page — after final extractor selection, merging,
          # and angle-hint replacement above, and BEFORE stats[:page_text_map]
          # (PartsBootstrap input) and GeometryBuilder consume the SAME item
          # objects below. This is what makes parts_bootstrap row span_ids and
          # source_provenance span_id join.
          TextSourceIdentity.assign!(text_items, page_num)
          TextSourceIdentity.validate!(text_items, page_num)
          stats[:text_source_span_ids].concat(
            Array(text_items).map { |item| item.source_span_id.to_s }
          )
          # Record what this page's fonts could and could not say. Per-item
          # records exist only where this host parsed the content stream
          # itself; Poppler's -bbox-layout output carries no font identity, so
          # on that path the fonts are named and the items are not.
          begin
            spans = glyph_code_text_parser ?
              glyph_code_text_parser.glyph_code_spans : []
            attribution = glyph_code_text_parser ?
              GlyphCodeReport::ATTRIBUTION_PER_ITEM :
              GlyphCodeReport::ATTRIBUTION_FONTS_ONLY
            stats[:glyph_code_pages] ||= []
            stats[:glyph_code_pages] << GlyphCodeReport.page_record(
              page_num, glyph_code_font_rows, spans, attribution
            )
          rescue StandardError => e
            Logger.warn("Pipeline",
              "Page #{page_num}: glyph-code report unavailable: #{e.message}")
          end
          Logger.info("Pipeline", "Page #{page_num}: text extractor=#{text_source}, items=#{text_items ? text_items.length : 0}")
          stats[:page_text_sources][page_num] = text_source if text_source
          stats[:page_text_map][page_num] = text_items if text_items && !text_items.empty?
          Array(text_items).each do |item|
            raw_text = if item.respond_to?(:text)
                         item.text
                       elsif item.is_a?(Hash)
                         item[:text] || item['text']
                       else
                         item
                       end
            raw_text = raw_text.to_s.strip
            stats[:model_3d_texts] << raw_text unless raw_text.empty?
          end
          record_pipeline_timing!(
            stats, :text_extract_ms, (Time.now - text_extract_started) * 1000.0
          )
        end

        if requested_text_mode == :text && !Array(text_items).empty?
          # Internal-only extracts (and whitespace spans kept after angle hints)
          # may lack pdftotext word bboxes. Fill from text-matrix origin/size so
          # Text-mode impossibility proofs certify in-mode instead of aborting.
          text_items = Array(text_items).map do |item|
            ensure_complete_source_text_bbox(item)
          end
          flat_text_fallbacks =
            prepare_flat_text_fallback_controllers!(text_items)
        end

        if opts[:import_text] && Array(text_items).empty?
          referenced_form_streams = xobj.form_xobjects.values.select do |form|
            form.respond_to?(:usage_count) && form.usage_count.to_i > 0
          end.map do |form|
            form.respond_to?(:stream_data) ? form.stream_data : nil
          end.compact
          # Text the PDF draws but no extractor could read is listed as not
          # delivered; the page's lines, fills and pictures still import.
          text_presence_proved = keep_page_on_text_failure(
            stats, page_num, requested_text_mode,
            :reason_code => 'text_not_read'
          ) do
            enforce_extracted_text_presence!(
              page_num, requested_text_mode, text_items, streams,
              referenced_form_streams
            )
          end
          if text_presence_proved
            record_empty_page_source_inspection!(stats, page_num, {
              :semantic_text_extraction_complete => true,
              :decoded_stream_text_operators => false,
              :decoded_form_stream_text_operators => false,
              :embedded_image_asset_count => Array(embedded_assets).length,
              :embedded_image_placed_count => 0
            })
          end
        end

        # Empty original glyph byte ranges retain their full semantic/layout
        # ledger. They need no picture of other page ink and no 3D solid.
        canonical_text_items = Array(text_items)
        zero_ink_font_cache = {}
        zero_ink_ids = {}
        parsed_zero_ink_sha = cached_source_pdf_sha256!(opts, path)
        canonical_text_items.each do |item|
          # A rewritten/salvaged font is not the original PDF font program.
          # This bounded route requires byte-identical original/parsed input.
          next unless stats[:source_input_sha256] == parsed_zero_ink_sha
          next unless item.respond_to?(:text) && item.text.to_s =~ /\A +\z/
          source_item = ensure_complete_source_text_bbox(item)
          proof = SourceZeroInk.qualify(
            parser, streams, source_item, page_num,
            parsed_zero_ink_sha, zero_ink_font_cache
          )
          next unless proof
          page_zero_ink_proofs << proof
          zero_ink_ids[proof['source_span_id']] = true
        end
        text_items = canonical_text_items.reject do |item|
          zero_ink_ids.key?(safe_text_source_id(item))
        end

        # A missing text helper turns off this page's helper-based text only.
        # Lines, fills and pictures still build; every text item is listed.
        text_renderer_missing = false
        if svg_renderer_required_for_page?(
          requested_text_mode, opts[:import_text], text_items, false
        )
          text_renderer_missing =
            !enforce_svg_renderer_available!(model, stats, requested_text_mode)
          if text_renderer_missing
            record_text_step_down!(
              stats, page_num, requested_text_mode, text_items,
              'renderer_missing', SVG_RENDERER_REMEDY
            )
          end
        end

        explicit_zero_canonical_page_raster =
          requested_zero_canonical_page_raster?(
            requested_text_mode, opts[:import_text], canonical_text_items
          )
        if empty_requested_page_artifacts?(paths, canonical_text_items, embedded_assets) ||
           explicit_zero_canonical_page_raster
          if svg_renderer_required_for_page?(
            requested_text_mode, opts[:import_text], text_items, true
          )
            enforce_svg_renderer_available!(model, stats, requested_text_mode)
          end
          svg_failure = {}
          use_cropbox = crop_box && crop_box.zip(media_box).any? do |a, b|
            (a.to_f - b.to_f).abs > 0.01
          end
          source_svg_document = CairoGlyphSource.render_page_svg(
            path, page_num,
            :failure_info => svg_failure,
            :use_cropbox => use_cropbox == true
          )
          if source_svg_document &&
             source_svg_document[:svg].to_s.length > 0
            source_summary = svg_page_source_summary(
              source_svg_document[:svg], media_box,
              :svg_page_box => svg_page_box, :page_rotation => page_rotation
            )
          elsif explicit_zero_canonical_page_raster
            reason = svg_failure[:reason].to_s
            reason = 'source_svg_inspection_failed' if reason.empty?
            source_summary = {
              :source_glyph_placements => 0,
              :visible_nontext_source =>
                (!Array(paths).empty? || !Array(embedded_assets).empty?),
              :inspection_error => reason
            }
          else
            reason = svg_failure[:reason].to_s
            reason = 'source_svg_inspection_failed' if reason.empty?
            raise RepresentationFidelity::ContractError,
                  "Page #{page_num}: no requested-representation artifacts " \
                  "were certified and source inspection failed: #{reason}"
          end
          record_empty_page_source_inspection!(stats, page_num,
            source_summary.merge(
            :semantic_text_extraction_complete => true,
            :decoded_stream_text_operators => false,
            :decoded_form_stream_text_operators => false,
            :embedded_image_asset_count => Array(embedded_assets).length,
            :embedded_image_placed_count => 0
          ))

          if requested_text_mode == :text3d &&
             source_summary[:source_glyph_placements].to_i > 0
            Logger.info(
              'Pipeline',
              "Page #{page_num}: semantic extraction found no text, but " \
              "#{source_summary[:source_glyph_placements]} exact SVG source " \
              'glyph placement(s) remain eligible for 3D Text.'
            )
          elsif explicit_zero_canonical_page_raster ||
                source_summary[:visible_nontext_source] == true
            if opts[:page_certifier].respond_to?(:call)
              page_group_for_certification =
                create_resumable_page_group!(model, page_num)
            end
            raster = verified_raster_entity!(
              model, path, page_num, media_box, opts, import_start,
              page_y_offset, svg_page_box, page_rotation,
              page_group_for_certification &&
                page_group_for_certification.entities
            )
            record_raster_performance!(stats, raster[:performance])
            stats[:pages] += 1
            stats[:xobjects] += xobj.form_xobjects.length
            stats[:mode_used] = :raster
            explicit_page_raster = requested_text_mode == :raster
            stats[:raster_fallback_used] = true unless explicit_page_raster
            stats[:text_mode] = :raster unless requested_text_mode == :none
            unless explicit_page_raster
              stats[:page_representation_fallbacks] << {
                :page => page_num,
                :scope => :page,
                :reason_code => :visible_nontext_source_only,
                :affirmative_impossibility => true,
                :requested_text_mode => requested_text_mode,
                :source_text_items => 0,
                :canonical_text_item_count => 0,
                :source_page_number => page_num,
                :immutable_pdf_sha256 => stats[:source_input_sha256],
                :rendered_pdf_sha256 => stats[:normalized_input_sha256],
                :embedded_image_asset_count => Array(embedded_assets).length,
                :embedded_image_placed_count => 0,
                :source_summary => source_summary,
                :delivered_mode => :raster,
                :resulting_entity_ids => [raster[:entity_id]],
                :real_raster_verified => true,
                :visual_fidelity_verified => true
              }
            end
            unless requested_text_mode == :none
              stats[:terminal_text_delivery_records] << {
                :page => page_num,
                :source_span_ids => [],
                :requested_mode => requested_text_mode,
                :delivered_mode => :raster,
                :no_semantic_text => true,
                :delivery_basis => :verified_zero_canonical_text,
                :semantic_text_evaluated => true,
                :canonical_text_item_count => 0,
                :source_page_number => page_num,
                :immutable_pdf_sha256 => stats[:source_input_sha256],
                :rendered_pdf_sha256 => stats[:normalized_input_sha256],
                :resulting_entity_ids => [raster[:entity_id]],
                :created_entity_type => 'raster_image',
                :real_raster_verified => true,
                :visual_fidelity_verified => true,
                :artifact_evidence => raster[:artifact_evidence],
                :cleanup_outcome => :not_required,
                :delivery_scope => :page_raster,
                :explicit_request => explicit_page_raster,
                :degraded => !explicit_page_raster
              }
              stats[:raster_delivery_records] <<
                stats[:terminal_text_delivery_records].last.dup
              record_text_renderer(
                stats, page_num,
                :renderer => :pdftocairo_real_raster,
                :mode => :raster,
                :requested_mode => requested_text_mode,
                :delivered_mode => :raster,
                :degraded => !explicit_page_raster,
                :reason => explicit_page_raster ?
                  'explicit requested page Raster for a zero-canonical-text page' :
                  'visible page source has no semantic or exact source-glyph text representation',
                :count => 0,
                :resulting_entity_ids => [raster[:entity_id]],
                :real_raster_verified => true
              )
            end
            add_page_fit_bounds(
              page_fit_bounds, media_box, stack_box, opts[:scale],
              page_y_offset, page_rotation
            )
            running_y_offset += page_stack_step(
              curr_page_height_in, page_arrangement, page_gap_ratio
            )
            next
          else
            detail = source_summary[:inspection_error].to_s
            detail = 'renderer SVG contains no visible source material' if detail.empty?
            raise RepresentationFidelity::ContractError,
                  "Page #{page_num}: no requested-representation artifacts " \
                  "were certified (#{detail})."
          end
        end

        pipeline_status!(opts, :analyzing_page, :page => page_num)

        complexity = confirm_page_complexity!(
          opts, page_num, paths.length, text_items.length
        )
        if complexity.is_a?(Hash) && complexity[:class] != :normal
          stats[:complexity_notices] ||= []
          stats[:complexity_notices] << {
            :page => page_num.to_i,
            :class => complexity[:class].to_s,
            :work_units => complexity[:work_units].to_i,
            :paths => paths.length,
            :text_items => text_items.length
          }
        end

        prebuild_analysis_started = Time.now
        page_data = PrimitiveExtractor.extract(paths, text_items, media_box, page_num,
          scale: opts[:scale], bezier_segments: opts[:bezier_segments],
          page_rotation: page_rotation)
        page_data.layers = ocg.layer_list
        page_data.xobject_names = xobj.form_xobjects.keys
        stats[:primitives] += page_data.primitives.length
        stats[:resolved_scale] = ResolvedScaleDetect.merge_best(
          stats[:resolved_scale],
          ResolvedScaleDetect.resolve(page_data)
        )
        stats[:pages] += 1
        stats[:xobjects] += xobj.form_xobjects.length

        recog_mode = opts[:recognition_mode] || :auto
        recognition = nil
        if recog_mode == :auto && heavy_auto_recognition_skip?(page_data, paths, stream_bytes)
          stats[:mode_used] = :none
          skip = {
            page: page_num,
            reason: 'heavy_page',
            primitives: page_data.primitives.length,
            paths: paths.length,
            stream_mb: (stream_bytes.to_f / 1_000_000.0).round(1)
          }
          stats[:recognition_skipped_pages] << skip
          Logger.warn("Pipeline",
            "Page #{page_num}: skipped auto recognition for heavy page " \
            "(#{skip[:primitives]} primitives, #{skip[:paths]} paths, #{skip[:stream_mb]}MB streams); " \
            "vector/text import continues.")
        elsif recog_mode != :none
          pipeline_status!(opts, :analyzing_page, :page => page_num)
          recognition = Recognizer.run(page_data, mode: recog_mode, config: config)
          stats[:mode_used] = recognition[:mode_used]
          if recognition[:generic]
            g = recognition[:generic]
            stats[:generic] = {
              circles: g.circles.length, boundaries: g.closed_boundaries.length,
              patterns: g.repeated_patterns.length, tables: g.tables.length,
              title_block: g.title_block_bbox ? true : false,
              dimensions: g.dimension_assocs.length,
              profile: g.page_profile.primary_type }
          end
        end

        # ── Complexity warning for very large pages ──
        total_subpaths = paths.inject(0) { |sum, p| sum + p.subpaths.length }
        if paths.length > 5000 || total_subpaths > 10000
          Logger.warn("Pipeline",
            "Page #{page_num}: heavy page (#{paths.length} paths, " \
            "#{total_subpaths} subpaths). Import may take several minutes.")
        end
        pipeline_status!(opts, :geometry_path, :page => page_num,
                         :completed => 0, :total => paths.length)

        # ── Hatch detection ──
        source_paths_for_paint_order = paths.dup
        hatch_mode = opts[:hatch_mode] || :import
        hatch_paths = []
        if hatch_mode != :import && paths.length > 20
          hatch_indices = HatchDetector.detect(page_data.primitives)
          if hatch_indices && !hatch_indices.empty?
            hatch_set = hatch_indices.to_a
            if hatch_mode == :skip
              paths = paths.each_with_index.reject { |_, i| hatch_set.include?(i) }.map(&:first)
            elsif hatch_mode == :group
              hatch_paths = paths.each_with_index.select { |_, i| hatch_set.include?(i) }.map(&:first)
              paths = paths.each_with_index.reject { |_, i| hatch_set.include?(i) }.map(&:first)
            end
          end
        end

        # Only pages with supported embedded assets need a reserved display
        # parent. The source claim is born inside it; it is never regrouped.
        page_text_opts = opts.merge(:decorative_text_containers => !embedded_assets.empty?,
          :source_fill_only_paint_cache => {},
          :source_fill_only_original_context => { :source_path=>source_input_path,
            :prepared_path=>path, :parser=>parser, :raw=>raw })

        # Geometry text uses raw transformed path edges in one owned group;
        # Glyphs uses reusable component instances in a different owned group.
        # The ordinary PDF vectors remain on GeometryBuilder's established
        # parser path.  The unsafe dormant full-page SVG renderer is not loaded.
        # Labels with layer matching use internal parsing so each span lands on its OCG tag.
        use_svg_text = [:geometry, :glyphs].include?(requested_text_mode) &&
                       opts[:import_text]
        use_svg_3d_text = [:text, :text3d].include?(requested_text_mode) &&
                          opts[:import_text]
        if verified_empty_page_text_source?(stats, page_num, text_items)
          use_svg_text = false
          use_svg_3d_text = false
        end
        use_item_raster = requested_text_mode == :raster && opts[:import_text]
        if match_pdf_layers && !ocg.layer_list.empty? &&
           [:text, :labels].include?(requested_text_mode)
          use_svg_text = false
        end
        # Helper missing on this page: its text was already listed as not
        # delivered (renderer_missing). Build the page without it.
        if text_renderer_missing
          use_svg_text = false
          use_svg_3d_text = false
        end
        # Native add_3d_text cannot certify embedded PDF font identity. Exact
        # 3D text therefore uses the renderer's own glyph outlines; native 3D
        # text remains available only behind GeometryBuilder's explicit font
        # identity proof gate.
        builder_use_3d_text = false
        builder_text_items =
          (use_svg_text || use_svg_3d_text || use_item_raster ||
           text_renderer_missing) ? [] : text_items
        representation_renderer = if use_svg_3d_text
                                    :svg_3d_text
                                  elsif use_svg_text
                                    :svg_text
                                  elsif !page_zero_ink_proofs.empty?
                                    :source_zero_ink
                                  end
        group_policy = RepresentationFidelity.owned_page_group_policy(
          opts[:group_per_page], representation_renderer
        )
        if group_policy[:forced]
          stats[:representation_ownership_group_forced_pages] << {
            :page => page_num,
            :requested_text_mode => requested_text_mode,
            :requested_group_per_page => false,
            :effective_group_per_page => true,
            :reason_code => group_policy[:reason_code]
          }
        end
        # Only a completely proved final paint suffix may be displayed over
        # native text. The original text geometry and its certificates stay intact.
        late_overlays = []
        if group_policy[:effective_group_per_page] &&
           (opts[:import_fills] || force_import_fills_for_page)
          late_overlays = LatePdfOverlays.eligible_records(
            source_paths_for_paint_order, cs.other_paint_orders)
          visible_paths = {}
          paths.each { |source_path| visible_paths[source_path.object_id] = true }
          late_overlays.select! { |record| visible_paths.key?(record[:path].object_id) }
          late_ids = {}
          late_overlays.each { |record| late_ids[record[:path].object_id] = true }
          paths = paths.reject { |source_path| late_ids.key?(source_path.object_id) }
        end
        if (opts[:import_fills] || force_import_fills_for_page) && VisiblePaint.simple_page?(parser, page_num)
          paths = VisiblePaint.prepare(paths, media_box)
        end
        provenance_opts = {
          provenance_bucket: stats[:source_provenance_objects],
          import_session_id: stats[:import_session_id]
        }
        builder = GeometryBuilder.new(model, paths, builder_text_items, media_box,
          page_clip_box: svg_page_box,
          scale_factor: opts[:scale], bezier_segments: opts[:bezier_segments],
          import_as: opts[:import_as], layer_name: opts[:layer_name],
          group_per_page: group_policy[:effective_group_per_page], page_number: page_num,
          flatten_to_2d: true, merge_tolerance: opts[:merge_tolerance],
          import_fills: (opts[:import_fills] || force_import_fills_for_page), group_by_color: opts[:group_by_color],
          detect_arcs: opts[:detect_arcs], map_dashes: opts[:map_dashes],
          lineweight_mode: opts[:lineweight_mode],
          import_text: (use_svg_text || use_svg_3d_text || use_item_raster ||
                        text_renderer_missing) ? false : opts[:import_text],
          use_3d_text: builder_use_3d_text,
          strict_text_fidelity: opts[:strict_text_fidelity],
          requested_text_mode: requested_text_mode,
          layer_manager: layer_mgr,
          y_offset: page_y_offset,
          page_rotation: page_rotation,
          provenance_bucket: provenance_opts[:provenance_bucket],
          import_session_id: provenance_opts[:import_session_id],
          progress_callback: opts[:progress_callback],
          run_controller: opts[:run_controller])
        record_pipeline_timing!(
          stats, :prebuild_analysis_ms,
          (Time.now - prebuild_analysis_started) * 1000.0
        )
        builder_started = Time.now
        result = builder.build
        page_group_for_certification = builder.page_group
        unless page_zero_ink_proofs.empty?
          begin
            zero_records = SourceZeroInk.persist!(
              builder.page_group, page_zero_ink_proofs, requested_text_mode,
              :media_box => media_box, :page_rotation => page_rotation,
              :scale => opts[:scale], :y_offset => page_y_offset
            )
            stats[:zero_ink_text_deliveries] ||= []
            stats[:zero_ink_text_deliveries].concat(zero_records)
            zero_records.each do |record|
              stats[:source_provenance_objects] << {
                :object_id => record['source_span_id'], :span_id => record['source_span_id'],
                :page => page_num, :source_kind => 'zero_ink_text_span',
                :created_entity_type => 'source_zero_ink', :renderer => 'original_truetype_zero_ink',
                :resulting_entity_ids => [], :zero_ink_delivery => record
              }
            end
          rescue SourceZeroInk::UncertainRollback
            raise
          rescue StandardError => e
            # A carrier failure is reported; never picture neighboring page
            # ink and call those pixels delivery of this empty source glyph.
            record_uncertified_text_spans!(stats, page_num,
              page_zero_ink_proofs.map do |proof|
                { :source_span_id => proof['source_span_id'],
                  :reason => 'zero_ink_ledger_unavailable', :detail => e.message }
              end)
          end
        end
        builder_elapsed_ms = ((Time.now - builder_started) * 1000.0).round(3)
        if result[:geometry_staging].is_a?(Hash)
          staging_evidence = result[:geometry_staging].merge(
            :page => page_num,
            :path_count => paths.length,
            :builder_elapsed_ms => builder_elapsed_ms
          )
          stats[:geometry_staging] << staging_evidence
          Logger.info(
            "Pipeline",
            "Page #{page_num}: geometry builder #{builder_elapsed_ms} ms; " \
            "bulk staging=#{staging_evidence[:enabled]}, " \
            "batches=#{staging_evidence[:batch_count]}, " \
            "explode=#{staging_evidence[:explode_ms]} ms"
          )
          footprints = staging_evidence[:stroke_footprints]
          if footprints.is_a?(Hash) && footprints[:simplified]
            stats[:lineweight_simplified_pages] ||= []
            stats[:lineweight_simplified_pages] << {
              :page => page_num,
              :estimated_cells => footprints[:estimated_cells],
              :message => footprints[:message]
            }
            Logger.warn('Pipeline', "Page #{page_num}: #{footprints[:message]}")
          end
        end
        stats[:edges] += result[:edges]; stats[:faces] += result[:faces]
        stats[:fill_delivery_failures].concat(Array(result[:fill_delivery_failures]))
        stats[:arcs] += result[:arcs]; stats[:text] += result[:text_objects]
        merge_text_height_samples!(stats, result[:text_height_samples])
        stats[:text_height_fallback_count] =
          stats[:text_height_fallback_count].to_i + result[:text_height_fallback_count].to_i
        merge_text_width_crosscheck!(stats, result)

        builder_failures = Array(result[:text_delivery_failures])
        if requested_text_mode == :text && !use_svg_3d_text
          bind_flat_text_capability_rows!(
            result[:text_attempts], builder_failures, flat_text_fallbacks
          )
        end
        label_fallback_failures = []
        if [:text, :labels].include?(requested_text_mode)
          label_fallback_failures = builder_failures.select do |failure|
            failure[:transition_proof].is_a?(Hash)
          end
        end
        hard_builder_failures = builder_failures - label_fallback_failures
        hard_failure_source_ids = hard_builder_failures.map do |failure|
          failure[:source_span_id].to_s
        end
        unless hard_builder_failures.empty?
          # Each item the builder could not deliver is listed; the page and
          # the text it did deliver stay (owner ruling: deliver, step down,
          # report). The builder already erased each failed item's artifacts.
          record_text_step_down_rows!(
            stats, page_num, requested_text_mode, hard_builder_failures,
            'text_item_failed',
            "#{hard_builder_failures.length} text item(s) could not be " \
              'placed in the requested mode'
          )
        end

        fallback_source_ids = label_fallback_failures.map do |failure|
          failure[:source_span_id].to_s
        end
        completed_builder_attempts = Array(result[:text_attempts]).reject do |attempt|
          fallback_source_ids.include?(attempt[:source_span_id].to_s) ||
            hard_failure_source_ids.include?(attempt[:source_span_id].to_s)
        end
        merge_text_attempts!(stats, completed_builder_attempts)
        if requested_text_mode == :text
          completed_builder_attempts.each do |attempt|
            source_id = RepresentationFidelity.source_span_id(
              attempt[:source_span_id]
            )
            record_fallback_transitions!(
              stats, page_num,
              flat_text_fallbacks.fetch(source_id)[:controller].transitions
            )
          end
        end

        if opts[:import_text] && !use_svg_text && !use_svg_3d_text &&
           result[:text_objects].to_i > 0
          renderer = builder_use_3d_text ? :add_3d_text : :labels
          delivered_mode = builder_use_3d_text ? :text3d : :labels
          record_text_renderer(stats, page_num,
            renderer: renderer, mode: delivered_mode,
            requested_mode: requested_text_mode,
            delivered_mode: delivered_mode,
            degraded: delivered_mode != requested_text_mode,
            reason: (requested_text_mode == :text ?
              'SketchUp has no distinct flat editable model Text entity; ' \
              'item-bound capability proof advanced to Labels' : nil),
            count: result[:text_objects].to_i)
        end

        # Assigned inside the step-down wrappers below and read after them.
        svg_document = nil
        unless label_fallback_failures.empty?
          fallback_items = text_items.select do |item|
            fallback_source_ids.include?(
              RepresentationFidelity.source_span_id(item)
            )
          end
          fallback_parent = builder.page_group ?
            builder.page_group.entities : model.active_entities
          # Delivered Labels stay; only these items' outlines are undone.
          keep_page_on_text_failure(
            stats, page_num, requested_text_mode,
            :parent => fallback_parent, :owner => fallback_source_ids,
            :items => fallback_items, :reason_code => 'text_stage_failed'
          ) do
          label_svg_failure = {}
          use_cropbox = crop_box && crop_box.zip(media_box).any? do |a, b|
            (a.to_f - b.to_f).abs > 0.01
          end
          # Reuse a page SVG already certified this import (Glyphs/3D/empty-page
          # inspection). Re-running pdftocairo for Labels fallback is pure I/O
          # waste and does not change the certified SVG payload.
          label_svg_document = source_svg_document
          if label_svg_document.nil? ||
             label_svg_document[:svg].to_s.empty?
            label_svg_document = CairoGlyphSource.render_page_svg(
              path, page_num, :failure_info => label_svg_failure,
              :use_cropbox => use_cropbox == true
            )
            source_svg_document = label_svg_document if label_svg_document
          end
          unless label_svg_document &&
                 !label_svg_document[:svg].to_s.empty?
            raise RepresentationFidelity::ContractError,
                  "Page #{page_num}: Labels fallback source inspection failed: " \
                  "#{label_svg_failure[:reason]}"
          end
          complete_label_item_fallbacks!(
            stats, model, fallback_parent, path, page_num, fallback_items,
            media_box, svg_page_box, page_rotation, page_text_opts, import_start,
            page_y_offset, label_svg_document, label_fallback_failures,
            result[:text_attempts], layer_mgr.text_fallback_layer, text_items,
            requested_text_mode, flat_text_fallbacks
          )
          end
        end


        # Explicit text-mode Raster is item-scoped whenever canonical source
        # spans exist. It is requested delivery, not a fallback, and therefore
        # begins at the terminal Raster rung with no transition ledger.
        if use_item_raster && !Array(text_items).empty?
          raster_opts = opts
          if text_source == :internal
            raster_opts = opts.merge(:internal_raster_fonts =>
              ItemRasterSourceBounds.page_font_metrics(parser, page_num))
          end
          raster_parent = builder.page_group ?
            builder.page_group.entities : model.active_entities
          raster_delivery_started = Time.now
          unless source_svg_document && !source_svg_document[:svg].to_s.empty?
            # One optional page inspection, never one renderer per text item.
            # Missing/ambiguous outlines retain bounded extractor-box delivery
            # with an explicit unqualified coverage reason in the report.
            source_binding = begin_source_pdf_render_binding!(opts, path)
            begin
              source_svg_document = CairoGlyphSource.render_page_svg(
                path, page_num, :use_cropbox => crop_box &&
                  crop_box.zip(media_box).any? { |a, b| (a.to_f - b.to_f).abs > 0.01 })
            rescue StandardError => error
              Logger.warn('Raster', "source ink inspection unavailable: #{error.message}")
              source_svg_document = nil
            end
            verify_source_pdf_render_binding!(source_binding)
          end
          Array(text_items).each_with_index do |source_item, item_index|
            run_control_checkpoint!(
              opts, :text_item, :completed => item_index,
              :total => Array(text_items).length, :page => page_num
            )
            source_id = RepresentationFidelity.source_span_id(source_item)
            controller = RepresentationFidelity::FallbackController.new(
              :raster, source_id
            )
            # One item that cannot be pictured is listed; its peers and the
            # page stay.
            keep_page_on_text_failure(
              stats, page_num, :raster, :parent => raster_parent,
              :owner => source_id, :items => [source_item],
              :reason_code => 'text_item_failed'
            ) do
            complete_item_representation_ladder!(
              stats, model, raster_parent, path, page_num, source_item,
              :raster, controller, [], media_box, svg_page_box,
              page_rotation, raster_opts, import_start, page_y_offset,
              source_svg_document || {},
              layer_mgr.text_fallback_layer, text_items
            )
            end
            completed_items = item_index + 1
            if completed_items == Array(text_items).length ||
               (completed_items % 50).zero?
              report_pipeline_progress(
                opts, 'item_raster_delivery_progress',
                "completed=#{completed_items}; " \
                  "total=#{Array(text_items).length}"
              )
            end
          end
          stats[:pipeline_performance][:item_delivery_ms] =
            ((Time.now - raster_delivery_started) * 1000.0).round(3)
          stats[:text_mode] = :raster
        end

        # Exact 3D Text: build filled solids from the PDF renderer's own glyph
        # outlines. Arial/native-font substitution is never used as a visual
        # correction. Each source span owns one independently verified group.
        if use_svg_3d_text && builder.page_group
          # Encloses this entire branch, the text-family counterpart of
          # item_delivery_ms on the glyph path. Without it the text/labels/3d_text
          # modes reported item_delivery_ms = 0.0 and left 68-70% of elapsed in
          # unaccounted_ms: 292 s of 429 s on the Alvord text cell, 318 s of 454 s on
          # labels, 283 s of 418 s on 3d_text, against 4.3-15.6 s on the same 1011
          # modes. text3d_render_ms + text3d_record_ms + their sub-stages covered only
          # about 60 s of that ~300 s, so the bulk of the slowest cells in the corpus
          # was invisible and could not be optimised. Declared a PHASE_PARENT in
          # qa_report.rb because it encloses those already-parented spans.
          text_delivery_started = Time.now
          exact_3d_requested_mode =
            requested_text_mode == :text ? :text : :text3d
          # A failure anywhere in this stage undoes this stage's text only and
          # lists the page's text items; the page's lines and fills stay. The
          # builder put no text in the page group, so every text-owned entity
          # in it belongs to this stage.
          keep_page_on_text_failure(
            stats, page_num, exact_3d_requested_mode,
            :parent => builder.page_group.entities, :owner => :any_text,
            :items => text_items, :reason_code => 'text_stage_failed'
          ) do
          svg_failure = {}
          use_cropbox = crop_box && crop_box.zip(media_box).any? do |a, b|
            (a.to_f - b.to_f).abs > 0.01
          end
          svg_source_started = Time.now
          svg_document = source_svg_document ||
            CairoGlyphSource.render_page_svg(
              path, page_num,
              :failure_info => svg_failure,
              :use_cropbox => use_cropbox == true
            )
          record_pipeline_timing!(
            stats, :svg_source_render_ms,
            (Time.now - svg_source_started) * 1000.0
          )
          svg_payload_ready = svg_document &&
            svg_document[:svg].to_s.length > 0
          unless svg_payload_ready
            reason = svg_failure[:reason].to_s
            reason = 'svg_3d_text_renderer_failed' if reason.empty?
            if text_items.empty?
              raise RepresentationFidelity::ContractError,
                    "Page #{page_num}: exact 3D text source inspection failed: #{reason}"
            end
            # Geometry is already in the page group. A missing SVG is not
            # permission to fake 3D glyphs, and it is not permission to roll
            # the whole page back. Keep lines/arcs/fills and report each
            # uncertified span.
            record_uncertified_text_spans!(
              stats, page_num,
              text_items.map do |item|
                {
                  :source_span_id => RepresentationFidelity.source_span_id(item),
                  :reason => reason,
                  :detail => 'page renderer/font inventory could not be proven'
                }
              end
            )
          end

          if svg_payload_ready
          representation_parent = builder.page_group.entities
          depth = opts[:text_3d_depth]
          depth = Svg3DTextRenderer::DEFAULT_DEPTH_INCHES if depth.nil?
          # The whole-page inventory includes visible source glyphs outside
          # semantic span boxes (for example a clipped edge annotation). The
          # renderer preserves only unassigned placement IDs in its separate
          # physically verified source-ink group, so matched text is not painted
          # twice and text without a semantic span is not silently discarded.
          text3d_render_started = Time.now
          text3d_render_cpu_started = pipeline_cpu_ms
          text3d_result = Svg3DTextRenderer.render_svg(
            representation_parent, svg_document[:svg], media_box, text_items,
            :scale => opts[:scale],
            :svg_page_box => svg_page_box,
            :page_rotation => page_rotation,
            :y_offset => 0.0,
            :depth => depth,
            :layer => layer_mgr.text_fallback_layer,
            :model => model,
            :page_number => page_num,
            :run_controller => opts[:run_controller],
            :preserve_unmatched_source_placements => true,
            :decorative_text_containers => page_text_opts[:decorative_text_containers],
            :keep_id_names => page_text_opts[:keep_id_names] == true,
            :source_context => svg_source_context(
              svg_document, page_num, svg_failure
            )
          )
          stats[:pipeline_performance][:text3d_render_ms] =
            ((Time.now - text3d_render_started) * 1000.0).round(3)
          record_pipeline_cpu_timing!(
            stats, :text3d_render_cpu_ms, text3d_render_cpu_started
          )

          unless Array(text3d_result[:failures]).empty?
            mapped_failures = map_text_renderer_failures(
              text3d_result[:failures]
            )
            page_failures = page_level_text_delivery_failures(mapped_failures)
            item_failures = item_level_text_delivery_failures(mapped_failures)
            unless page_failures.empty?
              enforce_requested_text_delivery!(
                page_num, exact_3d_requested_mode, page_failures
              )
            end
            record_uncertified_text_spans!(
              stats, page_num, item_failures
            ) unless item_failures.empty?
          end

          transition_proofs = Array(text3d_result[:transition_proofs])
          unless transition_proofs.empty?
            # Every stepped-down item can end at Raster, which needs one
            # whole-page render. Start it now so it runs while the 3D Text
            # evidence is recorded.
            start_item_raster_page_prefetch!(
              path, page_num, media_box, page_rotation, page_text_opts
            )
          end
          if text3d_result[:no_semantic_text] == true
            # This renderer subset can be empty while canonical source spaces
            # were retained in the page ledger. Do not call that "no text".
            no_semantic_source = page_zero_ink_proofs.empty?
            record_text_renderer(
              stats, page_num,
              :renderer => (no_semantic_source ? :no_semantic_text : :source_zero_ink),
              :mode => :text3d,
              :requested_mode => exact_3d_requested_mode,
              :delivered_mode => :text3d,
              :degraded => false,
              :affirmative_transition => exact_3d_requested_mode != :text3d,
              :affirmative_transition_reason_code =>
                (exact_3d_requested_mode == :text3d ? nil : :host_representation_unsupported),
              :count => 0,
              :no_semantic_text => no_semantic_source,
              :source_zero_ink_span_count => page_zero_ink_proofs.length,
              :source_svg_inspected => true
            )
          else
            all_source_rows = Array(text3d_result[:span_results]) +
              Array(text3d_result[:unmatched_source_results])
            text3d_transform_started = Time.now
            transforms_ok = all_source_rows.all? do |row|
              apply_and_verify_page_representation_transform(
                row[:group], media_box, opts[:scale], page_rotation,
                page_y_offset, row
              )
            end
            stats[:pipeline_performance][:text3d_transform_ms] =
              ((Time.now - text3d_transform_started) * 1000.0).round(3)
            unless transforms_ok
              all_source_rows.each do |row|
                group = row[:group]
                RepresentationFidelity.erase_owned!(
                  representation_parent, [group]
                ) if group
              end
              raise RepresentationFidelity::ContractError,
                    "Page #{page_num}: exact 3D text page transform was not verified"
            end
            delivered_ids = Array(text3d_result[:span_results]).map do |row|
              row[:source_span_id].to_s
            end
            delivered_items = Array(text_items).select do |item|
              delivered_ids.include?(
                RepresentationFidelity.source_span_id(item)
              )
            end
            unless all_source_rows.empty?
              text3d_record_started = Time.now
              text3d_record_cpu_started = pipeline_cpu_ms
              prior_attempts = if exact_3d_requested_mode == :text
                                 direct_flat_text_3d_attempts!(
                                   stats, page_num, delivered_items,
                                   flat_text_fallbacks
                                 )
                               else
                                 {}
                               end
              record_svg_3d_text_delivery!(
                stats, page_num, delivered_items, text3d_result,
                exact_3d_requested_mode, prior_attempts,
                page_rotation
              )
              stats[:pipeline_performance][:text3d_record_ms] =
                ((Time.now - text3d_record_started) * 1000.0).round(3)
              record_pipeline_cpu_timing!(
                stats, :text3d_record_cpu_ms, text3d_record_cpu_started
              )
            end
            # QA text_entities counts created host text-representation groups;
            # the placement count remains explicit in renderer/provenance data.
            stats[:text] += text3d_result[:span_results].length +
              Array(text3d_result[:unmatched_source_results]).length
            stats[:faces] += all_source_rows.inject(0) do |sum, row|
              sum + row[:face_count].to_i
            end
            unless transition_proofs.empty?
              # Items stepping down from 3D Text: if that step fails, only
              # those items are listed; the delivered 3D Text stays.
              proof_ids = transition_proofs.map do |proof|
                RepresentationFidelity.source_span_id(proof[:source_span_id])
              end
              keep_page_on_text_failure(
                stats, page_num, exact_3d_requested_mode,
                :parent => representation_parent, :owner => proof_ids,
                :items => Array(text_items).select { |item|
                  proof_ids.include?(safe_text_source_id(item))
                },
                :reason_code => 'text_stage_failed'
              ) do
              complete_text3d_item_fallbacks!(
                stats, model, representation_parent, path, page_num,
                text_items, media_box, svg_page_box, page_rotation, page_text_opts,
                import_start, page_y_offset, svg_document,
                transition_proofs, exact_3d_requested_mode,
                (exact_3d_requested_mode == :text ?
                  flat_text_fallbacks : nil)
              )
              end
            end
            discard_item_raster_page_prefetch!(page_text_opts, page_num)
          end
          end
          end
          stats[:pipeline_performance][:text_delivery_ms] =
            ((Time.now - text_delivery_started) * 1000.0).round(3)
          report_pipeline_progress(
            opts, 'text_delivery_completed',
            "delivery_ms=#{stats[:pipeline_performance][:text_delivery_ms]}; " \
              "mode=#{requested_text_mode}"
          )
        end

        # Build hatching on separate layer if group mode
        if hatch_mode == :group && !hatch_paths.empty? && builder.page_group
          hatch_layer_name = "#{opts[:layer_name] || 'PDF Import'}:Hatching"
          hatch_builder = GeometryBuilder.new(model, hatch_paths, [], media_box,
            page_clip_box: svg_page_box,
            scale_factor: opts[:scale], bezier_segments: opts[:bezier_segments],
            import_as: :edges, layer_name: hatch_layer_name,
            group_per_page: false, page_number: page_num,
            flatten_to_2d: true, merge_tolerance: opts[:merge_tolerance],
            import_fills: false, group_by_color: false,
            detect_arcs: false, map_dashes: false,
            import_text: false, use_3d_text: false,
            layer_manager: layer_mgr,
            y_offset: page_y_offset,
            page_rotation: page_rotation,
            target_entities: builder.page_group.entities)
          hatch_result = hatch_builder.build
          stats[:edges] += hatch_result[:edges]
          # Default hatching layer to hidden
          begin
            hl = model.layers[hatch_layer_name]
            hl.visible = false if hl
          rescue StandardError => e
            Logger.warn("Main", "hide hatch layer failed: #{e.message}")
          end
        end

        # Render text as precise vector geometry via Poppler/MuPDF SVG.
        if use_svg_text && builder.page_group
          pipeline_status!(opts, :renderer_stage, :page => page_num)
          text_layer = layer_mgr.text_fallback_layer

          # A failure in this stage undoes this stage's text only and lists
          # the page's text items; lines and fills stay. Glyphs/Geometry put
          # no builder text in the page group, so every text-owned entity in
          # it belongs to this stage.
          keep_page_on_text_failure(
            stats, page_num, requested_text_mode,
            :parent => builder.page_group.entities, :owner => :any_text,
            :items => text_items, :reason_code => 'text_stage_failed'
          ) do
          # A page container cannot prove which physical descendants belong to
          # which source span. Render and certify every source item independently.
          # This also keeps same-text spans distinct by their deterministic span
          # identity and exact source placement set.
          svg_failure = {}
          use_cropbox = crop_box && crop_box.zip(media_box).any? do |a, b|
            (a.to_f - b.to_f).abs > 0.01
          end
          svg_document = source_svg_document ||
            CairoGlyphSource.render_page_svg(
              path, page_num,
              :failure_info => svg_failure,
              :use_cropbox => use_cropbox == true
            )
          unless svg_document && !svg_document[:svg].to_s.empty?
            reason = svg_failure[:reason].to_s
            reason = 'requested_svg_representation_unavailable' if reason.empty?
            raise RepresentationFidelity::ContractError,
                  "Page #{page_num}: item source inspection failed: #{reason}"
          end
          page_representation_parent = builder.page_group ?
            builder.page_group.entities : model.active_entities
          representation_container = create_text_representation_container!(
            page_representation_parent, page_num, requested_text_mode, text_layer
          )
          representation_parent = representation_container.entities
          report_pipeline_progress(
            opts, 'svg_item_container_created',
            "page=#{page_num}; mode=#{requested_text_mode}"
          )
          report_pipeline_progress(opts, 'svg_item_inventory_started')
          inventory_started = Time.now
          precomputed_match, precomputed_peer_boxes,
            precomputed_placed, precomputed_pens,
            precomputed_peer_owners =
            prepare_item_page_match_and_peer_boxes(
              svg_document[:svg], media_box, text_items, opts,
              svg_page_box, 0.0, page_rotation
            )
          stats[:pipeline_performance][:item_page_inventory_ms] =
            ((Time.now - inventory_started) * 1000.0).round(3)
          report_pipeline_progress(
            opts, 'svg_item_inventory_completed',
            "inventory_ms=" \
              "#{stats[:pipeline_performance][:item_page_inventory_ms]}; " \
              "placements=#{Array(precomputed_placed).length}; " \
              "items=#{Array(text_items).length}"
          )

          report_pipeline_progress(
            opts, 'svg_item_delivery_started',
            "items=#{Array(text_items).length}; mode=#{requested_text_mode}"
          )
          delivery_started = Time.now
          glyph_component_cache = {}
          Array(text_items).each_with_index do |source_item, item_index|
            run_control_checkpoint!(
              opts, :text_item,
              :completed => item_index,
              :total => Array(text_items).length,
              :page => page_num
            )
            source_id = RepresentationFidelity.source_span_id(source_item)
            detailed_checkpoint = item_index < 10 ||
              ((item_index + 1) % 25).zero?
            item_delivery_started = Time.now
            if detailed_checkpoint
              report_pipeline_progress(
                opts, 'svg_item_delivery_item_started',
                "index=#{item_index + 1}; source_id=#{source_id}; " \
                  "mode=#{requested_text_mode}"
              )
            end
            controller = RepresentationFidelity::FallbackController.new(
              requested_text_mode, source_id
            )
            # One item that fails is listed; its peers and the page stay.
            keep_page_on_text_failure(
              stats, page_num, requested_text_mode,
              :parent => representation_parent, :owner => source_id,
              :items => [source_item], :reason_code => 'text_item_failed'
            ) do
            complete_item_representation_ladder!(
              stats, model, representation_parent, path, page_num,
              source_item, requested_text_mode, controller, [], media_box,
              svg_page_box, page_rotation, page_text_opts, import_start, page_y_offset,
              svg_document, text_layer, text_items,
              precomputed_match, precomputed_peer_boxes,
              precomputed_placed, precomputed_pens, glyph_component_cache,
              precomputed_peer_owners
            )
            end
            completed_items = item_index + 1
            run_control_checkpoint!(
              opts, :text_item,
              :completed => completed_items,
              :total => Array(text_items).length,
              :page => page_num
            )
            if detailed_checkpoint
              report_pipeline_progress(
                opts, 'svg_item_delivery_item_completed',
                "index=#{completed_items}; source_id=#{source_id}; " \
                  "elapsed_ms=" \
                  "#{((Time.now - item_delivery_started) * 1000.0).round(3)}; " \
                  "mode=#{requested_text_mode}"
              )
            end
            if completed_items == Array(text_items).length ||
               (completed_items % 50).zero?
              report_pipeline_progress(
                opts, 'svg_item_delivery_progress',
                "completed=#{completed_items}; " \
                  "total=#{Array(text_items).length}; " \
                  "mode=#{requested_text_mode}"
              )
            end
          end
          # Drawn letters no text item claimed: if they fail, one page row
          # is listed and every delivered item stays.
          keep_page_on_text_failure(
            stats, page_num, requested_text_mode,
            :parent => representation_parent, :owner => :source_unit,
            :items => [], :reason_code => 'text_stage_failed'
          ) do
          source_unit_paint = source_fill_only_paint_for_page!(stats,page_text_opts,page_num,svg_document)
          source_unit = SvgItemRepresentationRenderer.render_unmatched_svg(
            representation_parent, svg_document[:svg], media_box, text_items,
            requested_text_mode, :scale => opts[:scale], :svg_page_box => svg_page_box,
            :page_rotation => page_rotation,
            :y_offset => 0.0, :page_number => page_num, :model => model,
            :layer => text_layer, :glyph_component_cache => glyph_component_cache,
            :source_context => svg_source_context(svg_document,page_num,svg_failure),
            :source_fill_only_paint => source_unit_paint[:proof],
            :source_fill_only_paint_binding => source_unit_paint[:binding])
          if source_unit
            transformed = apply_and_verify_page_representation_transform(
              source_unit[:group],media_box,opts[:scale],page_rotation,page_y_offset,source_unit)
            raise RepresentationFidelity::ContractError, 'source-only vector transform is unverified' unless transformed
            SvgItemRepresentationRenderer.finalize_source_unit_evidence!(source_unit,page_rotation)
            record_source_unit_vector_delivery!(stats,page_num,source_unit)
          end
          end
          stats[:pipeline_performance][:item_delivery_ms] =
            ((Time.now - delivery_started) * 1000.0).round(3)
          stats[:pipeline_performance][:glyph_component_definition_count] =
            glyph_component_cache.length
          report_pipeline_progress(
            opts, 'svg_item_delivery_completed',
            "delivery_ms=#{stats[:pipeline_performance][:item_delivery_ms]}; " \
              "items=#{Array(text_items).length}; mode=#{requested_text_mode}"
          )
          stats[:text_mode] = requested_text_mode
          end
        end

        if opts[:cleanup_geometry] && builder.page_group
          pipeline_status!(opts, :cleanup, :page => page_num)
          cl = time_pipeline_stage!(stats, :geometry_cleanup_ms) do
            GeometryCleanup.cleanup(builder.page_group.entities,
              merge_tolerance:    opts[:merge_tolerance],
              min_edge_length:    opts[:merge_tolerance],
              cleanup_level:      opts[:cleanup_level])
          end
          cl.each { |k, v| stats[:cleanup][k] = (stats[:cleanup][k] || 0) + v }
        end

        embedded_image_records = []
        if !embedded_assets.empty? && builder.page_group
          placed = place_embedded_images(
            model,
            embedded_assets,
            media_box,
            opts.merge(:embedded_source_pdf_sha256 =>
              cached_source_pdf_sha256!(opts, path)),
            page_y_offset,
            page_rotation,
            builder.page_group.entities,
            embedded_image_records
          )
          stats[:embedded_images_placed] += placed
          Logger.info(
            "EmbeddedImages",
            "Page #{page_num}: placed #{placed}/#{embedded_assets.length} supported embedded image(s)."
          )
        end
        if page_inline_accounting
          record_inline_image_delivery!(
            stats, page_num, page_inline_accounting, embedded_image_records
          )
        end

        paint_svg_provider = lambda do
          source_svg_document || svg_document || CairoGlyphSource.render_page_svg(
            path, page_num, :use_cropbox => use_cropbox == true)
        end
        # White areas are cut around the text drawn on them. If that check
        # fails, the remaining white areas stay as plain white shapes and the
        # page is kept and listed (owner ruling: deliver, step down, report).
        # Areas already cut stay cut. A failed area's unfinished work is erased
        # and its source restored before trying later areas. Source-binding or
        # uncertain-cleanup failures still leave this refinement stage.
        composition = nil
        composition_inventory = nil
        composition_opts = {
          :scale => opts[:scale], :svg_page_box => svg_page_box,
          :page_rotation => page_rotation, :y_offset => page_y_offset,
          :run_controller => opts[:run_controller], :page_number => page_num,
          :svg_provider => paint_svg_provider,
          :source_units => Array(stats[:source_glyph_physical_deliveries]).select { |row| row[:page] == page_num }
        }
        time_pipeline_stage!(stats, :white_mask_ms) do
        keep_page_on_page_stage_failure(
          stats, page_num, 'white_areas', 'white_area_check_failed',
          'Some white areas were left as plain white shapes; text drawn ' \
            'over them may be hidden'
        ) do
        composition_inventory = collect_page_composition_inventory!(
          builder, text_items, composition_opts)
        composition = compose_page_white_masks!(builder, text_items, media_box,
          composition_opts.merge(:composition_inventory => composition_inventory))
        end
        end
        if composition
          record_page_white_mask_composition!(stats, page_num, composition)
        end

        # ── Closed-shape extrusion (disabled; independent of 3D text) ───
        unless late_overlays.empty?
          unless builder.page_group
            raise RepresentationFidelity::ContractError,
              'final vector annotations require the page group'
          end
          overlay_context = nil
          keep_page_on_page_stage_failure(
              stats, page_num, 'final_vector_annotations',
              'text_inventory_unavailable',
              'Marks drawn last in the PDF were placed without the text ' \
                'height and raster-overlap checks'
          ) do
            overlay_context = late_overlay_composition_context!(
              composition, composition_inventory,
              :run_controller => opts[:run_controller], :page_number => page_num)
          end
          overlay_top = overlay_context ? overlay_context[:highest_text_z] : 0.0
          overlay_crops = overlay_context ? overlay_context[:final_page_crops] : []
          factor = opts[:scale].to_f / 72.0
          mapper = lambda do |pdf_x, pdf_y|
            xy = PageTransform.transform_point(pdf_x, pdf_y, media_box, page_rotation)
            Geom::Point3d.new(xy[0] * factor, xy[1] * factor + page_y_offset, 0.0)
          end
          built_overlays = LatePdfOverlays.build!(builder.page_group.entities, late_overlays,
            :point_mapper => mapper, :materials => model.materials,
            :highest_text_z => overlay_top, :page_number => page_num,
            :source_pdf_sha256 => cached_source_pdf_sha256!(opts, path),
            :final_page_crops => overlay_crops)
          stats[:late_pdf_overlays] ||= []
          stats[:late_pdf_overlays] << {
            :page => page_num, :count => built_overlays.length,
            :source_xy_preserved => true, :source_opacity_preserved => true,
            :text_geometry_unchanged => true,
            :display_depth_inches => built_overlays.map { |record| record[:display_depth] },
            :final_crop_overlap_area => built_overlays.inject(0.0) { |sum, record| sum + record[:cropped_area] }
          }
        end

        # An inline composite stands for hundreds or thousands of source
        # strips; Cairo paints each strip as its own <image>, so the
        # single-image paint-order proof can never bind it and would decode
        # every strip trying. Composites are recorded as unqualified (the
        # same standing an unproven XObject image has) without that render.
        composite_image_records = []
        source_image_records = []
        embedded_image_records.each do |record|
          if inline_composite_asset?(record[:asset])
            composite_image_records << record
          else
            source_image_records << record
          end
        end
        unless composite_image_records.empty?
          stats[:embedded_image_paint_order] ||= []
          stats[:embedded_image_paint_order] << {
            :page => page_num, :source_svg_sha256 => nil, :qualified_count => 0,
            :unqualified => composite_image_records.map do |record|
              { :image_id => RepresentationFidelity.stable_entity_id(record[:image_entity]),
                :reason => 'inline composite: the source paints its strips as ' \
                           'separate images; no single-image paint-order proof is attempted' }
            end
          }
        end
        unless source_image_records.empty?
          display_plan = prepare_embedded_image_display_plans(
            builder.page_group, source_image_records, paint_svg_provider.call,
            media_box, :scale => opts[:scale], :svg_page_box => svg_page_box,
            :page_rotation => page_rotation,
            :parsed_pdf_sha256 => cached_source_pdf_sha256!(opts, path),
            :page_number => page_num,
            :raster_delivery_records => stats[:raster_delivery_records])
          stats[:embedded_image_paint_order] ||= []
          stats[:embedded_image_paint_order] << {
            :page => page_num, :source_svg_sha256 => display_plan[:source_svg_sha256],
            :qualified_count => display_plan[:qualified_plans].length,
            :unqualified => display_plan[:unqualified]
          }
          display_plan[:unqualified].each do |item|
            Logger.warn('EmbeddedImages', "Page #{page_num}: source paint-order display remains unqualified for #{item[:image_id]}: #{item[:reason]}")
          end
          unless display_plan[:qualified_plans].empty?
            DecorativeDisplay.apply!(builder.page_group, stats,
              display_plan[:qualified_plans],
              :page => page_num, :source_pdf_sha256 => cached_source_pdf_sha256!(opts, path),
              :source_svg_sha256 => display_plan[:source_svg_sha256],
              :svg_page_box => display_plan[:svg_page_box],
              :svg_viewbox => display_plan[:svg_viewbox],
              :media_box => media_box, :scale => opts[:scale],
              :page_y_offset => page_y_offset, :page_rotation => page_rotation)
          end
        end

        if composition && builder.page_group
          ItemRasterDisplay.apply!(builder.page_group, stats,
            :page => page_num, :media_box => media_box, :page_rotation => page_rotation,
            :scale => opts[:scale].to_f, :page_y_offset => page_y_offset,
            :source_pdf_sha256 => cached_source_pdf_sha256!(opts, path),
            :final_page_crops => composition[:final_page_crops])
        end

        if builder.page_group
          embedded_image_records.each do |record|
            asset = record[:asset]
            next unless asset.respond_to?(:opaque_display) && asset.respond_to?(:appearance_warning)
            next unless asset.opaque_display || asset.appearance_warning
            apply_opaque_image_display!(builder.page_group.entities, record[:image_entity], asset, stats)
          end
        end

        apply_original_annotation_microstrokes!(builder,model,stats,opts,
          source_input_path,path,parser,page_num,page_y_offset,layer_mgr.base_layer)

        if SHAPE_EXTRUSION_ENABLED && opts[:extrude_depth].to_f > 0.0 && builder.page_group &&
           opts[:import_mode].to_s != 'raster'
          begin
            pipeline_status!(opts, :extruding, :page => page_num)
            ex = Extrude3D.apply(builder.page_group.entities, opts[:extrude_depth].to_f)
            stats[:extruded_faces] = (stats[:extruded_faces] || 0) + ex[:faces_extruded]
            Logger.info('Extrude3D',
              "Page #{page_num}: #{ex[:faces_extruded]}/#{ex[:faces_found]} face(s) extruded " \
              "#{opts[:extrude_depth].to_f.round(4)}in")
          rescue StandardError => e
            Logger.warn('Extrude3D', "Page #{page_num}: extrude failed: #{e.message}")
          end
        end

        # Host commit purges empty groups. Keep that automatic housekeeping out
        # of the strict retained-tree signature by finalizing this builder's
        # own empty containers (source color groups, fill-only groups) and then
        # every other empty group left under the page by any stage, before
        # page certification. Otherwise the immediate post-commit re-validation
        # reads a different signature ("page N retained entity signature
        # changed") and a multi-page import dies after its first pages.
        pruned_fill_groups = 0
        pruned_groups = []
        time_pipeline_stage!(stats, :prune_empty_groups_ms) do
          pruned_fill_groups = builder.prune_empty_fill_groups!
          builder.prune_empty_color_groups!
          pruned_groups = builder.prune_empty_page_groups!
        end
        if pruned_fill_groups > 0 || !pruned_groups.empty?
          Logger.info(
            'Pipeline',
            "Page #{page_num}: removed #{pruned_fill_groups} empty fill container(s) and " \
            "#{pruned_groups.length} other empty group(s) before certification " \
            "(host commit would purge them afterwards): " \
            "#{pruned_groups.uniq.first(8).inspect}"
          )
        end
        ensure_kept_page_has_content!(
          builder.page_group, page_num, stats, page_text_failures_before
        )
        add_page_fit_bounds(page_fit_bounds, media_box, stack_box, opts[:scale], page_y_offset, page_rotation)

        # Advance the running page stack only after a successful import.
        running_y_offset += page_stack_step(curr_page_height_in, page_arrangement, page_gap_ratio)
        record_pipeline_timing!(
          stats, :page_total_ms, (Time.now - page_started) * 1000.0
        )

      rescue ImportRunControl::RollbackFailure
        raise
      rescue RepresentationFidelity::ContractError => e
        Logger.error(
          'Pipeline',
          "Page #{page_num} ownership/identity proof failed: #{e.message}", e
        )
        operation_open = abort_open_operation!(
          model, operation_open, 'Pipeline'
        )
        raise e
      rescue StandardError => e
        Logger.error("Pipeline", "Page #{page_num} failed: #{e.message}", e)
        operation_open = abort_open_operation!(
          model, operation_open, 'Pipeline'
        )
        raise e
      end
      end

      if SHAPE_EXTRUSION_ENABLED && opts[:extrude_to_3d]
        stats[:model_3d] = Model3DExtruder.extrude_imported(model, pre_import_entities, opts)
      end

      stats[:pipeline_performance] ||= {}
      post_build_started = Time.now
      report_pipeline_progress(opts, 'post_build_commit_started')
      verified_commit_started = Time.now
      run_control_checkpoint!(opts, :pre_commit, :completed => 0, :total => 1)
      source_verify_started = Time.now
      cleanup_item_raster_page_cache!(opts)
      verify_cached_source_pdf_bindings!(opts)
      stats[:pipeline_performance][:source_verify_ms] =
        ((Time.now - source_verify_started) * 1000.0).round(3)
      page_certify_started = Time.now
      if opts[:page_certifier].respond_to?(:call)
        unless pages.length == 1 && page_group_for_certification
          raise ImportRunControl::ResumeMismatch,
                'resumable page did not produce exactly one retained page group'
        end
        opts[:page_certifier].call(
          page_group_for_certification, running_y_offset, stats
        )
      end
      stats[:pipeline_performance][:page_certify_ms] =
        ((Time.now - page_certify_started) * 1000.0).round(3)
      commit_operation_started = Time.now
      model.commit_operation
      operation_open = false
      stats[:pipeline_performance][:commit_operation_ms] =
        ((Time.now - commit_operation_started) * 1000.0).round(3)
      # The host may still change the retained tree AT commit (empty-group
      # purge and whatever else a given SketchUp build does). Re-read the
      # durable tree now: if it differs from what was certified a moment ago,
      # the journal is re-sealed to it and the difference is logged, so the
      # orchestrator's re-validation (and every later resume) compares
      # against what the model actually keeps.
      if opts[:page_certifier].respond_to?(:call) &&
         opts[:run_controller].respond_to?(:reseal_page!) &&
         page_group_for_certification
        reseal_started = Time.now
        resealed = nil
        # Read-only check first: the host sees a new operation only when the
        # journal really has to be rewritten.
        if opts[:run_controller].page_reseal_pending?(
             page_group_for_certification, pages.first
           )
          model.start_operation('PDF Import page seal', true, false, true)
          begin
            resealed = opts[:run_controller].reseal_page!(
              page_group_for_certification, pages.first
            )
          ensure
            model.commit_operation
          end
        end
        if resealed
          stats[:resume_resealed_pages] ||= []
          stats[:resume_resealed_pages] << { :page => pages.first, :detail => resealed }
        end
        stats[:pipeline_performance][:page_reseal_ms] =
          ((Time.now - reseal_started) * 1000.0).round(3)
      end
      stats[:pipeline_performance][:commit_ms] =
        ((Time.now - verified_commit_started) * 1000.0).round(3)
      stats[:pipeline_performance][:commit_includes_source_binding_verification] =
        true
      report_pipeline_progress(
        opts, 'post_build_commit_completed',
        "commit_ms=#{stats[:pipeline_performance][:commit_ms]}"
      )

      report_pipeline_progress(opts, 'post_commit_cleanup_started')
      post_commit_cleanup_started = Time.now
      layer_mgr.register_imported_names!
      stats[:layers] = layer_mgr.imported_names
      stats[:layer_warning] = layer_mgr.warning

      # Release the raw PDF buffer and object cache to free memory.
      begin
        parser.release unless opts[:preserve_prepared_parser]
      rescue StandardError => e
        Logger.warn("Pipeline", "parser.release failed: #{e.message}")
      end
      stats[:pipeline_performance][:post_commit_cleanup_ms] =
        ((Time.now - post_commit_cleanup_started) * 1000.0).round(3)
      report_pipeline_progress(
        opts, 'post_commit_cleanup_completed',
        "post_commit_cleanup_ms=" \
          "#{stats[:pipeline_performance][:post_commit_cleanup_ms]}"
      )

      elapsed = (Time.now - import_start).round(1)
      stats[:elapsed_seconds] = elapsed

      # ── Auto fit view to newly imported geometry (not model-wide extents) ──
      report_pipeline_progress(opts, 'entity_diff_started')
      entity_diff_started = Time.now
      imported_entities = []
      begin
        imported_entities = model.active_entities.to_a - pre_import_entities
      rescue StandardError
        imported_entities = []
      end
      stats[:pipeline_performance][:entity_diff_ms] =
        ((Time.now - entity_diff_started) * 1000.0).round(3)
      report_pipeline_progress(
        opts, 'entity_diff_completed',
        "entity_diff_ms=#{stats[:pipeline_performance][:entity_diff_ms]}; " \
          "entities=#{imported_entities.length}"
      )

      report_pipeline_progress(opts, 'view_fit_started')
      view_fit_started = Time.now
      apply_top_view_fit(model, page_fit_bounds, imported_entities) unless opts[:defer_view_fit]
      stats[:pipeline_performance][:view_fit_ms] =
        ((Time.now - view_fit_started) * 1000.0).round(3)
      report_pipeline_progress(
        opts, 'view_fit_completed',
        "view_fit_ms=#{stats[:pipeline_performance][:view_fit_ms]}"
      )

      stats[:next_y_offset] = running_y_offset
      stats[:log_path] = Logger.log_path
      if (!opts[:resumable_page_call] || opts[:non_resumable_request]) &&
         stats[:result_status].to_s.empty? &&
         retained_item_failures_present?(stats)
        stats[:result_status] = 'incomplete'
        stats[:requested_pages] = Array(stats[:selected_pages]).dup
        stats[:retained_pages] = Array(stats[:selected_pages]).dup
      end
      unless opts[:defer_final_diagnostics]
        report_pipeline_progress(opts, 'diagnostics_started')
        diagnostics_started = Time.now
        finalize_import_diagnostics!(source_input_path, opts, stats)
        stats[:pipeline_performance][:diagnostics_ms] =
          ((Time.now - diagnostics_started) * 1000.0).round(3)
        report_pipeline_progress(
          opts, 'diagnostics_completed',
          "diagnostics_ms=#{stats[:pipeline_performance][:diagnostics_ms]}"
        )
      end
      stats[:pipeline_performance][:post_build_ms] =
        ((Time.now - post_build_started) * 1000.0).round(3)
      report_pipeline_progress(
        opts, 'post_build_completed',
        "post_build_ms=#{stats[:pipeline_performance][:post_build_ms]}"
      )
      # Batch/host jobs must not touch Sketchup.status_text after a large
      # solid-text commit. SketchUp 2017 can spend tens of minutes redrawing
      # the status bar / viewport and block Ruby before the pipeline returns,
      # which looks like a host hang after text already certified (Alvord).
      begin
        interactive = !(defined?(BatchHostPolicy) &&
                        BatchHostPolicy.respond_to?(:noninteractive?) &&
                        BatchHostPolicy.noninteractive?)
        if interactive && defined?(Sketchup) && Sketchup.respond_to?(:status_text=)
          simplified_pages = stats[:lineweight_simplified_pages]
          notice = if simplified_pages.is_a?(Array) && !simplified_pages.empty?
                     ' — thick strokes kept as centerlines so this large sheet could finish'
                   else
                     ''
                   end
          Sketchup.status_text = if import_contract_ready?(stats)
            "PDF Import complete — #{stats[:edges]} edges, #{stats[:text]} text " \
              "items — #{elapsed}s#{notice}"
          else
            "PDF Import finished, but QA contract is NOT READY — " \
              "#{stats[:edges]} edges, #{stats[:text]} text items#{notice}"
          end
        end
      rescue StandardError
        # Status text is advisory only.
      end
      report_pipeline_progress(opts, 'pipeline_return_ready')
      stats
    rescue ImportRunControl::RollbackFailure
      # A failed rollback is terminal; a retry could affect a different host
      # operation and must never turn this into a skippable page error.
      raise
    rescue ImportRunControl::ImportCancelled
      operation_open =
        abort_open_operation!(model, operation_open, 'Pipeline cancellation')
      raise
    rescue StandardError => e
      operation_open =
        abort_open_operation!(model, operation_open, 'Pipeline')
      raise e
    ensure
      preserve_terminal_import_error($!) do
        begin
          report_pipeline_progress(opts, 'pipeline_ensure_started') if
            defined?(opts) && opts.is_a?(Hash)
        rescue StandardError
        end
        cleanup_item_raster_page_cache!(opts) if
          defined?(opts) && opts.is_a?(Hash)
        if defined?(opts) && opts.is_a?(Hash) && !opts[:preserve_prepared_parser]
          release_original_annotation_cache!(opts[:original_annotation_cache])
        end
        Logger.flush_log
        if defined?(PdfSalvage) &&
           !(defined?(opts) && opts.is_a?(Hash) &&
             opts[:preserve_prepared_parser])
          PdfSalvage.cleanup(path)
        end
        # A page of a resumable import keeps the copy for the next page; the
        # resumable import releases it once, when the whole file ends.
        release_import_temp_copies! unless
          defined?(opts) && opts.is_a?(Hash) && opts[:preserve_prepared_parser]
        begin
          report_pipeline_progress(opts, 'pipeline_ensure_finished') if
            defined?(opts) && opts.is_a?(Hash)
        rescue StandardError
        end
      end
    end

    def self.place_embedded_images(model, assets, media_box, opts, y_offset, page_rotation, target_entities = nil, placed_records = nil)
      return 0 unless model && assets && !assets.empty?
      entities = target_entities || model.active_entities
      return 0 unless entities && entities.respond_to?(:add_image)

      layer = begin
        model.layers['PDF Import: Images'] || model.layers.add('PDF Import: Images')
      rescue StandardError
        nil
      end

      placed = 0
      assets.each do |asset|
        next unless asset && asset.file_path && File.file?(asset.file_path)
        unless EmbeddedImageExtractor.placeable_sketchup_image?(asset)
          if asset.placement_error
            Logger.warn(
              'EmbeddedImages',
              "Skipping unsafe PDF image #{asset.name}: " \
              "#{asset.placement_error}."
            )
          elsif asset.fully_transparent
            Logger.info(
              'EmbeddedImages',
              "Skipping fully transparent PDF image #{asset.name}."
            )
          else
            Logger.warn(
              'EmbeddedImages',
              "Skipping SketchUp placement for #{asset.name}: exported #{File.extname(asset.file_path)} is not a SketchUp image format."
            )
          end
          next
        end

        image = nil
        begin
          # Bind the bytes actually handed to the host. PNG pixels can be
          # independently decoded with the bundled Ruby/native PNG helper.
          # SketchUp 2017 supplies the JPEG decoder through add_image; its
          # TextureWriter pixels are independently checked across save/load
          # by host acceptance, without inventing a JPEG-to-PNG substitute.
          artifact_sha256 = Digest::SHA256.file(asset.file_path).hexdigest
          artifact_bytes = File.size(asset.file_path).to_i
          source_pixels = if File.extname(asset.file_path).downcase == '.png'
                            PngCropper.inspect_pixels!(asset.file_path, false)
                          end
          placement = EmbeddedImagePlacement.affine(
            asset.corners_pts, media_box, opts[:scale], y_offset, page_rotation
          )
          # add_image sets its own pixel-to-inch scale. Apply our affine map to
          # an actual 1x1-inch image; do not replace that intrinsic transform.
          image = entities.add_image(asset.file_path, Geom::Point3d.new(0.0, 0.0, 0.0), 1.0, 1.0)
          if image
            unless artifact_bytes > 0 &&
                   File.size(asset.file_path).to_i == artifact_bytes &&
                   Digest::SHA256.file(asset.file_path).hexdigest == artifact_sha256
              raise RepresentationFidelity::ContractError,
                    'embedded source image changed while the host loaded it'
            end
            source_width = source_pixels ? source_pixels[:pixel_width] :
              (asset.respond_to?(:width) ? asset.width.to_i : 0)
            source_height = source_pixels ? source_pixels[:pixel_height] :
              (asset.respond_to?(:height) ? asset.height.to_i : 0)
            unless source_width > 0 && source_height > 0 &&
                   image.respond_to?(:set_attribute) && image.respond_to?(:get_attribute)
              raise RepresentationFidelity::ContractError,
                    'embedded source image dimensions or host binding are unavailable'
            end
            binding = {
              'artifact_sha256' => artifact_sha256,
              'artifact_bytes' => artifact_bytes,
              'pixel_width' => source_width, 'pixel_height' => source_height,
              'visual_pixel_sha256' => source_pixels && source_pixels[:visual_pixel_sha256],
              'pdf_sha256' => opts[:embedded_source_pdf_sha256],
              'page' => (asset.respond_to?(:page_number) ? asset.page_number : nil),
              'object_number' => (asset.respond_to?(:obj_num) ? asset.obj_num : nil),
              'placement_index' => (asset.respond_to?(:placement_index) ? asset.placement_index : nil)
            }
            binding.each do |key, value|
              next if value.nil?
              attribute = "embedded_source_#{key}"
              image.set_attribute('BC_PDF_Importer', attribute, value)
              unless image.get_attribute('BC_PDF_Importer', attribute, nil) == value
                raise RepresentationFidelity::ContractError,
                      'embedded source image host binding readback differs'
              end
            end
            transform = Geom::Transformation.new(placement[:matrix])
            expected = transform * image.transformation
            image.transform!(transform)
            unless EmbeddedImagePlacement.same_matrix?(image.transformation.to_a, expected.to_a)
              raise RepresentationFidelity::ContractError,
                    'native embedded image did not retain its source affine transform'
            end
            begin
              image.layer = layer if layer
            rescue StandardError => e
              Logger.warn('EmbeddedImages', "Image layer assignment failed: #{e.message}")
            end
            placed += 1
            placed_records << { :asset => asset, :image_entity => image } if placed_records
          else
            raise RepresentationFidelity::ContractError,
                  'native embedded image creation returned no Image'
          end
        rescue StandardError => e
          image.erase! if image && image.respond_to?(:valid?) && image.valid?
          raise RepresentationFidelity::ContractError,
                "Embedded image #{asset.name} placement failed: #{e.message}"
        end
      end
      placed
    end

    def self.inline_composite_asset?(asset)
      asset.respond_to?(:inline_composite) && asset.inline_composite.is_a?(Hash)
    end

    # Three-way accounting for a page that kept its vectors and carried
    # inline images: every detected instance is in a PLACED composite
    # (delivered, with the entity and the artifact proof) or in a recorded
    # omission with its reason. A composite that was prepared but never
    # reached the model (no page group, placement refused) is an omission,
    # never a delivery. Both ledgers balance detected == page-raster +
    # composited + omitted.
    def self.record_inline_image_delivery!(stats, page_num, accounting, placed_records)
      placed_records = Array(placed_records)
      delivered = []
      omissions = Array(accounting[:omissions]).map do |row|
        { :count => row[:count].to_i, :reason => row[:reason].to_s }
      end
      Array(accounting[:composites]).each do |record|
        asset = record[:asset]
        placed = placed_records.find { |row| row[:asset].equal?(asset) }
        if placed
          delivered << record.merge(
            :entity_id => RepresentationFidelity.stable_entity_id(placed[:image_entity])
          )
        else
          reason = if asset.respond_to?(:placement_error) && asset.placement_error
                     asset.placement_error.to_s
                   elsif placed_records.empty?
                     'no page group received the composite image'
                   else
                     'composite image was not placed'
                   end
          omissions << { :count => record[:instance_count].to_i,
                         :reason => "inline composite not placed: #{reason}" }
        end
      end
      composited_total = delivered.inject(0) { |sum, row| sum + row[:instance_count].to_i }
      omitted_total = omissions.inject(0) { |sum, row| sum + row[:count] }
      remainder = accounting[:count].to_i - composited_total - omitted_total
      if remainder > 0
        reason = if Array(accounting[:composites]).empty? && Array(accounting[:omissions]).empty?
                   'inline images were counted but not extracted: this import ' \
                   'mode writes no image assets'
                 else
                   'inline image instances were not accounted by the extractor'
                 end
        omissions << { :count => remainder, :reason => reason }
        omitted_total += remainder
      elsif remainder < 0
        raise RepresentationFidelity::ContractError,
              "Page #{page_num}: inline image accounting (#{composited_total} " \
              "composited + #{omitted_total} omitted) exceeds the " \
              "#{accounting[:count]} detected placement(s)"
      end
      merged = []
      omissions.each do |row|
        next if row[:count] <= 0
        existing = merged.find { |entry| entry[:reason] == row[:reason] }
        if existing
          existing[:count] += row[:count]
        else
          merged << { :count => row[:count], :reason => row[:reason] }
        end
      end
      unless delivered.empty?
        stats[:inline_image_composites] ||= []
        stats[:inline_image_composites] << {
          :page => page_num,
          :inline_image_instance_count => composited_total,
          :vector_path_count => accounting[:vector_path_count].to_i,
          :delivery => :inline_images_composited,
          :placed => true,
          :region_count => delivered.length,
          :resulting_entity_ids => delivered.map { |row| row[:entity_id] },
          :artifacts => delivered.map do |row|
            { :kind => row[:kind], :file_path => row[:file_path],
              :sha256 => row[:sha256], :source_sha256 => row[:source_sha256],
              :instance_count => row[:instance_count].to_i,
              :pixel_width => row[:pixel_width], :pixel_height => row[:pixel_height],
              :region_box_pts => row[:region_box_pts],
              :downsampled => row[:downsampled] == true, :coverage => row[:coverage],
              :member_sequences => row[:member_sequences] }
          end
        }
        Logger.info(
          'InlineImages',
          "Page #{page_num}: composited #{composited_total} inline image " \
          "placement(s) into #{delivered.length} native image(s) beside " \
          "#{accounting[:vector_path_count]} editable vector paths."
        )
      end
      if omitted_total > 0
        stats[:inline_image_vector_retentions] << {
          :page => page_num,
          :inline_image_instance_count => omitted_total,
          :vector_path_count => accounting[:vector_path_count].to_i,
          :delivery => :inline_images_omitted,
          :reason => merged.map { |row| "#{row[:count]} x #{row[:reason]}" }.join('; '),
          :reasons => merged
        }
        Logger.warn(
          'InlineImages',
          "Page #{page_num}: #{omitted_total} of #{accounting[:count]} inline " \
          'image placement(s) were NOT delivered (' +
          merged.map { |row| "#{row[:count]} x #{row[:reason]}" }.join('; ') +
          '). The vectors stay editable; the omission is recorded in the QA report.'
        )
      end
      { :composited => composited_total, :omitted => omitted_total }
    end

    # Join final-page crop proof to the actual existing native Image. These
    # records never give Raster Images invented Cairo placement indices.
    def self.embedded_image_final_page_crops(roots, media_box, page_box, viewbox, opts)
      context = { :page => opts[:page_number], :source_pdf_sha256 => opts[:parsed_pdf_sha256] }
      ItemRasterDisplay.item_records(opts, opts[:page_number]).map do |record|
        artifact, sid, id = ItemRasterDisplay.validate_binding!(record, context)
        matches = roots.select { |root| root[:source_span_id] == sid && root[:id] == id }
        unless matches.length == 1
          raise RepresentationFidelity::ContractError, 'final-page crop lacks one actual native Image'
        end
        entity = matches.first[:entity]
        box = artifact[:source_box]
        dictionary = ItemRasterDisplay::DICTIONARY
        unless entity.typename.to_s == 'Image' &&
          ['ghostscript_transparent_page_crop', 'pdftocairo_transparent_page_crop'].include?(entity.get_attribute(dictionary, 'renderer', '')) &&
          entity.get_attribute(dictionary, 'raster_source_pdf_sha256', '') == context[:source_pdf_sha256] &&
          entity.get_attribute(dictionary, 'raster_page_number', nil) == context[:page] &&
          entity.get_attribute(dictionary, 'raster_source_box', nil) == box &&
          entity.get_attribute(dictionary, 'raster_visual_pixel_sha256', '') == artifact[:visual_pixel_sha256] &&
          box.is_a?(Array) && box.length == 4 && box.all? { |v| v.is_a?(Numeric) && v.to_f.finite? } &&
          box[0] < box[2] && box[1] < box[3] &&
          ItemRasterDisplay.source_box!(artifact, media_box, opts[:page_rotation] || 0) == box
          raise RepresentationFidelity::ContractError, 'final-page crop native/source binding differs'
        end
        { :source_span_id => sid, :resulting_entity_id => id, :source_box => box.dup,
          :page_rotation => opts[:page_rotation] || 0,
          :page_number => context[:page], :source_pdf_sha256 => context[:source_pdf_sha256],
          :bounds_svg => SourceImagePaintOrder.pdf_box_to_svg(box, page_box, viewbox, opts[:page_rotation] || 0) }
      end
    end

    # Qualify display changes against the exact source renderer paint program.
    # All actual geometry changes remain in DecorativeDisplay's independently
    # verified wrapper/image-placement boundary.
    def self.prepare_embedded_image_display_plans(page_group, records, document, media_box, opts)
      return { :qualified_plans => [], :unqualified => [] } if records.empty?
      unless document && document[:svg].is_a?(String) && !document[:svg].empty?
        # Owner ruling 2026-10-05: the pictures are already placed; without
        # the page drawing (for example when the free text helper cannot
        # run) they keep their plain placement instead of costing the page.
        return { :qualified_plans => [], :unqualified => records.map do |record|
          { :image_id => RepresentationFidelity.stable_entity_id(record[:image_entity]),
            :reason => 'embedded image source paint-order SVG is unavailable; ' \
                       'the picture keeps its plain placement' }
        end }
      end
      svg = document[:svg]
      page_box = opts[:svg_page_box] || media_box
      mapping = SvgPaintOrder.coordinate_mapping(svg, media_box,
        :svg_page_box => page_box, :scale => opts[:scale])
      viewbox = mapping[:viewbox]
      roots = ItemRasterDisplay.live_roots(page_group.entities).map do |root|
        entity = root[:entity]
        root.merge(:id => RepresentationFidelity.stable_entity_id(entity),
          :placement_indices => PlanarWhiteKnockout.source_indices_for(entity))
      end
      source_roots = roots.map do |root|
        { :id => root[:id], :source_span_id => root[:source_span_id],
          :placement_indices => root[:placement_indices] }
      end
      final_page_crops = embedded_image_final_page_crops(roots, media_box, page_box, viewbox, opts)
      plans, unqualified = [], []
      begin
        inventory = SourceImagePaintOrder::Inventory.new(svg)
      rescue SourceImagePaintOrder::Unproven => error
        return { :qualified_plans => [], :unqualified => records.map do |record|
          { :image_id => RepresentationFidelity.stable_entity_id(record[:image_entity]),
            :reason => error.message }
        end }
      end
      records.each do |record|
        asset, image = record[:asset], record[:image_entity]
        image_id = RepresentationFidelity.stable_entity_id(image)
        if File.extname(asset.file_path).downcase != '.png'
          unqualified << { :image_id => image_id, :reason => 'original image RGBA decoder is unavailable for this source encoding' }
          next
        end
        # A decoder/file/runtime failure propagates. It is neither source
        # impossibility nor permission to invent paint order.
        pixels = PngCropper.inspect_pixels!(asset.file_path, false)
        corners = Array(asset.corners_pts)
        unless corners.length == 4 && corners.all? { |p| p.is_a?(Array) && p.length == 2 && p.all? { |v| v.is_a?(Numeric) && v.to_f.finite? } }
          raise RepresentationFidelity::ContractError, 'embedded source image corner inventory is invalid'
        end
        # PNG rows start at image top-left; PDF image unit-square corners start
        # bottom-left. Reverse the vertical ordering without changing pixels.
        svg_corners = [3,2,1,0].map do |index|
          x,y = corners[index]
          SourceImagePaintOrder.pdf_point_to_svg(x, y, page_box, viewbox, opts[:page_rotation] || 0)
        end
        binding = pixels.merge(:id => image_id, :corners_svg => svg_corners,
          :parsed_pdf_sha256 => opts[:parsed_pdf_sha256], :page_number => opts[:page_number],
          :image_object_number => asset.obj_num, :placement_index => asset.placement_index,
          :ctm => asset.ctm, :corners_pts => corners,
          :svg_page_box => page_box, :svg_viewbox => viewbox,
          :page_rotation => opts[:page_rotation] || 0,
          :original_clip_proof => (asset.respond_to?(:original_clip_proof) ? asset.original_clip_proof : nil))
        begin
          proof = inventory.qualify(binding, source_roots, final_page_crops)
          later = proof[:later_roots].map do |source_root|
            root = roots.find { |candidate| candidate[:id] == source_root[:id] }
            raise RepresentationFidelity::ContractError, 'qualified source text root disappeared' unless root
            root.merge(:source_paint_ranks => source_root[:source_paint_ranks])
          end
          plans << record.merge(:source_proof => proof, :later_roots => later)
        rescue SourceImagePaintOrder::Unproven => error
          unqualified << { :image_id => image_id, :reason => error.message }
        end
      end
      { :qualified_plans => plans, :unqualified => unqualified,
        :source_svg_sha256 => inventory.svg_sha256,
        :svg_page_box => page_box.dup, :svg_viewbox => viewbox.dup }
    end

    # Native faces and solid text that the PDF painted under a picture can
    # still draw over a flat SketchUp Image. For a masked picture the
    # extractor kept a copy holding only the pixels the original page shows
    # from it (EmbeddedImageExtractor#build_opaque_displays!). Place that copy
    # just above the overlapping native geometry with the picture's own
    # affine placement, after re-checking its pixels, size and placement.
    # One failure never costs the page: the copy is erased and the picture is
    # listed in embedded_appearance_warnings. Only a copy that cannot be
    # erased stops the page. Design: Codex (a61e131), adapted.
    def self.apply_opaque_image_display!(entities, image, asset, stats)
      display = nil
      box = image.bounds
      tops = entities.to_a.select do |entity|
        next false if entity.equal?(image)
        other = entity.bounds
        other.valid? && other.min.x < box.max.x && other.max.x > box.min.x &&
          other.min.y < box.max.y && other.max.y > box.min.y
      end.map { |entity| entity.bounds.max.z.to_f }
      return if tops.empty?
      depth = tops.max + DecorativeDisplay::IMAGE_GAP - box.min.z.to_f
      return unless depth > 0.0

      proof = asset.opaque_display
      unless proof
        # Nothing was verified to draw on top, and native geometry overlaps
        # the picture: say so instead of leaving it silently covered.
        record_embedded_appearance_warning!(stats, asset, image, asset.appearance_warning.to_s)
        return
      end
      path = proof.fetch(:path)
      raise 'source image display pixels changed' unless Digest::SHA256.file(path).hexdigest == proof.fetch(:sha256)
      if proof[:source_image_sha256] &&
         image.get_attribute('BC_PDF_Importer', 'embedded_source_artifact_sha256', nil) != proof[:source_image_sha256]
        raise 'display pixels belong to a different placed picture'
      end

      display = entities.add_image(path, Geom::Point3d.new(0, 0, 0), 1.0, 1.0)
      raise 'native display image creation failed' unless display
      expected = Geom::Transformation.translation([0, 0, depth]) * image.transformation
      display.transformation = expected
      display.layer = image.layer
      unless EmbeddedImagePlacement.same_matrix?(display.transformation.to_a, expected.to_a) &&
          display.pixelwidth == asset.width && display.pixelheight == asset.height &&
          Digest::SHA256.file(path).hexdigest == proof[:sha256]
        raise 'native display image lost its source pixels or affine placement'
      end
      parent_id = RepresentationFidelity.stable_entity_id(image)
      display.set_attribute('BC_PDF_Importer', 'opaque_display_for_image', parent_id)
      display.set_attribute('BC_PDF_Importer', 'opaque_display_sha256', proof[:sha256])
      stats[:opaque_image_displays] ||= []
      stats[:opaque_image_displays] << { :page => asset.page_number, :source_image => parent_id,
        :display_image => RepresentationFidelity.stable_entity_id(display), :depth => depth,
        :sha256 => proof[:sha256], :verified_opaque_pixels => proof[:verified_opaque_pixels] }
    rescue StandardError => error
      if display && display.valid?
        begin
          display.erase!
        rescue StandardError
          nil
        end
        raise ImportRunControl::RollbackFailure, 'source display image cleanup failed' if display.valid?
      end
      record_embedded_appearance_warning!(stats, asset, image,
        "Could not display the source-verified opaque pixels: #{error.message}")
    end

    def self.record_embedded_appearance_warning!(stats, asset, image, reason)
      image_id = begin
        RepresentationFidelity.stable_entity_id(image)
      rescue StandardError
        nil
      end
      stats[:embedded_appearance_warnings] ||= []
      stats[:embedded_appearance_warnings] << { :page => asset.page_number, :object_number => asset.obj_num,
        :image_id => image_id, :reason => reason.empty? ? 'picture display was not verified' : reason }
    end

    def self.embedded_image_su_bbox(asset, media_box, scale, y_offset, page_rotation)
      corners = asset.respond_to?(:corners_pts) ? asset.corners_pts : nil
      return nil unless corners && corners.length >= 2

      s = scale.to_f
      s = 1.0 if s <= 0.0
      ox = media_box[0].to_f
      oy = media_box[1].to_f
      rot = PageTransform.normalize_rotation(page_rotation)
      pts = corners.map do |corner|
        if rot != 0
          x_pts, y_pts = PageTransform.transform_point(corner[0], corner[1], media_box, rot)
        else
          x_pts = corner[0].to_f - ox
          y_pts = corner[1].to_f - oy
        end
        [
          x_pts * (1.0 / 72.0) * s,
          y_pts * (1.0 / 72.0) * s + y_offset.to_f
        ]
      end
      xs = pts.map { |pt| pt[0] }
      ys = pts.map { |pt| pt[1] }
      [xs.min, ys.min, xs.max, ys.max]
    rescue StandardError => e
      Logger.warn('EmbeddedImages', "placement bbox failed: #{e.message}")
      nil
    end

    # ================================================================
    # RASTER FALLBACK — render scanned page as positioned image
    # ================================================================
    def self.raster_command_value(arguments, option)
      args = Array(arguments).map { |value| value.to_s }
      index = args.index(option.to_s)
      return nil unless index && index + 1 < args.length
      args[index + 1]
    end

    def self.distinct_page_box?(left, right)
      return false unless left.is_a?(Array) && right.is_a?(Array)
      return false unless left.length >= 4 && right.length >= 4
      4.times.any? do |index|
        (left[index].to_f - right[index].to_f).abs > 0.01
      end
    rescue StandardError
      false
    end

    def self.raster_display_dimensions(render_box, page_rotation)
      width = PageTransform.box_width(render_box).to_f
      height = PageTransform.box_height(render_box).to_f
      raise RepresentationFidelity::ContractError,
            'raster render box is empty' unless width > 0.0 && height > 0.0
      if [90, 270].include?(PageTransform.normalize_rotation(page_rotation))
        [height, width]
      else
        [width, height]
      end
    end

    def self.raster_placement_geometry(media_box, render_box, page_rotation,
                                       scale, y_offset)
      transformed = PageTransform.transform_bbox(
        render_box[0], render_box[1], render_box[2], render_box[3],
        media_box, page_rotation
      )
      factor = (1.0 / 72.0) * scale.to_f
      {
        :x => transformed[0].to_f * factor,
        :y => y_offset.to_f + (transformed[1].to_f * factor),
        :width => (transformed[2].to_f - transformed[0].to_f).abs * factor,
        :height => (transformed[3].to_f - transformed[1].to_f).abs * factor
      }
    rescue RepresentationFidelity::ContractError
      raise
    rescue StandardError => e
      raise RepresentationFidelity::ContractError,
            "raster placement geometry failed: #{e.message}"
    end

    def self.verify_raster_artifact!(png_path, page_num, media_box, render_box,
                                     page_rotation, arguments,
                                     source_pdf_path = nil,
                                     source_pdf_binding = nil)
      raise RepresentationFidelity::ContractError,
            'raster artifact file is missing' unless
        png_path && File.file?(png_path)
      header = File.open(png_path, 'rb') { |file| file.read(24) }
      signature = "\x89PNG\r\n\x1a\n".dup
      signature.force_encoding(Encoding::BINARY) if signature.respond_to?(:force_encoding)
      unless header && header.bytesize >= 24 && header[0, 8] == signature &&
             header[12, 4] == 'IHDR'
        raise RepresentationFidelity::ContractError,
              'raster artifact is not a PNG with an IHDR header'
      end
      pixel_width, pixel_height = header[16, 8].unpack('N2')
      unless pixel_width.to_i > 0 && pixel_height.to_i > 0
        raise RepresentationFidelity::ContractError,
              'raster PNG dimensions are empty'
      end

      requested_page = page_num.to_i
      first_page = raster_command_value(arguments, '-f').to_i
      last_page = raster_command_value(arguments, '-l').to_i
      unless requested_page > 0 && first_page == requested_page &&
             last_page == requested_page &&
             Array(arguments).map { |value| value.to_s }.include?('-singlefile')
        raise RepresentationFidelity::ContractError,
              'raster command is not bound to exactly the requested page'
      end

      source_binding = {}
      pixel_binding = {}
      if source_pdf_path
        source_path = File.expand_path(source_pdf_path.to_s)
        unless File.file?(source_path)
          raise RepresentationFidelity::ContractError,
                'raster source PDF is missing'
        end
        argv = Array(arguments).map { |value| value.to_s }
        command_source = argv.length >= 2 ? argv[-2] : nil
        unless command_source &&
               File.expand_path(command_source).downcase == source_path.downcase
          raise RepresentationFidelity::ContractError,
                'raster command source does not match the selected PDF'
        end
        binding_sha = nil
        if source_pdf_binding.is_a?(Hash)
          unless source_pdf_binding[:pre_render_verified] == true &&
                 source_pdf_binding[:post_render_verified] == true &&
                 File.expand_path(source_pdf_binding[:source_pdf_path].to_s).downcase ==
                   source_path.downcase
            raise RepresentationFidelity::ContractError,
                  'raster source lacks a complete pre/post render binding'
          end
          binding_sha = source_pdf_binding[:source_pdf_sha256].to_s.downcase
        else
          # Kept for isolated verifier callers; production render paths always
          # supply the pre/post command-window binding.
          binding_sha = Digest::SHA256.file(source_path).hexdigest
        end
        source_binding = {
          :source_pdf_path => source_path,
          :source_pdf_sha256 => binding_sha,
          :source_pdf_binding_verified => true
        }

        # Production render paths supply a command-window source binding.  At
        # that boundary, decode the exact PNG as pixels as well; a valid header
        # and self-authored attributes are not proof of visible raster content.
        if source_pdf_binding.is_a?(Hash)
          pixel_proof_started = Time.now
          inspected_pixels = PngCropper.inspect_pixels!(png_path, false)
          pixel_binding = {
            :visual_pixel_sha256 =>
              inspected_pixels[:visual_pixel_sha256].to_s.downcase,
            :visual_pixel_binding_verified => true,
            :pixel_proof_ms =>
              ((Time.now - pixel_proof_started) * 1000.0).round(3),
            :pixel_proof_temp_bytes =>
              inspected_pixels[:temp_bytes_written].to_i,
            :pixel_proof_decoder_backend =>
              inspected_pixels[:decoder_backend]
          }
        end
      end

      crop_expected = distinct_page_box?(render_box, media_box)
      crop_used = Array(arguments).map { |value| value.to_s.downcase }.include?('-cropbox')
      unless crop_expected == crop_used
        raise RepresentationFidelity::ContractError,
              'raster command box does not match the placement box'
      end

      display_width, display_height = raster_display_dimensions(
        render_box, page_rotation
      )
      expected_aspect = display_width / display_height
      pixel_aspect = pixel_width.to_f / pixel_height.to_f
      aspect_tolerance = [0.01, 2.0 / [pixel_width, pixel_height].min.to_f].max
      unless (pixel_aspect - expected_aspect).abs <= aspect_tolerance
        raise RepresentationFidelity::ContractError,
              "raster PNG aspect #{pixel_aspect} does not match page aspect #{expected_aspect}"
      end

      {
        :png_path => png_path.to_s,
        :content_sha256 => Digest::SHA256.file(png_path).hexdigest,
        :content_byte_size => File.size(png_path).to_i,
        :pixel_width => pixel_width.to_i,
        :pixel_height => pixel_height.to_i,
        :page_number => requested_page,
        :page_rotation => PageTransform.normalize_rotation(page_rotation),
        :render_box_used => crop_used ? :crop_box : :media_box,
        :render_box => render_box.map { |value| value.to_f },
        :png_signature_verified => true,
        :page_binding_verified => true,
        :box_binding_verified => true,
        :aspect_verified => true
      }.merge(source_binding).merge(pixel_binding)
    rescue RepresentationFidelity::ContractError
      raise
    rescue StandardError => e
      raise RepresentationFidelity::ContractError,
            "raster artifact verification failed: #{e.message}"
    end

    def self.verify_item_raster_artifact!(png_path, item, page_num,
                                          crop_geometry, arguments,
                                          source_pdf_path, crop_proof = nil,
                                          source_pdf_sha256 = nil)
      source_id = RepresentationFidelity.source_span_id(item)
      binding = RepresentationFidelity.proof_binding(source_id)
      unless binding[:page_number] == page_num.to_i
        raise RepresentationFidelity::ContractError,
              'item raster source identity belongs to a different page'
      end
      raise RepresentationFidelity::ContractError,
            'item raster artifact file is missing' unless
        png_path && File.file?(png_path)
      source_path = File.expand_path(source_pdf_path.to_s)
      unless File.file?(source_path)
        raise RepresentationFidelity::ContractError,
              'item raster source PDF is missing'
      end
      argv = Array(arguments).map { |value| value.to_s }
      ghostscript = ItemRasterPageRenderer.ghostscript_command?(argv)
      command_source = ghostscript ? argv[-1] : (argv.length >= 2 ? argv[-2] : nil)
      unless command_source &&
             File.expand_path(command_source).downcase == source_path.downcase
        raise RepresentationFidelity::ContractError,
              'item raster command source does not match the selected PDF'
      end
      header = File.open(png_path, 'rb') { |file| file.read(24) }
      signature = "\x89PNG\r\n\x1a\n".dup
      signature.force_encoding(Encoding::BINARY) if
        signature.respond_to?(:force_encoding)
      unless header && header.bytesize >= 24 && header[0, 8] == signature &&
             header[12, 4] == 'IHDR'
        raise RepresentationFidelity::ContractError,
              'item raster artifact is not a PNG with an IHDR header'
      end
      pixel_width, pixel_height = header[16, 8].unpack('N2')
      expected_crop = Array(crop_geometry[:pixel_crop]).map { |value| value.to_i }
      unless expected_crop.length == 4 && expected_crop[2] > 0 &&
             expected_crop[3] > 0
        raise RepresentationFidelity::ContractError,
              'item raster expected crop is invalid'
      end
      crop_options = ['-x', '-y', '-W', '-H']
      unless crop_options.none? { |option| argv.include?(option) }
        raise RepresentationFidelity::ContractError,
              'item raster page renderer must not launch once per crop'
      end
      requested_page = page_num.to_i
      args = Array(arguments).map { |value| value.to_s }
      if ghostscript
        ItemRasterPageRenderer.verify_command!(args, source_path, requested_page, crop_geometry[:dpi].to_i)
      elsif !(raster_command_value(args, '-f').to_i == requested_page &&
             raster_command_value(args, '-l').to_i == requested_page &&
             args.include?('-singlefile') && args.include?('-transp') &&
             !args.include?('-cropbox'))
        raise RepresentationFidelity::ContractError,
              'item raster command is not bound to exactly one MediaBox page'
      end
      unless ghostscript || raster_command_value(args, '-r').to_i == crop_geometry[:dpi].to_i
        raise RepresentationFidelity::ContractError,
              'item raster command DPI is not bound to crop geometry'
      end
      unless pixel_width.to_i == expected_crop[2] &&
             pixel_height.to_i == expected_crop[3]
        raise RepresentationFidelity::ContractError,
              'item raster PNG dimensions do not equal its source crop'
      end
      proof = crop_proof.is_a?(Hash) ? crop_proof : {}
      page_render_sha = proof[:page_render_content_sha256].to_s.downcase
      visual_pixel_sha = proof[:visual_pixel_sha256].to_s.downcase
      unless proof[:alpha_channel_verified] == true &&
             proof[:transparent_background_verified] == true &&
             proof[:visible_pixel_verified] == true &&
             proof[:page_render_once_verified] == true &&
             page_render_sha =~ /\A[0-9a-f]{64}\z/ &&
             visual_pixel_sha =~ /\A[0-9a-f]{64}\z/
        raise RepresentationFidelity::ContractError,
              'item raster crop lacks transparent one-page-render pixel proof'
      end
      exact_source_sha = source_pdf_sha256.to_s.downcase
      unless exact_source_sha =~ /\A[0-9a-f]{64}\z/
        raise RepresentationFidelity::ContractError,
              'item raster cached source PDF digest is missing'
      end
      content_sha = proof[:content_sha256].to_s.downcase
      unless content_sha =~ /\A[0-9a-f]{64}\z/
        content_sha = Digest::SHA256.file(png_path).hexdigest
      end
      artifact = {
        :png_path => png_path.to_s,
        :content_sha256 => content_sha,
        :content_byte_size => File.size(png_path).to_i,
        :source_span_id => source_id,
        :page_number => requested_page,
        :source_pdf_path => source_path,
        :source_pdf_sha256 => exact_source_sha,
        :source_pdf_binding_verified => true,
        :page_rotation => crop_geometry[:page_rotation].to_i,
        :source_box => Array(crop_geometry[:source_box]).map { |value| value.to_f },
        :requested_source_box => Array(crop_geometry[:requested_source_box]).map { |value| value.to_f },
        :page_pixel_size => Array(crop_geometry[:page_pixel_size]).map { |value| value.to_i },
        :raster_dpi => crop_geometry[:dpi].to_i,
        :display_box => Array(crop_geometry[:display_box]).map { |value| value.to_f },
        :pixel_crop => expected_crop,
        :pixel_width => pixel_width.to_i,
        :pixel_height => pixel_height.to_i,
        :png_signature_verified => true,
        :page_binding_verified => true,
        :source_crop_binding_verified => true,
        :aspect_verified => true,
        :alpha_channel_verified => true,
        :transparent_background_verified => true,
        :page_render_once_verified => true,
        :page_render_content_sha256 => page_render_sha,
        :visual_pixel_sha256 => visual_pixel_sha,
        :visual_pixel_binding_verified => true,
        :visible_pixel_verified => proof[:visible_pixel_verified] == true
      }
      if crop_geometry[:source_bounds_evidence]
        bounds = crop_geometry[:source_bounds_evidence]
        ItemRasterSourceBounds.validate!(bounds,
          :source_span_id => source_id, :page_number => requested_page,
          :source_pdf_sha256 => exact_source_sha,
          :source_text_sha256 => Digest::SHA256.hexdigest(item.text.to_s))
        artifact[:source_bounds_evidence] = bounds
        artifact[:source_crop_padding_points] = crop_geometry[:source_crop_padding_points]
        artifact[:source_ink_coverage_verified] =
          ItemRasterSourceBounds.value(bounds, :status) == ItemRasterSourceBounds::QUALIFIED
      end
      if crop_geometry[:media_box]
        ItemRasterDisplay.source_box!(artifact, crop_geometry[:media_box], artifact[:page_rotation])
      end
      artifact
    rescue RepresentationFidelity::ContractError
      raise
    rescue StandardError => e
      raise RepresentationFidelity::ContractError,
            "item raster artifact verification failed: #{e.message}"
    end

    def self.fetch_item_raster_page_cache!(opts, cache_key)
      raise ArgumentError, 'item raster options must be a Hash' unless
        opts.is_a?(Hash)
      cache = opts[:item_raster_page_cache]
      cache = {} unless cache.is_a?(Hash)
      opts[:item_raster_page_cache] = cache
      return cache[cache_key] if cache.key?(cache_key)
      # A rejected page render is as final as a good one for this import: the
      # same PDF bytes, page, DPI and renderer give the same rejection. Without
      # this, every later text item on the page ran Ghostscript over the whole
      # page again (1.3-1.8 s each, dozens of items on a sheet with
      # non-embedded fonts) only to be rejected for the same reason.
      failures = opts[:item_raster_page_failures]
      failures = {} unless failures.is_a?(Hash)
      opts[:item_raster_page_failures] = failures
      if failures.key?(cache_key)
        raise RepresentationFidelity::ContractError, failures[cache_key]
      end
      begin
        value = yield
      rescue RepresentationFidelity::ContractError => error
        failures[cache_key] = error.message.to_s
        raise
      end
      unless value.is_a?(Hash)
        raise RepresentationFidelity::ContractError,
              'item raster page cache producer returned no artifact'
      end
      cache[cache_key] = value
    end

    def self.initialize_item_raster_import_cache!(opts, import_text)
      raise ArgumentError, 'item raster options must be a Hash' unless
        opts.is_a?(Hash)
      unless import_text == true
        opts.delete(:item_raster_page_cache)
        opts.delete(:item_raster_page_failures)
        opts.delete(:item_raster_page_prefetch)
        opts.delete(:source_pdf_digest_cache)
        opts.delete(:item_raster_cache_persistent)
        opts.delete(:item_raster_source_bounds_cache)
        return opts
      end
      # Every finite text-representation ladder can legitimately terminate at
      # Raster. Own one cache for the entire import regardless of the requested
      # starting rung so a terminal fallback cannot render the same page twice.
      opts[:item_raster_page_cache] = {}
      opts[:item_raster_page_failures] = {}
      opts[:item_raster_page_prefetch] = {}
      opts[:item_raster_source_bounds_cache] = {}
      opts[:source_pdf_digest_cache] = {}
      opts[:item_raster_cache_persistent] = true
      opts
    end

    def self.cached_source_pdf_sha256!(opts, pdf_path)
      source_path = File.expand_path(pdf_path.to_s)
      raise RepresentationFidelity::ContractError,
            'item raster source PDF is missing' unless File.file?(source_path)
      identity = source_pdf_file_identity!(source_path)
      cache = opts[:source_pdf_digest_cache]
      cache = {} unless cache.is_a?(Hash)
      opts[:source_pdf_digest_cache] = cache
      key = source_path.downcase
      entry = cache[key]
      if entry.is_a?(Hash) && entry[:sha256].to_s =~ /\A[0-9a-f]{64}\z/
        unless entry[:file_identity] == identity
          raise RepresentationFidelity::ContractError,
                'source PDF identity changed after the import digest was frozen'
        end
        return entry[:sha256]
      end
      sha256 = import_file_sha256(opts, source_path)
      cache[key] = {
        :source_pdf_path => source_path,
        :file_identity => identity,
        :sha256 => sha256
      }
      sha256
    end


    def self.source_pdf_file_identity!(pdf_path)
      source_path = File.expand_path(pdf_path.to_s)
      stat = File.stat(source_path)
      {
        :path => source_path.downcase,
        :size => stat.size.to_i,
        :mtime => stat.mtime.to_f,
        :ctime => stat.ctime.to_f,
        :device => (stat.dev.to_i rescue 0),
        :inode => (stat.ino.to_i rescue 0)
      }
    rescue StandardError => e
      raise RepresentationFidelity::ContractError,
            "source PDF identity is unavailable: #{e.message}"
    end

    def self.begin_source_pdf_render_binding!(opts, pdf_path)
      source_path = File.expand_path(pdf_path.to_s)
      identity = source_pdf_file_identity!(source_path)
      cache = opts[:source_pdf_digest_cache]
      cache = {} unless cache.is_a?(Hash)
      opts[:source_pdf_digest_cache] = cache
      key = source_path.downcase
      entry = cache[key]
      if entry.is_a?(Hash) && entry[:sha256].to_s =~ /\A[0-9a-f]{64}\z/ &&
         entry[:file_identity] == identity
        # Warm cache: one content hash catches same-mtime/size rewrites.
        # Cold path below hashes once while freezing the cache — do not hash
        # twice for a file that cannot have changed between consecutive reads.
        actual_sha = Digest::SHA256.file(source_path).hexdigest
        unless actual_sha == entry[:sha256].to_s
          raise RepresentationFidelity::ContractError,
                'source PDF content changed before page rendering began'
        end
        frozen_sha = actual_sha
      else
        frozen_sha = cached_source_pdf_sha256!(opts, source_path)
        identity = source_pdf_file_identity!(source_path)
      end
      {
        :source_pdf_path => source_path,
        :source_pdf_sha256 => frozen_sha,
        :file_identity => identity,
        :pre_render_verified => true
      }
    end

    def self.verify_source_pdf_render_binding!(binding)
      unless binding.is_a?(Hash) && binding[:pre_render_verified] == true
        raise RepresentationFidelity::ContractError,
              'source PDF pre-render binding is missing'
      end
      source_path = File.expand_path(binding[:source_pdf_path].to_s)
      identity = source_pdf_file_identity!(source_path)
      # Same-mtime content swaps are in-scope (see contract tests). Always
      # re-hash at the post-render gate even when identity looks unchanged.
      sha256 = Digest::SHA256.file(source_path).hexdigest
      unless identity == binding[:file_identity] &&
             sha256 == binding[:source_pdf_sha256].to_s
        raise RepresentationFidelity::ContractError,
              'source PDF changed while the page renderer was running'
      end
      binding[:post_render_verified] = true
      true
    end

    def self.verify_cached_source_pdf_bindings!(opts)
      cache = opts.is_a?(Hash) ? opts[:source_pdf_digest_cache] : nil
      Array(cache && cache.values).each do |entry|
        unless entry.is_a?(Hash)
          raise RepresentationFidelity::ContractError,
                'source PDF digest cache contains an invalid entry'
        end
        path = File.expand_path(entry[:source_pdf_path].to_s)
        identity = source_pdf_file_identity!(path)
        unless identity == entry[:file_identity]
          raise RepresentationFidelity::ContractError,
                'source PDF changed before the SketchUp operation committed'
        end
        # Audit on: re-hash, because identity alone cannot prove content (a
        # same-size, same-time rewrite). Audit off: size and times are
        # trusted, and the whole PDF is not re-read for every page.
        next unless audit_mode?(opts)
        sha256 = Digest::SHA256.file(path).hexdigest
        unless sha256 == entry[:sha256].to_s
          raise RepresentationFidelity::ContractError,
                'source PDF changed before the SketchUp operation committed'
        end
      end
      true
    end

    def self.cleanup_item_raster_page_cache!(opts)
      return true unless opts.is_a?(Hash)
      cache = opts[:item_raster_page_cache]
      paths = []
      directories = []
      # A background page render still running (Esc, a failure, or no item
      # needed it) is stopped before its folder is deleted.
      prefetch = opts[:item_raster_page_prefetch]
      if prefetch.is_a?(Hash)
        prefetch.values.each do |job|
          stop_item_raster_page_prefetch!(job)
          directories << job[:owned_temp_dir] if job.is_a?(Hash)
        end
        prefetch.clear
      end
      Array(cache && cache.values).each do |entry|
        next unless entry.is_a?(Hash)
        paths.concat(Array(entry[:owned_temp_paths]))
        directories.concat(Array(entry[:owned_temp_directories]))
      end
      cleanup_owned_temp_artifacts!(paths, directories)
      cache.clear if cache.respond_to?(:clear)
      failures = opts[:item_raster_page_failures]
      failures.clear if failures.respond_to?(:clear)
      bounds_cache = opts[:item_raster_source_bounds_cache]
      bounds_cache.clear if bounds_cache.respond_to?(:clear)
      true
    end

    def self.cleanup_owned_temp_artifacts!(paths, directories = [])
      failures = []
      Array(paths).compact.uniq.each do |path|
        begin
          File.delete(path) if File.file?(path)
        rescue StandardError => e
          failures << "#{path}: #{e.message}"
        end
      end
      Array(directories).compact.uniq.sort_by { |path| -path.to_s.length }.each do |path|
        begin
          FileUtils.remove_entry(path) if File.directory?(path)
        rescue StandardError => e
          failures << "#{path}: #{e.message}"
        end
      end
      remaining = (Array(paths) + Array(directories)).compact.uniq.select do |path|
        File.exist?(path)
      end
      failures << "still present: #{remaining.join(', ')}" unless remaining.empty?
      unless failures.empty?
        raise RepresentationFidelity::ContractError,
              "owned temporary artifact cleanup failed: #{failures.join('; ')}"
      end
      true
    end

    # The time one item Raster page render may take, in the foreground or in
    # the background (counted from its start).
    ITEM_RASTER_PAGE_TIMEOUT_S = 180

    # One item Raster page render per (PDF bytes, page, DPI, rotation).
    def self.item_raster_page_identity(pdf_path, page_num, media_box,
                                       page_rotation, opts)
      page_width = PageTransform.effective_width(media_box, page_rotation)
      page_height = PageTransform.effective_height(media_box, page_rotation)
      dpi_plan = compute_effective_raster_dpi(opts, page_width, page_height)
      dpi = dpi_plan[:effective].to_i
      source_path = File.expand_path(pdf_path.to_s)
      source_sha = cached_source_pdf_sha256!(opts, source_path)
      key = [source_path.downcase, source_sha, page_num.to_i, dpi,
             PageTransform.normalize_rotation(page_rotation)].join('|')
      {
        :key => key, :dpi => dpi, :source_path => source_path,
        :source_sha => source_sha, :page_width => page_width,
        :page_height => page_height
      }
    end

    # Starts the page's one item Raster render in the background as soon as
    # the page knows some text items step down from 3D Text, so Ghostscript
    # runs while the importer records the 3D Text evidence. The ladder then
    # collects it (prepare_item_raster_page!) instead of starting it and
    # waiting. Same plan, argv, environment, source binding and checks as
    # the synchronous render. Never fails the import: on any problem nothing
    # is started and the ladder renders as before.
    def self.start_item_raster_page_prefetch!(pdf_path, page_num, media_box,
                                              page_rotation, opts)
      return nil unless opts.is_a?(Hash) &&
                        opts[:item_raster_cache_persistent] == true
      registry = opts[:item_raster_page_prefetch]
      return nil unless registry.is_a?(Hash)
      job = nil
      begin
        identity = item_raster_page_identity(
          pdf_path, page_num, media_box, page_rotation, opts
        )
        key = identity[:key]
        cache = opts[:item_raster_page_cache]
        failures = opts[:item_raster_page_failures]
        return nil if registry.key?(key) ||
                      (cache.is_a?(Hash) && cache.key?(key)) ||
                      (failures.is_a?(Hash) && failures.key?(key))
        job = { :key => key, :page_number => page_num.to_i }
        owned_temp_dir = SafeTemp.mktmpdir("bc_item_page_p#{page_num}_")
        job[:owned_temp_dir] = owned_temp_dir
        png_path = File.join(owned_temp_dir, 'page.png')
        job[:png_path] = png_path
        job[:raw_path] = File.join(owned_temp_dir, 'page.rgba')
        job[:plan] = ItemRasterPageRenderer.plan(
          DependencyResolver.find_ghostscript, identity[:source_path],
          page_num.to_i, identity[:dpi], png_path
        )
        job[:source_binding] = begin_source_pdf_render_binding!(
          opts, identity[:source_path]
        )
        job[:render] = ItemRasterPageRenderer::BackgroundRender.new(
          job[:plan][:arguments], job[:plan][:environment],
          owned_temp_dir, ITEM_RASTER_PAGE_TIMEOUT_S
        )
      rescue StandardError => e
        if job
          stop_item_raster_page_prefetch!(job)
          begin
            cleanup_owned_temp_artifacts!([], [job[:owned_temp_dir]].compact)
          rescue StandardError
            nil
          end
        end
        Logger.warn('Raster', "background item page render not started: #{e.message}")
        return nil
      end
      registry[key] = job
      Logger.info('Raster', "item page #{page_num} render started in the background")
      job
    end

    def self.take_item_raster_page_prefetch!(opts, key)
      registry = opts.is_a?(Hash) ? opts[:item_raster_page_prefetch] : nil
      return nil unless registry.is_a?(Hash)
      registry.delete(key)
    end

    def self.stop_item_raster_page_prefetch!(job)
      return true unless job.is_a?(Hash)
      render = job[:render]
      render.stop! if render && render.respond_to?(:stop!)
      true
    rescue StandardError => e
      Logger.warn('Raster', "background item page render could not be stopped: #{e.message}")
      false
    end

    # A page whose step-downs finished without Raster leaves its render
    # unused: stop it and delete its folder now instead of at import end.
    def self.discard_item_raster_page_prefetch!(opts, page_num)
      registry = opts.is_a?(Hash) ? opts[:item_raster_page_prefetch] : nil
      return true unless registry.is_a?(Hash)
      registry.keys.each do |key|
        job = registry[key]
        next unless job.is_a?(Hash) && job[:page_number] == page_num.to_i
        stop_item_raster_page_prefetch!(job)
        begin
          cleanup_owned_temp_artifacts!([], [job[:owned_temp_dir]].compact)
          registry.delete(key)
        rescue StandardError => e
          # Kept in the registry: the import's own cleanup tries again and
          # reports it there. An unused picture never fails the page.
          Logger.warn('Raster', "unused background item page render not removed yet: #{e.message}")
        end
      end
      true
    end

    # Waits for a background render, checking Esc between polls (an Esc
    # stops the child before ImportCancelled leaves this method).
    def self.wait_item_raster_page_prefetch!(job, opts)
      waited_started = Time.now
      tick = lambda do
        # Keeps the window answering during the wait even when no run
        # controller is attached (the heartbeat rate-limits itself).
        ImportRunControl.heartbeat!(:item_raster_page_render) if defined?(ImportRunControl)
        run_control_checkpoint!(
          opts, :item_raster_page_render, :page => job[:page_number]
        )
      end
      run = job[:render].wait!(tick)
      job[:wait_ms] = ((Time.now - waited_started) * 1000.0).round(3)
      unless run[:ok]
        Logger.warn('Raster.item_page.ghostscript',
                    "background render ended: exit #{run[:exitstatus].inspect}" \
                    "#{run[:timed_out] ? ' (timed out)' : ''}")
      end
      run
    end

    def self.prepare_item_raster_page!(pdf_path, page_num, media_box,
                                       page_rotation, opts)
      identity = item_raster_page_identity(
        pdf_path, page_num, media_box, page_rotation, opts
      )
      page_width = identity[:page_width]
      page_height = identity[:page_height]
      dpi = identity[:dpi]
      source_path = identity[:source_path]
      source_sha = identity[:source_sha]
      key = identity[:key]
      candidates = []
      raw_path = nil
      owned_temp_dir = nil
      fetch_item_raster_page_cache!(opts, key) do
        prefetched = take_item_raster_page_prefetch!(opts, key)
        if prefetched
          owned_temp_dir = prefetched[:owned_temp_dir]
          png_path = prefetched[:png_path]
          raw_path = prefetched[:raw_path]
          candidates = [png_path]
          plan = prefetched[:plan]
          args = plan[:arguments]
          source_binding = prefetched[:source_binding]
          run = wait_item_raster_page_prefetch!(prefetched, opts)
        else
          owned_temp_dir = SafeTemp.mktmpdir("bc_item_page_p#{page_num}_")
          png_path = File.join(owned_temp_dir, 'page.png')
          raw_path = File.join(owned_temp_dir, 'page.rgba')
          candidates = [png_path]
          plan = ItemRasterPageRenderer.plan(
            DependencyResolver.find_ghostscript, source_path, page_num.to_i, dpi, png_path
          )
          args = plan[:arguments]
          source_binding = begin_source_pdf_render_binding!(opts, source_path)
          run = CommandRunner.run(
            args, :timeout_s => ITEM_RASTER_PAGE_TIMEOUT_S,
            :context => 'Raster.item_page.ghostscript',
            :env => plan[:environment]
          )
        end
        verify_source_pdf_render_binding!(source_binding)
        substitutions = []
        ItemRasterPageRenderer.validate_result!(run, plan) do |requested, rendered|
          substitutions << { :page => page_num.to_i, :requested_font => requested,
                             :rendered_font => rendered }
        end
        actual_png = candidates.find { |candidate| File.file?(candidate) }
        raise RepresentationFidelity::ContractError,
              'transparent item Raster page PNG is missing' unless actual_png
        prepared = PngCropper.prepare_rgba!(actual_png, raw_path)
        expected_width = page_width.to_f * dpi.to_f / 72.0
        expected_height = page_height.to_f * dpi.to_f / 72.0
        unless (prepared[:pixel_width].to_f - expected_width).abs <= 2.0 &&
               (prepared[:pixel_height].to_f - expected_height).abs <= 2.0
          raise RepresentationFidelity::ContractError,
                'transparent item Raster page dimensions are misbound'
        end
        unless substitutions.empty?
          opts[:raster_font_substitutions] ||= []
          opts[:raster_font_substitutions].concat(substitutions)
          substitutions.each do |row|
            Logger.warn('Raster.item_page.ghostscript',
              "Page #{page_num}: rendered #{row[:requested_font]} with #{row[:rendered_font]}; letter shapes, bold and italic may differ.")
          end
        end
        prepared.merge(
          :page_number => page_num.to_i,
          :page_rotation => PageTransform.normalize_rotation(page_rotation),
          :dpi => dpi,
          :arguments => args,
          :render_engine => plan[:engine],
          :renderer => plan[:renderer],
          :render_executable_sha256 => plan[:executable_sha256],
          :render_environment => plan[:environment],
          :source_pdf_path => source_path,
          :source_pdf_sha256 => source_sha,
          :source_pdf_render_binding => source_binding,
          :source_pdf_binding_verified => true,
          :page_render_once_verified => true,
          :render_count => 1,
          :render_started_in_background => prefetched ? true : false,
          :render_wait_ms => prefetched ? prefetched[:wait_ms] : nil,
          :owned_temp_paths => (candidates + [raw_path]).uniq,
          :owned_temp_directories => [owned_temp_dir]
        )
      end
    rescue StandardError => original_error
      cleanup_paths = Array(defined?(candidates) && candidates)
      cleanup_paths << raw_path if defined?(raw_path) && raw_path
      begin
        cleanup_owned_temp_artifacts!(
          cleanup_paths, [defined?(owned_temp_dir) && owned_temp_dir].compact
        )
      rescue StandardError => cleanup_error
        # Esc during the background-render wait still stops the import; a
        # render folder that could not be removed is only logged then.
        if terminal_import_error?(original_error)
          Logger.warn('Raster', "item page render folder not removed after the stop: #{cleanup_error.message}")
          raise original_error
        end
        raise RepresentationFidelity::ContractError,
              "#{original_error.message}; #{cleanup_error.message}"
      end
      raise original_error
    end

    def self.compute_effective_raster_dpi(opts, page_w_pts, page_h_pts)
      requested = (opts[:raster_dpi] || 300).to_i
      requested = 300 if requested <= 0
      requested = [[requested, 150].max, 1200].min
      desired = requested

      page_w_in = page_w_pts.to_f / 72.0
      page_h_in = page_h_pts.to_f / 72.0
      page_area_in2 = page_w_in * page_h_in
      page_area_in2 = 1.0 if page_area_in2 <= 0.0 || !page_area_in2.finite?

      # Guardrail against giant raster allocations.
      pixel_budget = (opts[:raster_pixel_budget] || 120_000_000).to_i
      pixel_budget = [[pixel_budget, 25_000_000].max, 240_000_000].min
      cap_from_budget = Math.sqrt(pixel_budget.to_f / page_area_in2).floor
      cap_from_budget = [[cap_from_budget, 150].max, 1200].min

      effective = [desired, cap_from_budget].min
      effective = [[effective, 150].max, 1200].min

      {
        requested: requested,
        desired: desired,
        effective: effective,
        cap: cap_from_budget,
        pixel_budget: pixel_budget
      }
    rescue StandardError => e
      Logger.warn("Raster", "DPI planner failed: #{e.message}")
      { requested: 300, desired: 300, effective: 300, cap: 300, pixel_budget: 120_000_000 }
    end

    def self.import_item_as_raster(model, target_entities, pdf_path, page_num,
                                   item, media_box, opts, import_start,
                                   y_offset = 0.0, page_rotation = 0,
                                   source_bounds = nil)
      image = nil
      owned_crop_dir = nil
      standalone_cache = opts[:item_raster_cache_persistent] != true
      opts.delete(:item_raster_failure_evidence)
      source_id = RepresentationFidelity.source_span_id(item)
      page_render = prepare_item_raster_page!(
        pdf_path, page_num, media_box, page_rotation, opts
      )
      source_bounds ||= ItemRasterSourceBounds.base(item, media_box, media_box,
        page_rotation, page_num, page_render[:source_pdf_sha256],
        'source_svg_unavailable')
      crop = item_raster_crop_geometry(
        item, media_box, page_rotation, page_render[:dpi], 1.5,
        [page_render[:pixel_width], page_render[:pixel_height]], source_bounds
      )
      owned_crop_dir = SafeTemp.mktmpdir("bc_item_crop_p#{page_num}_")
      png_path = File.join(owned_crop_dir, 'crop.png')
      crop_proof = PngCropper.crop_rgba!(
        page_render, crop[:pixel_crop], png_path
      )
      artifact = verify_item_raster_artifact!(
        png_path, item, page_num, crop, page_render[:arguments], pdf_path,
        crop_proof, page_render[:source_pdf_sha256]
      )
      artifact[:render_engine] = page_render[:render_engine]
      artifact[:render_executable_sha256] = page_render[:render_executable_sha256]
      artifact[:render_environment] = page_render[:render_environment]
      scale = opts[:scale].to_f
      scale = 1.0 if scale <= 0.0
      factor = (1.0 / 72.0) * scale
      display_box = crop[:display_box]
      placement = {
        :x => display_box[0].to_f * factor,
        :y => y_offset.to_f + (display_box[1].to_f * factor),
        :width => crop[:display_width].to_f * factor,
        :height => crop[:display_height].to_f * factor
      }
      point = Geom::Point3d.new(placement[:x], placement[:y], 0.0)
      image = target_entities.add_image(
        png_path, point, placement[:width], placement[:height]
      )
      return false unless image
      begin
        layer = model.layers['PDF Import: Text Fallback'] ||
          model.layers.add('PDF Import: Text Fallback')
        image.layer = layer if layer
      rescue StandardError => e
        Logger.warn('Raster', "item image layer assignment failed: #{e.message}")
      end
      begin
        if image.respond_to?(:set_attribute)
          dictionary = 'BC_PDF_Importer'
          image.set_attribute(dictionary, 'source_claim_root', true)
          image.set_attribute(dictionary, 'source_span_id', source_id)
          image.set_attribute(dictionary, 'source_kind', 'text_span')
          # The words this picture shows, so they can be found and read.
          unless opts[:keep_id_names] == true ||
                 Svg3DTextRenderer.display_text(item).nil?
            image.set_attribute(
              dictionary, 'source_text',
              Svg3DTextRenderer.utf8_text(CairoGlyphSource.item_text(item))
            )
          end
          image.set_attribute(dictionary, 'representation', 'raster')
          image.set_attribute(
            dictionary, 'renderer', page_render[:renderer]
          )
          image.set_attribute(dictionary, 'raster_render_engine', page_render[:render_engine].to_s)
          image.set_attribute(dictionary, 'raster_render_executable_sha256', page_render[:render_executable_sha256])
          image.set_attribute(dictionary, 'raster_page_number', page_num.to_i)
          image.set_attribute(
            dictionary, 'raster_page_rotation',
            PageTransform.normalize_rotation(page_rotation)
          )
          image.set_attribute(dictionary, 'raster_source_box', artifact[:source_box])
          image.set_attribute(dictionary, 'raster_pixel_crop', artifact[:pixel_crop])
          image.set_attribute(dictionary, 'raster_pixel_width', artifact[:pixel_width])
          image.set_attribute(dictionary, 'raster_pixel_height', artifact[:pixel_height])
          image.set_attribute(
            dictionary, 'raster_content_sha256', artifact[:content_sha256]
          )
          image.set_attribute(
            dictionary, 'raster_visual_pixel_sha256',
            artifact[:visual_pixel_sha256]
          )
          image.set_attribute(
            dictionary, 'raster_source_pdf_sha256',
            artifact[:source_pdf_sha256]
          )
          image.set_attribute(
            dictionary, 'raster_content_bytes', artifact[:content_byte_size]
          )
          image.set_attribute(
            dictionary, 'raster_alpha_verified',
            artifact[:alpha_channel_verified]
          )
          image.set_attribute(
            dictionary, 'raster_transparent_background_verified',
            artifact[:transparent_background_verified]
          )
          image.set_attribute(
            dictionary, 'raster_visible_pixel_verified',
            artifact[:visible_pixel_verified]
          )
          image.set_attribute(
            dictionary, 'raster_page_render_once_verified',
            artifact[:page_render_once_verified]
          )
          image.set_attribute(
            dictionary, 'raster_page_render_sha256',
            artifact[:page_render_content_sha256]
          )
        end
      rescue StandardError => e
        Logger.warn('Raster', "item image evidence attributes unavailable: #{e.message}")
      end
      delivery = {
        :entity => image,
        :artifact_evidence => artifact,
        :placement => placement,
        :command => page_render[:arguments]
      }
      cleanup_owned_temp_artifacts!([png_path], [owned_crop_dir])
      owned_crop_dir = nil
      png_path = nil
      delivery
    rescue ImportRunControl::ImportCancelled
      raise
    rescue StandardError => e
      Logger.warn('Raster', "Item raster failed: #{e.message}")
      opts[:item_raster_failure_evidence] = {
        :source_span_id => source_id, :page_number => page_num.to_i,
        :source_pdf_path => File.expand_path(pdf_path.to_s),
        :error_class => e.class.name.to_s, :error => e.message.to_s
      }
      image ? {
        :failure => true,
        :error => e.message.to_s,
        :owned_entities => [image]
      } : false
    ensure
      cleanup_owned_temp_artifacts!(
        [defined?(png_path) && png_path].compact,
        [defined?(owned_crop_dir) && owned_crop_dir].compact
      )
      cleanup_item_raster_page_cache!(opts) if standalone_cache
    end

    def self.import_page_as_raster(model, pdf_path, page_num, media_box, opts,
                                   import_start, y_offset = 0.0,
                                   render_box = nil, page_rotation = 0,
                                   target_entities = nil, z_offset = 0.0)
      raster_started = Time.now
      performance = {
        :render_ms => 0.0, :verify_ms => 0.0, :add_image_ms => 0.0,
        :cleanup_ms => 0.0, :total_ms => 0.0, :png_temp_bytes => 0,
        :pixel_proof_ms => 0.0, :pixel_proof_temp_bytes => 0
      }
      img = nil
      exe = safe_find_pdftocairo
      return false unless exe

      # Render/placement box (usually CropBox when available, else MediaBox).
      render_box = media_box unless render_box.is_a?(Array) && render_box.length >= 4
      page_w_pts = (render_box[2] - render_box[0]).abs
      page_h_pts = (render_box[3] - render_box[1]).abs
      page_w_pts = 612.0 if page_w_pts < 1
      page_h_pts = 792.0 if page_h_pts < 1
      dpi_plan = compute_effective_raster_dpi(opts, page_w_pts, page_h_pts)
      dpi = dpi_plan[:effective]

      use_cropbox = distinct_page_box?(render_box, media_box)

      # Render page to PNG
      owned_page_dir = SafeTemp.mktmpdir("bc_page_raster_p#{page_num}_")
      png_path = File.join(owned_page_dir, 'page.png')
      candidates = [png_path,
       png_path.sub(/\.png$/, "-#{page_num}.png"),
       png_path.sub(/\.png$/, "-01.png"),
       png_path.sub(/\.png$/, "-1.png")
      ]
      variants = []
      variants << { :cropbox => true, :render_box => render_box } if use_cropbox
      variants << { :cropbox => false, :render_box => media_box }
      actual_png = nil
      actual_box = nil
      artifact_evidence = nil
      successful_args = nil

      variants.each_with_index do |variant, variant_index|
        candidates.each do |candidate|
          begin
            File.delete(candidate) if File.exist?(candidate)
          rescue StandardError
            # verification below rejects a stale/missing artifact
          end
        end
        args = [exe, '-png', '-singlefile', '-r', dpi.to_s]
        args << '-cropbox' if variant[:cropbox]
        args += [
          '-f', page_num.to_s, '-l', page_num.to_s,
          pdf_path, png_path.sub(/\.png$/, '')
        ]
        source_binding = begin_source_pdf_render_binding!(opts, pdf_path)
        render_started = Time.now
        run = CommandRunner.run(
          args,
          timeout_s: 180,
          context: "Raster.pdftocairo"
        )
        verify_source_pdf_render_binding!(source_binding)
        performance[:render_ms] += (Time.now - render_started) * 1000.0
        validation = PopplerResultValidator.validate(
          run,
          :executable => exe,
          :argv => args,
          :context => 'Raster.pdftocairo',
          :page => page_num,
          :attempt => variant_index + 1,
          :representation => :page_raster,
          :artifacts => candidates,
          :artifact_policy => :any_nonempty
        )
        PopplerResultValidator.log_rejection(
          validation, 'Raster'
        ) unless validation[:ok]
        attempt_ok = validation[:ok] && !run[:timed_out]
        unless attempt_ok
          candidates.each do |path|
            begin
              File.delete(path) if File.exist?(path)
            rescue StandardError => e
              Logger.warn('Raster', "cleanup rejected PNG failed: #{e.message}")
            end
          end
        end
        break if run[:timed_out]
        next unless attempt_ok
        candidate = candidates.find { |path| File.file?(path) }
        next unless candidate
        begin
          verify_started = Time.now
          proof = verify_raster_artifact!(
            candidate, page_num, media_box, variant[:render_box],
            page_rotation, args, pdf_path, source_binding
          )
          performance[:verify_ms] += (Time.now - verify_started) * 1000.0
          actual_png = candidate
          actual_box = variant[:render_box]
          artifact_evidence = proof
          successful_args = args
          break
        rescue RepresentationFidelity::ContractError => e
          Logger.warn('Raster', "artifact rejected: #{e.message}")
          candidates.each do |path|
            begin
              File.delete(path) if File.exist?(path)
            rescue StandardError => cleanup_error
              Logger.warn(
                'Raster',
                "cleanup invalid PNG failed: #{cleanup_error.message}"
              )
            end
          end
        end
      end
      return false unless actual_png && artifact_evidence && actual_box
      performance[:png_temp_bytes] = File.size(actual_png).to_i
      performance[:pixel_proof_ms] =
        artifact_evidence[:pixel_proof_ms].to_f
      performance[:pixel_proof_temp_bytes] =
        artifact_evidence[:pixel_proof_temp_bytes].to_i

      scale = opts[:scale] || 1.0
      placement = raster_placement_geometry(
        media_box, actual_box, page_rotation, scale, y_offset
      )
       pt = Geom::Point3d.new(
         placement[:x], placement[:y], z_offset.to_f
       )
       begin
         entities = target_entities || model.active_entities
         add_image_started = Time.now
         img = entities.add_image(
          actual_png, pt, placement[:width], placement[:height]
        )
        performance[:add_image_ms] +=
          (Time.now - add_image_started) * 1000.0
        return false unless img
        layer = model.layers['PDF Import'] || model.layers.add('PDF Import')
        begin
          img.layer = layer if layer
        rescue StandardError => e
          Logger.warn("Raster", "Image layer assignment failed: #{e.message}")
        end
        begin
          if img.respond_to?(:set_attribute)
            dictionary = 'BC_PDF_Importer'
            # A terminal page raster is the root of its own source claim, like
            # an item raster. Inside a resumable "PDF Page N" group it is no
            # longer top-level, and the compact host-evidence snapshot keeps a
            # nested row only for claim roots, so without this flag the page
            # raster vanishes from the manifest and the batch harness fails
            # with "identities are absent from manifest".
            img.set_attribute(dictionary, 'source_claim_root', true)
            img.set_attribute(dictionary, 'source_kind', 'page_raster')
            img.set_attribute(dictionary, 'representation', 'raster')
            img.set_attribute(dictionary, 'raster_page_number', page_num.to_i)
            img.set_attribute(dictionary, 'raster_page_rotation',
                              PageTransform.normalize_rotation(page_rotation))
            img.set_attribute(dictionary, 'raster_render_box',
                              artifact_evidence[:render_box])
            img.set_attribute(dictionary, 'raster_pixel_width',
                              artifact_evidence[:pixel_width])
            img.set_attribute(dictionary, 'raster_pixel_height',
                              artifact_evidence[:pixel_height])
            img.set_attribute(dictionary, 'raster_content_sha256',
                              artifact_evidence[:content_sha256])
            img.set_attribute(dictionary, 'raster_visual_pixel_sha256',
                              artifact_evidence[:visual_pixel_sha256])
            img.set_attribute(dictionary, 'raster_content_bytes',
                              artifact_evidence[:content_byte_size])
            img.set_attribute(dictionary, 'raster_source_pdf_sha256',
                              artifact_evidence[:source_pdf_sha256])
          end
        rescue StandardError => e
          Logger.warn('Raster', "image evidence attributes unavailable: #{e.message}")
        end
        box_msg = artifact_evidence[:render_box_used] == :crop_box ?
          'cropbox' : 'mediabox'
        req = dpi_plan[:requested]
        cap = dpi_plan[:cap]
        sharpened = dpi > req
        status_suffix = sharpened ? " (enhanced)" : ""
        Sketchup.status_text = "PDF Import — Page #{page_num} — Raster image placed at #{dpi} DPI#{status_suffix} [#{(Time.now - import_start).round(1)}s]"
        Logger.info(
          "Raster",
          "Page #{page_num}: placed verified #{box_msg} raster " \
          "#{placement[:width].round(3)}x#{placement[:height].round(3)} in at " \
          "(#{pt.x.round(3)},#{pt.y.round(3)}), rotation=#{artifact_evidence[:page_rotation]}, " \
          "pixels=#{artifact_evidence[:pixel_width]}x#{artifact_evidence[:pixel_height]}, " \
          "dpi req=#{req}, eff=#{dpi}, cap=#{cap}, budget=#{dpi_plan[:pixel_budget]}"
        )
        delivery = {
          :entity => img,
          :artifact_evidence => artifact_evidence,
          :placement => placement,
          :command => successful_args,
          :performance => performance
        }
        cleanup_started = Time.now
        cleanup_owned_temp_artifacts!(candidates, [owned_page_dir])
        performance[:cleanup_ms] +=
          (Time.now - cleanup_started) * 1000.0
        performance[:total_ms] = (Time.now - raster_started) * 1000.0
        performance.keys.each do |key|
          performance[key] = performance[key].round(3) if
            performance[key].is_a?(Float)
        end
        owned_page_dir = nil
        candidates = []
        delivery
      rescue StandardError => e
        Logger.warn("Raster", "add_image failed: #{e.message}")
        img ? {
          :failure => true,
          :error => e.message.to_s,
          :owned_entities => [img]
        } : false
      end
    rescue StandardError => e
      Logger.warn("Raster", "Failed: #{e.message}")
      img ? {
        :failure => true,
        :error => e.message.to_s,
        :owned_entities => [img]
      } : false
    ensure
      if defined?(candidates) && candidates
        cleanup_owned_temp_artifacts!(
          candidates,
          [defined?(owned_page_dir) && owned_page_dir].compact
        )
      end
    end

    # ================================================================
    # OPEN-TIME GATE — refuse malformed/unsupported PDFs cleanly
    # ================================================================
    # Mirrors the Python hosts' shared safe_open contract. Runs before
    # the import dialog / pipeline so a bad file shows one actionable
    # message (no Ruby traceback), logs a warning, and records the
    # structured reason in import_report.json.
    #
    # Returns the failure result Hash when the import should be aborted,
    # or nil when the file passed the gate. Pass show_ui: false for batch
    # imports so the per-file refusal is logged/recorded without stacking
    # message boxes (the batch summary reports the totals instead).
    def self.handle_open_gate(path, opts = {}, show_ui: true)
      result = PdfOpenGate.inspect_path(path)
      return nil if result[:ok]

      reason = result[:reason]
      message = result[:message]

      # Round 18: gate runs first at entry points; salvage may OVERRIDE a
      # refusal when poppler can normalize the file (empty-password encryption,
      # damaged xref — files every viewer opens). Salvage is memoized, so
      # run_pipeline's later prepare_if_needed reuses this result.
      # R21-18 / QQ-3: denylist skips salvage for not_a_pdf + file_missing
      # (file_missing cannot be memo-keyed; every retry would spawn doomed
      # pdftocairo). Prefer extending this denylist over flipping to an
      # allowlist — an allowlist would silently exclude future salvageable
      # reasons. Escape hatch: add/remove a reason here intentionally when a
      # new gate code should/shouldn't attempt salvage; keep file_missing and
      # not_a_pdf skipped (safety, not a product freeze).
      if reason.to_s != 'not_a_pdf' && reason.to_s != 'file_missing'
        begin
          _sp, note = PdfSalvage.prepare_if_needed(path)
          if note
            Logger.info("OpenGate", "gate '#{reason}' overridden: #{note}")
            return nil
          end
        rescue PdfSalvage::SalvageError => e
          message = e.message
        rescue StandardError => e
          Logger.warn("OpenGate", "salvage attempt failed: #{e.message}")
        end
      end

      Logger.reset if Logger.log_path.nil?
      Logger.warn("OpenGate",
        "Refusing #{path ? File.basename(path.to_s) : 'file'}: #{reason} — #{message}")
      record_open_failure_report(path, opts, reason, message)
      Logger.flush_log
      if show_ui && defined?(UI) && UI.respond_to?(:messagebox)
        UI.messagebox(message)
      end
      result
    rescue StandardError => e
      # Fail closed (Python-host parity): never admit the file because the
      # gate wrapper crashed. Record a visible refusal instead.
      Logger.warn("OpenGate", "gate check failed: #{e.message}")
      reason = 'unreadable'
      message = PdfOpenGate.message_for(reason)
      begin
        record_open_failure_report(path, opts, reason, message)
        Logger.flush_log
      rescue StandardError
        # best-effort diagnostics only
      end
      if show_ui && defined?(UI) && UI.respond_to?(:messagebox)
        UI.messagebox(message)
      end
      { ok: false, reason: reason, message: message }
    end

    def self.write_source_provenance_sidecar(pdf_path, opts, stats, output_dir = nil)
      objects = Array(stats[:source_provenance_objects])
      return nil if objects.empty?

      session_id = (stats[:import_session_id] || SourceProvenance.new_import_session_id).to_s
      sidecar_path = SourceProvenance.default_sidecar_path(pdf_path, output_dir)
      SourceProvenance.write_sidecar(
        output_path: sidecar_path,
        import_session_id: session_id,
        pdf_path: pdf_path,
        objects: objects,
        version: BlueCollarSystems::PDFVectorImporter::VERSION,
        page_count: stats[:pages]
      )
    rescue StandardError => e
      Logger.warn('Pipeline', "source_provenance sidecar failed: #{e.message}")
      nil
    end

    def self.record_open_failure_report(path, opts, reason, message)
      report = QAReport.build_open_failure(path, opts, reason, message)
      QAReport.write_json(report, QAReport.default_output_path(path))
    rescue StandardError => e
      Logger.warn("OpenGate", "open-failure report write failed: #{e.message}")
      nil
    end

    # ================================================================
    # PUBLIC ENTRY POINTS
    # ================================================================
    def self.import_pdf
      model = Sketchup.active_model
      return UI.messagebox("No active model.") unless model
      path = UI.openpanel("Select PDF File", "", "PDF Files|*.pdf||")
      return unless path && File.exist?(path)
      import_pdf_path(model, path)
    end

    # One import of one chosen file, shared by Extensions > Import PDF...,
    # File > Import PDF Vectors... and SketchUp's own File > Import: the
    # open check, the options dialog, the import, then one status-bar line
    # or one "PDF import failed" box with the reason. Returns :success
    # (also when every page arrived and only some text was listed as not
    # delivered), :incomplete (some pages failed and were skipped; the
    # rest are in the model and the status line names the skipped pages),
    # :cancelled or :failed. Every outcome has already told the user what
    # happened.
    def self.import_pdf_path(model, path)
      return :cancelled if handle_open_gate(path)
      opts = ImportDialog.show(path)
      return :cancelled unless opts
      stats = run_resumable_pipeline(model, path, opts)
      unless stats
        UI.messagebox("No vector content found in PDF.")
        return :failed
      end
      # No blocking every-import modal (owner rule). Concise result on
      # the status bar; full summary in import_report.json + Import Health.
      outcome = import_result_status(stats)
      if outcome == 'cancelled'
        ReportDialog.announce_cancelled(stats)
        return :cancelled
      end
      ReportDialog.announce(stats)
      return :success if outcome == 'success'
      # Pages kept with text listed as not delivered are an import, not a
      # failure; the list is in Import Health.
      return :success if pages_kept_with_step_downs?(stats)
      outcome == 'incomplete' ? :incomplete : :failed
    rescue ImportRunControl::ImportCancelled
      :cancelled
    rescue StandardError => e
      safe_abort_operation(model, "Import") unless e.is_a?(ImportRunControl::RollbackFailure)
      Logger.error("Import", "Import failed", e)
      log_hint = Logger.log_path ? "\n\nDetails saved to:\n#{Logger.log_path}" : ""
      UI.messagebox("PDF import failed:\n#{e.message}#{log_hint}")
      :failed
    end

    # True once SketchUp's File > Import lists this importer.
    def self.importer_registered?
      @importer_registered == true
    end

    def self.import_pdf_safe
      model = Sketchup.active_model
      return UI.messagebox("No active model.") unless model
      path = UI.openpanel("Select PDF File (Safe Mode)", "", "PDF Files|*.pdf||")
      return unless path && File.exist?(path)
      return if handle_open_gate(path)

      begin
        # BCS-ARCH-001: safe mode uses explicit Vector extraction
        # (no raster fallback) — the most predictable pure-vector path.
        mode = ImportDialog::MODES['Vector'] || {}
        sym_attrs = {}
        mode.each { |k, v| sym_attrs[k.to_sym] = v }
        opts = ImportDialog.send(:build_opts, sym_attrs.merge(pages: 'All'))
        stats = run_pipeline(model, path, opts)
        unless stats
          UI.messagebox("No vector content found in PDF.")
        end
      rescue StandardError => e
        safe_abort_operation(model, "ImportSafe") unless e.is_a?(ImportRunControl::RollbackFailure)
        Logger.error("ImportSafe", "Safe mode import failed", e)
        log_hint = Logger.log_path ? "\n\nDetails saved to:\n#{Logger.log_path}" : ""
        UI.messagebox("PDF import failed:\n#{e.message}#{log_hint}")
      end
    end

    def self.batch_import
      model = Sketchup.active_model
      return UI.messagebox("No active model.") unless model
      # UI.select_directory is not available in SketchUp Make (free) editions.
      # Fall back to an inputbox for the folder path.
      folder = if UI.respond_to?(:select_directory)
                 UI.select_directory(title: "Select Folder of PDFs")
               else
                 result = UI.inputbox(["Folder path:"], [""], "Select Folder of PDFs")
                 result ? result[0] : nil
               end
      return unless folder && File.directory?(folder)
      pdfs = (Dir.glob(File.join(folder, "*.pdf")) + Dir.glob(File.join(folder, "*.PDF"))).uniq
      return UI.messagebox("No PDF files found.") if pdfs.empty?
      # A saved Audit = Yes applies to the batch too, so the question says so.
      audit_note = ImportDialog.audit_requested?({}) ? "\n\n#{ImportDialog::AUDIT_ON_BATCH_NOTE}" : ''
      return unless UI.messagebox(
        "Import #{pdfs.length} PDF(s): all pages, 3D Text, scale 1.0 (Auto)?#{audit_note}",
        MB_YESNO
      ) == IDYES
      # The very-large-PDF question is asked once, for the whole folder,
      # before anything is built. Yes imports them; No skips them and the
      # rest still import. No file asks again mid-batch.
      large = batch_large_pdfs(pdfs)
      import_large = large.empty? || batch_confirm_large_pdfs(large)
      ok = 0; fail_c = 0; cancel_c = 0; skip_c = 0
      stop_reason = nil
      # BCS-ARCH-001: batch import uses Auto mode — per-page strategy selection.
      mode_raw = ImportDialog::MODES['Auto']
      sym_attrs = {}
      mode_raw.each { |k, v| sym_attrs[k.to_sym] = v }
      pdfs.sort.each_with_index do |pdf, idx|
        Sketchup.status_text = "Batch: #{idx+1}/#{pdfs.length} #{File.basename(pdf)}"
        if large.include?(pdf) && !import_large
          skip_c += 1
          next
        end
        begin
          opts = ImportDialog.send(:build_opts, sym_attrs.merge(pages: 'All'))
          opts[:large_pdf_confirmed] = true if large.include?(pdf)
          # Refuse bad PDFs quietly here; the summary box reports the count.
          if handle_open_gate(pdf, opts, show_ui: false)
            fail_c += 1
            next
          end
          stats = run_pipeline(model, pdf, opts)
          outcome = import_result_status(stats)
          if outcome == 'success'
            ok += 1
          elsif outcome == 'cancelled'
            cancel_c += 1
            stop_reason = 'Import cancelled; remaining PDFs were not started.'
            break
          elsif pages_kept_with_step_downs?(stats)
            # Every page arrived; some text is listed in Import Health.
            ok += 1
          else
            fail_c += 1
          end
        rescue ImportRunControl::ImportCancelled
          cancel_c += 1
          stop_reason = 'Import cancelled; remaining PDFs were not started.'
          break
        rescue ImportRunControl::RollbackFailure => e
          # SketchUp could not confirm the undo: the model may be changed,
          # so nothing more is imported on top of it.
          fail_c += 1
          Logger.error('Batch', File.basename(pdf), e)
          stop_reason = e.message
          break
        rescue ImportRunControl::ResumeMismatch => e
          # This file's earlier import record does not match the model; the
          # file is counted as failed and the batch moves on.
          fail_c += 1
          Logger.error('Batch', File.basename(pdf), e)
        rescue StandardError => e
          fail_c += 1; Logger.error("Batch", File.basename(pdf), e)
        end
      end
      summary = "Batch: #{ok} imported, #{fail_c} failed, " \
                "#{cancel_c} cancelled, #{skip_c} skipped, #{pdfs.length} total."
      summary += " Stopped: #{stop_reason}" if stop_reason
      UI.messagebox(summary)
    end

    def self.batch_large_pdfs(pdfs)
      pdfs.select do |pdf|
        size = begin
          File.size(pdf)
        rescue StandardError
          0
        end
        size.to_i > BatchHostPolicy::LARGE_PDF_BYTES
      end
    end

    # One question for every very large file in the folder. True imports
    # them, false skips them.
    def self.batch_confirm_large_pdfs(large)
      names = large.map { |pdf| File.basename(pdf) }
      shown = names.first(5).join(', ')
      shown += ", and #{names.length - 5} more" if names.length > 5
      limit_mb = (BatchHostPolicy::LARGE_PDF_BYTES / (1024.0 * 1024.0)).round
      largest = large.map { |pdf| File.size(pdf) rescue 0 }.max.to_i
      choice = BatchHostPolicy.confirm_large_pdf!(largest) do
        UI.messagebox(
          "#{names.length} PDF(s) in this folder are very large (over " \
          "#{limit_mb} MB): #{shown}. They may take a long time and use a lot " \
          "of memory.\n\nImport them too? Yes imports them; No skips them " \
          'and the rest still import.',
          MB_YESNO
        )
      end
      choice == true || (defined?(IDYES) && choice == IDYES)
    end

    def self.scale_by_reference; ScaleTool.activate; end
    def self.quick_scale; ScaleTool.quick_scale; end

    def self.extrude_selected_faces
      model = Sketchup.active_model
      return UI.messagebox('Please open a SketchUp model first.') unless model
      if model.selection.empty?
        UI.messagebox('Close any open group or component, then select isolated closed profiles, plates, or whole instances.')
        return
      end
      values = UI.inputbox(['Depth upward (+Z; bare numbers mean inches):'], ['0.125"'], 'Extrude Selected Planar Faces')
      return unless values
      depth = SelectedFaceExtruder.parse_depth(values[0])
      outcome = SelectedFaceExtruder.run(model, depth)
      labels = {
        :source_stroke_paint => 'PDF stroke paint', :source_text => 'PDF text',
        :hidden => 'hidden objects', :locked => 'locked objects',
        :non_horizontal_face => 'nonhorizontal faces', :unsupported_entity => 'other objects'
      }
      skipped = outcome[:skipped].select { |_kind,count| count > 0 }.map do |kind,count|
        "#{count} #{labels[kind] || kind.to_s.tr('_',' ')}"
      end
      note = skipped.empty? ? '' : "\nSkipped: #{skipped.join(', ')}."
      if outcome[:status] == :completed
        UI.messagebox("Extruded #{outcome[:faces_extruded]} closed profile(s) upward by #{values[0].to_s.strip}.#{note}")
      else
        UI.messagebox("No eligible planar profiles were selected.#{note}\nSelect isolated horizontal closed faces; connected geometry needs a separate edit.")
      end
      outcome
    rescue SelectedFaceExtruder::RollbackFailure => error
      Logger.error('Manual extrusion', error.message, error)
      UI.messagebox("Extrusion failed: #{error.primary_error.message.to_s[0,500]}\n\n" \
        "SketchUp could not confirm rollback: #{error.rollback_error.to_s[0,300]}.\n" \
        'Partial model changes may remain. Inspect the model before continuing.')
      nil
    rescue StandardError => error
      Logger.error('Manual extrusion', error.message, error)
      UI.messagebox("Extrusion did not finish: #{error.message.to_s[0,1000]}")
      nil
    end

    def self.cleanup_selected
      operation_open = false
      model = Sketchup.active_model; return unless model
      groups = model.selection.grep(Sketchup::Group)
      return UI.messagebox("Select groups to clean.") if groups.empty?
      model.start_operation("Cleanup", true)
      operation_open = true
      total = {}
      groups.each { |g| GeometryCleanup.cleanup(g.entities).each { |k,v| total[k]=(total[k]||0)+v } }
      model.commit_operation
      operation_open = false
      UI.messagebox("Cleanup:\n"+total.select{|_,v|v>0}.map{|k,v|"  #{v} #{k}"}.join("\n"))
    rescue StandardError => error
      rollback_failure = nil
      begin
        operation_open = abort_open_operation!(model, operation_open, 'Cleanup')
      rescue ImportRunControl::RollbackFailure => failure
        rollback_failure = failure
      end
      Logger.error('Cleanup', error.message, error)
      message = "Cleanup failed: #{error.message}"
      if rollback_failure
        Logger.error('Cleanup', rollback_failure.message, rollback_failure)
        message += "\nSketchUp could not confirm rollback. Model geometry may " \
                   'have changed; inspect the model before continuing.'
      end
      UI.messagebox(message)
      nil
    end

    # What an import built, page by page (or for the selected groups):
    # edges, faces, groups, components, pictures and labels.
    def self.feature_inventory
      model = Sketchup.active_model; return unless model
      picked = model.selection.to_a.select do |entity|
        entity.respond_to?(:typename) && entity.typename == 'Group'
      end
      targets = picked.empty? ? pdf_page_entities(model) : picked
      if targets.empty?
        return UI.messagebox('No imported PDF pages found. Import a PDF, ' \
                             'or select a group, then try again.')
      end
      lines = ['PDF Feature Inventory', '']
      targets.each do |entity|
        counts = Hash.new(0)
        if entity.respond_to?(:typename) && entity.typename == 'Image'
          counts[:pictures] += 1
        else
          count_inventory(entity, counts, 0)
        end
        label = entity.respond_to?(:name) ? entity.name.to_s : ''
        label = entity.typename.to_s if label.empty? && entity.respond_to?(:typename)
        lines << "#{label}: #{inventory_text(counts)}"
      end
      UI.messagebox(lines.join("\n"))
    end

    INVENTORY_KINDS = [
      ['Edge', :edges, 'edge'], ['Face', :faces, 'face'],
      ['Group', :groups, 'group'],
      ['ComponentInstance', :components, 'component'],
      ['Image', :pictures, 'picture'], ['Text', :labels, 'label']
    ].freeze

    def self.count_inventory(entity, counts, depth)
      return if depth > 32 || !entity.respond_to?(:entities)
      entity.entities.to_a.each do |child|
        typename = child.respond_to?(:typename) ? child.typename.to_s : ''
        kind = INVENTORY_KINDS.find { |row| row[0] == typename }
        counts[kind[1]] += 1 if kind
        # Groups are unique and counted inside; a component's shared
        # definition (one letter used many times) is counted once per use
        # as a component, not opened again.
        count_inventory(child, counts, depth + 1) if typename == 'Group'
      end
    end

    def self.inventory_text(counts)
      parts = INVENTORY_KINDS.map do |_typename, key, word|
        value = counts[key].to_i
        next nil unless value > 0
        "#{ImportDialog.format_integer(value)} #{word}#{value == 1 ? '' : 's'}"
      end.compact
      parts.empty? ? 'nothing inside' : parts.join(', ')
    end

    def self.visibility_toggles; ReportDialog.show_visibility_menu; end

    # ================================================================
    # MENUS (File > Import PDF Vectors... and Extensions submenu)
    # ================================================================
    if !@loaded && defined?(UI) && UI.respond_to?(:menu)
      UI.menu('File').add_item('Import PDF Vectors...') { self.import_pdf }

      sub = UI.menu('Extensions').add_submenu('PDF Vector Importer')
      sub.add_item('Import PDF...') { self.import_pdf }
      sub.add_item('Import PDF (Safe Mode)...') { self.import_pdf_safe }
      sub.add_item('Batch Import Folder...') { self.batch_import }
      sub.add_separator
      sub.add_item('Scale to Real Dimensions...') { self.scale_by_reference }
      sub.add_item('Quick Scale...') { self.quick_scale }
      sub.add_item('Extrude Selected Planar Faces...') { self.extrude_selected_faces }
      sub.add_separator
      sub.add_item('Clean Up Selected Groups') { self.cleanup_selected }
      sub.add_item('Feature Inventory...') { self.feature_inventory }
      sub.add_item('Show/Hide PDF Tags...') { self.visibility_toggles }
      sub.add_separator
      sub.add_item('Compatibility Report...') { CompatibilityReport.show }
      sub.add_item('Import Health...') { ImportHealth.show }
      sub.add_separator
      sub.add_item('About PDF Importer') {
        version = begin
          BlueCollarSystems::PDFVectorImporter::VERSION
        rescue NameError
          PLUGIN_VERSION
        end
        UI.messagebox(
          "PDF Vector Importer v#{version}\n" \
          "by BlueCollar-Systems\n\n" \
          "Import PDF drawings as editable SketchUp geometry.\n\n" \
          "BUILT. NOT BOUGHT.")
      }

      @loaded = true
      DependencyResolver.maybe_show_first_run_notice
    end

    # ================================================================
    # File Importer — drag-drop + File > Import
    # Guarded: Sketchup::Importer only exists in SU 2017+ Pro/Make
    # (some early 2017 builds may lack it). If missing, the plugin
    # still works via the Extensions menu — just no File > Import.
    # ================================================================
    if defined?(Sketchup::Importer)
    class PDFFileImporter < Sketchup::Importer
      def description; "PDF Vector Drawings (*.pdf)"; end
      def file_extension; "pdf"; end
      def id; "com.bluecollar.pdfvectorimporter"; end
      # There are no importer options; the import's own dialog opens.
      def supports_options?; false; end

      def load_file(file_path, status)
        model = Sketchup.active_model
        return Sketchup::Importer::ImportFail unless model
        outcome = BlueCollarSystems::PDFVectorImporter.import_pdf_path(model, file_path)
        # import_pdf_path has already shown its own message. ImportFail would
        # make SketchUp show its generic failure box as a second message, so
        # a failure we explained reports Canceled. An incomplete import left
        # its good pages in the model and the status line names the skipped
        # ones, so it reports Success.
        case outcome
        when :success, :incomplete then Sketchup::Importer::ImportSuccess
        else Sketchup::Importer::ImportCanceled
        end
      rescue StandardError => e
        Logger.error("PDFFileImporter", "load_file failed", e)
        Sketchup::Importer::ImportFail
      end
    end

    # Register once per SketchUp session (main.rb can be loaded again).
    unless @importer_registered
      begin
        if defined?(Sketchup) && Sketchup.respond_to?(:register_importer)
          Sketchup.register_importer(PDFFileImporter.new)
          @importer_registered = true
        end
      rescue StandardError => e
        @importer_registered = :failed
        Logger.error('PDFFileImporter', 'File > Import registration failed', e)
      end
    end
    end # if defined?(Sketchup::Importer)

    if defined?(Sketchup) && Sketchup.respond_to?(:add_observer)
      unless defined?(@@bc_pdf_version_observer) && @@bc_pdf_version_observer
        class BCPDFVersionObserver < Sketchup::AppObserver
          def expectsStartupModelNotifications
            false
          end

          def onExtensionsLoaded
            BlueCollarSystems::PDFVectorImporter::VersionNotice.check
          end
        end
        Sketchup.add_observer(BCPDFVersionObserver.new)
        @@bc_pdf_version_observer = true
      end
    end

  end
end
