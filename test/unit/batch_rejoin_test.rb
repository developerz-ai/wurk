# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'

# Which batch a stored job is counted in when it is pushed again. A retry or a
# promotion goes back to the batch it came from without being counted a second
# time; a job the app puts into a batch, however old it is, is a new member of it.
class BatchRejoinTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class << self
    attr_accessor :broken, :put_off
  end

  class Fragile
    include Sidekiq::Job

    sidekiq_options retry: 0

    def perform(*) = (raise 'broken' if BatchRejoinTest.broken)
  end

  class Limited
    include Sidekiq::Job

    def perform(*) = Wurk::Limiter.window('rejoin', 1, :day, wait_timeout: 0).within_limit { nil }
  end

  # Puts a job off instead of pushing it: the same job, later, and nil for this push.
  class PutOff
    include Wurk::Middleware::ClientMiddleware

    def call(_klass, job, _queue, _pool)
      return yield if job['at'] || !BatchRejoinTest.put_off&.call(job)

      Sidekiq::Client.push(job.merge('at' => Time.now.to_f + 600))
      nil
    end
  end

  def setup
    super
    @queue = "rejoin-#{Process.pid}-#{object_id}"
    self.class.broken = true
    self.class.put_off = nil
    Wurk.configuration.client_middleware.add(PutOff)
    start_worker(@queue)
  end

  def teardown
    Wurk.configuration.client_middleware.remove(PutOff)
  ensure
    super
  end

  # --- stored jobs put into a batch ----------------------------------------------

  { 'one_by_one' => ->(set) { set.each(&:retry) }, 'all_at_once' => lambda(&:retry_all) }.each do |name, retry_them|
    define_method("test_dead_jobs_run_again_#{name}_in_a_new_batch_are_its_jobs") do
      dead_jobs(3)
      batch = recorded_batch(@queue) { retry_them.call(Sidekiq::DeadSet.new) }

      assert_equal [3, 3, 0], counters(batch)
      assert_empty events_of(batch)
      drain

      assert_equal %i[complete success], events_of(batch).sort
    end
  end

  def test_a_job_moved_from_one_batch_into_another_is_counted_there
    first = recorded_batch(@queue) { push(Fragile) }
    drain
    self.class.broken = false
    second = recorded_batch(@queue) { Sidekiq::DeadSet.new.first.retry }

    assert_equal [1, 1, 0], counters(second)
    drain

    assert_equal %i[complete success], events_of(second).sort
    assert_equal [1, 1, 0], counters(first), 'its old batch keeps it as the dead job it was there'
  end

  def test_a_removed_job_put_back_into_its_batch_counts_again
    jid = nil
    batch = recorded_batch(@queue) do
      jid = Fragile.set(queue: @queue).perform_in(3600)
      Fragile.set(queue: @queue).perform_in(7200)
    end
    batch.remove_jobs(jid)

    assert_equal [1, 1, 0], counters(batch)
    batch.jobs { Sidekiq::ScheduledSet.new.find_job(jid).add_to_queue }

    assert_equal [2, 2, 0], counters(batch)
    assert_includes live(batch), jid
  end

  # --- jobs a middleware puts off on their first push ------------------------------

  def test_a_job_put_off_while_it_joins_a_batch_is_still_counted
    self.class.broken = false
    self.class.put_off = ->(job) { job['class'] == Fragile.name }
    batch = recorded_batch(@queue) { push(Fragile) }
    self.class.put_off = nil

    assert_equal [1, 1, 0], counters(batch)
    drain

    assert_empty events_of(batch)
    promote('schedule')
    drain

    assert_equal %i[complete success], events_of(batch).sort
  end

  # A child's callback jobs are members of the parent batch, which waits for them.
  def test_a_childs_callback_put_off_still_holds_the_parent
    self.class.broken = false
    child = nil
    parent = recorded_batch(@queue) { child = recorded_batch(@queue) { push(Fragile) } }
    self.class.put_off = ->(job) { job['class'] == 'Wurk::Batch::CallbackJob' && job['args'].first == child.bid }
    drain
    self.class.put_off = nil

    assert_empty events_of(parent), 'the child has callbacks to run'
    promote('schedule')
    drain

    assert_equal %i[complete success], events_of(parent).sort
  end

  # --- a job that was taken out ------------------------------------------------------

  def test_a_removed_job_stays_out_when_a_limiter_reschedules_it
    Wurk::Limiter.window('rejoin', 1, :day, wait_timeout: 0).within_limit { nil }
    jid = nil
    batch = recorded_batch(@queue) do
      jid = push(Limited)
      Fragile.set(queue: @queue).perform_in(3600)
    end
    batch.remove_jobs(jid)
    drain

    assert_equal 2, redis('ZCARD', 'schedule'), 'precondition: the limiter rescheduled it'
    assert_equal [1, 1, 0], counters(batch)
    refute_includes live(batch), jid
  end

  private

  def push(klass) = klass.set(queue: @queue).perform_async

  def dead_jobs(count)
    count.times { push(Fragile) }
    drain

    assert_equal count, redis('ZCARD', 'dead'), 'precondition: the jobs died'
    self.class.broken = false
  end
end
