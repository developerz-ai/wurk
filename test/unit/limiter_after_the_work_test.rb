# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/reply_dropping_proxy'

# What a limiter does once the caller's block has run is bookkeeping: give the slot
# back, settle the estimate. If Redis does not answer then, the work is still done,
# and raising would have the job retried and the work done twice. The slot frees
# itself at `lock_timeout`; the caller is told nothing, the error handlers are.
#
# The limiter's own pool goes through a relay that loses replies, so real Redis
# applies each command and only this test's connection sees the outage.
class LimiterAfterTheWorkTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker

  class << self
    attr_accessor :charges, :outage
  end

  class Charge
    include Wurk::Job

    def perform
      Wurk::Limiter.concurrent('after-work', 1).within_limit do
        LimiterAfterTheWorkTest.charges += 1
        LimiterAfterTheWorkTest.outage.call
      end
    end
  end

  def setup
    super
    @queue = "after-work-#{Process.pid}-#{object_id}"
    @proxy = Wurk::Test::ReplyDroppingProxy.new(Wurk::Test.redis_url)
    @limiter_pool = Wurk::RedisPool.new(size: 1, url: @proxy.url, timeout: 1, name: 'after-work')
    Wurk::Limiter.reset_config!
    Wurk::Limiter.config.redis = @limiter_pool
    self.class.charges = 0
    self.class.outage = method(:lose_replies)
    start_worker(@queue)
  end

  def teardown
    Wurk::Limiter.reset_config!
    @limiter_pool&.disconnect!
    @proxy&.stop!
  ensure
    super
  end

  def test_the_blocks_value_survives_a_failed_release
    limiter = Wurk::Limiter.concurrent('after-work', 1)
    value = nil
    reported = reported_errors do
      value = limiter.within_limit do
        lose_replies
        :charged
      end
    end

    assert_equal :charged, value
    assert_equal 1, reported.size, 'the failed release was not reported'
    assert_kind_of RedisClient::ConnectionError, reported.first.first
  end

  def test_the_blocks_own_error_survives_a_failed_release
    limiter = Wurk::Limiter.concurrent('after-work', 1)
    error = assert_raises(StandardError) do
      limiter.within_limit do
        lose_replies
        raise ArgumentError, 'the real cause'
      end
    end

    assert_instance_of ArgumentError, error
    assert_equal 'the real cause', error.message
  end

  def test_a_job_whose_release_failed_is_not_run_again
    Charge.set(queue: @queue).perform_async
    drain

    assert_equal 1, self.class.charges
    assert_equal 0, redis('ZCARD', 'retry')
  end

  def test_settling_a_points_estimate_does_not_fail_the_block
    limiter = Wurk::Limiter.points('after-work', 100, 1)
    finished = false
    reported = reported_errors do
      limiter.within_limit(estimate: 10) do |handle|
        lose_replies
        handle.points_used(5)
        finished = true
      end
    end

    assert finished, 'the block was cut short after its work was done'
    assert_equal 1, reported.size
  end

  # Before the work it is the other way round: a slot that could not be taken is a
  # reason not to run.
  def test_an_acquire_that_fails_still_raises_and_runs_nothing
    limiter = Wurk::Limiter.concurrent('after-work', 1)
    lose_replies
    ran = false
    assert_raises(RedisClient::ConnectionError) { limiter.within_limit { ran = true } }

    refute ran
  end

  private

  def lose_replies = @proxy.drop_reply_to(/EVALSHA/i, times: 50)
end
