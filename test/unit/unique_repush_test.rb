# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'
require_relative '../support/reply_dropping_proxy'

# `unique_for` refuses a second ENQUEUE. A job that was accepted (its caller holds
# a jid) and goes back to a queue later is not one: it failed and is retried, was
# rescheduled by a limiter, or an operator pressed Retry. By then its lock may be
# gone and a duplicate may hold it (`unique_until: :start`, or a TTL shorter than
# the wait), and refusing the push there deletes work nobody else will do.
class UniqueRepushTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class << self
    attr_accessor :failing, :ran
  end

  class Job
    include Wurk::Job

    # One lock per account; the second argument is what this job alone will do.
    def self.sidekiq_unique_context(job) = [job['class'], job['args'].first]

    def perform(_account, page)
      raise 'fails' if UniqueRepushTest.failing == page

      UniqueRepushTest.ran << page
    end
  end

  class UntilStart < Job
    sidekiq_options unique_for: 600, unique_until: :start
  end

  class UntilSuccess < Job
    sidekiq_options unique_for: 600
  end

  class NoRetries < Job
    sidekiq_options unique_for: 600, retry: 0
  end

  class Limited < Job
    sidekiq_options unique_for: 600

    def perform(_account, page)
      limiter = Wurk::Limiter.window('unique-repush', 1, :day, wait_timeout: 0, backoff: ->(*) { 300 })
      limiter.within_limit { UniqueRepushTest.ran << page }
    end
  end

  def setup
    super
    @queue = "repush-#{Process.pid}-#{object_id}"
    self.class.ran = []
    self.class.failing = nil
    Wurk::Unique.enable!
    start_worker(@queue)
  end

  def teardown
    Wurk::Unique.disable!
    Wurk.configuration.client_middleware.remove(Wurk::Unique::ClientMiddleware)
    Wurk.configuration.server_middleware.remove(Wurk::Unique::ServerMiddleware)
    Wurk.configuration.death_handlers.delete(Wurk::Unique::DEATH_HANDLER)
  ensure
    super
  end

  # --- an accepted job goes back to its queue ---------------------------------

  def test_a_retry_runs_although_a_duplicate_took_the_released_lock
    accepted = fail_once(UntilStart)
    duplicate = push(UntilStart, 2)

    assert duplicate, 'precondition: the lock was released at start'
    promote('retry')

    assert_equal([accepted, duplicate].sort, queued(@queue).map { |job| job['jid'] }.sort)
    drain

    assert_equal [1, 2], self.class.ran.sort
  end

  def test_a_retry_runs_although_its_lock_expired_and_was_taken
    accepted = fail_once(UntilSuccess)
    expire_lock(UntilSuccess)
    duplicate = push(UntilSuccess, 2)
    promote('retry')

    assert_equal([accepted, duplicate].sort, queued(@queue).map { |job| job['jid'] }.sort)
  end

  # The lock it finds is not its own: neither taken from the holder, nor released
  # when this job is done.
  def test_a_retry_that_runs_beside_the_holder_leaves_the_holders_lock
    fail_once(UntilSuccess)
    expire_lock(UntilSuccess)
    duplicate = UntilSuccess.set(queue: @queue).perform_in(3600, 7, 2)
    promote('retry')
    drain

    assert_equal [1], self.class.ran
    assert_equal duplicate, redis('GET', lock_key(UntilSuccess))
  end

  def test_a_rescheduled_job_runs_although_its_lock_expired_and_was_taken
    Wurk::Limiter.window('unique-repush', 1, :day, wait_timeout: 0).within_limit {}
    accepted = push(Limited, 1)
    drain

    assert_equal 1, redis('ZCARD', 'schedule'), 'precondition: the limiter rescheduled the job'
    expire_lock(Limited)
    duplicate = push(Limited, 2)
    promote('schedule')

    assert_equal([accepted, duplicate].sort, queued(@queue).map { |job| job['jid'] }.sort)
  end

  # `perform_in` locks for the delay plus `unique_for`, so this takes a scheduler
  # that was down for longer than `unique_for`.
  def test_a_scheduled_job_promoted_late_runs_although_its_lock_was_taken
    accepted = UntilSuccess.set(queue: @queue).perform_in(3600, 7, 1)
    expire_lock(UntilSuccess)
    duplicate = push(UntilSuccess, 2)
    promote('schedule')

    assert_equal([accepted, duplicate].sort, queued(@queue).map { |job| job['jid'] }.sort)
  end

  def test_retrying_a_dead_job_queues_it_although_a_duplicate_holds_the_lock
    accepted, duplicate = dead_job_and_duplicate
    Wurk::DeadSet.new.find_job(accepted).retry

    assert_equal([accepted, duplicate].sort, queued(@queue).map { |job| job['jid'] }.sort)
  end

  def test_retrying_all_dead_jobs_queues_them_although_a_duplicate_holds_the_lock
    accepted, duplicate = dead_job_and_duplicate
    Wurk::DeadSet.new.retry_all

    assert_equal([accepted, duplicate].sort, queued(@queue).map { |job| job['jid'] }.sort)
  end

  def test_the_batch_of_a_retried_unique_job_finishes
    self.class.failing = 1
    batch = recorded_batch(@queue) { push(UntilStart, 1) }
    drain
    push(UntilStart, 2)
    self.class.failing = nil
    promote('retry')
    drain

    assert_equal %i[complete success], events_of(batch).sort
  end

  # --- what stays refused, and what stays locked --------------------------------

  def test_a_second_enqueue_is_still_refused
    assert push(UntilSuccess, 1)
    assert_nil push(UntilSuccess, 2)
  end

  def test_a_retry_that_finds_its_lock_free_takes_it_again
    accepted = fail_once(UntilStart)
    promote('retry')

    assert_equal accepted, redis('GET', lock_key(UntilStart))
    assert_nil push(UntilStart, 2)
  end

  # --- a push Redis refuses ----------------------------------------------------

  # The server answered: the job is in no queue. A lock left behind refuses every
  # later enqueue until its TTL, for a job that does not exist.
  def test_a_refused_push_releases_the_lock_it_took
    redis('SET', "queue:#{@queue}", 'not a list')
    assert_raises(RedisClient::CommandError) { push(UntilSuccess, 1) }

    assert_nil redis('GET', lock_key(UntilSuccess))
    redis('DEL', "queue:#{@queue}")

    assert push(UntilSuccess, 1), 'the next enqueue was refused by the lock of a job that does not exist'
  end

  def test_a_refused_bulk_push_releases_every_lock_it_took
    redis('SET', "queue:#{@queue}", 'not a list')
    assert_raises(RedisClient::CommandError) do
      Wurk::Client.push_bulk('class' => UntilSuccess, 'queue' => @queue, 'args' => [[7, 1], [8, 1]])
    end

    assert_empty redis('KEYS', 'unique:*')
  end

  def test_a_refused_scheduled_push_releases_the_lock_it_took
    redis('SET', 'schedule', 'not a sorted set')
    assert_raises(RedisClient::CommandError) { UntilSuccess.set(queue: @queue).perform_in(60, 7, 1) }

    assert_empty redis('KEYS', 'unique:*')
  end

  def test_a_refused_batch_flush_releases_the_lock_it_took
    redis('SET', "queue:#{@queue}", 'not a list')
    assert_raises(RedisClient::CommandError) { Wurk::Batch.new.jobs { push(UntilSuccess, 1) } }

    assert_empty redis('KEYS', 'unique:*')
  end

  # A refused re-push took no lock: the one it found is the original enqueue's, and
  # that job is still in its set.
  def test_a_refused_re_push_keeps_the_lock_of_the_job_still_in_its_set
    accepted = fail_once(UntilSuccess)
    redis('SET', "queue:#{@queue}", 'not a list')
    promote('retry')

    assert_equal 1, redis('ZCARD', 'retry')
    assert_equal accepted, redis('GET', lock_key(UntilSuccess))
  end

  # No answer is not a refusal: this job is in its queue.
  def test_a_push_whose_reply_was_lost_keeps_the_lock
    proxy = Wurk::Test::ReplyDroppingProxy.new(Wurk::Test.redis_url)
    pool = Wurk::RedisPool.new(size: 1, url: proxy.url, timeout: 2, name: 'lost-reply')
    proxy.drop_reply_to(/LPUSH/i, times: 10)
    # Another class in this process may have turned reliable_push! on for good.
    Wurk::Client::Buffered.unbuffered do
      assert_raises(RedisClient::ConnectionError) do
        Wurk::Client.new(pool: pool).push('class' => UntilSuccess, 'queue' => @queue, 'args' => [7, 1])
      end
    end

    assert_operator queued(@queue).size, :>=, 1, 'precondition: Redis applied the push'
    assert redis('GET', lock_key(UntilSuccess))
  ensure
    pool&.disconnect!
    proxy&.stop!
  end

  private

  def push(klass, page) = klass.set(queue: @queue).perform_async(7, page)

  # An accepted job whose first run fails; it sits in the retry set afterwards.
  def fail_once(klass)
    self.class.failing = 1
    jid = push(klass, 1)
    drain
    self.class.failing = nil

    assert_equal 1, redis('ZCARD', 'retry'), 'precondition: the job waits for its retry'
    jid
  end

  def dead_job_and_duplicate
    self.class.failing = 1
    accepted = push(NoRetries, 1)
    drain
    self.class.failing = nil

    assert Wurk::DeadSet.new.find_job(accepted), 'precondition: the job is dead'
    [accepted, push(NoRetries, 2)]
  end

  def lock_key(klass) = Wurk::Unique.lock_key_for('class' => klass.name, 'queue' => @queue, 'args' => [7])

  # A TTL running out, without the wait.
  def expire_lock(klass) = assert_equal(1, redis('DEL', lock_key(klass)), 'precondition: the job held its lock')
end
