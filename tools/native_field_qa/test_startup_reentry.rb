ENV['BC_STROKE_TEST'] = 'harness-self-check'
ENV['BC_STROKE_REOPEN'] = '0'
module UI
  class << self
    attr_reader :timer, :scheduled, :stopped
    def start_timer(seconds, repeat, &callback)
      @scheduled = (@scheduled || 0)+1
      @timer = callback
      42
    end
    def stop_timer(id)
      raise 'wrong timer' unless id == 42
      @stopped = (@stopped || 0)+1
      @timer.call
    end
  end
end
module Sketchup
  def self.quit
    @quits = (@quits || 0)+1
  end
  def self.quits
    @quits || 0
  end
end
load File.join(File.dirname(__FILE__), 'native.rb')
module StrokeFieldQA
  class << self
    attr_reader :invocations, :receipts
    def run
      @invocations = (@invocations || 0)+1
      UI.timer.call
      raise 'simulated failure' if ARGV.first=='failure'
      return :deferred if ARGV.first=='deferred'
      :success
    end
    def log(file, data)
      (@receipts ||= []) << data if file=='end.jsonl'
    end
  end
end
StrokeFieldQA.arm_startup
2.times { UI.timer.call }
raise unless [UI.scheduled,UI.stopped,StrokeFieldQA.invocations]==[1,1,1]
if ARGV.first=='deferred'
  raise unless Sketchup.quits==0 && StrokeFieldQA.receipts.nil?
else
  raise unless Sketchup.quits==1 && StrokeFieldQA.receipts.length==1
  raise unless StrokeFieldQA.receipts.first.fetch(:ok)==(ARGV.first!='failure')
end
puts "startup reentry control passed (#{ARGV.first})"