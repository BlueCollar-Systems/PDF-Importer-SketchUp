# bc_pdf_vector_importer/import_run_control.rb
# Deterministic workload, progress, and cancellation control.
# Ruby 2.2 compatible.

require 'digest'
require 'json'
require File.join(File.dirname(__FILE__), 'hidden_process')

module BlueCollarSystems
  module PDFVectorImporter
    module ImportRunControl
      JOURNAL_SCHEMA = 'bcs.sketchup_import_resume/1.0'.freeze
      JOURNAL_DICTIONARY = 'BC_PDF_Importer_Resume'.freeze
      JOURNAL_KEY = 'journal_json'.freeze
      IDENTITY_KEYS = %w[
        pdf_sha256 options_sha256 importer_sha256 package_sha256
        source_tree_sha256
      ].freeze
      TRANSIENT_OPTION_KEYS = [
        :progress_callback, :run_controller, :cancel_probe, :status_sink,
        :page_certifier, :resumable_page_call, :initial_y_offset,
        :defer_final_diagnostics, :complexity_confirm, :prepared_parser,
        :prepared_pdf_path, :preserve_prepared_parser, :preserve_logger,
        :stop_on_page_error, :ui_heartbeat,
        # Audit (slow self-checks) changes how much the importer re-proves,
        # never what it builds, so it does not change resume identity.
        :audit, :import_digest_memo
      ].freeze
      # Per-span evidence trees are restored from the live page groups on resume.
      # Cloning them into the model attribute dictionary is a multi-second JSON
      # walk on 1011 3D Text (791 expected_evidence payloads) and does not
      # change physical geometry/style SHA.
      JOURNAL_STATS_OMIT = %w[
        text_renderers
        text_attempts
        source_provenance_objects
      ].freeze

      def self.identity_for(pdf_path, options, source_root)
        opts = options.is_a?(Hash) ? options : {}
        source_sha = tree_sha256(source_root)
        package_sha = opts[:package_sha256].to_s.downcase
        if package_sha !~ /\A[0-9a-f]{64}\z/
          package_path = opts[:package_path].to_s
          package_sha = if !package_path.empty? && File.file?(package_path)
                          Digest::SHA256.file(package_path).hexdigest
                        else
                          source_sha
                        end
        end
        behavior = {}
        opts.each do |key, value|
          next if TRANSIENT_OPTION_KEYS.include?(key.to_sym)
          next if [:package_sha256, :package_path, :source_tree_sha256].include?(key.to_sym)
          behavior[key.to_s] = value
        end
        {
          :pdf_sha256 => Digest::SHA256.file(pdf_path.to_s).hexdigest,
          :options_sha256 => Digest::SHA256.hexdigest(
            module_canonical_json(behavior)
          ),
          :importer_sha256 => source_sha,
          :package_sha256 => package_sha,
          :source_tree_sha256 => source_sha
        }
      end

      def self.tree_sha256(source_root)
        root = File.expand_path(source_root.to_s)
        files = Dir.glob(File.join(root, '**', '*.rb')).select do |path|
          File.file?(path)
        end.sort
        raise ArgumentError, "no Ruby importer files under #{root}" if files.empty?
        digest = Digest::SHA256.new
        files.each do |path|
          relative = path[root.length..-1].to_s.gsub('\\', '/').sub(%r{\A/+}, '')
          digest.update(relative)
          digest.update("\0")
          digest.update(Digest::SHA256.file(path).hexdigest)
          digest.update("\n")
        end
        digest.hexdigest
      end

      def self.module_canonical_json(value)
        JSON.generate(module_canonical_value(value))
      end

      def self.module_canonical_value(value)
        if value.is_a?(Hash)
          ordered = {}
          value.keys.map { |key| key.to_s }.sort.each do |key|
            source_key = value.key?(key) ? key :
              value.keys.find { |item| item.to_s == key }
            ordered[key] = module_canonical_value(value[source_key])
          end
          ordered
        elsif value.is_a?(Array)
          value.map { |item| module_canonical_value(item) }
        elsif value.is_a?(Symbol)
          value.to_s
        elsif value.nil? || value == true || value == false ||
              value.is_a?(String) || value.is_a?(Numeric)
          value
        else
          value.to_s
        end
      end
      LARGE_WORK_UNITS = 2_000
      VERY_LARGE_WORK_UNITS = 8_000

      COUNT_WEIGHTS = {
        :paths => 1,
        :text_items => :mode,
        :glyph_placements => 1,
        :estimated_edges => 1
      }.freeze

      MODE_WEIGHTS = {
        :none => 1,
        :raster => 1,
        :text => 2,
        :labels => 2,
        :geometry => 3,
        :glyphs => 3,
        :text3d => 4,
        :'3d_text' => 4
      }.freeze

      class ImportCancelled < StandardError
        attr_reader :retained_pages, :next_page, :snapshot

        def initialize(retained_pages, next_page, snapshot)
          @retained_pages = Array(retained_pages).map { |page| page.to_i }.sort
          @next_page = next_page.nil? ? nil : next_page.to_i
          @snapshot = snapshot
          super('PDF import cancelled at a safe checkpoint')
        end

        def cancelled?
          true
        end
      end

      class ResumeMismatch < StandardError; end

      # An uncertain host rollback invalidates the page boundary. It must
      # stop even an unattended run that normally skips individual errors.
      class RollbackFailure < ResumeMismatch; end

      # The user32 loader shared by the Esc probe and the UI heartbeat.
      # SketchUp 2017-2023 ship Win32API, which stays the first choice
      # there. SketchUp 2024+ ships Ruby 3.2, which no longer has Win32API,
      # so the stdlib Fiddle reader (present in every SketchUp Ruby) is used
      # instead. Tests override these private methods with fixtures.
      module User32Loader
        private

        # WINAPI is stdcall on 32-bit Windows. Windows x64 uses its unified
        # platform ABI, exposed by Fiddle::Function::DEFAULT.
        def windows_api_abi(fiddle)
          function_class = fiddle.const_get(:Function)
          if function_class.const_defined?(:STDCALL)
            function_class.const_get(:STDCALL)
          elsif fiddle.const_get(:SIZEOF_VOIDP) == 8
            function_class.const_get(:DEFAULT)
          else
            raise LoadError, 'Fiddle Windows stdcall ABI is unavailable'
          end
        end

        def system_user32_path
          system_root = ENV['SystemRoot'].to_s
          system_root = 'C:/Windows' if system_root.empty?
          File.join(system_root, 'System32', 'user32.dll')
        end

        def windows_platform?
          RUBY_PLATFORM =~ /mswin|mingw|cygwin/i
        end

        def load_key_library(name)
          require name
        end

        def win32api_class
          Win32API
        end

        def fiddle_module
          Fiddle
        end
      end

      # Keeps Windows from marking SketchUp "Not Responding" while an import
      # runs. SketchUp runs extension Ruby on its window thread, so a long
      # import never returns to SketchUp's message loop, and after 5 s
      # Windows swaps the window for a frozen "Not Responding" ghost that
      # invites a force close. pulse! calls user32 PeekMessageW with
      # PM_NOREMOVE | PM_NOYIELD at most once per interval (250 ms). That
      # tells Windows the program is still checking its messages. It never
      # removes, translates or dispatches a queued message: clicks, keys,
      # menu commands, timers and paint requests stay queued until the
      # import ends, so nothing the user does can run in the middle of an
      # import. (During any PeekMessage call Windows itself still delivers
      # messages that another program sends straight to the window, such as
      # the "are you still running?" check; none of them come from the
      # keyboard or mouse.)
      #
      # Without a Windows message reader (macOS, a failed load) pulse! is a
      # no-op, reported once. BC_PDF_UI_HEARTBEAT=0 turns it off.
      #
      # The heartbeat also measures itself: the longest time between two
      # pulses, and which progress points surrounded it, so an import report
      # names the stage that still kept the window busy.
      class UiHeartbeat
        include User32Loader

        PM_NOREMOVE = 0x0000
        PM_REMOVE = 0x0001
        PM_NOYIELD = 0x0002
        PEEK_FLAGS = PM_NOREMOVE | PM_NOYIELD
        # A Windows MSG is 48 bytes on x64 and 28 on x86.
        MESSAGE_BUFFER_BYTES = 64
        DEFAULT_INTERVAL_SECONDS = 0.25
        SLOW_GAP_SECONDS = 1.0
        HUNG_GAP_SECONDS = 5.0
        SLOW_GAP_LIMIT = 8
        DISABLE_ENV_KEY = 'BC_PDF_UI_HEARTBEAT'.freeze

        attr_reader :backend, :unavailable_reason, :requests, :pulses

        # options:
        #   :peek     - callable that peeks once (tests inject one); without
        #               it the real user32 PeekMessageW is loaded.
        #   :clock    - monotonic seconds (tests inject one).
        #   :interval - minimum seconds between two peeks.
        #   :logger   - anything with #warn(context, message).
        #   :env      - environment Hash (tests inject one).
        def initialize(options = {})
          @clock = options[:clock] ||
                   lambda { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
          interval = options[:interval].to_f
          @interval = interval > 0.0 ? interval : DEFAULT_INTERVAL_SECONDS
          @logger = options[:logger]
          @diagnostic_reported = false
          @unavailable_reason = nil
          @requests = 0
          @pulses = 0
          @peek_seconds = 0.0
          @inside = false
          @started_at = nil
          @last_pulse_at = nil
          @last_request_label = nil
          @longest_gap = 0.0
          @longest_gap_labels = [nil, nil]
          @slow_gaps = []
          @slow_gap_count = 0
          @hung_gap_count = 0
          environment = options[:env] || ENV
          if environment[DISABLE_ENV_KEY].to_s.strip =~ /\A(?:0|false|no|off)\z/i
            @backend = :disabled
            @unavailable_reason = "turned off by #{DISABLE_ENV_KEY}"
            @peek = nil
          elsif options[:peek]
            @backend = :injected
            @peek = options[:peek]
          else
            @backend = nil
            @peek = windows_peek
          end
        end

        def available?
          !@peek.nil? && @backend != :unavailable && @backend != :disabled
        end

        # :win32api, :fiddle, :injected, :disabled or :none.
        def adapter_kind
          return @backend if @backend == :disabled
          available? ? @backend : :none
        end

        def interval_seconds
          @interval
        end

        # Starts the gap clock and peeks once.
        def start!(label = :import_started)
          @started_at = now_seconds
          @last_pulse_at = nil
          pulse!(label)
        end

        # Peeks if at least one interval has passed since the last beat.
        # Returns true when it peeked. Never raises. Without a message
        # reader the beat is still timed, so the report shows how dense the
        # progress points were.
        def pulse!(label = nil)
          @requests += 1
          now = now_seconds
          last = @last_pulse_at
          if last && now - last < @interval
            @last_request_label = label
            return false
          end
          # A message Windows delivers during the peek never starts a
          # second peek.
          return false if @inside
          @inside = true
          peeked = false
          begin
            record_gap!(now - last, label) if last
            @last_pulse_at = now
            peeked = peek_once!
          ensure
            @inside = false
          end
          @last_request_label = label
          peeked
        rescue StandardError => error
          @inside = false
          disable!("heartbeat failed: #{error.class}: #{error.message}")
          false
        end

        # The status-line sink reports what each status-bar write cost, so
        # the report shows whether showing progress slowed the import.
        def record_status_write(seconds)
          value = seconds.to_f
          return unless value.finite? && value >= 0.0
          @status_writes = @status_writes.to_i + 1
          @status_write_seconds = @status_write_seconds.to_f + value
          @status_write_max = value if value > @status_write_max.to_f
        end

        # What the import report shows. Labels name the progress points on
        # both sides of the longest stretch without a peek.
        def summary(now = nil)
          now ||= now_seconds
          active = @started_at ? now - @started_at : 0.0
          open_gap = @last_pulse_at ? now - @last_pulse_at : 0.0
          {
            :backend => adapter_kind,
            :available => available?,
            :unavailable_reason => @unavailable_reason,
            :interval_ms => (@interval * 1000.0).round(1),
            :active_ms => (active * 1000.0).round(1),
            :requests => @requests,
            :pulses => @pulses,
            :peek_ms => (@peek_seconds * 1000.0).round(3),
            :longest_gap_ms => (@longest_gap * 1000.0).round(1),
            :longest_gap_after => label_text(@longest_gap_labels[0]),
            :longest_gap_before => label_text(@longest_gap_labels[1]),
            :gaps_over_1s => @slow_gap_count,
            :gaps_over_5s => @hung_gap_count,
            :since_last_pulse_ms => (open_gap * 1000.0).round(1),
            :status_writes => @status_writes.to_i,
            :status_write_ms => (@status_write_seconds.to_f * 1000.0).round(1),
            :status_write_max_ms => (@status_write_max.to_f * 1000.0).round(1),
            :slow_gaps => @slow_gaps.map do |gap|
              { :gap_ms => (gap[0] * 1000.0).round(1),
                :after => label_text(gap[1]), :before => label_text(gap[2]),
                :at_ms => (gap[3] * 1000.0).round(1) }
            end
          }
        end

        private

        def now_seconds
          @clock.call.to_f
        end

        def label_text(label)
          label.nil? ? nil : label.to_s
        end

        def record_gap!(gap, label)
          if gap > @longest_gap
            @longest_gap = gap
            @longest_gap_labels = [@last_request_label, label]
          end
          return if gap < SLOW_GAP_SECONDS
          @slow_gap_count += 1
          @hung_gap_count += 1 if gap >= HUNG_GAP_SECONDS
          at = @started_at ? now_seconds - @started_at : 0.0
          @slow_gaps << [gap, @last_request_label, label, at]
          @slow_gaps = @slow_gaps.sort_by { |row| -row[0] }.first(SLOW_GAP_LIMIT)
        end

        def peek_once!
          return false unless available?
          started = now_seconds
          @peek.call
          @peek_seconds += now_seconds - started
          @pulses += 1
          true
        end

        def disable!(reason)
          @backend = :unavailable
          @unavailable_reason = reason
          @peek = nil
          report_unavailable!
        end

        # Only PeekMessageW is loaded: no Translate/DispatchMessage exists
        # here to call by mistake. The MSG buffer is reused and never read.
        def windows_peek
          unless windows_platform?
            @backend = :unavailable
            @unavailable_reason = 'no Windows message reader on this platform'
            return nil
          end
          @message_buffer = "\0" * MESSAGE_BUFFER_BYTES
          failures = []
          begin
            load_key_library('Win32API')
            api = win32api_class.new('user32', 'PeekMessageW',
                                     ['P', 'P', 'I', 'I', 'I'], 'I')
            @backend = :win32api
            buffer = @message_buffer
            return lambda { api.call(buffer, 0, 0, 0, PEEK_FLAGS) }
          rescue LoadError, StandardError => error
            failures << "Win32API: #{error.class}: #{error.message}"
          end
          begin
            load_key_library('fiddle')
            fiddle = fiddle_module
            function_class = fiddle.const_get(:Function)
            voidp = fiddle.const_get(:TYPE_VOIDP)
            int = fiddle.const_get(:TYPE_INT)
            @peek_library = fiddle.dlopen(system_user32_path)
            @peek_function = function_class.new(
              @peek_library['PeekMessageW'], [voidp, voidp, int, int, int],
              int, windows_api_abi(fiddle)
            )
            @backend = :fiddle
            buffer = @message_buffer
            # Keep both the DLL handle and the function alive for the run.
            return lambda { @peek_function.call(buffer, 0, 0, 0, PEEK_FLAGS) }
          rescue LoadError, StandardError => error
            failures << "Fiddle: #{error.class}: #{error.message}"
            @peek_function = nil
            @peek_library = nil
          end
          @backend = :unavailable
          @unavailable_reason = failures.join('; ')
          report_unavailable!
          nil
        end

        def report_unavailable!
          return if @diagnostic_reported
          @diagnostic_reported = true
          message = "SketchUp may show Not Responding during long imports: " \
                    "the window heartbeat is unavailable (#{@unavailable_reason})"
          logger = @logger
          logger = Logger if logger.nil? && defined?(Logger) && Logger.respond_to?(:warn)
          if logger && logger.respond_to?(:warn)
            logger.warn('ImportRunControl', message)
          else
            warn(message)
          end
        rescue StandardError
          nil
        end
      end

      # The heartbeat and run controller of the import in progress. Deep
      # code (subprocess waits, PNG decoding, evidence readback, cleanup)
      # reaches them through ImportRunControl.heartbeat! and progress!
      # without a controller being threaded through every call. Outside an
      # import both are no-ops.
      @active_heartbeat = nil
      @active_controller = nil
      @active_depth = 0

      def self.with_ui_heartbeat(heartbeat)
        previous = [@active_heartbeat, @active_controller]
        @active_depth += 1
        @active_heartbeat = heartbeat
        @active_controller = nil
        heartbeat.start! if heartbeat.respond_to?(:start!)
        yield
      ensure
        @active_depth -= 1
        @active_heartbeat, @active_controller = previous
      end

      def self.active_heartbeat
        @active_heartbeat
      end

      # Registers the controller whose status line progress! updates. Only
      # inside with_ui_heartbeat, so a test's controller never leaks.
      def self.active_controller=(controller)
        @active_controller = controller if @active_depth > 0
      end

      def self.active_controller
        @active_controller
      end

      def self.heartbeat!(label = nil)
        beat = @active_heartbeat
        return false unless beat
        beat.pulse!(label)
      rescue StandardError
        false
      end

      # Unique ids for an import session or a resume-journal generation,
      # without OpenSSL. In SketchUp 2017 (Ruby 2.2) the first SecureRandom
      # call of a session seeds OpenSSL by walking the whole process heap:
      # measured 6,667 ms inside an import, with the window frozen. These ids
      # only have to be unique, never secret. Ruby's Random is seeded from
      # the operating system's random source when it is created.
      def self.unique_hex(byte_count = 16)
        @unique_random ||= Random.new
        @unique_random.bytes(byte_count.to_i).unpack('H*').first
      end

      # The same shape as SecureRandom.uuid (version 4, RFC 4122 variant).
      def self.unique_uuid
        bytes = (@unique_random ||= Random.new).bytes(16).unpack('C*')
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        hex = bytes.pack('C*').unpack('H*').first
        [hex[0, 8], hex[8, 4], hex[12, 4], hex[16, 4], hex[20, 12]].join('-')
      end

      # For hot per-entity walks: only every 64th call even reads the clock.
      @tick_count = 0
      def self.heartbeat_tick!(label = nil)
        return false unless @active_heartbeat
        @tick_count = (@tick_count + 1) & 63
        return false unless @tick_count.zero?
        heartbeat!(label)
      end

      # Progress from code that has no run controller handy. It updates the
      # status line (rate-limited by the sink) and pulses the heartbeat. It
      # never reads Esc and never raises: these points sit inside work that
      # is not a safe place to stop, so Esc takes effect at the next real
      # checkpoint.
      def self.progress!(stage, completed = 0, total = 0, page = nil)
        controller = @active_controller
        if controller && controller.respond_to?(:progress)
          detail = { :completed => completed.to_i, :total => total.to_i }
          detail[:page] = page unless page.nil?
          controller.progress(stage, detail)
        else
          heartbeat!(stage)
        end
        true
      rescue StandardError
        false
      end

      # Waits for a Ruby thread (a subprocess waiter) while pulsing the
      # heartbeat. Returns true when the thread finished, false when
      # timeout_s ran out first. Without a heartbeat this is a plain join.
      def self.wait_with_heartbeat(thread, timeout_s = nil, label = :waiting)
        clock = lambda { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        deadline = timeout_s ? clock.call + timeout_s.to_f : nil
        if @active_heartbeat.nil?
          return !thread.join(deadline ? [deadline - clock.call, 0.0].max : nil).nil?
        end
        poll = UiHeartbeat::DEFAULT_INTERVAL_SECONDS / 2.0
        loop do
          heartbeat!(label)
          step = poll
          if deadline
            left = deadline - clock.call
            return !thread.join(0).nil? if left <= 0.0
            step = left if left < step
          end
          return true if thread.join(step)
        end
      end

      # Open3.capture3 that keeps the window answering while the child
      # runs. Same return value and exceptions as Open3.capture3. On Windows
      # the child starts without a console window (HiddenProcess.capture3,
      # same text-mode streams as Open3); Open3 stays the fallback.
      def self.capture3_with_heartbeat(*command)
        if HiddenProcess.windows_platform?
          hidden = HiddenProcess.capture3(
            command, :heartbeat => :external_program,
                     :context => 'ImportRunControl.capture3_with_heartbeat'
          )
          return hidden if hidden
        end
        require 'open3'
        return Open3.capture3(*command) if @active_heartbeat.nil?
        worker = Thread.new { Open3.capture3(*command) }
        worker.report_on_exception = false if worker.respond_to?(:report_on_exception=)
        wait_with_heartbeat(worker, nil, :external_program)
        worker.value
      end

      # Reads the Esc key for the run controller (Win32API on SketchUp
      # 2017-2023, Fiddle on SketchUp 2024+, see User32Loader). Without
      # either, Esc cannot be read: that is reported once and the import
      # simply runs to the end.
      class EscapeCancelProbe
        include User32Loader

        ESCAPE_VIRTUAL_KEY = 0x1B
        # GetAsyncKeyState: 0x8000 = held down now, 0x0001 = pressed since
        # the previous read.
        KEY_DOWN_BIT = 0x8000
        PRESSED_SINCE_LAST_READ_BIT = 0x0001

        attr_reader :backend, :unavailable_reason

        # Answers "is SketchUp the program in front?": true, false, or nil
        # when Windows cannot say. A hung SketchUp shows a "Not Responding"
        # ghost window owned by another process; the ghost counts as
        # SketchUp, so Esc still works while an import keeps it busy.
        class ForegroundCheck
          def initialize(foreground_window, window_process_id,
                         hung_window_from_ghost = nil, process_id = nil)
            @foreground_window = foreground_window
            @window_process_id = window_process_id
            @hung_window_from_ghost = hung_window_from_ghost
            @process_id = (process_id || Process.pid).to_i
          end

          def call
            window = @foreground_window.call.to_i
            return nil if window == 0
            owner = @window_process_id.call(window).to_i
            return nil if owner == 0
            return true if owner == @process_id
            return nil unless @hung_window_from_ghost
            hung = @hung_window_from_ghost.call(window).to_i
            return false if hung == 0
            hung_owner = @window_process_id.call(hung).to_i
            hung_owner == 0 ? nil : hung_owner == @process_id
          rescue StandardError
            nil
          end
        end

        # adapter: answers #call(key) like GetAsyncKeyState (tests inject
        # one). logger: anything with #warn(context, message); without one
        # the importer Logger, or stderr, gets the one unavailable notice.
        # foreground: answers #call like ForegroundCheck. Without an adapter
        # the real Windows key reader is used together with the real Windows
        # "which program is in front" check.
        def initialize(adapter = nil, logger = nil, foreground = nil)
          @logger = logger
          @backend = adapter ? :injected : nil
          @unavailable_reason = nil
          @diagnostic_reported = false
          @adapter = adapter || windows_key_adapter
          @foreground = foreground
          @foreground ||= default_foreground_check if adapter.nil? && available?
          # A real reader's first "pressed since the previous read" bit can
          # carry a press from before the import (for example the Esc that
          # closed a dialog), so that first bit is ignored.
          @first_read = adapter.nil?
        end

        def available?
          @backend != :unavailable
        end

        # :win32api, :fiddle, :injected, or :none when Esc cannot be read.
        def adapter_kind
          available? ? @backend : :none
        end

        def foreground_check?
          !@foreground.nil?
        end

        # Holding Esc (the key-down bit) cancels unless another program is
        # known to be in front, so Esc pressed in another program does not
        # stop the import. A quick tap between two checkpoints leaves only
        # the "pressed since the previous read" bit, which Windows does not
        # tie to one program, so a tap counts only while SketchUp is
        # confirmed to be the program in front.
        def call
          unless available?
            report_unavailable!
            return false
          end
          value = @adapter.call(ESCAPE_VIRTUAL_KEY).to_i
          first_read = @first_read
          @first_read = false
          held = (value & KEY_DOWN_BIT) != 0
          tapped = !first_read && (value & PRESSED_SINCE_LAST_READ_BIT) != 0
          return false unless held || tapped
          in_front = host_in_front
          held ? in_front != false : in_front == true
        rescue StandardError => error
          @backend = :unavailable
          @unavailable_reason = "keyboard read failed: #{error.class}: #{error.message}"
          report_unavailable!
          false
        end

        private

        # true, false, or nil when there is no check or it cannot say.
        def host_in_front
          return nil unless @foreground
          answer = @foreground.call
          answer == true || answer == false ? answer : nil
        rescue StandardError
          nil
        end

        def windows_key_adapter
          unless windows_platform?
            @backend = :unavailable
            @unavailable_reason = 'no Windows keyboard reader on this platform'
            return lambda { |_key| 0 }
          end
          failures = []
          begin
            load_key_library('Win32API')
            api = win32api_class.new('user32', 'GetAsyncKeyState', ['I'], 'I')
            @backend = :win32api
            return lambda { |key| api.call(key) }
          rescue LoadError, StandardError => error
            failures << "Win32API: #{error.class}: #{error.message}"
          end
          begin
            load_key_library('fiddle')
            fiddle = fiddle_module
            raise LoadError, 'Fiddle signed SHORT return type is unavailable' unless fiddle.const_defined?(:TYPE_SHORT)
            function_class = fiddle.const_get(:Function)
            abi = windows_api_abi(fiddle)
            @keyboard_library = fiddle.dlopen(system_user32_path)
            @keyboard_function = function_class.new(
              @keyboard_library['GetAsyncKeyState'],
              [fiddle.const_get(:TYPE_INT)], fiddle.const_get(:TYPE_SHORT), abi
            )
            @backend = :fiddle
            # Keep both the DLL handle and function alive for every checkpoint.
            return lambda { |key| @keyboard_function.call(key) }
          rescue LoadError, StandardError => error
            failures << "Fiddle: #{error.class}: #{error.message}"
            @keyboard_function = nil
            @keyboard_library = nil
          end
          @backend = :unavailable
          @unavailable_reason = failures.join('; ')
          lambda { |_key| 0 }
        end

        # The real "is SketchUp in front?" check over user32 through Fiddle.
        # It reuses the key reader's user32 handle when that reader is Fiddle.
        # nil when it cannot be built: a held Esc then counts wherever it is
        # pressed, as before.
        def default_foreground_check
          load_key_library('fiddle')
          fiddle = fiddle_module
          abi = windows_api_abi(fiddle)
          user32 = @keyboard_library
          user32 ||= fiddle.dlopen(system_user32_path)
          function_class = fiddle.const_get(:Function)
          voidp = fiddle.const_get(:TYPE_VOIDP)
          foreground = function_class.new(user32['GetForegroundWindow'], [], voidp, abi)
          thread_process = function_class.new(
            user32['GetWindowThreadProcessId'], [voidp, voidp],
            fiddle.const_get(:TYPE_INT), abi
          )
          ghost = begin
            function_class.new(user32['HungWindowFromGhostWindow'], [voidp], voidp, abi)
          rescue StandardError
            nil
          end
          # Keep the handle and functions alive for every checkpoint.
          @foreground_library = user32
          @foreground_functions = [foreground, thread_process, ghost]
          ForegroundCheck.new(
            lambda { foreground.call.to_i },
            lambda { |window|
              buffer = [0].pack('L')
              thread_process.call(window, buffer)
              buffer.unpack('L').first
            },
            ghost ? lambda { |window| ghost.call(window).to_i } : nil
          )
        rescue LoadError, StandardError
          nil
        end

        def report_unavailable!
          return if @diagnostic_reported
          @diagnostic_reported = true
          message = "Escape-key cancellation is unavailable: #{@unavailable_reason}"
          logger = @logger
          logger = Logger if logger.nil? && defined?(Logger) && Logger.respond_to?(:warn)
          if logger && logger.respond_to?(:warn)
            logger.warn('ImportRunControl', message)
          else
            warn(message)
          end
        rescue StandardError
          # Keyboard diagnostics must not change import/fidelity outcomes.
          nil
        end
      end

      class Controller
        attr_reader :pages, :requested_mode, :retained_pages

        def initialize(options = {})
          @pages = Array(options[:pages]).map { |page| page.to_i }
          @requested_mode = normalize_mode(options[:requested_mode])
          @cancel_probe = options[:cancel_probe]
          @status_sink = options[:status_sink]
          @clock = options[:clock] || lambda { Time.now.to_f }
          @started_at = finite_number(@clock.call, 'clock')
          # Per [stage, page]: [when the current pass started, its count
          # then] and the last [completed, total] seen (see stage_pace!).
          @stage_started_at = {}
          @stage_last_counts = {}
          @stage_percentages = {}
          @retained_pages = []
          @current_page = nil
          # Page number => its 1-based place in this request, for the status
          # line ("page 7 (2 of 3)").
          @page_positions = {}
          @pages.uniq.sort.each_with_index do |page, index|
            @page_positions[page] = index + 1
          end
          @model = options[:model]
          @identity = stringify_hash(options[:identity] || {})
          @entity_signature_proc = options[:entity_signature]
          # Audit import (slow self-checks): the per-page entity census below
          # only feeds mismatch messages, so it is taken only when asked for.
          @audit = options[:audit] == true
          # Per page, the group/typename census taken when the page was
          # certified in THIS process. It is never persisted; it only lets a
          # same-run signature mismatch name what changed instead of failing
          # with a bare "retained entity signature changed".
          @certified_census = {}
        end

        def assess(counts = {})
          normalized = {}
          counts.each do |key, value|
            unless COUNT_WEIGHTS.key?(key)
              raise ArgumentError, "unknown workload count: #{key}"
            end
            unless value.is_a?(Integer) && value >= 0
              raise ArgumentError, "#{key} must be a non-negative Integer"
            end
            normalized[key] = value
          end

          mode_weight = MODE_WEIGHTS[@requested_mode] || 1
          work_units = COUNT_WEIGHTS.inject(0) do |sum, pair|
            key = pair[0]
            weight = pair[1] == :mode ? mode_weight : pair[1]
            sum + (normalized[key] || 0) * weight
          end
          work_class = if work_units >= VERY_LARGE_WORK_UNITS
                         :very_large
                       elsif work_units >= LARGE_WORK_UNITS
                         :large
                       else
                         :normal
                       end

          {
            :class => work_class,
            :work_units => work_units,
            :mode_weight => mode_weight,
            :counts => normalized
          }
        end

        def progress(stage, detail = {})
          # Every progress point also keeps the window answering Windows.
          ImportRunControl.heartbeat!(stage)
          now = finite_number(@clock.call, 'clock')
          stage_key = [stage.to_sym, detail[:page]]
          @current_page = detail[:page] unless detail[:page].nil?

          completed = non_negative_integer(detail[:completed] || 0, 'completed')
          total = non_negative_integer(detail[:total] || 0, 'total')
          completed = total if total > 0 && completed > total
          raw_percentage = total > 0 ? (completed.to_f * 100.0 / total.to_f) : 0.0
          previous = @stage_percentages[stage_key] || 0.0
          percentage = raw_percentage < previous ? previous : raw_percentage
          @stage_percentages[stage_key] = percentage

          stage_elapsed, eta = stage_pace!(stage_key, now, completed, total)

          page_index = detail[:page_index]
          page_total = detail[:page_total]
          # Progress points deep in a page often do not know the page; the
          # status line still names the page being built.
          shown_page = detail[:page].nil? ? @current_page : detail[:page]
          if page_total.nil? && !shown_page.nil?
            position = @page_positions[shown_page.to_i]
            if position
              page_index = position
              page_total = @page_positions.length
            end
          end
          snapshot = {
            :stage => stage.to_sym,
            :completed => completed,
            :total => total,
            :percentage => percentage,
            :elapsed_seconds => [now - @started_at, 0.0].max,
            :stage_elapsed_seconds => stage_elapsed,
            :eta_seconds => eta,
            :page => detail[:page],
            :current_page => shown_page,
            :page_index => page_index,
            :page_total => page_total
          }
          publish(snapshot)
          snapshot
        end

        def checkpoint!(stage, detail = {})
          snapshot = progress(stage, detail)
          if cancellation_requested?(snapshot)
            next_page = detail[:page]
            raise ImportCancelled.new(@retained_pages, next_page, snapshot)
          end
          snapshot
        end

        def retain_page!(page)
          page_number = non_negative_integer(page, 'page')
          @retained_pages << page_number unless @retained_pages.include?(page_number)
          @retained_pages.sort!
          page_number
        end

        def cancelled_result(error)
          kept = error.retained_pages
          kept_text = if kept.empty?
                        'No completed pages were kept.'
                      elsif kept.length == 1
                        "Page #{kept.first} was kept."
                      else
                        "Pages #{kept.join(', ')} were kept."
                      end
          resume_text = error.next_page ? " Resume starts at page #{error.next_page}." : ''
          {
            :cancelled => true,
            :retained_pages => kept.dup,
            :next_page => error.next_page,
            :snapshot => error.snapshot,
            :message => kept_text + resume_text
          }
        end

        def certify_page!(group, page, options = {})
          ensure_journal_ready!
          page_number = non_negative_integer(page, 'page')
          unless @pages.include?(page_number)
            raise ResumeMismatch, "page #{page_number} is outside this import run"
          end
          unless live_entity?(group)
            raise ResumeMismatch, "page #{page_number} group is not live"
          end
          group_id = persistent_id_for(group)
          raise ResumeMismatch, 'retained page group has no persistent ID' unless group_id

          data = load_or_initialize_journal
          validate_journal_identity!(data)
          existing = Array(data['pages']).find do |row|
            row['page_number'].to_i == page_number
          end
          if existing
            validate_page_entry!(existing, data)
            unless existing['group_persistent_id'].to_i == group_id
              raise ResumeMismatch, "page #{page_number} already has another certified group"
            end
            retain_page!(page_number)
            return existing
          end

          # SketchUp suspends empty-group cleanup inside start/commit_operation and
          # purges empty Groups at commit (api-issue-tracker #797). Certify against
          # the post-commit durable tree so host housekeeping cannot raise a false
          # "retained entity signature changed" after a legitimate page build.
          finalize_retained_tree_for_signature!(group)

          journal_id = data['journal_id']
          set_entity_attribute(group, 'journal_id', journal_id)
          set_entity_attribute(group, 'page_number', page_number)
          set_entity_attribute(group, 'identity_sha256', identity_digest)
          set_entity_attribute(group, 'certified', true)
          signature = entity_signature(group)
          # The key marks "certified in this run" (needed by the post-commit
          # re-seal); the census itself is only taken with Audit on.
          @certified_census[page_number] = @audit ? entity_census(group) : nil
          entry = {
            'page_number' => page_number,
            'group_persistent_id' => group_id,
            'entity_signature_sha256' => signature,
            'next_y_offset' => finite_number(options[:next_y_offset] || 0.0,
                                              'next_y_offset'),
            'stats' => journal_stats_payload(options[:stats])
          }
          data['pages'] << entry
          data['pages'].sort_by! { |row| row['page_number'].to_i }
          write_journal(data)
          retain_page!(page_number)
          entry
        end

        # Called once at the user-request boundary, never at an internal
        # checkpoint. A fully certified request has nothing left to resume;
        # importing it again creates a new instance even if the user moved or
        # erased the previous one. Incomplete requests keep every strict
        # physical resume check. Do not overwrite the old model journal until
        # a new page is certified inside its normal host operation.
        def begin_request!
          ensure_journal_ready!
          data = read_journal
          return :new unless data
          validate_journal_identity!(data)
          completed = data['pages'].map { |entry| entry['page_number'] }.sort
          return :resume unless !@pages.empty? && completed == @pages.uniq.sort

          @pending_journal = {
            'schema' => JOURNAL_SCHEMA,
            'generation' => ImportRunControl.unique_hex(16),
            'identity' => @identity.dup,
            'pages' => []
          }
          @pending_journal['journal_id'] =
            "bcs-resume-#{identity_digest[0, 24]}-#{@pending_journal['generation']}"
          @retained_pages = []
          @certified_census = {}
          :new
        end

        def resumable_pages
          ensure_journal_ready!
          data = read_journal
          return [] unless data
          validate_journal_identity!(data)
          pages = Array(data['pages']).map do |entry|
            validate_page_entry!(entry, data)
            entry['page_number'].to_i
          end.sort
          pages.each { |page| retain_page!(page) }
          pages
        end

        # The check after each new page: that page's journal entry and its
        # retained group only. Every kept page is still checked once at the
        # start of a run (resumable_pages); re-checking all finished pages
        # after every new page made each page slower than the last.
        def page_certified?(page)
          ensure_journal_ready!
          data = read_journal
          return false unless data
          validate_journal_identity!(data)
          entry = Array(data['pages']).find do |row|
            row['page_number'].to_i == page.to_i
          end
          return false unless entry
          validate_page_entry!(entry, data)
          retain_page!(entry['page_number'].to_i)
          true
        end

        def resume_y_offset
          pages = resumable_pages
          return 0.0 if pages.empty?
          entries = Array(journal['pages']).select do |entry|
            pages.include?(entry['page_number'].to_i)
          end
          entries.map { |entry| entry['next_y_offset'].to_f }.max || 0.0
        end

        def page_stats(page)
          data = read_journal
          return {} unless data
          validate_journal_identity!(data)
          entry = Array(data['pages']).find do |row|
            row['page_number'].to_i == page.to_i
          end
          entry && entry['stats'].is_a?(Hash) ? symbolize_hash(entry['stats']) : {}
        end

        def journal
          read_journal
        end

        # Immediately after the host committed a page THIS process certified,
        # compare the durable tree with the certified signature. If the host's
        # commit housekeeping changed it (empty-group purge, or anything else
        # a given SketchUp build does at commit), record the durable
        # signature in the journal, log what changed, and return true; the
        # caller reports it. Only pages certified in this process qualify:
        # a true resume from another session still fails closed in
        # validate_page_entry!.
        # Read-only: true when the durable tree of a page certified in this
        # process no longer matches its journal entry. Lets the caller open a
        # host operation only when a re-seal is actually needed.
        def page_reseal_pending?(group, page)
          entry, durable = durable_signature_for_reseal(group, page)
          durable != entry['entity_signature_sha256'].to_s
        end

        def reseal_page!(group, page)
          page_number = non_negative_integer(page, 'page')
          entry, durable = durable_signature_for_reseal(group, page_number)
          return nil if durable == entry['entity_signature_sha256'].to_s
          data = read_journal
          entry = Array(data['pages']).find do |row|
            row['page_number'].to_i == page_number
          end
          detail = signature_change_details(page_number, group)
          detail = 'turn on Audit import for a detailed list' if detail.empty?
          message = "page #{page_number} retained tree changed between certification " \
                    "and host commit (#{detail}); journal re-sealed to the durable tree"
          log_resume_diagnostic(message)
          entry['entity_signature_sha256'] = durable
          # The key marks "certified in this run" (needed by the post-commit
          # re-seal); the census itself is only taken with Audit on.
          @certified_census[page_number] = @audit ? entity_census(group) : nil
          write_journal(data)
          message
        end

        private

        # Seconds into the current pass of a stage, and the time left at
        # that pass's own pace (nil until some of it is done). The same
        # [stage, page] can run more than once: per white mask, per page
        # when a progress point does not know its page, and the 3D Text
        # evidence check runs again for items that stepped down. Timing a
        # later pass from the first pass's start showed "about 38 min left"
        # with 18 s to go. A pass starts when the stage is first seen, when
        # its total changes, or when its count goes back (to 0 for a new
        # pass). A count that stays at 0 keeps the clock, so a slow first
        # item still counts. Only work done since the pass started is
        # credited to its pace.
        def stage_pace!(stage_key, now, completed, total)
          last = @stage_last_counts[stage_key]
          if last.nil? || total != last[1] || completed < last[0]
            @stage_started_at[stage_key] = [now, completed]
          end
          @stage_last_counts[stage_key] = [completed, total]
          pass_started_at, pass_start_completed = @stage_started_at[stage_key]
          elapsed = now - pass_started_at
          elapsed = 0.0 if elapsed < 0.0
          done = completed - pass_start_completed
          eta = nil
          if total > 0 && completed >= total
            eta = 0.0
          elsif total > 0 && done > 0 && elapsed > 0.0
            eta = elapsed * (total - completed).to_f / done.to_f
          end
          [elapsed, eta]
        end

        def ensure_journal_ready!
          raise ResumeMismatch, 'resume journal requires a model' unless @model
          missing = IDENTITY_KEYS.reject do |key|
            @identity[key].to_s =~ /\A[0-9a-f]{64}\z/i
          end
          unless missing.empty?
            raise ResumeMismatch,
                  "resume identity is incomplete: #{missing.join(', ')}"
          end
        end

        def identity_digest
          Digest::SHA256.hexdigest(canonical_json(@identity))
        end

        def load_or_initialize_journal
          data = read_journal
          return data if data
          {
            'schema' => JOURNAL_SCHEMA,
            'journal_id' => "bcs-resume-#{identity_digest[0, 24]}",
            'identity' => @identity.dup,
            'pages' => []
          }
        end

        def read_journal
          return @pending_journal if @pending_journal
          raw = if @model.respond_to?(:get_attribute)
                  @model.get_attribute(
                    JOURNAL_DICTIONARY, journal_storage_key, nil
                  )
                end
          return nil if raw.nil? || raw.to_s.empty?
          data = JSON.parse(raw.to_s)
          unless data.is_a?(Hash) && data['schema'] == JOURNAL_SCHEMA &&
                 data['pages'].is_a?(Array)
            raise ResumeMismatch, 'resume journal schema is invalid'
          end
          data
        rescue JSON::ParserError => e
          raise ResumeMismatch, "resume journal is invalid JSON: #{e.message}"
        end

        def write_journal(data)
          unless @model.respond_to?(:set_attribute)
            raise ResumeMismatch, 'model cannot persist the resume journal'
          end
          @model.set_attribute(
            JOURNAL_DICTIONARY, journal_storage_key, canonical_json(data)
          )
          @pending_journal = nil
          data
        end

        def journal_storage_key
          "#{JOURNAL_KEY}_#{identity_digest}"
        end

        def validate_journal_identity!(data)
          generation = data['generation']
          unless generation.nil? || (generation.is_a?(String) && generation =~ /\A[0-9a-f]{32}\z/)
            raise ResumeMismatch, 'resume journal generation is invalid'
          end
          expected_id = "bcs-resume-#{identity_digest[0, 24]}"
          expected_id += "-#{generation}" if generation
          unless data['identity'].is_a?(Hash) &&
                 canonical_json(data['identity']) == canonical_json(@identity) &&
                 data['journal_id'].to_s == expected_id
            raise ResumeMismatch,
                  'resume identity differs from the certified PDF/options/importer/package'
          end
          true
        end

        # data: the journal the caller already parsed. The journal id is read
        # once here; it used to be re-parsed from JSON for every top-level
        # entity in the model.
        def validate_page_entry!(entry, data = nil)
          page = entry['page_number'].to_i
          journal_id = (data || journal)['journal_id'].to_s
          candidates = active_entities.select do |entity|
            live_entity?(entity) &&
              entity_attribute(entity, 'journal_id').to_s == journal_id &&
              entity_attribute(entity, 'page_number').to_i == page
          end
          unless candidates.length == 1
            raise ResumeMismatch,
                  "page #{page} has #{candidates.length} retained groups; expected exactly one"
          end
          group = candidates.first
          unless persistent_id_for(group).to_i ==
                 entry['group_persistent_id'].to_i
            raise ResumeMismatch, "page #{page} retained group identity changed"
          end
          unless entity_attribute(group, 'certified') == true &&
                 entity_attribute(group, 'identity_sha256').to_s == identity_digest
            raise ResumeMismatch, "page #{page} certification attributes changed"
          end
          unless entity_signature(group) == entry['entity_signature_sha256'].to_s
            message = "page #{page} retained entity signature changed"
            detail = signature_change_details(page, group)
            message += " (#{detail})" unless detail.empty?
            log_resume_diagnostic(message)
            raise ResumeMismatch, message
          end
          true
        end

        # Shared checks for the post-commit re-seal: the page must have been
        # certified in this process, the group must be live, its identity and
        # certification attributes intact. Returns the journal entry and the
        # durable signature; every failure raises ResumeMismatch.
        def durable_signature_for_reseal(group, page)
          ensure_journal_ready!
          page_number = non_negative_integer(page, 'page')
          unless @certified_census.key?(page_number)
            raise ResumeMismatch, "page #{page_number} was not certified in this run"
          end
          unless live_entity?(group)
            raise ResumeMismatch, "page #{page_number} group is not live after commit"
          end
          data = read_journal
          raise ResumeMismatch, 'resume journal vanished after commit' unless data
          validate_journal_identity!(data)
          entry = Array(data['pages']).find do |row|
            row['page_number'].to_i == page_number
          end
          raise ResumeMismatch, "page #{page_number} has no journal entry" unless entry
          unless persistent_id_for(group).to_i == entry['group_persistent_id'].to_i
            raise ResumeMismatch, "page #{page_number} retained group identity changed"
          end
          unless entity_attribute(group, 'certified') == true &&
                 entity_attribute(group, 'identity_sha256').to_s == identity_digest
            raise ResumeMismatch, "page #{page_number} certification attributes changed"
          end
          [entry, entity_signature(group)]
        end

        # Group rows and per-typename counts of a retained tree. Cheap next to
        # the signature walk (no JSON, no digest); groups are few, leaves many.
        def entity_census(entity)
          census = { 'groups' => [], 'counts' => {} }
          collect_entity_census(entity, census, 0)
          census
        end

        def collect_entity_census(entity, census, depth)
          return if depth > 64
          typename = entity.respond_to?(:typename) ? entity.typename.to_s : entity.class.name.to_s
          census['counts'][typename] = census['counts'].fetch(typename, 0) + 1
          children = entity.respond_to?(:entities) ? entity.entities : nil
          return unless children && children.respond_to?(:to_a)
          list = children.to_a
          name = entity.respond_to?(:name) ? entity.name.to_s : ''
          census['groups'] << [depth, persistent_id_for(entity), name, list.length]
          list.each { |child| collect_entity_census(child, census, depth + 1) }
        end

        # Names what differs between the tree certified in this process and
        # the tree now, so the log says WHICH container the host removed (or
        # which stage added one) instead of only that the digest moved.
        # Empty when this process did not certify the page (a true resume).
        def signature_change_details(page, group)
          before = @certified_census[page]
          return '' unless before
          after = entity_census(group)
          key = lambda { |row| [row[0], row[1].to_i, row[2]] }
          before_keys = before['groups'].map { |row| key.call(row) }
          after_keys = after['groups'].map { |row| key.call(row) }
          vanished = before['groups'].reject { |row| after_keys.include?(key.call(row)) }
          appeared = after['groups'].reject { |row| before_keys.include?(key.call(row)) }
          describe = lambda do |row|
            label = row[2].to_s.empty? ? 'unnamed group' : "group '#{row[2]}'"
            "#{label} pid #{row[1].inspect} depth #{row[0]} with #{row[3]} child(ren)"
          end
          parts = []
          unless vanished.empty?
            parts << "#{vanished.length} group(s) vanished since certification in this run: " +
                     vanished.first(6).map { |row| describe.call(row) }.join('; ')
          end
          unless appeared.empty?
            parts << "#{appeared.length} group(s) appeared after certification: " +
                     appeared.first(6).map { |row| describe.call(row) }.join('; ')
          end
          count_changes = (before['counts'].keys | after['counts'].keys).sort.map do |typename|
            was = before['counts'][typename].to_i
            now = after['counts'][typename].to_i
            was == now ? nil : "#{typename} #{was}->#{now}"
          end.compact
          unless count_changes.empty?
            parts << "entity counts changed: #{count_changes.first(8).join(', ')}"
          end
          if parts.empty?
            parts << 'same groups and entity counts; a position, layer, material, ' \
                     'name, hidden flag or text changed inside the retained tree'
          end
          parts.join('. ')
        rescue StandardError => error
          "diagnostic unavailable: #{error.message}"
        end

        def log_resume_diagnostic(message)
          return unless defined?(Logger) && Logger.respond_to?(:warn)
          Logger.warn('ImportRunControl', message)
        rescue StandardError
          nil
        end

        def active_entities
          entities = @model.respond_to?(:active_entities) ?
            @model.active_entities : nil
          entities && entities.respond_to?(:to_a) ? entities.to_a : []
        end

        def live_entity?(entity)
          return false unless entity
          !entity.respond_to?(:valid?) || entity.valid? == true
        rescue StandardError
          false
        end

        def persistent_id_for(entity)
          return nil unless entity.respond_to?(:persistent_id)
          value = entity.persistent_id.to_i
          value > 0 ? value : nil
        rescue StandardError
          nil
        end

        def set_entity_attribute(entity, key, value)
          unless entity.respond_to?(:set_attribute)
            raise ResumeMismatch, 'retained page group cannot store certification attributes'
          end
          entity.set_attribute(JOURNAL_DICTIONARY, key, value)
        end

        def entity_attribute(entity, key)
          return nil unless entity.respond_to?(:get_attribute)
          entity.get_attribute(JOURNAL_DICTIONARY, key, nil)
        end

        # Quantize host floats so commit/reopen rewrite and bounds jitter cannot
        # flip the retained signature. One-thousandth of an inch still catches
        # real geometry edits while absorbing typical SketchUp length noise.
        SIGNATURE_LENGTH_QUANTUM = 0.001

        def entity_signature(entity)
          if @entity_signature_proc.respond_to?(:call)
            return @entity_signature_proc.call(entity).to_s
          end
          digest = Digest::SHA256.new
          digest.update('[')
          first = [true]
          collect_entity_signature(entity, digest, first, 0)
          digest.update(']')
          digest.hexdigest
        end

        def collect_entity_signature(entity, digest, first, depth)
          raise ResumeMismatch, 'retained entity tree is too deep' if depth > 64
          ImportRunControl.heartbeat!(:certify_page)
          row = {
            'depth' => depth,
            'persistent_id' => persistent_id_for(entity),
            'typename' => entity.respond_to?(:typename) ? entity.typename.to_s : entity.class.name.to_s,
            'name' => entity.respond_to?(:name) ? entity.name.to_s : ''
          }
          row['transformation'] = numeric_sequence(entity.transformation.to_a) if
            entity.respond_to?(:transformation) &&
            entity.transformation.respond_to?(:to_a)
          if entity.respond_to?(:bounds)
            bounds = entity.bounds
            if bounds && bounds.respond_to?(:min) && bounds.respond_to?(:max)
              row['bounds'] = [point_signature(bounds.min), point_signature(bounds.max)]
            end
          end
          if entity.respond_to?(:start) && entity.respond_to?(:end)
            endpoints = [entity.start, entity.end].map do |vertex|
              point_signature(vertex.respond_to?(:position) ? vertex.position : vertex)
            end
            row['edge_endpoints'] = endpoints.sort
          end
          if entity.respond_to?(:vertices)
            vertices = Array(entity.vertices).map do |vertex|
              point_signature(vertex.respond_to?(:position) ? vertex.position : vertex)
            end
            row['vertices'] = vertices.sort
          end
          row['text'] = entity.text.to_s if entity.respond_to?(:text)
          row['hidden'] = entity.hidden? == true if entity.respond_to?(:hidden?)
          if row['typename'] == 'Group' && entity.respond_to?(:get_attribute)
            zero_json = entity.get_attribute('BC_PDF_ZERO_INK', 'ledger_json')
            zero_sha = entity.get_attribute('BC_PDF_ZERO_INK', 'ledger_sha256')
            unless zero_json.nil? && zero_sha.nil?
              row['source_zero_ink_ledger_json'] = zero_json
              row['source_zero_ink_ledger_sha256'] = zero_sha
            end
          elsif row['typename'] == 'ConstructionPoint' && entity.respond_to?(:get_attribute)
            row['source_zero_ink_carrier'] = entity.get_attribute('BC_PDF_ZERO_INK', 'page_carrier')
          end
          if entity.respond_to?(:material) && entity.material
            material = entity.material
            row['material'] = material.respond_to?(:name) ? material.name.to_s : material.to_s
          end
          if entity.respond_to?(:layer) && entity.layer
            layer = entity.layer
            row['layer'] = layer.respond_to?(:name) ? layer.name.to_s : layer.to_s
          end
          encoded = JSON.generate(canonical_value(row))
          digest.update(',') unless first[0]
          first[0] = false
          digest.update(encoded)
          signature_children(entity).each do |child|
            collect_entity_signature(child, digest, first, depth + 1)
          end
          true
        end

        def signature_children(entity)
          return [] unless entity.respond_to?(:entities)
          children = entity.entities
          rows = children && children.respond_to?(:to_a) ? children.to_a : []
          durable = rows.select do |child|
            live_entity?(child) && !ephemeral_empty_group?(child)
          end
          durable.sort_by { |child| signature_child_sort_key(child) }
        end

        def signature_child_sort_key(entity)
          [
            persistent_id_for(entity).to_i,
            entity.respond_to?(:typename) ? entity.typename.to_s : entity.class.name.to_s,
            entity.respond_to?(:name) ? entity.name.to_s : ''
          ]
        end

        # Match SketchUp commit housekeeping: empty Groups are not durable
        # content. Skip them in the signature walk as a second guard when a
        # caller certifies without finalize_retained_tree_for_signature!.
        def ephemeral_empty_group?(entity)
          return false unless entity.respond_to?(:typename)
          return false unless entity.typename.to_s == 'Group'
          empty_entities?(entity)
        end

        def empty_entities?(entity)
          return false unless entity.respond_to?(:entities)
          children = entity.entities
          return true unless children
          if children.respond_to?(:length)
            children.length.to_i == 0
          elsif children.respond_to?(:size)
            children.size.to_i == 0
          elsif children.respond_to?(:to_a)
            children.to_a.empty?
          else
            false
          end
        rescue StandardError
          false
        end

        def finalize_retained_tree_for_signature!(entity, depth = 0)
          raise ResumeMismatch, 'retained entity tree is too deep' if depth > 64
          return true unless entity && entity.respond_to?(:entities)
          # Never rewrite a shared ComponentDefinition through an instance.
          if entity.respond_to?(:typename) && entity.typename.to_s == 'ComponentInstance'
            return true
          end

          Array(entity.entities.respond_to?(:to_a) ? entity.entities.to_a : []).each do |child|
            next unless live_entity?(child)
            next unless child.respond_to?(:typename) && child.typename.to_s == 'Group'
            finalize_retained_tree_for_signature!(child, depth + 1)
          end

          Array(entity.entities.respond_to?(:to_a) ? entity.entities.to_a : []).each do |child|
            next unless live_entity?(child)
            next unless child.respond_to?(:typename) && child.typename.to_s == 'Group'
            next unless empty_entities?(child)
            erase_retained_entity!(child)
          end
          true
        end

        def erase_retained_entity!(entity)
          if entity.respond_to?(:erase!)
            entity.erase!
            return true
          end
          raise ResumeMismatch, 'retained empty group cannot be removed before certification'
        end

        def point_signature(point)
          values = if point.respond_to?(:to_a)
                     point.to_a
                   elsif point.respond_to?(:x) && point.respond_to?(:y) &&
                         point.respond_to?(:z)
                     [point.x, point.y, point.z]
                   else
                     [point.to_s]
                   end
          numeric_sequence(values)
        end

        def numeric_sequence(values)
          Array(values).map do |value|
            if value.respond_to?(:to_f)
              quantize_signature_number(value.to_f)
            else
              value.to_s
            end
          end
        end

        def quantize_signature_number(value)
          return value unless value.finite?
          quantum = SIGNATURE_LENGTH_QUANTUM.to_f
          (value / quantum).round * quantum
        end

        def canonical_json(value)
          JSON.generate(canonical_value(value))
        end

        def canonical_value(value)
          if value.is_a?(Hash)
            ordered = {}
            value.keys.map { |key| key.to_s }.sort.each do |key|
              source_key = value.key?(key) ? key : value.keys.find { |item| item.to_s == key }
              ordered[key] = canonical_value(value[source_key])
            end
            ordered
          elsif value.is_a?(Array)
            value.map { |item| canonical_value(item) }
          elsif value.is_a?(Symbol)
            value.to_s
          elsif value.nil? || value == true || value == false ||
                value.is_a?(String) || value.is_a?(Numeric)
            value
          else
            value.to_s
          end
        end

        def json_safe(value)
          canonical_value(value)
        end

        def journal_stats_payload(stats)
          return {} unless stats.is_a?(Hash)
          payload = {}
          stats.each do |key, value|
            name = key.to_s
            if name == 'source_provenance_objects'
              # Blank source spans have a small page-owned ledger instead of
              # physical glyph evidence to rehydrate. Keep those crosslinks;
              # retain the established omission of bulky visible glyph trees.
              zero = Array(value).select do |entry|
                entry.is_a?(Hash) &&
                  (entry[:source_kind] || entry['source_kind']) == 'zero_ink_text_span'
              end
              payload[name] = zero unless zero.empty?
              next
            end
            next if JOURNAL_STATS_OMIT.include?(name)
            payload[name] = value
          end
          json_safe(payload)
        end

        def stringify_hash(value)
          result = {}
          value.each { |key, item| result[key.to_s] = item.to_s.downcase }
          result
        end

        def symbolize_hash(value)
          result = {}
          value.each do |key, item|
            result[key.to_sym] = item.is_a?(Hash) ? symbolize_hash(item) : item
          end
          result
        end

        def normalize_mode(value)
          value.nil? ? :none : value.to_s.downcase.gsub(/[ -]/, '_').to_sym
        end

        def non_negative_integer(value, label)
          unless value.is_a?(Integer) && value >= 0
            raise ArgumentError, "#{label} must be a non-negative Integer"
          end
          value
        end

        def finite_number(value, label)
          number = Float(value)
          if number.respond_to?(:finite?) && !number.finite?
            raise ArgumentError, "#{label} must be finite"
          end
          number
        rescue ArgumentError, TypeError
          raise ArgumentError, "#{label} must be numeric"
        end

        def cancellation_requested?(snapshot)
          return false unless @cancel_probe.respond_to?(:call)
          arity = if @cancel_probe.respond_to?(:arity)
                    @cancel_probe.arity
                  else
                    @cancel_probe.method(:call).arity
                  end
          arity == 0 ? @cancel_probe.call : @cancel_probe.call(snapshot)
        end

        def publish(snapshot)
          return unless @status_sink.respond_to?(:call)
          @status_sink.call(snapshot)
        rescue ImportCancelled
          raise
        rescue StandardError
          nil
        end
      end

      class PageOrchestrator
        def initialize(options = {})
          @model = options[:model]
          @controller = options[:controller]
          @pages = Array(options[:pages]).map { |page| page.to_i }.uniq.sort
          @runner = options[:runner]
          @group_per_page = options.key?(:group_per_page) ?
            options[:group_per_page] == true : true
          # Unattended multi-page imports (owner rule 2026-09-28): one page
          # that fails is recorded and the remaining pages still import. The
          # failed page's own operation was already aborted by the runner, so
          # nothing partial is kept; it is never certified and a later resume
          # retries it. Callers opt in; the bare orchestrator stays strict.
          @continue_on_page_error = options[:continue_on_page_error] == true
          # Where a fresh import's first page starts (above earlier PDF
          # pages in the model). A number, or a callable evaluated only when
          # nothing is resumed. A resume keeps its journal offsets.
          @base_y_offset = options[:base_y_offset]
          @failed_pages = []
          @first_page_error = nil
        end

        attr_reader :failed_pages

        def fresh_start_offset
          value = @base_y_offset.respond_to?(:call) ? @base_y_offset.call : @base_y_offset
          number = value.to_f
          number.finite? ? number : 0.0
        rescue StandardError
          0.0
        end

        def run
          unless @group_per_page
            raise ArgumentError,
                  'Resume requires Group-per-page; this grouping remains atomic.'
          end
          raise ArgumentError, 'page runner is unavailable' unless @runner.respond_to?(:call)

          resumed = @controller.resumable_pages & @pages
          aggregate = {}
          resumed.each do |page|
            merge_stats!(aggregate, @controller.page_stats(page))
          end
          offset = resumed.empty? ? fresh_start_offset : @controller.resume_y_offset
          new_pages = []
          pending = @pages.reject { |page| resumed.include?(page) }

          pending.each do |page|
            certified = false
            certifier = lambda do |group, next_offset, stats = {}|
              @controller.certify_page!(
                group, page,
                :next_y_offset => next_offset,
                :stats => stats
              )
              certified = true
            end
            begin
              result = @runner.call(page, offset, certifier)
            rescue ImportCancelled, ResumeMismatch
              raise
            rescue StandardError => error
              raise unless continue_after_page_error?(error, certified)
              @failed_pages << page_failure_record(page, error)
              @first_page_error ||= error
              next
            end
            # Check only the page just built; finished pages were checked
            # when they were built and once more at the start of the run.
            unless certified && page_still_certified?(page)
              raise ResumeMismatch,
                    "page #{page} runner returned without a certified page group"
            end
            stats = result.is_a?(Hash) ? result[:stats] : nil
            merge_stats!(aggregate, stats || @controller.page_stats(page))
            offset = if result.is_a?(Hash) && result.key?(:next_y_offset)
                       result[:next_y_offset].to_f
                     else
                       @controller.resume_y_offset
                     end
            @controller.retain_page!(page)
            new_pages << page
          end

          # Every page failed: there is no partial import to summarize, so the
          # first real error propagates exactly as before.
          if @first_page_error && new_pages.empty? && resumed.empty?
            raise @first_page_error
          end

          result_status = @failed_pages.empty? ? 'success' : 'incomplete'
          result = {
            :cancelled => false,
            :requested_pages => @pages.dup,
            :result_status => result_status,
            :retained_pages => (resumed + new_pages).sort,
            :resumed_pages => resumed.sort,
            :new_pages => new_pages,
            :failed_pages => @failed_pages.dup,
            :next_page => nil,
            :stats => aggregate
          }
          record_request_outcome!(result)
          result
        rescue ImportCancelled => error
          result = @controller.cancelled_result(error)
          result[:retained_pages] = @controller.retained_pages.dup
          result[:resumed_pages] = resumed || []
          result[:new_pages] = new_pages || []
          result[:stats] = aggregate || {}
          result[:failed_pages] = @failed_pages.dup
          result[:requested_pages] = @pages.dup
          result[:result_status] = 'cancelled'
          record_request_outcome!(result)
          result
        end

        private

        # Controllers that predate page_certified? keep the full re-check.
        def page_still_certified?(page)
          if @controller.respond_to?(:page_certified?)
            return @controller.page_certified?(page)
          end
          @controller.resumable_pages.include?(page)
        end

        # Individual certified page stats stay page-local in the journal.
        # The final aggregate describes the entire request, including pages
        # that failed or had not started when cancellation was requested.
        def record_request_outcome!(result)
          stats = result[:stats]
          stats[:requested_pages] = @pages.dup
          stats[:selected_pages] = @pages.dup
          [:result_status, :cancelled, :retained_pages, :resumed_pages,
           :new_pages, :failed_pages, :next_page].each do |key|
            value = result[key]
            stats[key] = value.is_a?(Array) ? value.dup : value
          end
        end

        # Host-policy stops (noninteractive batch refusals) and errors raised
        # after the page was already certified are never swallowed: the first
        # is a deliberate whole-run stop, the second would leave the resume
        # journal claiming a page whose operation did not commit.
        def continue_after_page_error?(error, certified)
          return false unless @continue_on_page_error
          return false if certified
          return false if error.class.name.to_s =~ /NoninteractiveError\z/
          true
        end

        def page_failure_record(page, error)
          record = {
            :page => page.to_i,
            :error_class => error.class.name.to_s,
            :message => error.message.to_s[0, 500]
          }
          if error.respond_to?(:fill_delivery_failures)
            record[:fill_delivery_failures] = Array(error.fill_delivery_failures)
          end
          record
        end

        def merge_stats!(target, source)
          return target unless source.is_a?(Hash)
          source.each do |key, value|
            if key.to_s == 'resolved_scale' && value.is_a?(Hash)
              target[key] = merge_resolved_scale_hash(target[key], value)
            elsif value.is_a?(Numeric)
              target[key] = target[key].to_f + value
              target[key] = target[key].to_i if target[key] == target[key].to_i
            elsif value.is_a?(Array)
              target[key] = Array(target[key]) + value
            elsif value.is_a?(Hash)
              target[key] = {} unless target[key].is_a?(Hash)
              merge_stats!(target[key], value)
            elsif !target.key?(key)
              target[key] = value
            end
          end
          target
        end

        def merge_resolved_scale_hash(current, candidate)
          return candidate.dup unless current.is_a?(Hash)
          cur_conf = (current.key?(:confidence) ? current[:confidence] : current['confidence']).to_f
          cand_conf = (candidate.key?(:confidence) ? candidate[:confidence] : candidate['confidence']).to_f
          cand_conf > cur_conf ? candidate.dup : current
        end
      end
    end
  end
end
