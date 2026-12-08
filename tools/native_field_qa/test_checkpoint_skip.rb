# Plain-Ruby control for the retained-page checkpoint in native.rb.
# SketchUp 2017 refuses save_copy on a never-saved model, so the harness must
# record a skip (ok=nil) rather than a failure, and still save once a path exists.
ENV['BC_STROKE_TEST'] = 'harness-self-check'
module UI
  def self.start_timer(*) 1 end
end
module Sketchup
  class Model
    attr_accessor :path, :copies
    def save_copy(path)
      raise ArgumentError, 'Model must be saved before copying.' if @path.to_s.empty?
      (@copies ||= []) << path
      true
    end
  end
  def self.active_model
    @model ||= Model.new
  end
end
load File.join(File.dirname(__FILE__), 'native.rb')
module StrokeFieldQA
  class << self
    def log(file, data)
      (@logged ||= []) << data if file == 'checkpoint.jsonl'
    end
    attr_reader :logged
  end
end
class FakeController
  def retain_page!(page) :retained end
  prepend StrokeFieldQA::SaveRetainedCopies
end
c = FakeController.new
raise 'result changed' unless c.retain_page!(10) == :retained
first = StrokeFieldQA.logged.last
raise "unsaved model must be skipped: #{first.inspect}" unless first[:ok].nil? && first[:skipped]
raise 'non-checkpoint page logged' unless c.retain_page!(11) == :retained && StrokeFieldQA.logged.length == 1
Sketchup.active_model.path = 'C:/x/drawing.skp'
c.retain_page!(25)
raise "saved model must copy: #{StrokeFieldQA.logged.last.inspect}" unless StrokeFieldQA.logged.last[:ok] == true
puts 'checkpoint skip control passed'
