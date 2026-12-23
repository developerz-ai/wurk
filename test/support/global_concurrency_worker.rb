# frozen_string_literal: true

# The `-r` file of the worker processes global_concurrency_replacement_test.rb
# boots, and the job they run. Everything a process does that matters to the cap is
# appended to one Redis list, so the order of the list is the order it happened in.
module GlobalConcurrencyReplacement
  def self.record(event, job = nil)
    Wurk.redis { |conn| conn.call('RPUSH', ENV.fetch('GC_EVENTS'), "#{event} #{::Process.pid} #{job}".strip) }
  end

  class Job
    include Wurk::Job

    sidekiq_options retry: false

    # `gate` names a key the job waits for, so the test decides how long it runs.
    def perform(number, gate)
      GlobalConcurrencyReplacement.record('start', number)
      sleep 0.05 until gate.nil? || Wurk.redis { |conn| conn.call('EXISTS', gate) } == 1
      sleep 0.05
    ensure
      GlobalConcurrencyReplacement.record('stop', number)
    end
  end
end

Wurk.configure_server do |config|
  config.global_concurrency = { ENV.fetch('GC_QUEUE') => 1 }
  config[:super_fetch_reaper_interval] = 1
  config.on(:startup) { GlobalConcurrencyReplacement.record('up') }
  config.on(:quiet) { GlobalConcurrencyReplacement.record('quiet') }
end
