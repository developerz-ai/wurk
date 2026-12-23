# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'

# Parity oracle for when an iterable job stops, and which hooks it calls on the
# way. Sources:
#
# - Sidekiq wiki, "Iteration", Callbacks: `on_start` is for the first start,
#   `on_resume` for each later one; `on_stop` is called when the job is done
#   processing for now, "due to completion or interruption"; `on_cancel` when it was
#   cancelled; `on_complete` when the enumerator has finished. Iteration data is
#   removed after `on_complete`.
# - Sidekiq Changes.md: `max_iteration_runtime` is a global limit on how long an
#   iterable job may run before it is interrupted and put back to resume later.
# - docs/target/sidekiq-free.md §6.4 (the surface) and §4.1 (the config key, nil by
#   default).
#
# Three more were observed by running jobs like these on Sidekiq 8.1.7, since no
# page states them: an enumerator of nil means there is nothing to do, `throw
# :abort` ends the iteration and counts as completion, and the enumerator is built
# before the start hook runs. A job put back for its runtime limit goes behind the
# jobs already waiting, as any push does (spec §7.1, §10.3).
class IterableLifecycleParityTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker

  LOG = [] # rubocop:disable Style/MutableConstant -- the log itself

  # Three items, every hook recorded.
  class Traced
    include Sidekiq::IterableJob

    def build_enumerator(*, cursor:)
      LOG << [:build, cursor]
      array_enumerator(%w[a b c], cursor: cursor)
    end

    def each_iteration(item, *) = LOG << item
    def on_start = LOG << :start
    def on_resume = LOG << :resume
    def on_stop = LOG << :stop
    def on_cancel = LOG << :cancel
    def on_complete = LOG << :complete
  end

  class Nothing < Traced
    def build_enumerator(*, cursor:) = LOG.push([:build, cursor]) && nil
  end

  class Aborting < Traced
    def each_iteration(item, *)
      super
      throw :abort if item == 'b'
    end
  end

  # Throws VALUE once, inside the second item.
  class ThrowingOnce < Traced
    class << self
      attr_accessor :value
    end

    def each_iteration(item, *)
      super
      throw :abort, self.class.value if item == 'b' && LOG.count('b') == 1
    end
  end

  # Stops once, inside the second item.
  class InterruptedOnce < Traced
    def each_iteration(item, *)
      super
      raise Sidekiq::Job::Interrupted if item == 'b' && LOG.count('b') == 1
    end
  end

  # Another job in the queue, waiting for its turn.
  class Waiting
    include Sidekiq::Job

    def perform(*) = LOG << :waiting
  end

  # Uses up the runtime limit on every item.
  class Slow < Traced
    def each_iteration(item, *)
      super
      sleep MAX_RUNTIME * 1.5
    end
  end

  MAX_RUNTIME = 0.05

  def setup
    super
    LOG.clear
    @queue = "iterable-#{Process.pid}-#{object_id}"
    start_worker(@queue)
  end

  # --- hooks ----------------------------------------------------------------

  def test_a_completed_run_stops_then_completes
    run_job(Traced)

    assert_equal ['a', 'b', 'c', :stop, :complete], LOG.last(5)
  end

  def test_the_enumerator_is_built_before_the_start_hook
    run_job(Traced)

    assert_equal [[:build, nil], :start], LOG.first(2)
  end

  def test_a_resumed_run_builds_from_the_cursor_then_resumes
    jid = run_job(InterruptedOnce)

    first_run = [[:build, nil], :start, 'a', 'b', :stop]

    assert_equal first_run, LOG
    run_job(InterruptedOnce, jid: jid)

    assert_equal [[:build, 1], :resume, 'b', 'c', :stop, :complete], LOG.drop(first_run.size)
  end

  def test_a_cancelled_run_cancels_stops_and_completes_without_iterating
    jid = SecureRandom.hex(12)
    Sidekiq::Client.new.cancel!(jid)
    run_job(Traced, jid: jid)

    assert_equal %i[cancel stop complete], LOG.last(3)
    assert_empty LOG & %w[a b c]
  end

  # --- nothing to do ----------------------------------------------------------

  def test_an_enumerator_of_nil_finishes_the_job_without_running_a_hook
    jid = run_job(Nothing)

    assert_equal [[:build, nil]], LOG
    refute state?(jid)
  end

  # --- throw :abort --------------------------------------------------------------

  def test_throwing_abort_ends_the_iteration_and_completes_the_job
    jid = run_job(Aborting)

    assert_equal ['a', 'b', :stop, :complete], LOG.last(4)
    refute state?(jid), 'an aborted job is finished: nothing may resume it'
  end

  # Only nil and true mean "done".
  def test_throwing_abort_with_true_completes_the_job
    ThrowingOnce.value = true
    jid = run_job(ThrowingOnce)

    assert_equal ['b', :stop, :complete], LOG.last(3)
    refute state?(jid)
  end

  # `throw :abort, false` is an interruption: the items left are done on the next run.
  def test_throwing_abort_with_false_resumes_the_job_later
    ThrowingOnce.value = false
    ThrowingOnce.set(queue: @queue).perform_async
    drain

    assert_equal %w[a b b c], LOG.grep(String)
    assert_equal %i[start stop resume stop complete], LOG.grep(Symbol)
    assert_equal [0, 0], [redis('ZCARD', 'retry'), redis('ZCARD', 'dead')]
  end

  # Any other value is a mistake in the job, and fails it like one.
  def test_throwing_abort_with_anything_else_fails_the_job_and_keeps_its_place
    ThrowingOnce.value = :cancelled
    jid = SecureRandom.hex(12)
    error = assert_raises(RuntimeError) { perform(ThrowingOnce, jid) }

    refute_kind_of Sidekiq::Job::Interrupted, error
    assert_match(/:cancelled/, error.message)
    assert_equal :stop, LOG.last
    assert_equal '1', redis('HGET', "it-#{jid}", 'c')
  end

  # --- max_iteration_runtime -------------------------------------------------------

  def test_a_run_past_the_limit_is_interrupted_with_its_place_saved
    jid = SecureRandom.hex(12)

    with_max_runtime(MAX_RUNTIME) do
      assert_raises(Sidekiq::Job::Interrupted) { perform(Slow, jid) }
    end

    assert_equal ['a', :stop], LOG.last(2)
    assert_equal '1', redis('HGET', "it-#{jid}", 'c'), 'the cursor of the first item not run'
  end

  # Through a worker: each interrupted run is queued again, nothing is retried, and
  # every item runs exactly once.
  def test_a_job_over_the_limit_finishes_across_several_runs
    with_max_runtime(MAX_RUNTIME) do
      Slow.set(queue: @queue).perform_async
      drain
    end

    assert_equal %w[a b c], LOG.grep(String)
    assert_equal 1, LOG.count(:start)
    assert_equal 2, LOG.count(:resume)
    assert_equal 1, LOG.count(:complete)
    assert_equal [0, 0], [redis('ZCARD', 'retry'), redis('ZCARD', 'dead')]
  end

  # The limit is often read from ENV, or quoted in the YAML file.
  def test_a_limit_given_as_text_counts_as_a_number
    jid = SecureRandom.hex(12)
    with_max_runtime('0') { 3.times { run_job(Traced, jid: jid) } }

    assert_equal %w[a b c], LOG.grep(String)
    assert_raises(ArgumentError) { with_max_runtime('soon') { Traced.new.perform } }
  end

  # The limit may be used up before the first item. Every run still does one, or the
  # job would be interrupted at the same place for ever.
  def test_a_run_always_gets_through_one_item
    jid = SecureRandom.hex(12)
    with_max_runtime(0) { 3.times { run_job(Traced, jid: jid) } }

    assert_equal %w[a b c], LOG.grep(String)
    assert_equal 1, LOG.count(:complete)
  end

  def test_a_job_over_the_limit_lets_the_queue_go_first
    with_max_runtime(MAX_RUNTIME) do
      Slow.set(queue: @queue).perform_async
      Waiting.set(queue: @queue).perform_async
      drain
    end

    assert_equal ['a', :waiting, 'b', 'c'], LOG & ['a', 'b', 'c', :waiting]
  end

  # A job that waits for something throws this again and again. In front of its queue
  # it would be fetched each time, and nothing behind it would ever run.
  def test_a_job_that_gives_its_turn_away_lets_the_queue_go_first
    ThrowingOnce.value = false
    ThrowingOnce.set(queue: @queue).perform_async
    Waiting.set(queue: @queue).perform_async
    drain

    assert_equal(['a', 'b', :waiting, 'b', 'c'], LOG.select { |entry| entry.is_a?(String) || entry == :waiting })
  end

  # A stopping worker wants the job back first, so it finishes ahead of the backlog
  # after the restart. That holds when the limit is used up at the same moment.
  def test_a_shutdown_outranks_the_limit
    raised = [true, false].to_h do |stopping|
      job = Slow.new
      job.jid = SecureRandom.hex(12)
      job.define_singleton_method(:interrupted?) { stopping && LOG.include?('a') }
      LOG.clear
      [stopping, with_max_runtime(MAX_RUNTIME) { assert_raises(Sidekiq::Job::Interrupted) { job.perform } }.class]
    end

    assert_equal({ true => Sidekiq::Job::Interrupted, false => Wurk::IterableJob::Paused }, raised)
  end

  def test_a_cancellation_outranks_the_limit
    job = Slow.new
    job.jid = SecureRandom.hex(12)
    job.define_singleton_method(:around_iteration) { |&block| block.call.tap { cancel! } }
    with_max_runtime(MAX_RUNTIME) { job.perform }

    assert_equal ['a', :cancel, :stop, :complete], LOG.last(4)
  end

  def test_without_a_limit_a_slow_job_runs_through
    assert_nil Sidekiq.default_configuration[:max_iteration_runtime]
    run_job(Slow)

    assert_equal %w[a b c], LOG.grep(String)
    assert_equal 0, LOG.count(:resume)
  end

  private

  # One run, as the worker makes it; an interruption is part of the script here.
  def run_job(klass, jid: SecureRandom.hex(12))
    perform(klass, jid)
    jid
  rescue Sidekiq::Job::Interrupted
    jid
  end

  def perform(klass, jid)
    job = klass.new
    job.jid = jid
    job.perform
  end

  def state?(jid) = redis('EXISTS', "it-#{jid}") == 1

  def with_max_runtime(seconds)
    config = Sidekiq.default_configuration
    previous = config[:max_iteration_runtime]
    config[:max_iteration_runtime] = seconds
    yield
  ensure
    config[:max_iteration_runtime] = previous
  end
end
