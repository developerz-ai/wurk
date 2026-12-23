# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'
require 'wurk/unique_jobs'

# "Retry" and "Add to queue" take an entry out of its set and push it, and client
# middleware may halt that push: a lock gem drops a duplicate this way. As in
# Sidekiq the entry stays out. Put back, a duplicate that is dropped on purpose
# would come round again on every retry_all. What the caller gets back does not say
# so, hence the log line, and a batch must not wait for a job that is gone.
class HaltedManualRetryTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class << self
    attr_accessor :failing, :halting, :putting_off
  end

  class HaltsOnDemand
    include Wurk::Middleware::ClientMiddleware

    def call(_klass, job, _queue, _pool)
      yield unless HaltedManualRetryTest.halting && job['class'] != 'Wurk::Batch::CallbackJob'
    end
  end

  # Halts a push and pushes the same job for later instead, as a middleware that
  # spreads load does.
  class PutsOffOnDemand
    include Wurk::Middleware::ClientMiddleware

    def call(_klass, job, _queue, _pool)
      return yield if job['at'] || !HaltedManualRetryTest.putting_off

      Wurk::Client.new.push(job.merge('at' => Time.now.to_f + 600))
      nil
    end
  end

  class Plain
    include Wurk::Job

    def perform(*) = (raise 'fails' if HaltedManualRetryTest.failing)
  end

  class DiesAtOnce
    include Wurk::Job

    sidekiq_options retry: 0

    def perform(*) = (raise 'fails' if HaltedManualRetryTest.failing)
  end

  # sidekiq-unique-jobs' lock: a run gives it up as it starts, and every later push
  # asks for it again.
  class UntilExecuting
    include Wurk::Job

    sidekiq_options lock: :until_executing, lock_ttl: 60

    def perform(*) = (raise 'fails' if HaltedManualRetryTest.failing)
  end

  def setup
    super
    @queue = "halted-manual-#{Process.pid}-#{object_id}"
    self.class.failing = true
    self.class.halting = false
    self.class.putting_off = false
    Wurk::UniqueJobs.reset!
    Wurk.configuration.client_middleware.add(HaltsOnDemand)
    Wurk.configuration.client_middleware.add(PutsOffOnDemand)
    Wurk.configuration.client_middleware.add(Wurk::UniqueJobs::Middleware::Client)
    Wurk.configuration.server_middleware.add(Wurk::UniqueJobs::Middleware::Server)
    start_worker(@queue)
  end

  def teardown
    Wurk.configuration.client_middleware.remove(HaltsOnDemand)
    Wurk.configuration.client_middleware.remove(PutsOffOnDemand)
    Wurk.configuration.client_middleware.remove(Wurk::UniqueJobs::Middleware::Client)
    Wurk.configuration.server_middleware.remove(Wurk::UniqueJobs::Middleware::Server)
    Wurk::UniqueJobs.reset!
  ensure
    super
  end

  # --- without a batch ---------------------------------------------------

  { retry: %i[retry add_to_queue], dead: %i[retry add_to_queue], schedule: %i[add_to_queue] }.each do |set, actions|
    actions.each do |action|
      define_method("test_a_halted_#{action}_from_the_#{set}_set_says_which_job_is_gone") do
        jid = park_in(set)
        log = halted { assert entry_in(set, jid).public_send(action), 'the entry was there, as in Sidekiq' }

        assert_equal 0, redis('ZCARD', set.to_s)
        assert_equal 0, redis('LLEN', "queue:#{@queue}")
        warnings = log.lines.grep(/WARN/)

        assert_equal 1, warnings.size, log
        assert_match(/HaltedManualRetryTest::\w+ jid=#{jid} from #{set}\b/, warnings.first)
      end
    end
  end

  def test_a_retry_that_goes_through_says_nothing
    jid = park_in(:retry)
    log = captured_log { entry_in(:retry, jid).retry }

    assert_equal 1, redis('LLEN', "queue:#{@queue}")
    assert_empty log.lines.grep(/WARN/)
  end

  # --- with a batch ------------------------------------------------------

  def test_a_halted_retry_lets_its_batch_finish
    jid = nil
    batch = recorded_batch(@queue) do
      jid = push(Plain)
      Plain.set(queue: @queue).perform_in(3600)
    end
    drain

    assert_equal 2, live(batch).size, 'precondition: one job waits for its retry, one for its time'
    halted { entry_in(:retry, jid).retry }

    assert_equal [1, 1, 0], counters(batch)
    self.class.failing = false
    Wurk::ScheduledSet.new.first.add_to_queue
    drain

    assert_equal %i[complete success], events_of(batch).sort
  end

  def test_a_halted_add_to_queue_of_the_last_scheduled_job_finishes_its_batch
    jid = nil
    batch = recorded_batch(@queue) { jid = Plain.set(queue: @queue).perform_in(3600) }
    halted { entry_in(:schedule, jid).add_to_queue }
    drain

    assert_empty live(batch)
    assert_equal %i[complete success], events_of(batch).sort
  end

  # Its death is already the batch's: complete, and never successful. Dropping the
  # payload changes none of that, exactly as deleting the dead entry would not.
  %i[retry add_to_queue].each do |action|
    define_method("test_a_halted_#{action}_of_a_dead_job_leaves_its_batch_as_the_death_did") do
      jid = nil
      batch = recorded_batch(@queue) { jid = push(DiesAtOnce) }
      drain
      settled = batch_state(batch)

      assert_equal [jid], settled[:died], 'precondition: the job died in the batch'
      log = halted { entry_in(:dead, jid).public_send(action) }
      drain

      assert_equal settled, batch_state(batch)
      refute_includes events_of(batch), :success
      assert_match(/WARN.*jid=#{jid} from dead\b/, log)
    end
  end

  # The case that made this worth fixing: a duplicate took the lock meanwhile.
  def test_a_retry_an_until_executing_lock_drops_lets_its_batch_finish
    jid = nil
    batch = recorded_batch(@queue) { jid = push(UntilExecuting) }
    @worker.process_one
    release_lock

    assert push(UntilExecuting), 'precondition: the duplicate holds the lock'
    log = captured_log { entry_in(:retry, jid).retry }
    self.class.failing = false
    drain

    assert_match(/WARN.*jid=#{jid} from retry\b/, log)
    assert_empty live(batch)
    assert_equal %i[complete success], events_of(batch).sort
  end

  # Halted, but only to be pushed again for later: the job is still on its way, and
  # its batch has to go on waiting for it.
  { retry: :retry, schedule: :add_to_queue }.each do |set, action|
    define_method("test_a_job_put_off_on_its_way_from_the_#{set}_set_stays_in_its_batch") do
      jid = nil
      batch = recorded_batch(@queue) { jid = set == :retry ? push(Plain) : Plain.set(queue: @queue).perform_in(3600) }
      drain
      self.class.putting_off = true
      log = captured_log { entry_in(set, jid).public_send(action) }
      self.class.putting_off = self.class.failing = false

      assert_equal [jid], live(batch)
      assert_empty log.lines.grep(/WARN/)
      entry_in(:schedule, jid).add_to_queue
      drain

      assert_equal %i[complete success], events_of(batch).sort
    end
  end

  # Nothing may be half done: if the batch cannot be told, the entry goes back and
  # the caller sees why.
  def test_a_batch_that_cannot_be_told_puts_the_entry_back
    jid = nil
    batch = recorded_batch(@queue) { jid = push(Plain) }
    drain
    redis('DEL', "b-#{batch.bid}-jids")
    redis('SET', "b-#{batch.bid}-jids", 'not a set')
    log = halted { assert_raises(RedisClient::CommandError) { entry_in(:retry, jid).retry } }

    assert entry_in(:retry, jid)
    assert_empty log.lines.grep(/jid=#{jid} from retry/), 'the job is not gone, so nothing may say it is'
  end

  # --- inside a `batch.jobs` block ---------------------------------------
  #
  # A push made there belongs to the block's batch, whatever batch the stored job
  # came from.

  def test_a_dead_job_retried_in_a_batch_block_joins_that_batch
    jid = park_in(:dead)
    batch = recorded_batch(@queue) { entry_in(:dead, jid).retry }

    assert_equal [jid], live(batch)
    assert_equal [1, 1, 0], counters(batch)
    self.class.failing = false
    drain

    assert_equal %i[complete success], events_of(batch).sort
  end

  def test_a_dead_job_halted_in_a_batch_block_is_in_no_batch
    jid = nil
    former = recorded_batch(@queue) { jid = push(DiesAtOnce) }
    drain
    settled = batch_state(former)
    batch = nil
    log = halted { batch = recorded_batch(@queue) { entry_in(:dead, jid).retry } }
    drain

    assert_match(/WARN.*jid=#{jid} from dead\b/, log)
    assert_equal settled, batch_state(former)
    assert_empty live(batch)
    assert_equal %i[complete success], events_of(batch).sort
  end

  # The block holds its pushes in memory until it ends. The entry has left its set
  # by then, so a block that raises would take the only copy with it.
  %i[retry_one retry_all].each do |how|
    define_method("test_a_batch_block_that_raises_does_not_lose_a_dead_job_to_#{how}") do
      jid = park_in(:dead)
      assert_raises(IOError) do
        Wurk::Batch.new.jobs do
          how == :retry_all ? Wurk::DeadSet.new.retry_all : entry_in(:dead, jid).retry
          raise IOError, 'aborted'
        end
      end

      assert_equal 1, [entry_in(:dead, jid), *queued(@queue)].compact.size, 'the job is nowhere'
    end

    define_method("test_a_refused_write_in_a_batch_block_does_not_lose_a_dead_job_to_#{how}") do
      jid = park_in(:dead)
      redis('SET', "queue:#{@queue}", 'not a list')
      begin
        Wurk::Batch.new.jobs { how == :retry_all ? Wurk::DeadSet.new.retry_all : entry_in(:dead, jid).retry }
      rescue RedisClient::CommandError
        nil
      end

      assert entry_in(:dead, jid), 'the job is nowhere'
    end
  end

  # The other way round: a batch opened by client middleware while an entry is being
  # pushed is still all or nothing.
  def test_a_batch_block_opened_during_a_retry_still_writes_nothing_when_it_raises
    jid = park_in(:dead)

    Wurk::Client::Buffered.unbuffered do
      assert_raises(IOError) do
        Wurk::Batch.new.jobs do
          push(Plain)
          raise IOError, 'aborted'
        end
      end
    end

    assert_empty queued(@queue)
    assert entry_in(:dead, jid)
  end

  private

  def push(klass) = klass.set(queue: @queue).perform_async

  # A job sitting in `set` the way it would get there: failed, died or scheduled.
  def park_in(set)
    return Plain.set(queue: @queue).perform_in(3600) if set == :schedule

    push(set == :dead ? DiesAtOnce : Plain).tap { drain }
  end

  def entry_in(set, jid)
    { retry: Wurk::RetrySet, dead: Wurk::DeadSet, schedule: Wurk::ScheduledSet }.fetch(set).new.find_job(jid)
  end

  def halted(&)
    self.class.halting = true
    captured_log(&)
  ensure
    self.class.halting = false
  end

  def batch_state(batch)
    { counters: counters(batch), live: live(batch), died: redis('SMEMBERS', "b-#{batch.bid}-died"),
      death: redis('HGET', "b-#{batch.bid}", 'death'), events: events_of(batch).sort }
  end

  def release_lock
    digests = redis('KEYS', 'uniquejobs:*:LOCKED').map { |key| key.delete_suffix(':LOCKED') }

    refute_empty digests, 'precondition: the failed run took its lock back'
    digests.each { |digest| Wurk::UniqueJobs::Digests.new.delete_by_digest(digest) }
  end
end
