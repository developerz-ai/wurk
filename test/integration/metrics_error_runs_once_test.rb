# frozen_string_literal: true

require_relative '../test_helper'

class MetricsErrorRunsOnceJob
  include Wurk::Job

  RUNS = Queue.new

  def perform(tag)
    RUNS << tag
  end
end

# A `wrapped` that is not a String (a non-Ruby producer) breaks the execution
# metrics after `perform` returned. Reporting that error must not raise in turn:
# the job already ran, so a raise there sends finished work to the retry set and
# it runs again. Real Redis, real Processor.
class MetricsErrorRunsOnceTest < Wurk::Test::UnitCase
  def setup
    super
    MetricsErrorRunsOnceJob::RUNS.clear
    @reported = []
    @queue = "metrics-once-#{Process.pid}-#{object_id}"
    @config = Wurk::Configuration.new
    @config.logger = Logger.new(File::NULL)
    @config.redis = { url: Wurk::Test.redis_url }
    @config.error_handlers.replace([->(error, context, _config) { @reported << [error, context] }])
    @config.server_middleware.add(Wurk::Metrics::History)
    @capsule = @config.default_capsule
    @capsule.queues = [@queue]
    @capsule.prepare!
    @processor = Wurk::Processor.new(@capsule)
  end

  def teardown
    @config&.reset_redis_pools!
    super
  end

  def test_a_job_whose_metrics_cannot_be_recorded_runs_once
    Wurk::Client.new(config: @config).push('class' => MetricsErrorRunsOnceJob, 'args' => ['x'], 'queue' => @queue,
                                           'wrapped' => 123)
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 1, MetricsErrorRunsOnceJob::RUNS.size
    assert_equal [0, 0, 0], leftovers, 'retry set, queue and private list must be empty: the job is done'
    assert_equal 1, @reported.size
    assert_equal({ context: 'Wurk::Metrics::History' }, @reported.first.last)
  end

  private

  def leftovers
    @capsule.redis do |conn|
      [conn.call('ZCARD', 'retry'), conn.call('LLEN', "queue:#{@queue}"),
       conn.call('LLEN', Wurk::Fetcher::Reliable.private_queue_name("queue:#{@queue}"))]
    end
  end
end
