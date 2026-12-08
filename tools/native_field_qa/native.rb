require 'json'
require 'digest'
require 'fileutils'
module StrokeFieldQA
  ROOT = File.dirname(__FILE__)
  OUT = File.join(ROOT, ENV.fetch('BC_STROKE_TEST'))
  # Version of the extracted RBZ under ./runtime that this run must load.
  EXPECTED_VERSION = ENV.fetch('BC_EXPECTED_VERSION', '3.7.188')
  FileUtils.mkdir_p(OUT)
  def self.log(name, data)
    File.open(File.join(OUT,name),'ab') { |f| f.puts(JSON.generate(data.merge(:qa_pid=>Process.pid, :qa_launch=>ENV['BC_QA_LAUNCH_ID']))); f.flush }
  end
  def self.named_groups(model)
    model.entities.grep(Sketchup::Group).map { |g| [g.name, g.persistent_id, g.entities.length] }
  end
  def self.version_path
    File.join(ENV['APPDATA'],'SketchUp/SketchUp 2017/SketchUp/Plugins/bc_pdf_vector_importer/main.rb')
  end
  module EdgeObservation
    def add_edges(*args)
      result = super
      if !result.is_a?(Array) && caller.any? { |s| s.include?('commit_legacy_stroke_edges!') }
        pts = args.flatten.map { |p| p.to_a.map(&:to_f) }
        nearby = self.grep(Sketchup::Edge).select do |e|
          pts.any? { |p| [e.start.position,e.end.position].any? { |v| v.distance(Geom::Point3d.new(p)).to_f<0.002 } }
        end
        StrokeFieldQA.log('edge-failure.jsonl',{:result=>result.class.name,:value=>result.inspect,:points=>pts,:count=>length,
          :neighbours=>nearby.first(15).map { |e| [e.start.position.to_a.map(&:to_f),e.end.position.to_a.map(&:to_f)] }})
      end
      result
    end
  end
  # The QA session keeps recoverable copies after the ordinary import has
  # committed and retained a page. The import result and model stay unchanged.
  module SaveRetainedCopies
    def retain_page!(page)
      result = super
      if [10, 25, 45, 65, 80].include?(page)
        path = File.join(StrokeFieldQA::OUT, "checkpoint-#{page}.skp")
        # SketchUp 2017 refuses save_copy on a model that has never been
        # saved ("Model must be saved before copying."). The import model is
        # new and unsaved until the end, so record the skip instead of
        # logging a failure on every retained page.
        if Sketchup.active_model.path.to_s.empty?
          StrokeFieldQA.log('checkpoint.jsonl',{:page=>page,:ok=>nil,:skipped=>'model not yet saved; SketchUp 2017 save_copy requires a saved model'})
          return result
        end
        begin
          ok = Sketchup.active_model.save_copy(path)
          StrokeFieldQA.log('checkpoint.jsonl',{:page=>page,:ok=>ok,:file=>path,:size=>File.size?(path)})
        rescue StandardError => error
          StrokeFieldQA.log('checkpoint.jsonl',{:page=>page,:ok=>false,:reason=>error.message})
        end
      end
      result
    end
  end
  def self.run
    File.write(File.join(OUT,'ruby-started.txt'), Process.pid.to_s)
    model=Sketchup.active_model
    raise 'test requires new model' unless ENV['BC_ALREADY_OPEN']=='1' || model.path.to_s.empty?
    if ENV['BC_STROKE_MAIN']
      raise 'isolated process unexpectedly loaded normal importer' if defined?(BlueCollarSystems::PDFVectorImporter::GeometryBuilder)
      root = File.expand_path(File.join(ROOT, 'runtime'))
      $LOAD_PATH.unshift(root)
      require File.join(root, 'bc_pdf_vector_importer.rb')
      extension = nil
      Sketchup.extensions.each { |item| extension = item if item.name == 'PDF Vector Importer' && item.version == StrokeFieldQA::EXPECTED_VERSION }
      raise 'versioned extension did not register' unless extension
      require ENV.fetch('BC_STROKE_MAIN') unless defined?(BlueCollarSystems::PDFVectorImporter::GeometryBuilder)
      api = BlueCollarSystems::PDFVectorImporter
      impl = File.expand_path(api.method(:import_pdf).source_location.first)
      raise 'entry point outside tested archive' unless impl.casecmp(File.join(root, 'bc_pdf_vector_importer/main.rb')) == 0
      support = $LOADED_FEATURES.select { |file| file.tr('\\','/').downcase.include?('/bc_pdf_vector_importer/') }
      raise 'mixed extension runtime' unless support.all? { |file| File.expand_path(file).downcase.start_with?(root.downcase + '/') }
      raise 'version mismatch' unless api::PLUGIN_VERSION == api::VERSION && api::VERSION == StrokeFieldQA::EXPECTED_VERSION
      log('loaded-rbz.jsonl', {:version=>api::VERSION, :entry=>impl, :files_loaded=>support.length, :loader=>api::PLUGIN_DIR, :host=>Sketchup.version})
    else
      require version_path
    end
    api=BlueCollarSystems::PDFVectorImporter
    file=File.join(OUT,'source.pdf')
    output=File.join(OUT,'drawing.skp')
    stairs = File.basename(OUT).include?('stairs')
    hooks = File.join(ROOT,'stairs_regression','hooks.rb')
    stairs &&= File.file?(hooks)
    load hooks if stairs
    if ENV['BC_STROKE_REOPEN']=='1'
      log('stage.jsonl',{:stage=>'open_model',:active=>model.path,:pid=>Process.pid})
      unless ENV['BC_ALREADY_OPEN']=='1'
        raise 'open failed' unless Sketchup.open_file(output)
      end
      raise 'wrong document active' unless File.expand_path(Sketchup.active_model.path).casecmp(File.expand_path(output)) == 0
      model=Sketchup.active_model
      log('reopen.jsonl',{:groups=>named_groups(model),:version=>Sketchup.version})
      raise 'groups changed after save' unless JSON.parse(File.read(File.join(OUT,'saved.jsonl')))['groups']==named_groups(model)
      StairsRegression.reopened(model, OUT, output) if stairs
      if File.basename(OUT).include?('foundation')
        log('stage.jsonl',{:stage=>'registered_views'})
        load File.join(ROOT,'s505_visual','capture.rb')
        S505Visual.capture_async(model, OUT) do |error|
          log('end.jsonl',{:reopen=>'1',:ok=>error.nil?,:exception=>error && error.to_s})
          Sketchup.quit
        end
        return :deferred
      end
      return
    end
    geometry=api::GeometryBuilder.instance_method(:commit_legacy_stroke_edges!).source_location.first
    log('start.jsonl',{:sketchup=>Sketchup.version,:ruby=>RUBY_VERSION,:version=>api::VERSION,
      :geometry=>geometry,:geometry_sha256=>Digest::SHA256.file(geometry).hexdigest,:pdf=>Digest::SHA256.file(file).hexdigest})
    Sketchup::Entities.prepend(EdgeObservation) if ENV['BC_STROKE_DIAGNOSTIC']=='1'
    UI.singleton_class.send(:define_method,:openpanel){|*_| file }
    UI.singleton_class.send(:define_method,:messagebox){|message,*args|
      StrokeFieldQA.log('messages.jsonl',{:message=>message.to_s})
      args.empty? ? 1 : 6
    }
    api::ImportDialog.singleton_class.send(:define_method,:show){|path|
      raw={}
      self::MODES['Auto'].each{|k,v| raw[k.to_sym]=v}
      raw[:pages]='All'
      opts=send(:build_opts,raw)
      StrokeFieldQA.log('options.jsonl',opts)
      opts
    }
    api::ImportRunControl::Controller.prepend(SaveRetainedCopies) if stairs && model.respond_to?(:save_copy)
    status=api.import_pdf
    log('result.jsonl',{:status=>status,:groups=>named_groups(model)})
    raise "import result #{status}" unless status==:success
    log('stage.jsonl',{:stage=>'save'})
    raise 'save failed' unless model.save(output)
    StairsRegression.saved(model, OUT, output) if stairs
    log('saved.jsonl',{:groups=>named_groups(model),:bytes=>File.size(output)})
  end
end
module StrokeFieldQA
  def self.arm_startup
    return if @startup_armed
    @startup_armed = true
    timer = UI.start_timer(1, false) do
      # SketchUp 2017 can dispatch a one-shot timer again while Ruby pumps
      # the Windows message queue. Claim the invocation before any host call.
      next if @startup_claimed
      @startup_claimed = true
      begin
        UI.stop_timer(timer)
        deferred = run == :deferred
        log('end.jsonl', {:reopen=>ENV['BC_STROKE_REOPEN'], :ok=>true}) unless deferred
      rescue Exception => error
        log('end.jsonl', {:reopen=>ENV['BC_STROKE_REOPEN'], :ok=>false,
                          :exception=>error.message, :backtrace=>Array(error.backtrace).first(15)})
      ensure
        Sketchup.quit unless deferred
      end
    end
  end
end
StrokeFieldQA.arm_startup
