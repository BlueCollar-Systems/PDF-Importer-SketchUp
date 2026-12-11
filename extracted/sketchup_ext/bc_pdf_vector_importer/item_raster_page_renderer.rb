# Transparent whole-page rendering for native item Images. Ruby 2.2 compatible.
require 'digest'
require File.join(File.dirname(__FILE__), 'representation_fidelity')
require File.join(File.dirname(__FILE__), 'hidden_process')

module BlueCollarSystems
  module PDFVectorImporter
    module ItemRasterPageRenderer
      RENDERER = 'ghostscript_transparent_page_crop'.freeze
      # PDF's standard 14 fonts need not be embedded. Only these exact built-in
      # Ghostscript font programs are expected without a fidelity warning.
      STANDARD_FONT_PROGRAMS = {
        'Courier' => 'NimbusMonoPS-Regular', 'Courier-Bold' => 'NimbusMonoPS-Bold',
        'Courier-Oblique' => 'NimbusMonoPS-Italic', 'Courier-BoldOblique' => 'NimbusMonoPS-BoldItalic',
        'Helvetica' => 'NimbusSans-Regular', 'Helvetica-Bold' => 'NimbusSans-Bold',
        'Helvetica-Oblique' => 'NimbusSans-Italic', 'Helvetica-BoldOblique' => 'NimbusSans-BoldItalic',
        'Times-Roman' => 'NimbusRoman-Regular', 'Times-Bold' => 'NimbusRoman-Bold',
        'Times-Italic' => 'NimbusRoman-Italic', 'Times-BoldItalic' => 'NimbusRoman-BoldItalic',
        'Symbol' => 'StandardSymbolsPS', 'ZapfDingbats' => 'D050000L'
      }.freeze

      # A font the PDF names but does not carry is drawn with a built-in face.
      # Letter fonts keep the right characters in the right places; only the
      # letter shapes, weight or slant change, so the page is delivered with a
      # warning. Symbol, check-mark and barcode fonts do not: their codes would
      # come out as ordinary letters.
      SYMBOL_FONT_NAME = /symbol|ding|sorts|marlett|gdt|mt-?extra|barcode|code-?(?:39|93|128)|3of9|idautomation/i
      SYMBOL_FAMILY_NAME = /\ASymbol(?:MT)?(?:[,-].*)?\z/
      SYMBOL_PROGRAM = 'StandardSymbolsPS'.freeze
      PICTURE_PROGRAM = 'D050000L'.freeze

      def self.readable_replacement?(requested, rendered)
        return false if STANDARD_FONT_PROGRAMS.key?(requested) || rendered == PICTURE_PROGRAM
        return SYMBOL_FAMILY_NAME === requested if rendered == SYMBOL_PROGRAM
        (SYMBOL_FONT_NAME =~ requested).nil?
      end

      def self.arguments(executable, source, page, dpi, output)
        unless page.is_a?(Integer) && page > 0 && dpi.is_a?(Integer) && dpi > 0
          fail_contract('item Raster page and resolution must be positive integers')
        end
        [executable.to_s, '-dSAFER', '-dBATCH', '-dNOPAUSE',
         '-dPDFSTOPONWARNING', '-dPDFNOCIDFALLBACK',
         '-sDEVICE=pngalpha', "-r#{dpi}", '-dTextAlphaBits=4', '-dGraphicsAlphaBits=4',
         "-dFirstPage=#{page}", "-dLastPage=#{page}", '-o', output.to_s,
         '-f', source.to_s]
      end

      def self.plan(executable, source, page, dpi, output)
        if executable.to_s.empty? || !File.file?(executable.to_s)
          fail_contract('Ghostscript transparent page renderer is unavailable; repair the importer runtime')
        end
        { :engine => :ghostscript, :renderer => RENDERER,
          :executable => executable.to_s,
          :executable_sha256 => Digest::SHA256.file(executable.to_s).hexdigest,
          :environment => environment(executable),
          :output_path => output.to_s,
          :arguments => arguments(executable, source, page, dpi, output) }
      end

      # A verified argv is insufficient if inherited GS_OPTIONS can filter text
      # or GS_DLL / GS_LIB can replace the implementation and its ROM resources.
      # These overrides are passed only to this child; the host ENV is untouched.
      def self.environment(executable, inherited = ENV)
        result = {}
        inherited.keys.each { |key| result[key] = nil if key.upcase.start_with?('GS_') }
        result['GS_OPTIONS'] = ''
        result['GS_FONTPATH'] = ''
        separator = RUBY_PLATFORM =~ /mswin|mingw|cygwin/ ? ';' : ':'
        result['GS_LIB'] = "%rom%Resource/Init/#{separator}%rom%lib/"
        result['GS_DLL'] = nil
        if RUBY_PLATFORM =~ /mswin|mingw|cygwin/
          dll_name = File.basename(executable.to_s).downcase.include?('32') ? 'gsdll32.dll' : 'gsdll64.dll'
          dll = File.expand_path(File.join(File.dirname(executable.to_s), dll_name))
          result['GS_DLL'] = dll if File.file?(dll)
          system_root = inherited['SystemRoot'] || inherited['SYSTEMROOT']
          unless system_root.to_s.empty?
            result['PATH'] = File.join(system_root.to_s, 'System32')
          end
        end
        result
      end

      def self.ghostscript_command?(argv)
        Array(argv).map(&:to_s).include?('-sDEVICE=pngalpha')
      end

      # Exact allowlist: one original MediaBox canvas with original CropBox
      # clipping and intrinsic PDF rotation,
      # transparent RGBA device, requested DPI, and no extra PostScript code,
      # crop/fit/media overrides, or per-item rendering arguments.
      def self.verify_command!(argv, source, page, dpi)
        args = Array(argv).map(&:to_s)
        unless args.length == 16 && !args[0].empty? && !args[-3].empty? &&
               File.expand_path(args[-1]).downcase == File.expand_path(source.to_s).downcase &&
               args == arguments(args[0], args[-1], page, dpi, args[-3])
          fail_contract('item Raster Ghostscript command is not bound to one transparent MediaBox page')
        end
        true
      end

      def self.validate_result!(run, plan)
        unless run.is_a?(Hash) && run[:ok] == true && run[:exitstatus] == 0 &&
               !run[:timed_out] && run[:error].to_s.empty?
          output = run.is_a?(Hash) ? [run[:stdout], run[:stderr]].map(&:to_s).join("\n") : ''
          detail = output.each_line.find { |line| line =~ /\A\s*Error:/i }.to_s.strip
          if detail.empty? && run.is_a?(Hash)
            detail = run[:timed_out] ? 'renderer timed out' : run[:error].to_s.strip
          end
          detail = detail[0, 300]
          exit_code = run.is_a?(Hash) ? run[:exitstatus] : nil
          message = "transparent item Raster page renderer did not complete successfully (exit #{exit_code.inspect})"
          message += ": #{detail}" unless detail.empty?
          fail_contract(message)
        end
        substitutions = []
        [run[:stdout], run[:stderr]].each do |stream|
          stream.to_s.each_line do |line|
            match = /\ALoading font ([^\r\n]+) \(or substitute\) from %rom%Resource\/Font\/(\S+)\z/.match(line.chomp)
            if match
              requested, rendered = match.captures
              next if STANDARD_FONT_PROGRAMS[requested] == rendered
              if readable_replacement?(requested, rendered)
                substitutions << [requested, rendered]
                next
              end
              if SYMBOL_FONT_NAME =~ requested && !STANDARD_FONT_PROGRAMS.key?(requested)
                fail_contract("this page uses the symbol font #{requested[0, 100]}, which is not in the PDF; " \
                              "a replacement would show wrong symbols (#{line.strip[0, 300]})")
              end
            end
            if line =~ /\b(?:error|warning|unrecoverable|substitut\w*|repair\w*)\b/i
              fail_contract("transparent item Raster renderer reported unverified PDF interpretation: #{line.strip[0, 300]}")
            end
          end
        end
        output = plan[:output_path].to_s
        unless File.file?(output) && File.size(output) > 0
          fail_contract('transparent item Raster page PNG is missing or empty')
        end
        substitutions.uniq.each { |requested, rendered| yield(requested, rendered) } if block_given?
        true
      end

      def self.fail_contract(message)
        raise RepresentationFidelity::ContractError, message
      end

      # The one page render, started in the background while the import goes
      # on with other work, then collected when the first item needs it.
      # Same argv and environment as the synchronous CommandRunner.run; the
      # output goes to two log files in the render's own temp folder instead
      # of pipes, so nothing has to read while the import is busy. #result
      # answers in CommandRunner.run's shape, so validate_result! decides
      # exactly as before. #stop! ends the child (Esc, timeout, cleanup).
      #
      # On Windows the child starts through HiddenProcess: no console window
      # (closing one used to kill this render), and #stop! ends Ghostscript
      # and anything it started through its job object, with no taskkill
      # console. Process.spawn stays the fallback when that launcher cannot
      # start the command; #launcher says which one ran.
      class BackgroundRender
        POLL_SECONDS = 0.05
        STOP_WAIT_SECONDS = 5.0

        attr_reader :pid, :timeout_s, :stdout_path, :stderr_path, :launcher

        def self.monotonic
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        def initialize(args, environment, log_dir, timeout_s)
          cmd = Array(args).map { |value| value.to_s }
          raise ArgumentError, 'background render needs a command' if cmd.empty?
          @timeout_s = timeout_s.to_f
          @timeout_s = 180.0 unless @timeout_s > 0.0
          @stdout_path = File.join(log_dir.to_s, 'render_stdout.txt')
          @stderr_path = File.join(log_dir.to_s, 'render_stderr.txt')
          @status = nil
          @timed_out = false
          @stopped = false
          @killed = false
          @error = nil
          @started_at = self.class.monotonic
          @hidden = start_hidden(cmd, environment)
          if @hidden
            @pid = @hidden.pid
            @launcher = HiddenProcess::LAUNCHER
            return
          end
          @launcher = HiddenProcess::RUBY_LAUNCHER
          spawn_args = environment.nil? ? cmd : [environment] + cmd
          @pid = Process.spawn(
            *spawn_args,
            :in => File::NULL,
            :out => [@stdout_path, 'w'],
            :err => [@stderr_path, 'w']
          )
        end

        def elapsed_s
          self.class.monotonic - @started_at
        end

        # Non-blocking: true once the child has exited and been reaped.
        def finished?
          return true if @status || @stopped
          return hidden_finished? if @hidden
          reaped = Process.wait(@pid, Process::WNOHANG)
          @status = $? if reaped
          !@status.nil?
        rescue Errno::ECHILD
          @stopped = true
          @error ||= 'background render process was already reaped'
          true
        end

        def running?
          !finished?
        end

        # True once the child has exited and its exit status was collected.
        def exited?
          finished? && !@status.nil?
        end

        # Blocks until the child exits or its time is up. tick (optional) is
        # called between polls; an exception from it (Esc) stops the child
        # before it propagates.
        def wait!(tick = nil)
          until finished?
            if elapsed_s >= @timeout_s
              @timed_out = true
              stop!
              break
            end
            tick.call if tick
            sleep(POLL_SECONDS)
          end
          result
        rescue Exception
          stop!
          raise
        end

        # Ends the child if it is still running and reaps it. Safe to call
        # more than once.
        def stop!
          return true if finished?
          # Windows may report a killed child with exit code 0; a stopped
          # render is never a successful one.
          @killed = true
          @error ||= 'background render was stopped before it finished'
          return stop_hidden! if @hidden
          begin
            Process.kill('KILL', @pid)
          rescue StandardError
            nil
          end
          unless reaped_within?(STOP_WAIT_SECONDS)
            kill_tree!
            reaped_within?(STOP_WAIT_SECONDS)
          end
          @stopped = true
          true
        end

        def result
          ok = !@timed_out && !@killed && @status &&
            @status.respond_to?(:success?) && @status.success?
          {
            :ok => ok ? true : false,
            :timed_out => @timed_out,
            :exitstatus => @status && @status.respond_to?(:exitstatus) ?
              @status.exitstatus : nil,
            :stdout => read_log(@stdout_path),
            :stderr => read_log(@stderr_path),
            :error => @timed_out ? nil : (ok ? nil : @error)
          }
        end

        private

        # nil when the hidden launcher cannot start the command (nothing ran).
        def start_hidden(cmd, environment)
          return nil unless HiddenProcess.windows_platform?
          child = HiddenProcess.start(
            cmd, :env => environment, :stdout_path => @stdout_path,
                 :stderr_path => @stderr_path, :truncate => true
          )
          HiddenProcess.record_launch(:hidden, 'Raster.item_page.background', child.job_note)
          child
        rescue StandardError => error
          HiddenProcess.record_launch(:fallback, 'Raster.item_page.background', error.message)
          nil
        end

        def hidden_finished?
          return false unless @hidden.wait(0)
          # Programs Ghostscript left running are ended before the logs are read.
          @hidden.settle!(STOP_WAIT_SECONDS)
          @status = HiddenProcess::Status.new(@hidden.exit_code, @pid)
          @hidden.close
          true
        rescue HiddenProcess::WaitError => error
          @stopped = true
          @error ||= "background render exit could not be read: #{error.message}"
          @hidden.close
          true
        end

        # Ends Ghostscript and everything it started (its job) and waits,
        # bounded, for that to be verified. Closing the job handle afterwards
        # ends anything still left.
        def stop_hidden!
          begin
            @hidden.terminate!
            if @hidden.settle!(STOP_WAIT_SECONDS)
              @status = HiddenProcess::Status.new(@hidden.exit_code, @pid)
            else
              @error += '; its exit could not be verified within the stop wait'
            end
          rescue StandardError => error
            @error += "; its exit could not be verified: #{error.message}"
          end
          @hidden.close
          @stopped = true
          true
        end

        def reaped_within?(seconds)
          deadline = self.class.monotonic + seconds
          until finished?
            return false if self.class.monotonic >= deadline
            sleep(POLL_SECONDS)
          end
          true
        end

        def kill_tree!
          if RUBY_PLATFORM =~ /mswin|mingw|cygwin/
            system('taskkill', '/PID', @pid.to_s, '/T', '/F',
                   :out => File::NULL, :err => File::NULL)
          else
            Process.kill('KILL', @pid)
          end
        rescue StandardError
          nil
        end

        def read_log(path)
          return '' unless File.file?(path)
          text = File.binread(path)
          text.force_encoding(Encoding::UTF_8)
          text = text.scrub('?') unless text.valid_encoding?
          text
        rescue StandardError
          ''
        end
      end
    end
  end
end
