# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'
require 'wurk/unique_jobs'

# Client middleware may halt any push, and a halted promotion takes the job out of
# its set for good. That is the middleware's decision to make; what it must not do
# is take the job's batch with it, or happen without a trace. The job leaves the
# batch the way `remove_jobs` takes one out, and the log names it.
class HaltedRepushBatchTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class << self
    attr_accessor :failing, :halting, :putting_off
  end

  class HaltsOnDemand
    include Wurk::Middleware::ClientMiddleware

    def call(_klass, job, _queue, _pool)
      yield unless HaltedRepushBatchTest.halting && job['class'] != 'Wurk::Batch::CallbackJob'
    end
  end

  # Pushes the same job for later, with `putting_off` merged in, and halts this push.
  class PutsOff
    include Wurk::Middleware::ClientMiddleware

    LATER = 600

    def call(_klass, job, _queue, _pool)
      changes = HaltedRepushBatchTest.putting_off
      return yield if changes.nil? || job['at'].to_f > Time.now.to_f + (LATER / 2)

      Wurk::Client.push(job.merge('at' => Time.now.to_f + LATER, **changes))
      nil
    end
  end

  class Plain
    include Wurk::Job

    def perform(*) = (raise 'fails' if HaltedRepushBatchTest.failing)
  end

  class Quiet
    include Wurk::Job

    def perform(*); end
  end

  class Limited
    include Wurk::Job

    def perform(*)
      HaltedRepushBatchTest.halting = HaltedRepushBatchTest.putting_off.nil?
      Wurk::Limiter.window('halted-repush', 1, :day, wait_timeout: 0).within_limit {}
    end
  end

  # sidekiq-unique-jobs' lock: gone once `perform` starts, asked for again on every
  # later push, and a conflict there drops the job.
  class UntilExecuting
    include Wurk::Job

    sidekiq_options lock: :until_executing, lock_ttl: 60

    def perform(*) = (raise 'fails' if HaltedRepushBatchTest.failing)
  end

  def setup
    super
    @queue = "halted-#{Process.pid}-#{object_id}"
    self.class.failing = true
    self.class.halting = false
    self.class.putting_off = nil
    Wurk::UniqueJobs.reset!
    Wurk.configuration.client_middleware.add(HaltsOnDemand)
    Wurk.configuration.client_middleware.add(PutsOff)
    Wurk.configuration.client_middleware.add(Wurk::UniqueJobs::Middleware::Client)
    Wurk.configuration.server_middleware.add(Wurk::UniqueJobs::Middleware::Server)
    start_worker(@queue)
  end

  def teardown
    Wurk.configuration.client_middleware.remove(HaltsOnDemand)
    Wurk.configuration.client_middleware.remove(PutsOff)
    Wurk.configuration.client_middleware.remove(Wurk::UniqueJobs::Middleware::Client)
    Wurk.configuration.server_middleware.remove(Wurk::UniqueJobs::Middleware::Server)
    Wurk::UniqueJobs.reset!
  ensure
    super
  end

  def test_a_halted_retry_leaves_its_batch_able_to_finish
    jid = nil
    batch = recorded_batch(@queue) do
      jid = push(Plain)
      push(Quiet)
    end
    drain
    self.class.halting = true
    promote('retry')
    drain

    refute_includes live(batch), jid
    assert_equal [1, 0, 0], counters(batch)
    assert_equal %i[complete success], events_of(batch).sort
  end

  def test_a_halted_scheduled_job_leaves_its_batch_able_to_finish
    batch = recorded_batch(@queue) { Quiet.set(queue: @queue).perform_in(3600) }
    self.class.halting = true
    promote('schedule')
    drain

    assert_empty live(batch)
    assert_equal %i[complete success], events_of(batch).sort
  end

  def test_a_halted_limiter_reschedule_leaves_its_batch_able_to_finish
    Wurk::Limiter.window('halted-repush', 1, :day, wait_timeout: 0).within_limit {}
    batch = recorded_batch(@queue) { push(Limited) }
    drain

    assert_equal 0, redis('ZCARD', 'schedule'), 'precondition: the reschedule was halted'
    assert_empty live(batch)
    assert_equal %i[complete success], events_of(batch).sort
  end

  def test_a_retry_an_until_executing_lock_drops_leaves_its_batch_able_to_finish
    batch = recorded_batch(@queue) { push(UntilExecuting) }
    # A run that fails takes its lock back; a duplicate that got there first keeps it.
    @worker.process_one
    release_lock
    duplicate = push(UntilExecuting)

    assert duplicate, 'precondition: the duplicate holds the lock'
    promote('retry')
    self.class.failing = false
    drain

    assert_empty live(batch), 'the dropped retry still counts as a live job of its batch'
    assert_equal %i[complete success], events_of(batch).sort
  end

  def test_a_halted_promotion_is_logged_with_the_job_it_dropped
    jid = push(Plain)
    drain
    self.class.halting = true
    log = captured_log { promote('retry') }

    assert_equal 0, redis('ZCARD', 'retry')
    assert_match(/WARN.*#{jid}/, log)
    assert_match(/HaltedRepushBatchTest::Plain/, log)
  end

  # A job that was pushed is still in its batch.
  def test_a_promotion_that_goes_through_keeps_its_place_in_the_batch
    jid = nil
    batch = recorded_batch(@queue) { jid = push(Plain) }
    drain
    promote('retry')

    assert_equal [jid], live(batch)
    assert_equal [1, 1, 1], counters(batch)
  end

  # --- a job the middleware put off --------------------------------------------------

  # It is not gone, it is in `schedule`: the batch has to go on waiting for it.
  %w[retry schedule].each do |set|
    define_method("test_a_job_put_off_on_its_way_from_#{set}_keeps_its_batch_waiting") do
      batch = set == 'retry' ? batch_with_a_failed_job : scheduled_batch
      self.class.failing = false
      self.class.putting_off = {}
      promote(set)
      self.class.putting_off = nil
      drain

      assert_equal 1, redis('ZCARD', 'schedule'), 'the job that was put off'
      assert_empty events_of(batch), 'the batch finished before its job ran'
      promote('schedule')
      drain

      assert_equal %i[complete success], events_of(batch).sort
      assert_equal [1, 0, 0], counters(batch)
    end
  end

  # The same payload with a later `at` is the same member of `schedule`: the sweep that
  # halted must not take it out again.
  def test_a_scheduled_job_put_off_is_still_scheduled_without_a_batch_too
    jid = Quiet.set(queue: @queue).perform_in(3600)
    self.class.putting_off = {}
    log = captured_log { promote('schedule') }
    self.class.putting_off = nil

    assert_equal([jid], scheduled.map { |job| job['jid'] })
    refute_match(/#{jid}/, log, 'nothing was dropped')
    assert_operator redis('ZRANGE', 'schedule', 0, 0, 'WITHSCORES').flatten.last.to_f, :>, Time.now.to_f + 300
  end

  # Put off with a changed payload it is another member, and the old one has to go.
  def test_a_scheduled_job_put_off_with_a_changed_payload_is_there_once
    batch = scheduled_batch
    self.class.putting_off = { 'tags' => ['later'] }
    promote('schedule')
    self.class.putting_off = nil

    assert_equal([['later']], scheduled.map { |job| job['tags'] })
    assert_equal [1, 1, 0], counters(batch)
  end

  def test_a_limiter_reschedule_put_off_keeps_its_batch_waiting
    Wurk::Limiter.window('halted-repush', 1, :day, wait_timeout: 0).within_limit {}
    backoff = Wurk::Limiter.config.backoff
    Wurk::Limiter.config.backoff = ->(*) { 1 }
    batch = recorded_batch(@queue) { push(Limited) }
    self.class.putting_off = {}
    @worker.process_one
    self.class.putting_off = nil
    drain

    assert_equal 1, live(batch).size
    assert_equal(live(batch), scheduled.map { |job| job['jid'] })
    assert_equal [1, 1, 0], counters(batch)
    assert_empty events_of(batch)
  ensure
    Wurk::Limiter.config.backoff = backoff
  end

  # --- a release that fails half way -------------------------------------------------

  # The job has left the batch, the callbacks are not out yet. One refused push is
  # tried again on the spot.
  def test_a_callback_refused_once_is_pushed_again
    batch = scheduled_batch
    self.class.halting = true
    reported = refusing_callbacks(1) { reported_errors { promote('schedule') } }
    drain

    assert_equal 1, reported.size
    assert_released batch
  end

  STORE_FAILURES = {
    'out_of_memory' => RedisClient::OutOfMemoryError.new("OOM command not allowed when used memory > 'maxmemory'."),
    'loading' => RedisClient::CommandError.new('LOADING Redis is loading the dataset in memory'),
    'gone' => RedisClient::CannotConnectError.new('connection refused')
  }.freeze

  # The store fails for longer than that: the job stays in its set, and the next sweep
  # finishes what this one began.
  STORE_FAILURES.each do |name, error|
    define_method("test_a_release_that_fails_on_a_store_#{name}_is_finished_by_the_next_sweep") do
      batch = scheduled_batch
      self.class.halting = true
      refusing_callbacks(100, error) { reported_errors { promote('schedule') } }

      assert_equal 1, redis('ZCARD', 'schedule'), 'the job may only leave its set once its batch has let it go'
      assert_equal 0, redis('ZCARD', 'dead')
      promote('schedule')
      drain

      assert_released batch
    end
  end

  # One callback can never be pushed, and that is not the store's doing. Kept, the job
  # would come round once a lease for ever and push the batch's other callbacks again.
  REFUSED_FOR_GOOD = {
    'redis' => RedisClient::CommandError.new('WRONGTYPE Operation against a key holding the wrong kind of value'),
    'middleware' => RuntimeError.new('no callbacks today')
  }.freeze

  %w[retry schedule].product(REFUSED_FOR_GOOD.keys).each do |set, by|
    define_method("test_a_job_halted_on_its_way_from_#{set}_goes_although_#{by}_refuses_a_callback") do
      batch = set == 'retry' ? batch_with_a_failed_job : scheduled_batch
      self.class.halting = true
      reported = refusing_callbacks(100, REFUSED_FOR_GOOD[by], event: 'success') do
        reported_errors do
          3.times do
            promote(set)
            drain
          end
        end
      end

      assert_equal [0, 0], [redis('ZCARD', set), redis('ZCARD', 'dead')]
      assert_equal %i[complete], events_of(batch), 'the other callback runs once'
      refute_empty reported
    end
  end

  def test_a_scheduler_killed_half_way_through_a_release_is_repaired_by_the_next_sweep
    batch = scheduled_batch
    self.class.halting = true
    status = in_a_process_killed_before_the_callbacks { promote('schedule') }

    assert_equal Signal.list['KILL'], status.termsig, 'precondition: killed at the point under test'
    assert_empty live(batch), 'precondition: the job had left the batch'
    assert_empty events_of(batch)
    promote('schedule')
    drain

    assert_released batch
  end

  def test_a_limiter_release_that_is_refused_once_still_finishes_the_batch
    Wurk::Limiter.window('halted-repush', 1, :day, wait_timeout: 0).within_limit {}
    batch = recorded_batch(@queue) { Limited.set(queue: @queue, retry: false).perform_async }
    refusing_callbacks(1) { reported_errors { @worker.process_one } }
    self.class.halting = false
    drain

    assert_released batch
  end

  # Left by a run of the job that was killed inside `batch.jobs` on its own batch.
  def test_a_dropped_job_takes_its_stale_hold_with_it
    jid = nil
    batch = recorded_batch(@queue) { jid = Quiet.set(queue: @queue).perform_in(3600) }
    Wurk.redis do |conn|
      Wurk::Lua::Loader.eval_cached(conn, :batch_hold, keys: ["b-#{batch.bid}", "b-#{batch.bid}-jids"],
                                                       argv: ["hold:#{jid}", 3600])
    end
    self.class.halting = true
    promote('schedule')
    drain

    assert_empty live(batch)
    assert_equal [0, 0, 0], counters(batch)
    assert_released batch
  end

  private

  def batch_with_a_failed_job = recorded_batch(@queue) { push(Plain) }.tap { drain }
  def scheduled = redis('ZRANGE', 'schedule', 0, -1).map { |raw| JSON.parse(raw) }
  def scheduled_batch = recorded_batch(@queue) { Quiet.set(queue: @queue).perform_in(3600) }

  # Gone from its set, not buried, and its batch finished.
  def assert_released(batch)
    assert_equal [0, 0], [redis('ZCARD', 'schedule'), redis('ZCARD', 'dead')]
    assert_equal %i[complete success], events_of(batch).sort
  end

  # The first `times` pushes of a callback job, or of one for `event`, end in `error`.
  def refusing_callbacks(times, error = RedisClient::CommandError.new('ERR refused'), event: nil)
    callbacks = Wurk::Batch::Callbacks.singleton_class
    original = Wurk::Batch::Callbacks.method(:push_callback)
    left = times
    callbacks.define_method(:push_callback) do |bid, fired, item|
      next original.call(bid, fired, item) if (event && event != fired) || (left -= 1).negative?

      Wurk.configuration.handle_exception(error, { bid: bid })
      error
    end
    yield
  ensure
    callbacks.define_method(:push_callback) { |bid, event, item| original.call(bid, event, item) }
  end

  def in_a_process_killed_before_the_callbacks
    pid = fork do
      Wurk.configuration.reset_redis_pools!
      Wurk::Batch::Callbacks.define_singleton_method(:maybe_fire) { |*, **| Process.kill(:KILL, Process.pid) }
      yield
      exit!(0)
    end
    Process.wait2(pid).last
  end

  def push(klass) = klass.set(queue: @queue).perform_async

  def release_lock
    digests = redis('KEYS', 'uniquejobs:*:LOCKED').map { |key| key.delete_suffix(':LOCKED') }

    refute_empty digests, 'precondition: the failed run took its lock back'
    digests.each { |digest| Wurk::UniqueJobs::Digests.new.delete_by_digest(digest) }
  end
end
