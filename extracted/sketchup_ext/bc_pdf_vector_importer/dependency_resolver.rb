# bc_pdf_vector_importer/dependency_resolver.rb
# Locate bundled and system PDF helper executables with clear user guidance.
#
# Copyright 2024-2026 BlueCollar Systems — BUILT. NOT BOUGHT.

require File.join(File.dirname(__FILE__), 'command_runner')
require File.join(File.dirname(__FILE__), 'hidden_process')
require 'digest'
require 'json'

module BlueCollarSystems
  module PDFVectorImporter
    module DependencyResolver
      PREF_KEY = 'bc_pdf_vector_importer'.freeze
      PREF_NOTICE = 'dependency_notice_shown'.freeze
      PINNED_MEMBER_INVENTORY_SHA256 =
        'b21c01736d399b3b88b8f1b6cf74b6cf5619d13959433463ad820c94f81379a3'.freeze
      PINNED_GHOSTSCRIPT_INVENTORY_SHA256 =
        '0eed39d13b9e56e6c48f5b0b86e95bd5ff90cf51ec0172bfe41e93b1a6cd4924'.freeze
      RUNTIME_MEMBER_KEYS = %w[bytes category path sha256].freeze

      DOWNLOADS = {
        poppler: {
          label: 'Poppler for Windows (pdftocairo, pdftotext, pdffonts)',
          url: 'https://github.com/oschwartz10612/poppler-windows/releases/latest',
          detail: 'Windows RBZ releases ship a free bundled Poppler runtime. If Compatibility ' \
                  'Report still shows helpers missing, reinstall the latest RBZ.'
        },
        ghostscript: {
          label: 'Ghostscript 64-bit (transparent Raster and non-embedded font repair)',
          url: 'https://ghostscript.com/releases/gsdnld.html',
          detail: 'Windows RBZ releases include a separately verified free Ghostscript runtime. Reinstall the latest RBZ if it is missing or damaged.'
        }
      }.freeze

      class << self
        def support_dir
          File.dirname(__FILE__)
        end

        def bundled_runtime_manifest
          root = File.expand_path(support_dir)
          path = File.join(root, 'poppler-runtime-manifest.json')
          return nil unless runtime_path_components_symlink_free?(root)
          return nil unless runtime_path_components_symlink_free?(path)
          return nil unless File.file?(path)
          return nil if File.symlink?(path)
          parsed = JSON.parse(File.read(path))
          parsed.is_a?(Hash) ? parsed : nil
        rescue StandardError => e
          safe_warn('DependencyResolver',
            "bundled runtime manifest invalid: #{e.message}")
          nil
        end

        def bundled_bin_dir
          File.join(support_dir, 'Library', 'bin')
        end

        # Why the bundled runtime was last refused, or nil when it is usable.
        # Every rejection below used to be a bare `return false`, so the entire
        # Poppler runtime could switch off and leave the user -- and the
        # Compatibility Report -- with nothing to go on. Adding a file to
        # Library/bin without regenerating the manifest does exactly that.
        def bundled_runtime_unavailable_reason
          @bundled_runtime_unavailable_reason
        end

        def bundled_runtime_unavailable(reason)
          # Warn once per distinct reason: this runs before every helper
          # selection, so an unconditional warn would flood the console.
          if @bundled_runtime_unavailable_reason != reason
            @bundled_runtime_unavailable_reason = reason
            safe_warn('DependencyResolver',
              "bundled Poppler runtime unavailable: #{reason}")
          end
          false
        end

        def bundled_bin_ready?
          unless windows?
            return bundled_runtime_unavailable(
              'the bundled runtime ships Windows binaries only')
          end

          root = File.expand_path(support_dir)
          unless runtime_trust_paths_symlink_free?(root)
            @verified_bundled_runtime_root = nil
            return bundled_runtime_unavailable(
              "a symlink was found on the runtime trust path under #{root}")
          end
          return true if @verified_bundled_runtime_root == root

          manifest = bundled_runtime_manifest
          unless manifest
            return bundled_runtime_unavailable(
              'poppler-runtime-manifest.json is missing or unreadable')
          end
          layout = manifest['layout']
          review = manifest['license_review']
          unless manifest['schema'] == 1
            return bundled_runtime_unavailable(
              "manifest schema is #{manifest['schema'].inspect}, expected 1")
          end
          unless layout.is_a?(Hash)
            return bundled_runtime_unavailable('manifest has no layout section')
          end
          unless layout['bin'] == 'Library/bin'
            return bundled_runtime_unavailable(
              "manifest layout.bin is #{layout['bin'].inspect}, expected 'Library/bin'")
          end
          unless layout['data'] == 'share/poppler'
            return bundled_runtime_unavailable(
              "manifest layout.data is #{layout['data'].inspect}, expected 'share/poppler'")
          end
          unless layout['manifest'] == 'poppler-runtime-manifest.json'
            return bundled_runtime_unavailable(
              "manifest layout.manifest is #{layout['manifest'].inspect}")
          end
          unless review.is_a?(Hash) && review['status'] == 'approved'
            return bundled_runtime_unavailable(
              'manifest license_review status is not approved')
          end
          unless Array(review['missing']).empty?
            return bundled_runtime_unavailable(
              "license review lists missing items: #{Array(review['missing']).join(', ')}")
          end
          if review['reviewer'].to_s.strip.empty?
            return bundled_runtime_unavailable('license review records no reviewer')
          end
          if review['evidence'].to_s.strip.empty?
            return bundled_runtime_unavailable('license review records no evidence')
          end
          reviewed_at = review['reviewed_at'].to_s
          unless reviewed_at =~ /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/
            return bundled_runtime_unavailable(
              "license review timestamp #{reviewed_at.inspect} is not ISO-8601 UTC")
          end
          unless bundled_runtime_integrity_valid?(root, manifest)
            return bundled_runtime_unavailable(
              'the bundled runtime tree does not match its integrity manifest ' \
              '(a file was added, removed or changed without regenerating ' \
              'poppler-runtime-manifest.json and PINNED_MEMBER_INVENTORY_SHA256)')
          end

          # Cache only a successful full verification. The cheap symlink trust
          # boundary above is still rechecked before every helper selection.
          @verified_bundled_runtime_root = root
          @bundled_runtime_unavailable_reason = nil
          ensure_poppler_datadir!(root)
          true
        end

        def bundled_poppler_datadir
          File.join(support_dir, 'share', 'poppler')
        end

        def ensure_poppler_datadir!(root = File.expand_path(support_dir))
          data = File.join(root, 'share', 'poppler')
          return unless File.directory?(data)
          ENV['POPPLER_DATADIR'] = data
        rescue StandardError => e
          safe_warn('DependencyResolver',
            "POPPLER_DATADIR setup failed: #{e.message}")
        end

        def scan
          pdftocairo = find_pdftocairo
          {
            bundled_bin: bundled_bin_ready?,
            pdftocairo: pdftocairo,
            pdftotext: find_pdftotext,
            pdffonts: find_pdffonts(pdftocairo),
            ghostscript: find_ghostscript,
            mutool: find_mutool
          }
        end

        def missing_recommended(status = scan)
          missing = []
          missing << :poppler unless status[:pdftocairo] || status[:mutool]
          missing << :pdftotext unless status[:pdftotext]
          missing << :ghostscript unless status[:ghostscript]
          missing
        end

        def download_lines(missing)
          lines = []
          lines << 'Recommended helper downloads (one-time, no admin for portable ZIP installs):'
          if missing.include?(:poppler) || missing.include?(:pdftotext)
            info = DOWNLOADS[:poppler]
            lines << "- #{info[:label]}"
            lines << "  #{info[:url]}"
            lines << "  #{info[:detail]}"
          end
          if missing.include?(:ghostscript)
            info = DOWNLOADS[:ghostscript]
            lines << "- #{info[:label]}"
            lines << "  #{info[:url]}"
            lines << "  #{info[:detail]}"
          end
          lines
        end

        def build_notice_message(status = scan)
          missing = missing_recommended(status)
          return nil if missing.empty?

          lines = []
          lines << 'PDF Vector Importer — optional helpers not found'
          lines << ''
          lines << 'Core vector import works without these tools.'
          lines << 'For best text, raster, and font fidelity, install:'
          lines << ''
          lines.concat(download_lines(missing))
          lines << ''
          lines << 'After installing, use Extensions > PDF Vector Importer > Compatibility Report.'
          lines.join("\n")
        end

        def maybe_show_first_run_notice
          return if defined?(BatchHostPolicy) &&
                    BatchHostPolicy.noninteractive?
          return unless defined?(Sketchup) && Sketchup.respond_to?(:read_default)

          notice_key = "#{PREF_NOTICE}_#{defined?(PLUGIN_VERSION) ? PLUGIN_VERSION : 'unknown'}"
          return if Sketchup.read_default(PREF_KEY, notice_key, false)

          message = build_notice_message
          return unless message

          UI.messagebox(message)
          Sketchup.write_default(PREF_KEY, notice_key, true)
        rescue StandardError => e
          safe_warn('DependencyResolver', "first-run notice failed: #{e.message}")
        end

        def find_pdftocairo
          find_executable(
            windows? ? ['pdftocairo.exe'] : ['pdftocairo'],
            env_var: 'BC_PDFTOCAIRO_PATH',
            extra_candidates: pdftocairo_system_candidates
          )
        end

        def find_pdftotext
          find_executable(
            windows? ? ['pdftotext.exe'] : ['pdftotext'],
            env_var: 'BC_PDFTOTEXT_PATH',
            extra_candidates: pdftotext_system_candidates,
            path_probe: 'pdftotext'
          )
        end

        def find_mutool
          find_executable(
            windows? ? ['mutool.exe'] : ['mutool'],
            env_var: 'BC_MUTOOL_PATH',
            extra_candidates: mutool_system_candidates
          )
        end

        def find_pdffonts(pdftocairo_exe = find_pdftocairo)
          bundled = bundled_executable(windows? ? 'pdffonts.exe' : 'pdffonts')
          return bundled if bundled

          return nil unless pdftocairo_exe

          sibling = File.join(File.dirname(pdftocairo_exe.to_s), windows? ? 'pdffonts.exe' : 'pdffonts')
          File.exist?(sibling) ? sibling : nil
        end

        def find_ghostscript
          configured = ENV['BC_GHOSTSCRIPT_PATH'].to_s
          return configured if !configured.empty? && File.file?(configured)
          bundled = bundled_ghostscript_executable
          return bundled if bundled
          find_executable(
            windows? ? ['gswin64c.exe', 'gswin32c.exe'] : ['gs'],
            env_var: 'BC_GHOSTSCRIPT_PATH',
            extra_candidates: ghostscript_system_candidates
          )
        end

        # The two helper-tree checks below (bundled Ghostscript content and the
        # Poppler symlink walk) are remembered for ONE import only. The import
        # opens the window when it starts and closes it when it ends. Opening
        # and closing both forget what was remembered, so every import runs
        # each full check once, and a runtime changed between imports is caught
        # even when its sizes and times were kept. Outside an import nothing is
        # remembered and every call runs the full check.
        def open_import_checks!
          forget_verified_helper_trees! if @import_check_depth.to_i <= 0
          @import_check_depth = @import_check_depth.to_i + 1
          true
        end

        def close_import_checks!
          depth = @import_check_depth.to_i - 1
          @import_check_depth = depth > 0 ? depth : 0
          forget_verified_helper_trees! if @import_check_depth.zero?
          true
        end

        def with_import_checks
          opened = open_import_checks!
          yield
        ensure
          close_import_checks! if opened
        end

        def import_checks_open?
          @import_check_depth.to_i > 0
        end

        def forget_verified_helper_trees!
          @verified_bundled_ghostscript = nil
          @trusted_runtime_tree = nil
        end

        # Separate inventory: never modify or borrow Poppler's approval record.
        #
        # The full check hashes every member (27 MB, about 230 files, 0.3-0.6 s)
        # and used to run on every call: once per item Raster attempt and once
        # per font repair. Inside an import (with_import_checks) a successful
        # check is remembered together with the size, time and kind of every
        # entry in the tree, read before the check; any added, removed, resized
        # or re-timed entry, or any symlink, runs the full check again. A failed
        # check is never remembered, and nothing is kept past the import.
        def bundled_ghostscript_executable
          return nil unless windows?
          root = File.expand_path(File.join(support_dir, 'Ghostscript'))
          return nil unless runtime_path_components_symlink_free?(root)
          stamp = import_checks_open? ? runtime_tree_stamp(root) : nil
          memo = @verified_bundled_ghostscript
          if stamp && memo.is_a?(Hash) && memo[:root] == root &&
             memo[:stamp] == stamp
            return memo[:path]
          end
          @verified_bundled_ghostscript = nil
          path = verify_bundled_ghostscript_tree(root)
          if path && stamp
            @verified_bundled_ghostscript = {
              :root => root, :stamp => stamp, :path => path
            }
          end
          path
        end

        def verify_bundled_ghostscript_tree(root)
          manifest_path = File.join(root, 'runtime-manifest.json')
          return nil unless File.file?(manifest_path) && !File.symlink?(manifest_path)
          manifest = JSON.parse(File.read(manifest_path))
          return nil unless manifest['schema'] == 1 && manifest['version'] == '10.07.1'
          entries = manifest['members']
          return nil unless entries.is_a?(Array) && !entries.empty?
          normalized = []
          expected = {}
          entries.each do |entry|
            return nil unless entry.is_a?(Hash) && entry.keys.sort == %w[bytes path sha256]
            rel = entry['path']
            return nil unless rel.is_a?(String) && !rel.empty? &&
              rel !~ /[\\:]/ && !rel.start_with?('/') &&
              rel.split('/').none? { |part| part.empty? || part == '.' || part == '..' }
            return nil if expected.key?(rel)
            return nil unless entry['bytes'].is_a?(Integer) && entry['bytes'] >= 0 &&
              entry['sha256'].is_a?(String) && entry['sha256'] =~ /\A[0-9a-f]{64}\z/
            expected[rel] = entry
            normalized << { 'bytes' => entry['bytes'], 'path' => rel, 'sha256' => entry['sha256'] }
          end
          canonical = JSON.generate(normalized.sort_by { |entry| entry['path'] })
          return nil unless Digest::SHA256.hexdigest(canonical) == PINNED_GHOSTSCRIPT_INVENTORY_SHA256
          actual = {}
          Dir.glob(File.join(root, '**', '*'), File::FNM_DOTMATCH).each do |path|
            next if ['.', '..'].include?(File.basename(path))
            return nil if File.symlink?(path)
            next if File.directory?(path)
            return nil unless File.file?(path)
            next if path == manifest_path
            actual[path[(root.length + 1)..-1].tr('\\', '/')] = path
          end
          return nil unless actual.keys.sort == expected.keys.sort
          actual.each do |rel, path|
            return nil unless File.size(path) == expected[rel]['bytes'] &&
              sha256_file(path) == expected[rel]['sha256']
          end
          path = File.join(root, 'bin', 'gswin64c.exe')
          bundled_executable_launchable?(path) ? path : nil
        rescue StandardError => e
          safe_warn('DependencyResolver', "bundled Ghostscript verification failed: #{e.message}")
          nil
        end

        private

        def windows?
          RUBY_PLATFORM =~ /mswin|mingw|cygwin/
        end

        def runtime_path_components_symlink_free?(path)
          current = File.expand_path(path.to_s)
          loop do
            return false if File.symlink?(current)
            parent = File.dirname(current)
            break if parent == current
            current = parent
          end
          true
        rescue StandardError
          false
        end

        # Every helper selection rechecks this symlink boundary. The full walk
        # of Library/ and share/ (about 340 entries, roughly 0.1 s on Windows)
        # ran on every call. Inside an import (with_import_checks) a clean walk
        # is remembered with each scanned directory's modification time, read
        # before that directory was listed. A later call in the same import
        # re-reads only those directories: a new, removed or renamed entry
        # anywhere in the tree changes its directory's time, and a directory
        # that became a symlink fails its own check. Either runs the full walk
        # again. A walk that found a symlink is never remembered, and nothing
        # is kept past the import. File times are whole seconds on SketchUp
        # 2017's Ruby 2.2 on Windows, so there an entry added in the same
        # second as the remembered walk is seen by the next import, not later
        # in the same one.
        def runtime_trust_paths_symlink_free?(root)
          return false unless runtime_path_components_symlink_free?(root)
          return false unless File.directory?(root)
          manifest = File.join(root, 'poppler-runtime-manifest.json')
          return false unless File.file?(manifest)
          return false if File.symlink?(manifest)
          return true if import_checks_open? && trusted_runtime_tree_current?(root)
          @trusted_runtime_tree = nil
          directories = {}
          %w[Library share].each do |relative_root|
            runtime_root = File.join(root, relative_root)
            return false unless File.directory?(runtime_root)
            return false if File.symlink?(runtime_root)
            pending = [runtime_root]
            until pending.empty?
              directory = pending.pop
              stamp = trusted_directory_stamp(directory)
              return false unless stamp
              directories[directory] = stamp
              Dir.entries(directory).each do |base|
                next if base == '.' || base == '..'
                path = File.join(directory, base)
                return false if File.symlink?(path)
                pending << path if File.directory?(path)
              end
            end
          end
          if import_checks_open?
            @trusted_runtime_tree = { :root => root, :directories => directories }
          end
          true
        rescue StandardError
          @trusted_runtime_tree = nil
          false
        end

        def trusted_runtime_tree_current?(root)
          memo = @trusted_runtime_tree
          return false unless memo.is_a?(Hash) && memo[:root] == root
          directories = memo[:directories]
          return false unless directories.is_a?(Hash) && !directories.empty?
          directories.all? do |directory, stamp|
            trusted_directory_stamp(directory) == stamp
          end
        rescue StandardError
          false
        end

        def trusted_directory_stamp(directory)
          return nil if File.symlink?(directory)
          stat = File.lstat(directory)
          return nil unless stat.directory?
          [stat.mtime.to_i, stat.mtime.nsec]
        rescue StandardError
          nil
        end

        # Size, time and kind of every entry under root, sorted, or nil when
        # any entry is a symlink or the tree cannot be read. Used only to
        # decide whether a remembered full content check still applies.
        def runtime_tree_stamp(root)
          rows = []
          pending = [root]
          until pending.empty?
            directory = pending.pop
            Dir.entries(directory).each do |base|
              next if base == '.' || base == '..'
              path = File.join(directory, base)
              return nil if File.symlink?(path)
              stat = File.lstat(path)
              rel = path[(root.length + 1)..-1].to_s
              if stat.directory?
                rows << [rel, 'd', 0, stat.mtime.to_i, stat.mtime.nsec]
                pending << path
              elsif stat.file?
                rows << [rel, 'f', stat.size, stat.mtime.to_i, stat.mtime.nsec]
              else
                return nil
              end
            end
          end
          rows.sort
        rescue StandardError
          nil
        end

        def bundled_runtime_integrity_valid?(root, manifest)
          members = manifest['members']
          return false unless members.is_a?(Array)

          normalized = []
          expected_files = {}
          members.each do |entry|
            return false unless entry.is_a?(Hash)
            return false unless entry.keys.sort == RUNTIME_MEMBER_KEYS
            rel = entry['path']
            bytes = entry['bytes']
            digest = entry['sha256']
            return false unless safe_runtime_member_path?(rel)
            return false unless bytes.is_a?(Integer) && bytes >= 0
            return false unless digest.is_a?(String) &&
                                digest =~ /\A[0-9a-f]{64}\z/
            return false if expected_files.key?(rel)

            expected_files[rel] = entry
            normalized << {
              'bytes' => bytes,
              'category' => entry['category'],
              'path' => rel,
              'sha256' => digest
            }
          end
          canonical = JSON.generate(normalized.sort_by do |entry|
            entry['path']
          end)
          return false unless Digest::SHA256.hexdigest(canonical) ==
                              PINNED_MEMBER_INVENTORY_SHA256

          actual_files, actual_dirs = runtime_tree_inventory(root)
          return false unless actual_files.keys.sort ==
                              expected_files.keys.sort

          expected_dirs = {}
          expected_files.each_key do |rel|
            parts = rel.split('/')
            (1...parts.length).each do |length|
              expected_dirs[parts[0, length].join('/')] = true
            end
          end
          return false unless actual_dirs.keys.sort == expected_dirs.keys.sort

          expected_files.each do |rel, entry|
            path = actual_files[rel]
            return false unless File.size(path) == entry['bytes']
            return false unless sha256_file(path) == entry['sha256']
          end
          true
        rescue StandardError => e
          safe_warn('DependencyResolver',
            "bundled runtime integrity verification failed: #{e.message}")
          false
        end

        def safe_runtime_member_path?(rel)
          return false unless rel.is_a?(String) && !rel.empty?
          return false if rel.include?('\\') || rel.start_with?('/')
          parts = rel.split('/')
          return false if parts.any? do |part|
            part.empty? || part == '.' || part == '..'
          end
          parts[0] == 'Library' || parts[0, 2] == %w[share poppler]
        end

        def warn_legacy_bin_present_once(root)
          @warned_legacy_bin_roots ||= {}
          return if @warned_legacy_bin_roots[root]
          @warned_legacy_bin_roots[root] = true
          safe_warn('DependencyResolver',
            'ignoring leftover legacy bin/ directory from an older install; ' \
            'bundled helpers run only from verified Library/bin')
        end

        def runtime_tree_inventory(root)
          # SketchUp's Extension Manager extracts an upgraded RBZ over the
          # existing extension folder without removing older directories.
          # Pre-Library/bin installs leave a sibling bin/ directory behind;
          # DependencyResolver never executes or searches it, while build-time
          # gates (build_release.py, build_poppler_runtime_manifest.py) still
          # forbid shipping bin/ in any RBZ.
          legacy = File.join(root, 'bin')
          if File.exist?(legacy) || File.symlink?(legacy)
            warn_legacy_bin_present_once(root)
          end

          files = {}
          dirs = {}
          %w[Library share].each do |relative_root|
            runtime_root = File.join(root, relative_root)
            raise "runtime root missing: #{relative_root}" unless
              File.directory?(runtime_root)
            raise "runtime root is a symlink: #{relative_root}" if
              File.symlink?(runtime_root)
            dirs[relative_root] = true
            pattern = File.join(runtime_root, '**', '*')
            Dir.glob(pattern, File::FNM_DOTMATCH).each do |path|
              base = File.basename(path)
              next if base == '.' || base == '..'
              rel = path[(root.length + 1)..-1].to_s.tr('\\', '/')
              raise "runtime member is a symlink: #{rel}" if
                File.symlink?(path)
              if File.directory?(path)
                dirs[rel] = true
              elsif File.file?(path)
                files[rel] = path
              else
                raise "runtime member is not a regular file: #{rel}"
              end
            end
          end
          [files, dirs]
        end

        def sha256_file(path)
          digest = Digest::SHA256.new
          File.open(path, 'rb') do |io|
            while (chunk = io.read(1024 * 1024))
              digest.update(chunk)
              # Checking the bundled helpers hashes tens of megabytes; keep
              # SketchUp's window answering Windows meanwhile.
              ImportRunControl.heartbeat!(:checking_helpers) if defined?(ImportRunControl)
            end
          end
          digest.hexdigest
        end

        # Windows loader failures. The process is created and then killed before
        # main() runs, so there is no stdout, no stderr and no Ruby exception --
        # which is why an existence-only check reports a helper as available
        # right up until it cannot start.
        LOADER_FAILURE_EXIT_CODES = {
          3221225781 => 'a required DLL was not found (STATUS_DLL_NOT_FOUND)',
          3221225785 => 'a required DLL entry point was missing ' \
                        '(STATUS_ENTRYPOINT_NOT_FOUND)',
          3221225794 => 'a required DLL failed to initialise ' \
                        '(STATUS_DLL_INIT_FAILED)'
        }.freeze

        def bundled_executable(name)
          return nil unless bundled_bin_ready?
          path = File.join(bundled_bin_dir, name)
          return nil unless File.file?(path)
          bundled_executable_launchable?(path) ? path : nil
        end

        # Existing on disk is not the same as being able to run. Probe once per
        # path and cache, so this costs one short process per helper per session.
        #
        # Deliberately fail-safe: only a Windows LOADER failure marks a helper
        # unusable. Any other outcome -- non-zero exit, timeout, unparsable
        # status, probe raising -- is treated as launchable, because wrongly
        # disabling a working helper would be worse than the check it replaces.
        def bundled_executable_launchable?(path)
          @bundled_launch_probe ||= {}
          key = path.to_s
          return @bundled_launch_probe[key] if @bundled_launch_probe.key?(key)

          launchable = true
          begin
            result = CommandRunner.run([path, '-v'],
              timeout_s: 10,
              context: 'DependencyResolver.bundled_launch_probe')
            code = result[:exitstatus]
            reason = code.nil? ? nil : LOADER_FAILURE_EXIT_CODES[code.to_i]
            if reason
              launchable = false
              safe_warn('DependencyResolver',
                "bundled helper #{File.basename(path)} cannot start: #{reason}. " \
                'The bundled Visual C++ runtime DLLs are missing or unusable; ' \
                'reinstall the extension.')
            end
          rescue StandardError => e
            safe_warn('DependencyResolver',
              "launch probe for #{File.basename(path)} did not complete " \
              "(#{e.message}); treating it as available")
          end

          @bundled_launch_probe[key] = launchable
          launchable
        end

        def find_executable(exe_names, env_var:, extra_candidates: [], path_probe: nil)
          env = ENV[env_var.to_s]
          return env if env && !env.to_s.empty? && File.exist?(env)

          Array(exe_names).each do |name|
            bundled = bundled_executable(name)
            return bundled if bundled
          end

          extra_candidates.each do |candidate|
            return candidate if candidate && File.exist?(candidate)
          end

          if path_probe
            begin
              probe = CommandRunner.run([path_probe, '-v'],
                timeout_s: 10,
                context: "DependencyResolver.#{path_probe}_probe")
              return path_probe if probe[:ok]
            rescue StandardError => e
              safe_warn('DependencyResolver', "PATH probe failed for #{path_probe}: #{e.message}")
            end
          end

          Array(exe_names).each do |name|
            found = path_lookup(name)
            return found if found
          end

          nil
        end

        # On Windows `where` starts without a console window (HiddenProcess,
        # argv form, no shell); the backticks stay the fallback when that
        # launcher cannot start it.
        def path_lookup(exe_name)
          if windows?
            hidden = HiddenProcess.capture3(
              ['where', exe_name.to_s], :timeout_s => 30,
                                       :context => 'DependencyResolver.path_lookup'
            )
            r = hidden ? hidden[0].to_s.strip : `where #{exe_name} 2>NUL`.strip
          else
            r = `which #{exe_name} 2>/dev/null`.strip
          end
          return nil if r.empty?

          r.split("\n").first.to_s.strip
        rescue StandardError => e
          safe_warn('DependencyResolver', "path lookup failed for #{exe_name}: #{e.message}")
          nil
        end

        def pdftocairo_system_candidates
          return [] unless windows?

          candidates = [
            'C:\\Program Files\\poppler\\Library\\bin\\pdftocairo.exe',
            'C:\\Program Files\\poppler\\bin\\pdftocairo.exe',
            'C:\\Program Files\\FreeCAD 1.1\\bin\\pdftocairo.exe'
          ]
          if ENV['LOCALAPPDATA'] && !ENV['LOCALAPPDATA'].empty?
            candidates << File.join(
              ENV['LOCALAPPDATA'],
              'Programs', 'MiKTeX', 'miktex', 'bin', 'x64', 'pdftocairo.exe'
            )
          end
          candidates << 'C:\\Program Files\\MiKTeX\\miktex\\bin\\x64\\pdftocairo.exe'
          Dir.glob('C:/Program Files/FreeCAD*/bin/pdftocairo.exe').each { |p| candidates << p }
          Dir.glob('C:/poppler*/bin/pdftocairo.exe').each { |p| candidates << p }
          Dir.glob('C:/tools/poppler*/bin/pdftocairo.exe').each { |p| candidates << p }
          candidates
        end

        def pdftotext_system_candidates
          return [] unless windows?

          candidates = [
            'C:\\Program Files\\poppler\\Library\\bin\\pdftotext.exe',
            'C:\\Program Files\\poppler\\bin\\pdftotext.exe',
            'C:\\Program Files\\FreeCAD 1.1\\bin\\pdftotext.exe',
            'C:\\Program Files\\MiKTeX\\miktex\\bin\\x64\\pdftotext.exe'
          ]
          if ENV['LOCALAPPDATA'] && !ENV['LOCALAPPDATA'].empty?
            candidates << File.join(
              ENV['LOCALAPPDATA'],
              'Programs', 'MiKTeX', 'miktex', 'bin', 'x64', 'pdftotext.exe'
            )
          end
          Dir.glob('C:/Program Files/FreeCAD*/bin/pdftotext.exe').each { |p| candidates << p }
          Dir.glob('C:/poppler*/bin/pdftotext.exe').each { |p| candidates << p }
          Dir.glob('C:/tools/poppler*/bin/pdftotext.exe').each { |p| candidates << p }
          candidates
        end

        def mutool_system_candidates
          return [] unless windows?

          candidates = [
            'C:\\Program Files\\MuPDF\\mutool.exe'
          ]
          Dir.glob('C:/Program Files/MuPDF*/mutool.exe').each { |p| candidates << p }
          Dir.glob('C:/Program Files/mupdf*/mutool.exe').each { |p| candidates << p }
          candidates
        end

        def ghostscript_system_candidates
          if windows?
            matches = []
            ['C:/Program Files/gs/gs*/bin/gswin64c.exe',
             'C:/Program Files (x86)/gs/gs*/bin/gswin32c.exe'].each do |pat|
              Dir.glob(pat).each { |p| matches << p }
            end
            return matches.sort
          end

          []
        end

        def safe_warn(context, msg)
          Logger.warn(context, msg)
        rescue StandardError
          # Logger may be unavailable in minimal test contexts.
        end
      end
    end
  end
end
