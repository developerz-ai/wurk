# frozen_string_literal: true

require_relative '../test_helper'
require 'securerandom'
require 'stringio'

# Parity oracle: a run that ends in `Sidekiq::JobRetry::Skip` did not fail.
#
# Spec: docs/target/sidekiq-free.md §14 (`PROCESSED` / `FAILURE`, and a skipped
# unit of work is acked), §17 (`Skip`) and §18 (the job logger's lines). Whoever
# raises it has already settled the job: the interrupt handler, for one, has put
# it back on its queue. Sidekiq 8.1.8 counts such a run as processed only, and
# its log shows the start and no `fail`. Before 8.1.8 a deploy that interrupted
# a hundred iterable jobs added a hundred to the failed total.
class JobSkipParityTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    super
    @queue_name = "jsp-#{Process.pid}-#{SecureRandom.hex(4)}"
    @log = StringIO.new
    @config = Sidekiq::Config.new
    @config.logger = Sidekiq::Logger.new(@log)
    @config.logger.formatter = ->(_severity, _time, _progname, message) { "#{message}\n" }
    @capsule = Sidekiq::Capsule.new('parity', @config)
    @capsule.queues = [@queue_name]
    @capsule.fetcher = Sidekiq::BasicFetch.new(@capsule)
    @processor = Sidekiq::Processor.new(@capsule)
    reset_counters
  end

  def teardown
    @capsule.redis_pool.with { |c| c.call('DEL', "queue:#{@queue_name}", private_list) }
  ensure
    reset_counters
    super
  end

  def test_a_skipped_job_counts_as_processed_and_not_as_failed
    run_job { raise Sidekiq::JobRetry::Skip }

    assert_equal [1, 0], [Sidekiq::Processor::PROCESSED.reset, Sidekiq::Processor::FAILURE.reset]
  end

  def test_a_skipped_job_logs_its_start_and_no_fail
    run_job { raise Sidekiq::JobRetry::Skip }

    assert_equal %w[start], @log.string.lines(chomp: true)
  end

  # The interrupt handler itself, on a job a deploy cut short.
  def test_an_interrupted_job_counts_as_processed_and_goes_back_to_its_queue
    @capsule.server_middleware.add(Sidekiq::Job::InterruptHandler)
    run_job { raise Sidekiq::Job::Interrupted }

    assert_equal [1, 0], [Sidekiq::Processor::PROCESSED.reset, Sidekiq::Processor::FAILURE.reset]
    assert_equal %w[start], @log.string.lines(chomp: true)
    assert_equal(1, @capsule.redis_pool.with { |c| c.call('LLEN', "queue:#{@queue_name}") })
  end

  # The control: the same two measurements do see a failure.
  def test_a_job_that_raises_counts_and_logs_as_failed
    run_job { raise 'boom' }

    assert_equal [1, 1], [Sidekiq::Processor::PROCESSED.reset, Sidekiq::Processor::FAILURE.reset]
    assert_includes @log.string.lines(chomp: true), 'fail'
  end

  def test_a_skipped_job_is_acknowledged
    run_job { raise Sidekiq::JobRetry::Skip }
    @capsule.fetcher.flush_pending_acks

    @capsule.redis_pool.with do |c|
      assert_equal [0, 0], [c.call('LLEN', "queue:#{@queue_name}"), c.call('LLEN', private_list)]
    end
  end

  private

  def private_list = Sidekiq::BasicFetch.private_queue_name("queue:#{@queue_name}")

  def reset_counters
    Sidekiq::Processor::PROCESSED.reset
    Sidekiq::Processor::FAILURE.reset
  end

  def run_job(&body)
    klass = Class.new do
      include Sidekiq::Job

      define_method(:perform) { |*| body.call }
    end
    Object.const_set("JSP_Worker_#{Process.pid}_#{SecureRandom.hex(6)}", klass)
    payload = { 'class' => klass.name, 'args' => [], 'queue' => @queue_name, 'jid' => SecureRandom.hex(12),
                'retry' => false }
    @capsule.redis_pool.with { |c| c.call('LPUSH', "queue:#{@queue_name}", Sidekiq.dump_json(payload)) }
    @processor.process_one
  end
end
