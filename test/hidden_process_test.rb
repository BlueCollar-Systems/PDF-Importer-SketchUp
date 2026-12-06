#!/usr/bin/env ruby
# Helper programs start without a window on Windows (fix list K10).
#
# SketchUp is a window program with no console, so every console helper it
# started through Ruby's own launchers (Process.spawn, Open3, system,
# backticks) got a visible console window of its own, and closing that window
# killed the helper. HiddenProcess starts helpers through kernel32 with
# CREATE_NO_WINDOW and a job object. These tests cover the command line, the
# environment, exact output bytes, exit codes, the time limit ending a whole
# process tree, the fallback to the Ruby launchers, and that no launch point
# still reaches Open3, spawn, system or backticks first. Every child here is a
# Ruby child running made-up code; nothing is a real drawing.

require 'minitest/autorun'
require 'rbconfig'
require 'tmpdir'
require 'fileutils'
require_relative '../extracted/sketchup_ext/bc_pdf_vector_importer/main'

class HiddenProcessTest < Minitest::Test
  IMP = BlueCollarSystems::PDFVectorImporter
  HP = IMP::HiddenProcess
  CR = IMP::CommandRunner
  IRC = IMP::ImportRunControl
  B = '\\'
  Q = '"'

  def setup
    @parent = Dir.mktmpdir('hidden-process-test-')
    @prior_temp = ENV['BC_PDF_TEMP_DIR']
    ENV['BC_PDF_TEMP_DIR'] = @parent
    IMP::SafeTemp.reset!
  end

  def teardown
    ENV['BC_PDF_TEMP_DIR'] = @prior_temp
    IMP::SafeTemp.reset!
    FileUtils.remove_entry(@parent) if @parent && File.directory?(@parent)
  end

  # On Windows the hidden launcher must load (64-bit Ruby with Fiddle);
  # a broken loader is a failure here, not a skip.
  def windows!
    skip 'Windows only' unless HP.windows_platform?
    assert HP.available?, "hidden launcher unavailable: #{HP.unavailable_reason}"
  end

  def ruby_child(code, *args)
    [RbConfig.ruby, '--disable-gems', '-e', code] + args
  end

  def capture_dirs
    Dir.glob(File.join(@parent, 'bc-hidden-*'))
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH, Errno::EPERM, RangeError
    false
  end

  # Windows can still open a just-ended process for a moment; give it 3 s.
  def gone?(pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3.0
    while alive?(pid)
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.05
    end
    true
  end

  def wait_for_file(path, seconds = 15.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until File.file?(path) && File.size(path) > 0
      flunk "#{File.basename(path)} never appeared" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.05
    end
    File.read(path).to_i
  end

  # A child that starts a grandchild (sleep 60), writes the grandchild's
  # process id to pid_path, then sleeps itself.
  def tree_code
    'pid = Process.spawn(ARGV[0], "--disable-gems", "-e", "sleep 60"); ' \
      'File.open(ARGV[1] + ".tmp", "w") { |f| f.write(pid.to_s) }; ' \
      'File.rename(ARGV[1] + ".tmp", ARGV[1]); sleep 60'
  end

  # The reference splitter Windows itself documents (shell32
  # CommandLineToArgvW), read through Fiddle.
  def split_like_windows(line)
    require 'fiddle'
    abi = Fiddle::Function.const_defined?(:STDCALL) ? Fiddle::Function::STDCALL : Fiddle::Function::DEFAULT
    root = ENV['SystemRoot'].to_s.empty? ? 'C:/Windows' : ENV['SystemRoot']
    shell32 = Fiddle.dlopen(File.join(root, 'System32', 'shell32.dll'))
    kernel32 = Fiddle.dlopen(File.join(root, 'System32', 'kernel32.dll'))
    split = Fiddle::Function.new(shell32['CommandLineToArgvW'], [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP],
                                 Fiddle::TYPE_INTPTR_T, abi)
    free = Fiddle::Function.new(kernel32['LocalFree'], [Fiddle::TYPE_INTPTR_T], Fiddle::TYPE_INTPTR_T, abi)
    length = Fiddle::Function.new(kernel32['lstrlenW'], [Fiddle::TYPE_INTPTR_T], Fiddle::TYPE_INT, abi)
    count = [0].pack('l')
    array = split.call(HP.wide(line) + HP::WIDE_NUL, count)
    refute_equal 0, array
    begin
      (0...count.unpack('l').first).map do |index|
        address = Fiddle::Pointer.new(array + index * 8)[0, 8].unpack('q').first
        chars = length.call(address)
        Fiddle::Pointer.new(address)[0, chars * 2].force_encoding(Encoding::UTF_16LE).encode(Encoding::UTF_8)
      end
    ensure
      free.call(array)
    end
  end

  EDGE_ARGUMENTS = [
    'plain', '', 'two words', "tab\tinside", "say #{Q}hi#{Q}", "trailing#{B}",
    "space trailing#{B}", "C:#{B}made up#{B}dir#{B}", "a#{B}#{Q}b", "a#{B}#{B}#{Q}b",
    "#{B}#{B}server#{B}share", "it's", "-sOutputFile=C:#{B}x#{B}p_%04d.ppm",
    'pct %PATH% & ^ | < >', "unicode \u00e9 \u0416", "#{Q}", "#{B}"
  ].freeze

  def test_quoting_follows_the_c_runtime_rules
    {
      'plain' => 'plain',
      '' => '""',
      'two words' => '"two words"',
      "tab\tinside" => "#{Q}tab\tinside#{Q}",
      "say #{Q}hi#{Q}" => "#{Q}say #{B}#{Q}hi#{B}#{Q}#{Q}",
      "trailing#{B}" => "trailing#{B}",
      "space trailing#{B}" => "#{Q}space trailing#{B}#{B}#{Q}",
      "C:#{B}made up#{B}dir#{B}" => "#{Q}C:#{B}made up#{B}dir#{B}#{B}#{Q}",
      "a#{B}#{Q}b" => "#{Q}a#{B}#{B}#{B}#{Q}b#{Q}",
      "#{B}#{B}server#{B}share" => "#{B}#{B}server#{B}share",
      "it's" => "#{Q}it's#{Q}",
      "-sOutputFile=C:#{B}x#{B}p_%04d.ppm" => "-sOutputFile=C:#{B}x#{B}p_%04d.ppm"
    }.each do |input, expected|
      assert_equal expected, HP.quote_argument(input), input.inspect
    end
    assert_equal "#{Q}C:#{B}Program Files#{B}x.exe#{Q} a #{Q}b c#{Q}",
                 HP.command_line(["C:#{B}Program Files#{B}x.exe", 'a', 'b c'])
    assert_raises(HP::Unsupported) { HP.command_line(['prog', "nul\0inside"]) }
    assert_raises(HP::Unsupported) { HP.command_line(["bad#{Q}name", 'a']) }
    assert_raises(HP::Unsupported) { HP.command_line(['prog', 'x' * 40_000]) }
  end

  def test_windows_splits_every_quoted_argument_back_unchanged
    windows!
    line = HP.command_line(['C:/made up/prog.exe'] + EDGE_ARGUMENTS)
    assert_equal ['C:/made up/prog.exe'] + EDGE_ARGUMENTS, split_like_windows(line)
  end

  def test_a_real_child_receives_every_argument_unchanged
    windows!
    code = 'STDOUT.binmode; STDOUT.write(ARGV.map { |a| a.dup.force_encoding("BINARY").unpack("H*").first }.join(","))'
    value = HP.capture(ruby_child(code, *EDGE_ARGUMENTS))
    assert value[:ok], value.inspect
    expected = EDGE_ARGUMENTS.map { |arg| arg.dup.force_encoding(Encoding::BINARY).unpack('H*').first }.join(',')
    assert_equal expected, value[:stdout]
    assert_empty capture_dirs
  end

  def test_environment_overrides_and_removals_reach_only_the_child
    windows!
    names = %w[BC_HIDDEN_FIXTURE_A BC_HIDDEN_FIXTURE_B BC_HIDDEN_FIXTURE_NEW]
    prior = names.map { |name| ENV[name] }
    ENV['BC_HIDDEN_FIXTURE_A'] = 'parent-a'
    ENV['BC_HIDDEN_FIXTURE_B'] = 'parent-b'
    ENV.delete('BC_HIDDEN_FIXTURE_NEW')
    code = 'STDOUT.write([ENV["BC_HIDDEN_FIXTURE_A"], ENV["BC_HIDDEN_FIXTURE_B"], ' \
           'ENV["BC_HIDDEN_FIXTURE_NEW"], ENV.keys.count { |k| k.upcase == "BC_HIDDEN_FIXTURE_A" }, ' \
           '!ENV["SystemRoot"].to_s.empty?].inspect)'
    changed = HP.capture(ruby_child(code), :env => {
      'bc_hidden_fixture_a' => 'child-a', 'BC_HIDDEN_FIXTURE_B' => nil, 'BC_HIDDEN_FIXTURE_NEW' => 'made up'
    })
    assert changed[:ok], changed.inspect
    assert_equal ['child-a', nil, 'made up', 1, true].inspect, changed[:stdout]
    inherited = HP.capture(ruby_child(code))
    assert_equal ['parent-a', 'parent-b', nil, 1, true].inspect, inherited[:stdout]
    assert_equal 'parent-a', ENV['BC_HIDDEN_FIXTURE_A']
    assert_equal 'parent-b', ENV['BC_HIDDEN_FIXTURE_B']
    assert_nil ENV['BC_HIDDEN_FIXTURE_NEW']
  ensure
    names.each_with_index { |name, index| ENV[name] = prior[index] } if prior
  end

  def test_the_environment_block_is_sorted_utf16_and_double_nul_terminated
    windows!
    block = HP.environment_block(HP.api, 'BC_ZZ_FIXTURE' => "z\u00e9", 'PATH' => nil, 'bc_aa_fixture' => 'a')
    assert_equal HP::WIDE_NUL * 2, block[-4, 4]
    entries = block[0...-2].force_encoding(Encoding::UTF_16LE).encode(Encoding::UTF_8).split("\0")
    names = entries.map { |entry| entry[0, entry.index('=', 1) || entry.length] }
    assert_equal names.sort_by { |name| name.tr('a-z', 'A-Z') }, names
    refute names.any? { |name| name.casecmp('PATH') == 0 }, 'a nil value removes the variable'
    assert_includes entries, "BC_ZZ_FIXTURE=z\u00e9"
    assert_includes entries, 'bc_aa_fixture=a'
    assert_nil HP.environment_block(HP.api, nil), 'no overrides: the child inherits the block unchanged'
    assert_raises(HP::Unsupported) { HP.environment_block(HP.api, 'A=B' => 'x') }
  end

  def test_both_streams_keep_their_exact_bytes
    windows!
    code = 'STDOUT.binmode; STDERR.binmode; STDOUT.write((0..255).to_a.pack("C*") * 4096); ' \
           'STDERR.write([13, 10, 0, 255, 10].pack("C*"))'
    value = HP.capture(ruby_child(code), :binary => true)
    assert value[:ok], value[:error].inspect
    assert_equal((0..255).to_a.pack('C*') * 4096, value[:stdout])
    assert_equal [13, 10, 0, 255, 10].pack('C*'), value[:stderr]
    assert_equal Encoding::BINARY, value[:stdout].encoding
    text = HP.capture(ruby_child("STDOUT.binmode; STDOUT.write([0xc3, 0xa9, 13, 10, 0x61, 13, 0x62].pack('C*'))"))
    assert_equal [0xc3, 0xa9, 10, 0x61, 10, 0x62].pack('C*'), text[:stdout].dup.force_encoding(Encoding::BINARY),
                 'text output gets the newlines Open3 gave (CRLF and lone CR become LF)'
    assert_equal Encoding::UTF_8, text[:stdout].encoding, 'valid UTF-8 is tagged UTF-8 as Open3 did'
    out, _err, _status = HP.capture3(ruby_child("STDOUT.binmode; STDOUT.write([0x61, 13, 10, 0x62, 13, 0x63].pack('C*'))"))
    assert_equal "a\nb\nc", out.dup.force_encoding(Encoding::BINARY)
    broken = HP.capture(ruby_child("STDOUT.binmode; STDOUT.write([0xff, 0xfe].pack('C*'))"))
    assert_equal Encoding::BINARY, broken[:stdout].encoding, 'invalid UTF-8 stays binary'
    assert_empty capture_dirs
  end

  def test_nonzero_exit_status_is_returned_with_both_streams
    windows!
    value = HP.capture(ruby_child("STDOUT.write('made up out'); STDERR.write('made up err'); exit 7"))
    assert_equal [:error, :exitstatus, :ok, :stderr, :stdout, :timed_out], value.keys.sort
    assert_equal false, value[:ok]
    assert_equal false, value[:timed_out]
    assert_equal 7, value[:exitstatus]
    assert_equal 'made up out', value[:stdout]
    assert_equal 'made up err', value[:stderr]
    assert_nil value[:error]
    assert_equal 300, HP.capture(ruby_child('exit 300'))[:exitstatus]
  end

  def test_the_time_limit_ends_the_helper_and_the_program_it_started
    windows!
    pid_path = File.join(@parent, 'grandchild.pid')
    details = {}
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    value = HP.capture(ruby_child(tree_code, RbConfig.ruby, pid_path), :timeout_s => 5.0, :details => details)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert value[:timed_out], value.inspect
    assert_equal false, value[:ok]
    assert_nil value[:error]
    assert_equal true, details[:job]
    grandchild = wait_for_file(pid_path, 1.0)
    assert gone?(details[:pid]), 'the helper is ended'
    assert gone?(grandchild), 'the program it started is ended too (job object)'
    assert_operator elapsed, :<, 9.0
    assert_empty capture_dirs
  end

  def test_programs_a_finished_helper_left_running_are_ended_before_its_output_is_read
    windows!
    pid_path = File.join(@parent, 'orphan.pid')
    code = 'pid = Process.spawn(ARGV[0], "--disable-gems", "-e", "sleep 60"); ' \
           'File.open(ARGV[1], "w") { |f| f.write(pid.to_s) }; STDOUT.write("finished")'
    details = {}
    value = HP.capture(ruby_child(code, RbConfig.ruby, pid_path), :details => details)
    assert value[:ok], value.inspect
    assert_equal 'finished', value[:stdout]
    assert_equal true, details[:leftovers_stopped]
    assert gone?(wait_for_file(pid_path, 1.0)), 'the program it left running is ended'
    quick = {}
    HP.capture(ruby_child("STDOUT.write('x')"), :details => quick)
    assert_nil quick[:leftovers_stopped], 'the console host leaving on its own is not a leftover'
    assert_empty capture_dirs
  end

  def test_command_runner_starts_helpers_hidden_with_its_result_shape
    windows!
    before = HP.launch_counts[:hidden]
    value = CR.run(ruby_child("STDOUT.write('out'); STDERR.write('err'); exit 4"))
    assert_equal [:error, :exitstatus, :ok, :stderr, :stdout, :timed_out], value.keys.sort
    assert_equal [false, false, 4, 'out', 'err', nil],
                 [value[:ok], value[:timed_out], value[:exitstatus], value[:stdout], value[:stderr], value[:error]]
    timed = CR.run(ruby_child('sleep 30'), :timeout_s => 0.5)
    assert timed[:timed_out]
    assert_equal false, timed[:ok]
    assert_equal before + 2, HP.launch_counts[:hidden]
    assert_empty capture_dirs
  end

  def test_sketchup_2017_bundled_helpers_also_start_hidden_and_stay_binary
    windows!
    forbid = lambda { |*_args| flunk 'the Ruby 2.2 file capture must not run when the hidden launcher works' }
    value = CR.stub(:legacy_bundled_capture?, true) do
      Process.stub(:spawn, forbid) do
        CR.run(ruby_child("STDOUT.write('made up')"))
      end
    end
    assert value[:ok], value.inspect
    assert_equal 'made up', value[:stdout]
    assert_equal Encoding::BINARY, value[:stdout].encoding
  end

  def test_esc_and_resume_errors_end_the_helper_clean_up_and_are_raised_unchanged
    windows!
    [IRC::ImportCancelled.new([], 1, {}), IRC::ResumeMismatch.new('made up')].each do |failure|
      details = {}
      calls = 0
      raised = IRC.stub(:heartbeat!, lambda { |*_args| (calls += 1) >= 3 ? raise(failure) : false }) do
        assert_raises(failure.class) do
          HP.capture(ruby_child('sleep 30'), :timeout_s => 30, :details => details)
        end
      end
      assert_same failure, raised
      assert gone?(details[:pid])
      assert_empty capture_dirs
      raised = IRC.stub(:heartbeat!, lambda { |*_args| raise failure }) do
        assert_raises(failure.class) { CR.run(ruby_child('sleep 30')) }
      end
      assert_same failure, raised
      assert_empty capture_dirs
    end
  end

  def test_the_heartbeat_is_pulsed_while_a_hidden_helper_runs
    windows!
    peeks = []
    beat = IRC::UiHeartbeat.new(:peek => lambda { peeks << true }, :interval => 0.001)
    value = IRC.with_ui_heartbeat(beat) { CR.run(ruby_child("sleep 0.3; STDOUT.write('done')")) }
    assert value[:ok], value.inspect
    assert_equal 'done', value[:stdout]
    assert_operator peeks.length, :>, 1
  end

  def test_an_unverified_exit_keeps_the_capture_files_and_names_them
    windows!
    real_start = HP.method(:start)
    unverified = lambda do |*args|
      child = real_start.call(*args)
      child.define_singleton_method(:settle!) { |_seconds| false }
      child
    end
    details = {}
    value = HP.stub(:start, unverified) do
      File.stub(:binread, lambda { |*_args| flunk 'an unverified capture must never be read' }) do
        HP.capture(ruby_child("STDOUT.write('x')"), :details => details)
      end
    end
    assert gone?(details[:pid])
    assert_equal false, value[:ok]
    assert_match(/did not exit within bounded cleanup/, value[:error])
    assert_match(/capture files retained at/, value[:error])
    assert_equal '', value[:stdout]
    assert_equal [details[:retained]], capture_dirs
  end

  def test_a_helper_outside_a_job_is_still_stopped_and_the_result_says_so
    windows!
    real = HP.api
    refusing = Object.new
    refusing.define_singleton_method(:call) do |name, *args|
      name == 'AssignProcessToJobObject' ? 0 : real.call(name, *args)
    end
    [:last_error, :malloc, :free, :write, :read, :fiddle].each do |name|
      refusing.define_singleton_method(name) { |*args| real.send(name, *args) }
    end
    details = {}
    # The proxy answers #call, so minitest needs it wrapped in a lambda.
    value = HP.stub(:api, lambda { refusing }) do
      HP.capture(ruby_child('sleep 30'), :timeout_s => 0.5, :details => details)
    end
    assert value[:timed_out]
    assert_equal false, details[:job]
    assert_match(/AssignProcessToJobObject failed/, details[:job_note])
    assert_match(/only the helper itself was stopped/, value[:error])
    assert gone?(details[:pid])
    assert_empty capture_dirs
  end

  def test_an_unexpected_error_before_the_hand_over_ends_the_suspended_helper
    windows!
    real = HP.api
    calls = []
    breaking = Object.new
    breaking.define_singleton_method(:call) do |name, *args|
      calls << [name, args.first(2)]
      raise 'made-up Fiddle failure' if name == 'AssignProcessToJobObject'
      real.call(name, *args)
    end
    [:last_error, :malloc, :free, :write, :read, :fiddle].each do |name|
      breaking.define_singleton_method(name) { |*args| real.send(name, *args) }
    end
    details = {}
    value = HP.stub(:api, lambda { breaking }) do
      HP.capture(ruby_child("STDOUT.write('ran')"), :details => details)
    end
    assert_nil value # nothing ran, so the caller falls back
    assert_match(/made-up Fiddle failure/, details[:fallback_reason])
    process = calls.find { |name, _args| name == 'AssignProcessToJobObject' }[1][1]
    assert_includes calls, ['TerminateProcess', [process, HP::KILLED_EXIT_CODE]]
    assert_includes calls, ['CloseHandle', [process]]
    refute calls.any? { |name, _args| name == 'ResumeThread' }
    assert_empty capture_dirs
  end

  def test_kernel32_that_cannot_load_falls_back_to_the_ruby_launchers
    HP.reset!
    value = HP.stub(:load_api, lambda { |*_args| raise LoadError, 'made-up missing Fiddle' }) do
      refute HP.available?
      assert_match(/made-up missing Fiddle|not Windows/, HP.unavailable_reason)
      assert_nil HP.capture(ruby_child("STDOUT.write('x')"))
      assert_raises(HP::Unsupported) { HP.start(ruby_child('exit 0'), :stdout_path => 'a', :stderr_path => 'b') }
      CR.run(ruby_child("STDOUT.write('ruby launcher')"))
    end
    assert value[:ok], value.inspect
    assert_equal 'ruby launcher', value[:stdout]
  ensure
    HP.reset!
  end

  def test_a_32_bit_fiddle_is_refused
    fake = Module.new
    fake.const_set(:SIZEOF_VOIDP, 4)
    error = assert_raises(LoadError) { HP.load_api(fake) }
    assert_match(/64-bit/, error.message)
  end

  def test_the_switch_turns_the_hidden_launcher_off
    prior = ENV[HP::DISABLE_ENV]
    ENV[HP::DISABLE_ENV] = '0'
    refute HP.available?
    assert_match(/#{HP::DISABLE_ENV}=0|not Windows/, HP.unavailable_reason)
  ensure
    ENV[HP::DISABLE_ENV] = prior
  end

  def test_programs_it_cannot_start_hidden_fall_back_before_anything_runs
    windows!
    script = File.join(@parent, 'made_up_helper.cmd')
    File.open(script, 'w') { |file| file.write("@echo fallback ran\r\n") }
    assert_nil HP.resolve_program(script)
    details = {}
    assert_nil HP.capture([script], :details => details)
    assert_match(/not a \.exe or \.com/, details[:fallback_reason])
    # CommandRunner then behaves exactly as it did before the hidden launcher.
    without = HP.stub(:available?, false) { CR.run([script]) }
    assert_equal without, CR.run([script])
    missing = CR.run([File.join(@parent, 'missing-helper.exe'), '-v'])
    assert_equal false, missing[:ok]
    refute_nil missing[:error]
    assert_equal false, CR.run(ruby_child('exit 0', "nul\0inside"))[:ok]
    assert_empty capture_dirs
  end

  def test_programs_are_resolved_like_ruby_spawn
    windows!
    cmd = HP.resolve_program('cmd')
    assert_match(/cmd\.exe\z/i, cmd)
    assert_equal cmd, HP.resolve_program('cmd.exe')
    assert_nil HP.resolve_program('cmd', 'PATH' => @parent), 'a PATH override is searched instead'
    assert_equal File.expand_path(RbConfig.ruby).downcase, HP.resolve_program(RbConfig.ruby).downcase
  end

  def test_background_render_starts_hidden_and_stop_ends_its_whole_tree
    windows!
    pid_path = File.join(@parent, 'render-grandchild.pid')
    render = IMP::ItemRasterPageRenderer::BackgroundRender.new(
      ruby_child(tree_code, RbConfig.ruby, pid_path), nil, @parent, 60
    )
    assert_equal HP::LAUNCHER, render.launcher
    grandchild = wait_for_file(pid_path)
    assert alive?(grandchild)
    render.stop!
    assert gone?(render.pid)
    assert gone?(grandchild), 'stop! ends what the render started (job object)'
    assert_equal false, render.result[:ok]
    assert_match(/stopped/, render.result[:error])
    finished = IMP::ItemRasterPageRenderer::BackgroundRender.new(
      ruby_child("STDOUT.write('made up'); exit 0"), nil, @parent, 60
    ).wait!
    assert_equal true, finished[:ok]
    assert_equal 'made up', finished[:stdout]
  end

  # Every launch point, run for real, with the Ruby launchers made to fail.
  def test_no_launch_point_reaches_open3_spawn_system_or_backticks_first
    windows!
    forbid = lambda { |*_args| flunk 'a launch point used a Ruby launcher although the hidden launcher works' }
    guards = [[Open3, :popen3], [Open3, :capture3], [Process, :spawn], [CR, :system],
              [IMP::QAReport, :`], [IMP::DependencyResolver, :`]]
    before = HP.launch_counts[:hidden]
    with_stubs(guards, forbid) do
      assert_equal 'a', CR.run(ruby_child("STDOUT.write('a')"))[:stdout]
      assert_equal 'b', CR.stub(:legacy_bundled_capture?, true) { CR.run(ruby_child("STDOUT.write('b')")) }[:stdout]
      out, _err, status = IRC.capture3_with_heartbeat(*ruby_child("STDOUT.write('c')"))
      assert_equal ['c', true], [out, status.success?]
      out, _err, status = IMP::PngCropper.send(:capture_helper, ruby_child("STDOUT.write('d')"))
      assert_equal ['d', true], [out, status.success?]
      assert_equal 'e', IMP::PdfSalvage.send(:fallback_run_pdftocairo, ruby_child("STDOUT.write('e')"))[:stdout]
      assert_operator IMP::QAReport.powershell_working_set_bytes, :>, 1024 * 1024
      # The importer always looks up names with .exe on Windows. A bare 'cmd'
      # can match a cmd script from MSYS2 first on a CI runner's PATH.
      assert_match(/[\\\/]cmd\.exe\z/i, IMP::DependencyResolver.send(:path_lookup, 'cmd.exe'))
      render = IMP::ItemRasterPageRenderer::BackgroundRender.new(ruby_child("STDOUT.write('f')"), nil, @parent, 60)
      assert_equal 'f', render.wait![:stdout]
    end
    assert_equal before + 8, HP.launch_counts[:hidden]
  end

  def with_stubs(pairs, value, &block)
    return yield if pairs.empty?
    target, name = pairs.first
    target.stub(name, value) { with_stubs(pairs.drop(1), value, &block) }
  end

  # Ruby launchers left in the extension: each is the fallback behind a
  # HiddenProcess attempt. A new launch must go through CommandRunner.run or
  # HiddenProcess (capture, capture3, start), keeping a Ruby launcher only as
  # the fallback, and then be added here.
  EXPECTED_RUBY_LAUNCHERS = {
    'command_runner.rb' => 3,        # Open3.popen3 + taskkill, Ruby 2.2 Process.spawn capture
    'dependency_resolver.rb' => 2,   # where (Windows fallback), which (not Windows)
    'import_run_control.rb' => 2,    # Open3.capture3 fallback (with and without heartbeat)
    'item_raster_page_renderer.rb' => 2, # Process.spawn + taskkill fallback
    'pdf_salvage.rb' => 1,           # Open3.capture3 fallback
    'png_cropper.rb' => 1,           # Open3.capture3 fallback
    'qa_report.rb' => 2              # powershell backticks fallback (with and without heartbeat)
  }.freeze

  def test_every_ruby_launcher_left_in_the_extension_is_a_fallback
    root = File.expand_path('../extracted/sketchup_ext', File.dirname(__FILE__))
    pattern = /Open3\.|Process\.spawn|Kernel\.spawn|\bsystem\s*\(|\bIO\.popen|%x[\(\{\[]|`[^`]+`|\bexec\s*\(/
    found = Hash.new(0)
    Dir.glob(File.join(root, '**', '*.rb')).sort.each do |path|
      File.read(path).each_line do |line|
        next if line =~ /\A\s*#/
        found[File.basename(path)] += 1 if line =~ pattern
      end
    end
    assert_equal EXPECTED_RUBY_LAUNCHERS, found,
                 'route new helper launches through HiddenProcess (see the comment above)'
    EXPECTED_RUBY_LAUNCHERS.keys.each do |name|
      path = Dir.glob(File.join(root, '**', name)).first
      assert_match(/HiddenProcess/, File.read(path), "#{name} must try HiddenProcess first")
    end
  end
end
