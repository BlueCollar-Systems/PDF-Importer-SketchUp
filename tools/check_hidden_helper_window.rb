#!/usr/bin/env ruby
# Checks that helper programs start without a console window (fix list K10).
#
# Run it from a process WITHOUT a console, the way SketchUp starts helpers:
#
#   rubyw tools\check_hidden_helper_window.rb C:\some\folder\result.json
#   rubyw tools\check_hidden_helper_window.rb C:\some\folder\result.json --compare-ruby-launcher
#
# rubyw.exe is a window-subsystem Ruby, so like SketchUp it has no console of
# its own and every console child it starts gets a NEW console. The script
# lists the visible top-level windows (user32 GetWindow walk, no callbacks),
# starts `cmd /c ping -n 3 127.0.0.1` through HiddenProcess, watches for
# about 2.5 seconds, and records every new visible window and every console or
# terminal window whose title changed (Windows Terminal may open a tab in a
# window that is already open). --compare-ruby-launcher repeats the same run
# with Process.spawn, the launcher used before; that run is expected to show a
# window for about 2 seconds, so it is off by default. The bundled Ghostscript
# (gswin64c -v) is also started hidden once. The result is written as JSON to
# the given path (rubyw has no console to print to).

require 'json'
require 'fiddle'
require File.expand_path('../extracted/sketchup_ext/bc_pdf_vector_importer/hidden_process',
                         File.dirname(__FILE__))

module HiddenHelperWindowCheck
  HP = BlueCollarSystems::PDFVectorImporter::HiddenProcess
  CONSOLE_CLASSES = %w[ConsoleWindowClass CASCADIA_HOSTING_WINDOW_CLASS PseudoConsoleWindow].freeze
  CONSOLE_IMAGES = %w[conhost.exe openconsole.exe windowsterminal.exe cmd.exe ping.exe gswin64c.exe].freeze
  WATCH_SECONDS = 2.5

  def self.abi
    Fiddle::Function.const_defined?(:STDCALL) ? Fiddle::Function::STDCALL : Fiddle::Function::DEFAULT
  end

  def self.function(library, name, args, ret)
    Fiddle::Function.new(library[name], args, ret, abi)
  end

  def self.api
    return @api if @api
    root = ENV['SystemRoot'].to_s.empty? ? 'C:/Windows' : ENV['SystemRoot']
    user32 = Fiddle.dlopen(File.join(root, 'System32', 'user32.dll'))
    kernel32 = Fiddle.dlopen(File.join(root, 'System32', 'kernel32.dll'))
    h = Fiddle::TYPE_INTPTR_T
    i = Fiddle::TYPE_INT
    p = Fiddle::TYPE_VOIDP
    @api = {
      :libraries => [user32, kernel32],
      :desktop => function(user32, 'GetDesktopWindow', [], h),
      :next => function(user32, 'GetWindow', [h, i], h),
      :visible => function(user32, 'IsWindowVisible', [h], i),
      :class_name => function(user32, 'GetClassNameW', [h, p, i], i),
      :title => function(user32, 'GetWindowTextW', [h, p, i], i),
      :owner_pid => function(user32, 'GetWindowThreadProcessId', [h, p], i),
      :console_window => function(kernel32, 'GetConsoleWindow', [], h),
      :open_process => function(kernel32, 'OpenProcess', [i, i, i], h),
      :image_name => function(kernel32, 'QueryFullProcessImageNameW', [h, i, p, p], i),
      :close => function(kernel32, 'CloseHandle', [h], i)
    }
  end

  def self.wide_text(buffer, chars)
    buffer[0, chars * 2].force_encoding(Encoding::UTF_16LE).encode(Encoding::UTF_8, :invalid => :replace, :undef => :replace)
  end

  def self.image_name(pid)
    process = api[:open_process].call(0x1000, 0, pid)
    return nil if process == 0
    begin
      buffer = "\0" * 1024
      size = [512].pack('L')
      return nil if api[:image_name].call(process, 0, buffer, size) == 0
      File.basename(wide_text(buffer, size.unpack('L').first))
    ensure
      api[:close].call(process)
    end
  end

  # { hwnd => { :visible, :class, :title, :pid } } for every top-level window.
  def self.snapshot
    windows = {}
    hwnd = api[:next].call(api[:desktop].call, 5) # GW_CHILD
    count = 0
    while hwnd != 0 && count < 20_000
      count += 1
      name = "\0" * 512
      title = "\0" * 1024
      pid = [0].pack('L')
      api[:owner_pid].call(hwnd, pid)
      windows[hwnd] = {
        :visible => api[:visible].call(hwnd) != 0,
        :class => wide_text(name, api[:class_name].call(hwnd, name, 256)),
        :title => wide_text(title, api[:title].call(hwnd, title, 512)),
        :pid => pid.unpack('L').first
      }
      hwnd = api[:next].call(hwnd, 2) # GW_HWNDNEXT
    end
    windows
  end

  def self.console_like?(info)
    CONSOLE_CLASSES.include?(info[:class]) ||
      CONSOLE_IMAGES.include?((info[:image] ||= image_name(info[:pid]).to_s).downcase)
  end

  # Starts a child with the block, watches, and returns what appeared.
  def self.watch(label)
    before = snapshot
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    stop = yield
    appeared = {}
    changed = {}
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) - started < WATCH_SECONDS
      snapshot.each do |hwnd, info|
        next unless info[:visible]
        prior = before[hwnd]
        if prior.nil? || !prior[:visible]
          appeared[hwnd] ||= info.merge(:image => image_name(info[:pid]))
        elsif prior[:title] != info[:title] && console_like?(info)
          changed[hwnd] ||= info.merge(:previous_title => prior[:title])
        end
      end
      sleep 0.05
    end
    stop.call
    { :launcher => label, :new_visible_windows => appeared.values,
      :console_titles_changed => changed.values,
      :console_window_seen => !(appeared.values + changed.values).select { |info| console_like?(info) }.empty? }
  end

  def self.run(out_path, compare)
    folder = File.join(File.dirname(File.expand_path(out_path)), 'hidden-window-check-logs')
    Dir.mkdir(folder) unless File.directory?(folder)
    ping = ['cmd', '/c', 'ping -n 3 127.0.0.1 >nul']
    result = {
      :ruby => RUBY_VERSION, :hidden_launcher_available => HP.available?,
      :hidden_launcher_unavailable_reason => HP.unavailable_reason,
      :parent_has_console => api[:console_window].call != 0,
      :runs => []
    }
    result[:runs] << watch('kernel32_hidden (cmd /c ping)') do
      child = HP.start(ping, :stdout_path => File.join(folder, 'hidden_out.txt'),
                             :stderr_path => File.join(folder, 'hidden_err.txt'), :truncate => true)
      lambda { child.terminate! unless child.wait(0); child.settle!(2.0); child.close }
    end
    gs = File.expand_path('../extracted/sketchup_ext/bc_pdf_vector_importer/Ghostscript/bin/gswin64c.exe',
                          File.dirname(__FILE__))
    if File.file?(gs)
      captured = nil
      run = watch('kernel32_hidden (bundled gswin64c -v)') do
        captured = HP.capture([gs, '-v'], :heartbeat => nil)
        lambda { nil }
      end
      run[:helper_ok] = captured && captured[:ok]
      result[:runs] << run
    end
    if compare
      result[:runs] << watch('Process.spawn, the previous launcher (cmd /c ping)') do
        pid = Process.spawn(*ping, :in => File::NULL, :out => File.join(folder, 'spawn_out.txt'),
                                   :err => File.join(folder, 'spawn_err.txt'))
        lambda do
          begin
            Process.kill('KILL', pid) unless Process.wait(pid, Process::WNOHANG)
            Process.wait(pid)
          rescue StandardError
            nil
          end
        end
      end
    end
    File.open(out_path, 'w') { |file| file.write(JSON.pretty_generate(result)) }
    result
  rescue Exception => error
    File.open(out_path, 'w') { |file| file.write(JSON.pretty_generate(:error => "#{error.class}: #{error.message}", :backtrace => error.backtrace.first(8))) }
    raise
  end
end

if $0 == __FILE__
  out = ARGV.find { |arg| !arg.start_with?('--') }
  abort 'usage: rubyw tools/check_hidden_helper_window.rb RESULT.json [--compare-ruby-launcher]' unless out
  HiddenHelperWindowCheck.run(out, ARGV.include?('--compare-ruby-launcher'))
end
