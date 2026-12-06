# bc_pdf_vector_importer/hidden_process.rb
# Starts console helper programs without a window on Windows.
# Ruby 2.2 compatible (SketchUp Make 2017).
#
# Copyright 2024-2026 BlueCollar Systems — BUILT. NOT BOUGHT.
#
# WHY THIS EXISTS
# ---------------
# SketchUp is a window program with no console. When it starts a console
# program (Ghostscript, the Poppler tools, the PNG decoder, where, PowerShell)
# through Ruby's Process.spawn, Open3, system or backticks, Windows gives that
# child a NEW console, and on Windows 11 that console shows as a Windows
# Terminal window titled with the helper's path. Closing that window by
# accident kills the helper in the middle of its step. Ruby's own launchers
# call CreateProcessW without CREATE_NO_WINDOW and have no option for it, so
# this module calls kernel32 itself through Fiddle (in the standard library of
# every SketchUp Ruby, 2.2.4 through 3.2+).
#
# One launch:
#   * CreateProcessW with CREATE_NO_WINDOW (the child's console has no window,
#     and console programs it starts share that console, so they stay hidden
#     too), CREATE_SUSPENDED and CREATE_UNICODE_ENVIRONMENT;
#   * standard input from NUL, standard output and error into two files this
#     module creates; only those three handles are inherited
#     (PROC_THREAD_ATTRIBUTE_HANDLE_LIST), never other SketchUp handles;
#   * the suspended child joins a job object (KILL_ON_JOB_CLOSE) before its
#     first instruction runs, so a time limit, Esc or cleanup ends the helper
#     and every program it started with TerminateJobObject, and no taskkill
#     console is needed. A host that refuses the job (an old Windows inside
#     another job) still runs the helper; a stop then ends only the helper
#     itself, and the result and the log say so;
#   * the wait polls WaitForSingleObject in short slices and pulses the import
#     heartbeat between them, so SketchUp keeps answering Windows.
#
# Anything this module cannot do (not Windows, not 64-bit, Fiddle or a
# kernel32 function missing, a program that is not a .exe or .com it can find,
# an argument it cannot encode, CreateProcessW refusing) raises Unsupported
# BEFORE any child runs, and the caller uses its previous Ruby launcher (and
# logs which one ran). BC_PDF_HIDDEN_HELPERS=0 turns this launcher off.

require File.join(File.dirname(__FILE__), 'safe_temp')

module BlueCollarSystems
  module PDFVectorImporter
    module HiddenProcess
      LAUNCHER = 'kernel32_hidden'.freeze
      RUBY_LAUNCHER = 'ruby_launcher'.freeze
      DISABLE_ENV = 'BC_PDF_HIDDEN_HELPERS'.freeze

      # Nothing was started; the caller may use its previous launcher.
      class Unsupported < StandardError; end
      # The child's state could not be read (its exit is unverified).
      class WaitError < StandardError; end
      # capture3: the helper ran, but its result cannot be trusted.
      class CaptureError < StandardError; end

      POLL_MS = 25
      REAP_SECONDS = 2.0
      LEFTOVER_GRACE_SECONDS = 0.5
      KILLED_EXIT_CODE = 1
      MAX_COMMAND_LINE_CHARS = 32_766

      CREATE_SUSPENDED = 0x00000004
      CREATE_UNICODE_ENVIRONMENT = 0x00000400
      EXTENDED_STARTUPINFO_PRESENT = 0x00080000
      CREATE_NO_WINDOW = 0x08000000
      STARTF_USESHOWWINDOW = 0x00000001
      STARTF_USESTDHANDLES = 0x00000100
      SW_HIDE = 0
      GENERIC_READ = 0x80000000
      GENERIC_WRITE = 0x40000000
      FILE_SHARE_READ = 0x00000001
      FILE_SHARE_WRITE = 0x00000002
      CREATE_NEW = 1
      CREATE_ALWAYS = 2
      OPEN_EXISTING = 3
      FILE_ATTRIBUTE_NORMAL = 0x00000080
      INVALID_HANDLE_VALUE = -1
      WAIT_OBJECT_0 = 0x00000000
      WAIT_TIMEOUT = 0x00000102
      JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION = 0x00000400
      JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000
      JOB_OBJECT_BASIC_ACCOUNTING_INFORMATION = 1
      JOB_OBJECT_EXTENDED_LIMIT_INFORMATION = 9
      PROC_THREAD_ATTRIBUTE_HANDLE_LIST = 0x00020002

      # x64 layouts (this launcher refuses any other pointer size).
      SECURITY_ATTRIBUTES_PACK = 'L x4 Q L x4'.freeze
      SECURITY_ATTRIBUTES_BYTES = 24
      STARTUPINFO_PACK = 'L x4 Q3 L8 S2 x4 Q q3'.freeze
      STARTUPINFO_BYTES = 104
      STARTUPINFOEX_BYTES = 112
      PROCESS_INFORMATION_BYTES = 24
      JOB_EXTENDED_LIMIT_BYTES = 144
      JOB_LIMIT_FLAGS_OFFSET = 16
      JOB_ACCOUNTING_BYTES = 48
      JOB_ACTIVE_PROCESSES_OFFSET = 40

      # name => [argument types, return type]; p = pointer/String, i = 32-bit
      # DWORD/BOOL/int, h = pointer-sized integer (HANDLE, SIZE_T), v = void.
      FUNCTIONS = {
        'CreateProcessW' => [%w[p p p p i i p p p p], 'i'],
        'CreateFileW' => [%w[p i i p i i h], 'h'],
        'CloseHandle' => [%w[h], 'i'],
        'CreateJobObjectW' => [%w[p p], 'h'],
        'SetInformationJobObject' => [%w[h i p i], 'i'],
        'QueryInformationJobObject' => [%w[h i p i p], 'i'],
        'AssignProcessToJobObject' => [%w[h h], 'i'],
        'TerminateJobObject' => [%w[h i], 'i'],
        'TerminateProcess' => [%w[h i], 'i'],
        'ResumeThread' => [%w[h], 'i'],
        'WaitForSingleObject' => [%w[h i], 'i'],
        'GetExitCodeProcess' => [%w[h p], 'i'],
        'GetEnvironmentStringsW' => [[], 'h'],
        'FreeEnvironmentStringsW' => [%w[h], 'i'],
        'lstrlenW' => [%w[h], 'i'],
        'GetLastError' => [[], 'i'],
        'InitializeProcThreadAttributeList' => [%w[h i i p], 'i'],
        'UpdateProcThreadAttribute' => [%w[h i h h h h h], 'i'],
        'DeleteProcThreadAttributeList' => [%w[h], 'v']
      }.freeze

      WIDE_NUL = "\0\0".dup.force_encoding(Encoding::BINARY).freeze
      CRLF = "\r\n".dup.force_encoding(Encoding::BINARY).freeze
      CR = "\r".dup.force_encoding(Encoding::BINARY).freeze
      LF = "\n".dup.force_encoding(Encoding::BINARY).freeze

      # What Open3.capture3 hands back as a status.
      Status = Struct.new(:exitstatus, :pid) do
        def success?
          exitstatus == 0
        end

        def exited?
          true
        end

        def signaled?
          false
        end
      end

      # The bound kernel32 functions. The DLL handle and every
      # Fiddle::Function stay referenced here for the whole session, so
      # nothing is freed while a call runs.
      class Api
        attr_reader :fiddle

        def initialize(fiddle, library, functions)
          @fiddle = fiddle
          @library = library
          @functions = functions
        end

        def call(name, *args)
          @functions.fetch(name).call(*args)
        end

        # The Win32 error of the call just made: Ruby 3 keeps it in
        # Fiddle.win32_last_error, Ruby 2.2 leaves it in GetLastError. Read
        # it immediately after the failing call.
        def last_error
          code = 0
          code = @fiddle.win32_last_error.to_i if @fiddle.respond_to?(:win32_last_error)
          code = @functions.fetch('GetLastError').call.to_i if code == 0
          code & 0xFFFFFFFF
        rescue StandardError
          0
        end

        def malloc(bytes)
          @fiddle.malloc(bytes)
        end

        def free(address)
          @fiddle.free(address) if address && address != 0
        end

        def write(address, bytes)
          @fiddle.const_get(:Pointer).new(address)[0, bytes.bytesize] = bytes
        end

        def read(address, length)
          @fiddle.const_get(:Pointer).new(address)[0, length]
        end
      end

      # A started helper. Owns its process handle and (when the helper could
      # join one) its job handle until #close.
      class Child
        attr_reader :pid, :exit_code, :job_note

        def initialize(api, process, pid, job, job_note)
          @api = api
          @process = process
          @pid = pid
          @job = job
          @job_note = job_note
          @exit_code = nil
        end

        # True when the helper and everything it starts can be stopped as a
        # group (it joined a job object).
        def job?
          !@job.nil?
        end

        def exited?
          !@exit_code.nil?
        end

        # True once the helper has exited (its exit code is then known).
        # Blocks at most milliseconds.
        def wait(milliseconds = 0)
          return true if exited?
          raise WaitError, 'helper process handle is already closed' unless @process
          ms = milliseconds.to_i
          ms = 0 if ms < 0
          ms = 0x7FFFFFFF if ms > 0x7FFFFFFF
          result = @api.call('WaitForSingleObject', @process, ms) & 0xFFFFFFFF
          if result == WAIT_OBJECT_0
            code = HiddenProcess.buffer(4)
            if @api.call('GetExitCodeProcess', @process, code) == 0
              raise WaitError, "GetExitCodeProcess failed: Win32 error #{@api.last_error}"
            end
            @exit_code = code.unpack('L').first
            true
          elsif result == WAIT_TIMEOUT
            false
          else
            raise WaitError, "WaitForSingleObject failed: Win32 error #{@api.last_error}"
          end
        end

        # Processes of the helper's job still running, or nil without a job
        # (or when the job cannot be read).
        def active_processes
          return nil unless @job
          info = HiddenProcess.buffer(JOB_ACCOUNTING_BYTES)
          if @api.call('QueryInformationJobObject', @job,
                       JOB_OBJECT_BASIC_ACCOUNTING_INFORMATION, info,
                       JOB_ACCOUNTING_BYTES, 0) == 0
            return nil
          end
          info[JOB_ACTIVE_PROCESSES_OFFSET, 4].unpack('L').first
        end

        # The helper has exited and, with a job, nothing it started is left.
        def tree_gone?
          return false unless exited?
          return true unless @job
          active_processes == 0
        end

        # Ends the helper and every program it started (its job), or only the
        # helper when it could not join a job. A handle-based kill: no process
        # id is ever reused by mistake.
        def terminate!(code = KILLED_EXIT_CODE)
          if @job && @api.call('TerminateJobObject', @job, code) != 0
            return true
          end
          return false unless @process
          @api.call('TerminateProcess', @process, code) != 0
        end

        # Waits at most seconds for the helper to exit and, with a job, for
        # every program it started to be gone. The helper's console host
        # (conhost.exe, in the job too) needs a few milliseconds after the
        # helper exits, so anything still running after LEFTOVER_GRACE_SECONDS
        # is ended. True when that is verified.
        def settle!(seconds)
          now = HiddenProcess.clock
          deadline = now + seconds.to_f
          grace_end = nil
          stopped_leftovers = false
          loop do
            left_ms = ((deadline - HiddenProcess.clock) * 1000.0).ceil
            if wait([[left_ms, POLL_MS].min, 0].max)
              return true if tree_gone?
              now = HiddenProcess.clock
              grace_end ||= [now + LEFTOVER_GRACE_SECONDS, deadline].min
              if now >= grace_end && !stopped_leftovers
                stopped_leftovers = true
                @leftovers_stopped = true
                terminate!
              end
              return false if now >= deadline
              sleep(0.005)
            elsif HiddenProcess.clock >= deadline
              return false
            end
          end
        end

        # True when settle! had to end programs the helper left running.
        def leftovers_stopped?
          @leftovers_stopped == true
        end

        # Closes the handles. Closing the job ends anything still running in
        # it (KILL_ON_JOB_CLOSE). Safe to call more than once.
        def close
          job = @job
          process = @process
          if job
            active = active_processes
            @api.call('TerminateJobObject', job, KILLED_EXIT_CODE) if active.nil? || active > 0
          end
          @job = nil
          @process = nil
          @api.call('CloseHandle', job) if job
          @api.call('CloseHandle', process) if process
          true
        end
      end

      @api = nil
      @api_attempted = false
      @api_failure = nil
      @logged = {}
      @counts = Hash.new(0)

      def self.clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def self.buffer(bytes)
        ("\0" * bytes).force_encoding(Encoding::BINARY)
      end

      def self.windows_platform?
        !(RUBY_PLATFORM =~ /mswin|mingw|cygwin/i).nil?
      end

      def self.disabled?
        ENV[DISABLE_ENV].to_s.strip == '0'
      end

      def self.available?
        unavailable_reason.nil?
      end

      # nil when the hidden launcher can be used, otherwise why not.
      def self.unavailable_reason
        return 'not Windows' unless windows_platform?
        return "turned off by #{DISABLE_ENV}=0" if disabled?
        return nil if api
        @api_failure || 'kernel32 functions are unavailable'
      end

      # Forgets the loaded functions so the next use loads them again (tests).
      def self.reset!
        @api = nil
        @api_attempted = false
        @api_failure = nil
        @logged = {}
        true
      end

      def self.api
        return @api if @api_attempted
        @api_attempted = true
        @api = load_api
      rescue LoadError, StandardError => error
        @api_failure = "#{error.class}: #{error.message}"
        @api = nil
      end

      # WINAPI is stdcall on 32-bit Windows; Windows x64 has one calling
      # convention, Fiddle::Function::DEFAULT (same rule as User32Loader).
      def self.windows_api_abi(fiddle)
        function_class = fiddle.const_get(:Function)
        if function_class.const_defined?(:STDCALL)
          function_class.const_get(:STDCALL)
        elsif fiddle.const_get(:SIZEOF_VOIDP) == 8
          function_class.const_get(:DEFAULT)
        else
          raise LoadError, 'Fiddle Windows stdcall ABI is unavailable'
        end
      end

      # fiddle: injected by tests; the real Fiddle otherwise.
      def self.load_api(fiddle = nil)
        if fiddle.nil?
          require 'fiddle'
          fiddle = Fiddle
        end
        pointer_size = fiddle.const_get(:SIZEOF_VOIDP)
        unless pointer_size == 8
          raise LoadError, "hidden helper launch supports 64-bit SketchUp only (pointer size #{pointer_size})"
        end
        types = {
          'p' => fiddle.const_get(:TYPE_VOIDP), 'i' => fiddle.const_get(:TYPE_INT),
          'h' => fiddle.const_get(:TYPE_INTPTR_T), 'v' => fiddle.const_get(:TYPE_VOID)
        }
        function_class = fiddle.const_get(:Function)
        abi = windows_api_abi(fiddle)
        system_root = ENV['SystemRoot'].to_s
        system_root = 'C:/Windows' if system_root.empty?
        library = fiddle.dlopen(File.join(system_root, 'System32', 'kernel32.dll'))
        functions = {}
        FUNCTIONS.each do |name, signature|
          functions[name] = function_class.new(
            library[name], signature[0].map { |type| types.fetch(type) },
            types.fetch(signature[1]), abi
          )
        end
        Api.new(fiddle, library, functions)
      end

      # How many helpers each launcher started this session.
      def self.launch_counts
        @counts.dup
      end

      def self.log_once(level, key, message)
        return false if @logged[key]
        @logged[key] = true
        log(level, message)
      end

      def self.log(level, message)
        if defined?(Logger) && Logger.respond_to?(level)
          Logger.send(level, 'HiddenProcess', message)
        end
        true
      rescue StandardError
        false
      end

      # Records which launcher started a helper (log + counts).
      def self.record_launch(kind, context, detail = nil)
        @counts[kind] += 1
        if kind == :hidden
          log_once(:info, :hidden,
                   'helper programs start without a window ' \
                   '(kernel32 CreateProcessW, CREATE_NO_WINDOW, job object)')
          if detail
            log_once(:warn, [:job, detail],
                     'helper programs could not join a job object ' \
                     "(#{detail}); a time limit or Esc stops only the helper " \
                     'itself, not programs it started')
          end
        elsif windows_platform?
          log_once(:warn, [:fallback, context.to_s, detail.to_s],
                   "#{context}: helper started with Ruby's launcher, so " \
                   "Windows may show a console window for it (#{detail})")
        end
        true
      rescue StandardError
        false
      end

      # --- arguments, program and environment --------------------------------

      def self.dword(value)
        value >= 0x80000000 ? value - 0x100000000 : value
      end

      def self.utf8(value)
        text = value.to_s
        if text.encoding == Encoding::BINARY || text.encoding == Encoding::US_ASCII
          copy = text.dup.force_encoding(Encoding::UTF_8)
          raise Unsupported, 'an argument is not valid text' unless copy.valid_encoding?
          return copy
        end
        result = text.encode(Encoding::UTF_8)
        raise Unsupported, 'an argument is not valid text' unless result.valid_encoding?
        result
      rescue EncodingError => error
        raise Unsupported, "an argument cannot be converted to Unicode (#{error.class})"
      end

      def self.wide(text)
        utf8(text).encode(Encoding::UTF_16LE).force_encoding(Encoding::BINARY)
      end

      # One argument quoted the way the Microsoft C runtime (and
      # CommandLineToArgvW) splits it back: backslashes are literal unless
      # they precede a quote or the closing quote. Like Ruby's own spawn, an
      # argument with a single quote is quoted too, because a Ruby child
      # (ruby.exe) also treats ' as a quote character.
      def self.quote_argument(argument)
        text = utf8(argument)
        return text if !text.empty? && text !~ /[ \t\n\v"']/
        quoted = '"'.dup
        backslashes = 0
        text.each_char do |char|
          if char == '\\'
            backslashes += 1
          elsif char == '"'
            quoted << ('\\' * (backslashes * 2 + 1)) << '"'
            backslashes = 0
          else
            quoted << ('\\' * backslashes) << char
            backslashes = 0
          end
        end
        quoted << ('\\' * (backslashes * 2)) << '"'
      end

      # argv[0] follows a different rule (no escapes, quotes only group), and
      # a Windows file name never contains a quote.
      def self.command_line(argv)
        program = utf8(argv.first)
        raise Unsupported, 'the program name is empty' if program.empty?
        if program.include?('"') || program.include?("\0")
          raise Unsupported, 'the program name cannot be quoted'
        end
        parts = [program =~ /[ \t']/ ? "\"#{program}\"" : program]
        argv.drop(1).each do |argument|
          text = utf8(argument)
          raise Unsupported, 'an argument contains a NUL character' if text.include?("\0")
          parts << quote_argument(text)
        end
        line = parts.join(' ')
        if line.encode(Encoding::UTF_16LE).bytesize / 2 > MAX_COMMAND_LINE_CHARS
          raise Unsupported, 'the command line is longer than Windows allows'
        end
        line
      end

      # Directories Ruby's spawn would search: the child's PATH override when
      # one is given (as Ruby does), otherwise this process's PATH.
      def self.search_directories(overrides)
        key = overrides.is_a?(Hash) ? overrides.keys.find { |name| name.to_s.casecmp('PATH') == 0 } : nil
        value = key ? overrides[key] : ENV['PATH']
        value.to_s.split(';').map { |dir| dir.strip.delete('"') }.reject { |dir| dir.empty? }
      end

      def self.executable_candidates(path)
        extension = File.extname(path).downcase
        return [path] if extension == '.exe' || extension == '.com'
        return [path + '.exe', path + '.com'] if extension.empty?
        []
      end

      # The full path of the .exe/.com that would run, or nil (batch files,
      # scripts and anything not found go to the previous launcher).
      def self.resolve_program(program, overrides = nil)
        name = program.to_s
        return nil if name.empty? || name.include?("\0")
        explicit = !(name =~ /[\\\/]/).nil? || !(name =~ /\A[A-Za-z]:/).nil?
        candidates = if explicit
                       executable_candidates(File.expand_path(name))
                     else
                       search_directories(overrides).flat_map do |dir|
                         executable_candidates(File.join(dir, name))
                       end
                     end
        found = candidates.find { |path| File.file?(path) }
        found ? File.expand_path(found) : nil
      rescue StandardError
        nil
      end

      def self.environment_sort_key(name)
        wide(name.tr('a-z', 'A-Z')).unpack('v*')
      end

      # This process's environment exactly as Windows holds it:
      # [[name for comparison, raw UTF-16LE "name=value"], ...].
      def self.inherited_environment(api)
        base = api.call('GetEnvironmentStringsW').to_i
        raise Unsupported, 'GetEnvironmentStringsW failed' if base == 0
        entries = []
        begin
          offset = 0
          loop do
            chars = api.call('lstrlenW', base + offset).to_i
            break if chars <= 0
            raw = api.read(base + offset, chars * 2).force_encoding(Encoding::BINARY)
            offset += (chars + 1) * 2
            text = raw.dup.force_encoding(Encoding::UTF_16LE).encode(
              Encoding::UTF_8, :invalid => :replace, :undef => :replace
            )
            # "=C:=C:\dir" style entries have a name that starts with '='.
            split = text.index('=', 1)
            entries << [split ? text[0, split] : text, raw]
            raise Unsupported, 'the environment block is unreasonably large' if entries.length > 65_536
          end
        ensure
          api.call('FreeEnvironmentStringsW', base)
        end
        entries
      end

      # The child's environment block for CommandRunner-style overrides
      # (String names; a nil value removes the variable), or nil to inherit
      # this process's block unchanged.
      def self.environment_block(api, overrides)
        return nil if overrides.nil?
        unless overrides.is_a?(Hash)
          raise Unsupported, 'environment overrides must be a Hash'
        end
        entries = inherited_environment(api)
        overrides.each do |key, value|
          name = utf8(key)
          if name.empty? || name.include?('=') || name.include?("\0")
            raise Unsupported, 'an environment variable name is not valid'
          end
          entries = entries.reject { |entry| entry[0].casecmp(name) == 0 }
          next if value.nil?
          text = utf8(value)
          raise Unsupported, 'an environment value contains a NUL character' if text.include?("\0")
          entries << [name, wide("#{name}=#{text}")]
        end
        sorted = entries.sort_by { |entry| environment_sort_key(entry[0]) }
        block = sorted.map { |entry| entry[1] + WIDE_NUL }.join
        block = WIDE_NUL.dup if block.empty?
        (block + WIDE_NUL).force_encoding(Encoding::BINARY)
      end

      # --- start -------------------------------------------------------------

      # Starts cmd (an Array of Strings, no shell) hidden.
      #   :env         => nil, or { String => String/nil } overrides
      #   :stdout_path => file for the child's standard output
      #   :stderr_path => file for the child's standard error
      #   :truncate    => true replaces existing files (default: they must
      #                   not exist yet)
      # Returns a running Child. Raises Unsupported when nothing was started.
      def self.start(cmd, options = {})
        raise Unsupported, (unavailable_reason || 'hidden launcher unavailable') unless available?
        argv = Array(cmd).map { |value| value.to_s }
        raise Unsupported, 'empty command' if argv.empty?
        application = resolve_program(argv.first, options[:env])
        unless application
          raise Unsupported, "#{File.basename(argv.first.to_s)} is not a .exe or .com program on this computer"
        end
        api = self.api
        line = command_line(argv)
        environment = environment_block(api, options[:env])
        launch(api, application, line, environment, options)
      end

      def self.open_handle(api, path, access, share, security, disposition)
        name = path.to_s
        raise Unsupported, 'an output path is missing' if name.empty?
        name = File.expand_path(name).tr('/', '\\') unless name == 'NUL'
        handle = api.call('CreateFileW', wide(name) + WIDE_NUL, dword(access), share,
                          security, disposition, FILE_ATTRIBUTE_NORMAL, 0).to_i
        if handle == INVALID_HANDLE_VALUE || handle == 0
          raise Unsupported, "cannot open #{File.basename(name)} for the helper: Win32 error #{api.last_error}"
        end
        handle
      end

      def self.create_job(api)
        job = api.call('CreateJobObjectW', 0, 0).to_i
        return [nil, "CreateJobObjectW failed: Win32 error #{api.last_error}"] if job == 0
        info = buffer(JOB_EXTENDED_LIMIT_BYTES)
        info[JOB_LIMIT_FLAGS_OFFSET, 4] = [
          JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION
        ].pack('L')
        note = nil
        if api.call('SetInformationJobObject', job, JOB_OBJECT_EXTENDED_LIMIT_INFORMATION,
                    info, JOB_EXTENDED_LIMIT_BYTES) == 0
          # Still stoppable as a group with TerminateJobObject.
          note = "SetInformationJobObject failed: Win32 error #{api.last_error}"
        end
        [job, note]
      end

      # An attribute list that limits inheritance to exactly these handles.
      # Returns [list address, handle array address] or [nil, nil].
      def self.inherit_only(api, handles)
        size = buffer(8)
        api.call('InitializeProcThreadAttributeList', 0, 1, 0, size)
        bytes = size.unpack('Q').first.to_i
        return [nil, nil] unless bytes > 0 && bytes < 65_536
        list = api.malloc(bytes)
        array = api.malloc(8 * handles.length)
        api.write(array, handles.pack('q*'))
        if api.call('InitializeProcThreadAttributeList', list, 1, 0, size) == 0
          api.free(list)
          api.free(array)
          return [nil, nil]
        end
        if api.call('UpdateProcThreadAttribute', list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                    array, 8 * handles.length, 0, 0) == 0
          api.call('DeleteProcThreadAttributeList', list)
          api.free(list)
          api.free(array)
          return [nil, nil]
        end
        [list, array]
      end

      def self.release_attribute_list(api, list, array)
        api.call('DeleteProcThreadAttributeList', list) if list
        api.free(list) if list
        api.free(array) if array
      end

      # Returns [process handle, thread handle, process id], or
      # [nil, nil, Win32 error] when CreateProcessW refused.
      def self.create_process(api, application, line, environment, standard, list)
        flags = CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED
        values = [
          0, 0, 0,                        # lpReserved, lpDesktop, lpTitle
          0, 0, 0, 0, 0, 0, 0,            # dwX .. dwFillAttribute
          STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW,
          SW_HIDE, 0,                     # wShowWindow, cbReserved2
          0                               # lpReserved2
        ] + standard
        startup = if list
                    flags |= EXTENDED_STARTUPINFO_PRESENT
                    ([STARTUPINFOEX_BYTES] + values + [list]).pack(STARTUPINFO_PACK + ' Q')
                  else
                    ([STARTUPINFO_BYTES] + values).pack(STARTUPINFO_PACK)
                  end
        information = buffer(PROCESS_INFORMATION_BYTES)
        command = wide(line) + WIDE_NUL # writable: CreateProcessW may edit it
        program = wide(application.tr('/', '\\')) + WIDE_NUL
        created = api.call('CreateProcessW', program, command, 0, 0, 1, flags,
                           environment || 0, 0, startup, information)
        return [nil, nil, api.last_error] if created == 0
        information.unpack('q q L')
      end

      def self.launch(api, application, line, environment, options)
        security = [SECURITY_ATTRIBUTES_BYTES, 0, 1].pack(SECURITY_ATTRIBUTES_PACK)
        handles = []
        job = nil
        list = nil
        array = nil
        process = nil
        thread = nil
        child = nil
        begin
          handles << open_handle(api, 'NUL', GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                 security, OPEN_EXISTING)
          disposition = options[:truncate] ? CREATE_ALWAYS : CREATE_NEW
          [options[:stdout_path], options[:stderr_path]].each do |path|
            handles << open_handle(api, path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                   security, disposition)
          end
          job, job_note = create_job(api)
          list, array = inherit_only(api, handles)
          process, thread, pid = create_process(api, application, line, environment, handles, list)
          if process.nil? && list
            # Retry once with plain inheritance before giving up.
            release_attribute_list(api, list, array)
            list = array = nil
            process, thread, pid = create_process(api, application, line, environment, handles, nil)
          end
          # On failure the third value is the Win32 error.
          raise Unsupported, "CreateProcessW failed: Win32 error #{pid}" if process.nil?
          if job && api.call('AssignProcessToJobObject', job, process) == 0
            job_note = "AssignProcessToJobObject failed: Win32 error #{api.last_error}"
            api.call('CloseHandle', job)
            job = nil
          end
          if (api.call('ResumeThread', thread) & 0xFFFFFFFF) == 0xFFFFFFFF
            failure = api.last_error
            # The child never ran a single instruction.
            api.call('TerminateProcess', process, KILLED_EXIT_CODE)
            api.call('WaitForSingleObject', process, 2000)
            api.call('CloseHandle', thread)
            api.call('CloseHandle', process)
            process = thread = nil
            raise Unsupported, "ResumeThread failed: Win32 error #{failure}"
          end
          api.call('CloseHandle', thread)
          thread = nil
          child = Child.new(api, process, pid, job, job ? nil : job_note)
          job = nil # the child owns it now
          child
        ensure
          if process && child.nil?
            # Anything unexpected before the hand-over: the child is still
            # suspended (or was never handed to a caller), so end it here and
            # wait, bounded, until it has let go of the capture files.
            api.call('TerminateProcess', process, KILLED_EXIT_CODE)
            api.call('WaitForSingleObject', process, 2000)
            api.call('CloseHandle', thread) if thread
            api.call('CloseHandle', process)
          end
          # The child holds its own copies of the three inherited handles.
          handles.each { |handle| api.call('CloseHandle', handle) }
          release_attribute_list(api, list, array)
          api.call('CloseHandle', job) if job
        end
      end

      # --- synchronous capture ---------------------------------------------

      def self.terminal_error?(error)
        !error.is_a?(StandardError) ||
          (defined?(ImportRunControl::ImportCancelled) && error.is_a?(ImportRunControl::ImportCancelled)) ||
          (defined?(ImportRunControl::ResumeMismatch) && error.is_a?(ImportRunControl::ResumeMismatch))
      end

      def self.pulse(label)
        if label && defined?(ImportRunControl) && ImportRunControl.respond_to?(:heartbeat!)
          ImportRunControl.heartbeat!(label)
        end
      end

      # binary: the exact bytes, always ASCII-8BIT (what the SketchUp
      # 2017/2018 file capture always returned). Otherwise the newlines
      # Open3 handed callers on SketchUp 2019+: Ruby reads Windows pipes in
      # text mode, where CRLF and a lone CR both become LF (checked on Ruby
      # 2.2.4 and 3.4), so callers keep seeing the text they parsed before.
      # That text is UTF-8 when valid, else ASCII-8BIT so text matching
      # never meets an invalid string.
      def self.tag_output(bytes, binary)
        text = bytes.to_s.dup.force_encoding(Encoding::BINARY)
        return text if binary
        text = universal_newlines(text)
        utf8 = text.dup.force_encoding(Encoding::UTF_8)
        utf8.valid_encoding? ? utf8 : text
      end

      def self.universal_newlines(bytes)
        bytes.to_s.dup.force_encoding(Encoding::BINARY).gsub(CRLF, LF).gsub(CR, LF)
      end

      def self.remove_capture(directory, paths)
        paths.each { |path| File.delete(path) if File.exist?(path) }
        Dir.rmdir(directory) if directory && File.directory?(directory)
      rescue StandardError
        nil
      end

      # Runs cmd hidden and captures both streams exactly (two files, no
      # pipes). options:
      #   :env       => CommandRunner-style overrides (or nil)
      #   :timeout_s => seconds before the helper and its programs are ended
      #                 (nil: no limit)
      #   :heartbeat => ImportRunControl heartbeat label (default
      #                 :external_program); nil turns the pulse off
      #   :binary    => true keeps both streams ASCII-8BIT
      #   :context   => log context
      #   :details   => a Hash this fills with :launcher, :pid, :job,
      #                 :job_note, :leftovers_stopped, :retained,
      #                 :fallback_reason
      # Returns nil when the hidden launcher cannot start cmd (nothing ran;
      # use the previous launcher). Otherwise CommandRunner.run's shape:
      #   { :ok, :timed_out, :exitstatus, :stdout, :stderr, :error }
      # Esc / resume / non-StandardError exceptions from the heartbeat end the
      # helper, clean up, and are raised again unchanged. When the helper's
      # exit cannot be verified its capture files are left where they are and
      # the error names the folder.
      def self.capture(cmd, options = {})
        details = options[:details].is_a?(Hash) ? options[:details] : {}
        context = (options[:context] || 'HiddenProcess').to_s
        unless available?
          reason = unavailable_reason || 'hidden launcher unavailable'
          details[:fallback_reason] = reason
          record_launch(:fallback, context, reason)
          return nil
        end
        label = options.key?(:heartbeat) ? options[:heartbeat] : :external_program
        timeout_s = options[:timeout_s]
        timeout_s = nil unless timeout_s.is_a?(Numeric) && timeout_s.to_f > 0.0 &&
                               timeout_s.to_f.finite?
        directory = nil
        begin
          directory = SafeTemp.mktmpdir('bc-hidden-')
        rescue StandardError => error
          details[:fallback_reason] = "no capture folder: #{error.message}"
          record_launch(:fallback, context, details[:fallback_reason])
          return nil
        end
        out_path = File.join(directory, 'stdout.bin')
        err_path = File.join(directory, 'stderr.bin')
        child = nil
        begin
          child = start(cmd, :env => options[:env], :stdout_path => out_path,
                             :stderr_path => err_path)
        rescue StandardError => error
          remove_capture(directory, [out_path, err_path])
          details[:fallback_reason] = error.message
          record_launch(:fallback, context, error.message)
          return nil
        end
        had_job = child.job?
        details[:launcher] = LAUNCHER
        details[:pid] = child.pid
        details[:job] = had_job
        details[:job_note] = child.job_note if child.job_note
        record_launch(:hidden, context, child.job_note)

        timed_out = false
        killed = false
        failure = nil
        verified = false
        retained = false
        stdout_s = ''
        stderr_s = ''
        begin
          deadline = timeout_s ? clock + timeout_s : nil
          begin
            loop do
              pulse(label)
              slice = POLL_MS
              if deadline
                left = deadline - clock
                if left <= 0.0
                  # Final adjacent poll: an exit that won the race is kept.
                  break if child.wait(0)
                  timed_out = true
                  break
                end
                slice = [(left * 1000.0).ceil, POLL_MS].min
              end
              break if child.wait(slice)
            end
          rescue Exception => error
            failure = error
          end
          begin
            unless child.exited?
              killed = true
              child.terminate!
            end
            verified = child.settle!(options[:reap_seconds] || REAP_SECONDS)
            details[:leftovers_stopped] = true if child.leftovers_stopped? && !killed
          rescue StandardError => error
            failure ||= error
            verified = false
          end
          if verified
            begin
              stdout_s = File.binread(out_path)
              stderr_s = File.binread(err_path)
              # Delete only our two files and the now-empty owned folder.
              File.delete(out_path)
              File.delete(err_path)
              Dir.rmdir(directory)
            rescue StandardError => error
              failure ||= error
            end
          else
            retained = true
            details[:retained] = directory
            failure ||= CaptureError.new('Native helper did not exit within bounded cleanup')
          end
        ensure
          child.close if child
        end
        if retained
          log(:warn, "#{context}: helper exit is unverified; capture files retained at #{directory}")
        end
        if details[:leftovers_stopped]
          log(:warn, "#{context}: programs the helper left running were ended")
        end
        raise failure if failure && terminal_error?(failure)

        notes = []
        notes << failure.message if failure
        notes << "capture files retained at #{directory}" if retained
        if killed && !had_job
          notes << 'only the helper itself was stopped; programs it started may still run ' \
                   "(no job object: #{child.job_note})"
        end
        exit_code = child.exited? ? child.exit_code : nil
        ok = !timed_out && !killed && failure.nil? && exit_code == 0
        binary = options[:binary] == true
        {
          :ok => ok, :timed_out => timed_out, :exitstatus => exit_code,
          :stdout => tag_output(stdout_s, binary), :stderr => tag_output(stderr_s, binary),
          :error => notes.empty? ? nil : notes.join('; ')
        }
      end

      # Open3.capture3 without a window: [stdout, stderr, status], or nil when
      # the hidden launcher cannot start this command (use Open3 then). Like
      # Open3 on Windows, the streams are read in text mode: CRLF and a lone
      # CR become LF and the strings carry Encoding.default_external. A helper that ran
      # but whose result cannot be trusted raises CaptureError. Only a plain
      # argv is accepted; an env Hash or Open3 options go to Open3.
      def self.capture3(cmd, options = {})
        argv = Array(cmd)
        return nil if argv.empty? || !argv.all? { |value| value.is_a?(String) }
        details = {}
        result = capture(argv, options.merge(:details => details, :binary => true))
        return nil if result.nil?
        if result[:timed_out]
          raise CaptureError, "#{File.basename(argv.first)} timed out"
        end
        if result[:error] || result[:exitstatus].nil?
          raise CaptureError, "#{File.basename(argv.first)}: #{result[:error] || 'exit status unknown'}"
        end
        [text_mode(result[:stdout]), text_mode(result[:stderr]),
         Status.new(result[:exitstatus], details[:pid])]
      end

      def self.text_mode(bytes)
        universal_newlines(bytes).force_encoding(Encoding.default_external)
      end
    end
  end
end
