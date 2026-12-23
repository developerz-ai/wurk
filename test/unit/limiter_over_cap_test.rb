# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'
require 'wurk/unique'

# A job over its limiter's reschedule cap goes to the dead set without a retry. It
# never ran, so it is a failure in every place that keeps count, not a job done.
class LimiterOverCapTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  CAP = 3

  class Limited
    include Wurk::Job

    sidekiq_options track: true, unique_for: 600

    def perform(*)
      Wurk::Limiter.window('over-cap', 1, :day, wait_timeout: 0, reschedule: CAP).within_limit { nil }
    end
  end

  def setup
    super
    @queue = "cap-#{Process.pid}-#{object_id}"
    Wurk::Unique.enable!
    Wurk::Limiter.window('over-cap', 1, :day, wait_timeout: 0).within_limit { nil }
    start_worker(@queue)
  end

  def teardown
    Wurk::Unique.disable!
  ensure
    super
  end

  def test_it_is_counted_as_failed
    push_over_cap

    assert_equal({ processed: 1, failed: 1 }, counted { drain })
  end

  def test_it_is_logged_as_fail
    push_over_cap
    # The job logger takes its logger when the worker is built.
    log = captured_log do
      start_worker(@queue)
      drain
    end

    assert_match(/\bfail\b/, log)
    refute_match(/\bdone\b/, log)
  end

  def test_it_is_dead_and_not_retried
    jid = push_over_cap
    drain

    assert_equal([jid], redis('ZRANGE', 'dead', 0, -1).map { |raw| JSON.parse(raw)['jid'] })
    assert_equal [0, 0], [redis('ZCARD', 'retry'), redis('ZCARD', 'schedule')]
    assert_equal 0, redis('LLEN', "queue:#{@queue}")
    assert_equal 'dead', Wurk::Status.get(jid).state.to_s
    assert_empty redis('KEYS', 'unique:*'), 'a dead job holds no lock'
  end

  def test_its_batch_records_one_death
    batch = recorded_batch(@queue) { push_over_cap }
    drain

    assert_equal [1, 1, 0], counters(batch)
    assert_empty live(batch)
    assert_equal 1, redis('SCARD', "b-#{batch.bid}-died")
    assert_equal %i[complete death], events_of(batch).sort
  end

  # Below the cap the job is still coming back: not dead, and not this kind of end.
  def test_a_job_below_the_cap_is_rescheduled
    Limited.set(queue: @queue).perform_async
    drain

    assert_equal [1, 0], [redis('ZCARD', 'schedule'), redis('ZCARD', 'dead')]
    refute_operator Wurk::Limiter::Rescheduled, :<=, Wurk::JobRetry::Dead
  end

  private

  # One reschedule short of the cap already.
  def push_over_cap = Limited.set(queue: @queue, 'overrated' => CAP - 1).perform_async

  def counted
    [Wurk::Processor::PROCESSED, Wurk::Processor::FAILURE].each(&:reset)
    yield
    { processed: Wurk::Processor::PROCESSED.reset, failed: Wurk::Processor::FAILURE.reset }
  end
end
