# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'

# What one wait costs, and what the job looks like when it comes back. docs/rate-limiting.md
# has the same list.
class LimiterRescheduleTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class Waiting
    include Wurk::Job

    def perform(*) = LimiterRescheduleTest.full.within_limit { nil }
  end

  # Takes its options apart first, as a job may: they are its own arguments.
  class Mutating
    include Wurk::Job

    def perform(options, list)
      options.delete('account_id')
      list.clear
      LimiterRescheduleTest.full.within_limit { nil }
    end
  end

  def self.full = Wurk::Limiter.window('reschedule-test', 1, :day, wait_timeout: 0, reschedule: 2)

  def setup
    super
    @queue = "wait-#{Process.pid}-#{object_id}"
    self.class.full.within_limit { nil }
    start_worker(@queue)
  end

  # Sidekiq Enterprise 7.0.8 fixed the same (#5859).
  def test_a_job_that_changed_its_arguments_waits_with_the_ones_it_was_given
    Mutating.set(queue: @queue).perform_async({ 'account_id' => 7 }, [1, 2])
    drain

    assert_equal [{ 'account_id' => 7 }, [1, 2]], members('schedule').first['args']
    assert_equal 1, members('schedule').first['overrated']
  end

  def test_the_dead_record_has_the_arguments_the_job_was_given
    Mutating.set(queue: @queue, 'overrated' => 1).perform_async({ 'account_id' => 7 }, [1, 2])
    drain

    assert_equal [{ 'account_id' => 7 }, [1, 2]], members('dead').first['args']
  end

  # Called with no Processor on the thread, or inside another job.
  def test_a_job_the_processor_is_not_running_waits_with_the_arguments_it_has
    outer = { queue: @queue, payload: JSON.generate('jid' => 'outer', 'args' => [2]), run_at: 0 }

    assert_raises(Wurk::Limiter::Rescheduled) { over_limit(inline('alone')) }
    assert_raises(Wurk::Limiter::Rescheduled) do
      Wurk::Processor::WORK_STATE.track(Wurk::Component.tid, outer) { over_limit(inline('nested')) }
    end
    assert_equal([[1], [1]], members('schedule').map { |member| member['args'] })
  end

  def test_a_wait_counts_as_processed_and_failed_and_is_no_error
    errors = nil
    batch = nil
    log = captured_log do
      start_worker(@queue)
      counts = counted do
        errors = reported_errors do
          batch = recorded_batch(@queue) { Waiting.set(queue: @queue).perform_async }
          drain
        end
      end

      assert_equal({ processed: 1, failed: 1 }, counts)
    end

    assert_match(/\bfail\b/, log)
    assert_empty errors
    assert_equal [1, 1, 0], counters(batch)
    assert_empty redis('ZRANGE', 'retry', 0, -1)
    refute members('schedule').first.key?('retry_count')
  end

  %i[concurrent leaky points].each do |type|
    define_method("test_#{type}_takes_a_reschedule_cap") do
      limiter = capped(type)

      assert_equal 0, limiter.options[:reschedule]
      error = Wurk::Limiter::OverLimit.new(limiter)

      assert_same(error, assert_raises(Wurk::Limiter::OverLimit) { over_limit(inline('capped'), error) })
      assert_empty members('schedule')
    end
  end

  # The run is acked right after the reschedule, so memory must not count as delivered.
  def test_a_reschedule_redis_will_not_take_is_not_left_in_memory
    Wurk::Client.reliable_push!
    Waiting.set(queue: @queue, retry: 5).perform_async

    errors = run_with_the_schedule_refused

    assert_equal 0, Wurk::Client::Buffered.buffer_size
    assert_equal [Wurk::JobRetry::RepushFailed], errors
    assert_equal 1, queued(@queue).size
  ensure
    Wurk::Client::Buffered.reset!
  end

  # The job did not fail, so its retry policy has no say.
  [false, 0, 5].each do |retries|
    define_method("test_a_reschedule_redis_will_not_take_requeues_with_retry_#{retries}") do
      Waiting.set(queue: @queue, retry: retries).perform_async

      errors = run_with_the_schedule_refused

      assert_equal 1, queued(@queue).size
      assert_empty members('retry') + members('dead')
      assert_equal [Wurk::JobRetry::RepushFailed], errors
    end
  end

  def test_a_reschedule_redis_will_not_take_is_no_failure_of_the_batch
    batch = recorded_batch(@queue) { Waiting.set(queue: @queue).perform_async }

    errors = run_with_the_schedule_refused

    assert_equal [Wurk::JobRetry::RepushFailed], errors
    assert_equal [1, 1, 0], counters(batch)
    assert_empty redis('SMEMBERS', "b-#{batch.bid}-failed")
  end

  private

  def run_with_the_schedule_refused
    client = Wurk::Client.new
    client.define_singleton_method(:push_scheduled_split) { |*| raise RedisClient::ReadTimeoutError, 'stalled' }
    errors = reported_errors do
      Wurk::Client.stub(:new, client) { @worker.tap(&:terminate).process_one }
    end
    @worker_capsule.fetcher.flush_pending_acks
    errors.map { |error, _context| error.class }
  end

  def capped(type)
    case type
    when :concurrent then Wurk::Limiter.concurrent('capped-c', 1, reschedule: 0)
    when :leaky then Wurk::Limiter.leaky('capped-l', 1, :minute, reschedule: 0)
    when :points then Wurk::Limiter.points('capped-p', 1, 1, reschedule: 0)
    end
  end

  def inline(jid) = { 'class' => Waiting.name, 'args' => [1], 'queue' => @queue, 'jid' => jid }

  def over_limit(job, error = Wurk::Limiter::OverLimit.new(self.class.full))
    Wurk::Limiter::ServerMiddleware.new.call(nil, job, @queue) { raise error }
  end

  def members(set) = redis('ZRANGE', set, 0, -1).map { |raw| JSON.parse(raw) }

  def counted
    [Wurk::Processor::PROCESSED, Wurk::Processor::FAILURE].each(&:reset)
    yield
    { processed: Wurk::Processor::PROCESSED.reset, failed: Wurk::Processor::FAILURE.reset }
  end
end
