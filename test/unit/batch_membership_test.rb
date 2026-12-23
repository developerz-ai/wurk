# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'

# Only a member of a batch moves its ledger. A job leaves a batch by succeeding,
# by `remove_jobs`, or because the batch itself was deleted; its payload still
# carries the `bid`, so whatever happens to that payload afterwards reaches the
# ack scripts, and none of it is the batch's business any more.
class BatchMembershipTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class << self
    attr_accessor :failing
  end

  class Quiet
    include Wurk::Job

    def perform(*); end
  end

  class Dying
    include Wurk::Job

    sidekiq_options retry: false

    def perform(*) = raise('dies')
  end

  class Flaky
    include Wurk::Job

    def perform(*) = (raise 'fails' if BatchMembershipTest.failing)
  end

  # Succeeds once; a second run finds the work already done and raises.
  class NotIdempotent
    include Wurk::Job

    sidekiq_options retry: false

    class << self
      attr_accessor :runs
    end

    def perform(*)
      self.class.runs += 1
      raise 'already done' if self.class.runs > 1
    end
  end

  class RetriedNotIdempotent < NotIdempotent
    sidekiq_options retry: 3
  end

  def setup
    super
    @queue = "member-#{Process.pid}-#{object_id}"
    self.class.failing = true
    NotIdempotent.runs = RetriedNotIdempotent.runs = 0
    start_worker(@queue)
  end

  # --- a job taken out with remove_jobs ------------------------------------

  def test_the_death_of_a_removed_job_does_not_touch_the_batch
    removed = nil
    batch = recorded_batch(@queue) do
      removed = push(Dying)
      push(Quiet)
    end
    batch.remove_jobs(removed)
    drain

    assert_equal %i[complete success], events_of(batch).sort
    assert_empty dead_batches
    assert_empty batch.status.dead_jids
  end

  def test_the_failure_of_a_removed_job_is_not_counted
    removed = nil
    batch = recorded_batch(@queue) do
      removed = push(Flaky)
      Quiet.set(queue: @queue).perform_in(3600)
    end
    batch.remove_jobs(removed)
    drain

    assert_equal [1, 1, 0], counters(batch)
    assert_empty batch.status.failed_jids
  end

  # The retry set holds the removed job's payload; promoting it must queue the
  # job, not enrol it again.
  def test_the_retry_of_a_removed_job_does_not_rejoin_the_batch
    removed = nil
    batch = recorded_batch(@queue) do
      removed = push(Flaky)
      Quiet.set(queue: @queue).perform_in(3600)
    end
    drain
    batch.remove_jobs(removed)
    promote('retry')

    assert_equal([removed], queued(@queue).map { |job| job['jid'] }, 'the job itself still runs')
    assert_equal [1, 1, 0], counters(batch)
    refute_includes live(batch), removed
  end

  # --- a job that already succeeded and is delivered again ------------------

  def test_a_second_delivery_that_dies_does_not_kill_an_open_batch
    batch = recorded_batch(@queue) do
      push(NotIdempotent)
      Quiet.set(queue: @queue).perform_in(3600)
    end
    deliver_twice
    promote('schedule')
    drain

    assert_equal 2, NotIdempotent.runs
    assert_equal %i[complete success], events_of(batch).sort
    assert_empty dead_batches
  end

  def test_a_second_delivery_that_dies_does_not_kill_a_succeeded_batch
    batch = recorded_batch(@queue) { push(NotIdempotent) }
    deliver_twice

    assert_equal %i[complete success], events_of(batch).sort
    assert_nil redis('HGET', "b-#{batch.bid}", 'death')
    assert_empty dead_batches
  end

  def test_a_second_delivery_that_is_retried_is_not_counted_again
    batch = recorded_batch(@queue) do
      push(RetriedNotIdempotent)
      Quiet.set(queue: @queue).perform_in(3600)
    end
    deliver_twice
    promote('retry')

    assert_equal [2, 1, 0], counters(batch)
  end

  # --- a batch that is gone -------------------------------------------------

  def test_a_straggler_dying_after_the_batch_was_deleted_leaves_nothing_behind
    batch = recorded_batch(@queue) { push(Dying) }
    batch.status.delete
    drain

    assert_empty batch_keys(batch.bid)
    assert_empty dead_batches
    assert_empty Wurk::Batch::DeadSet.new.to_a
  end

  def test_a_straggler_failing_after_the_batch_was_deleted_leaves_nothing_behind
    batch = recorded_batch(@queue) { push(Flaky) }
    batch.status.delete
    drain

    assert_empty batch_keys(batch.bid)
  end

  # flows.md: "Nothing that ack does can revive the flow."
  def test_a_straggler_dying_after_its_flow_was_abandoned_leaves_nothing_behind
    queue = @queue
    flow = Wurk::Flow.new { |f| f.job(Quiet, queue: queue, depends_on: f.job(Dying, queue: queue)) }
    flow.callback_queue = @queue
    flow.run
    flow.abandon
    drain

    assert_empty(flow.bids.flat_map { |bid| batch_keys(bid) })
    assert_empty dead_batches
  end

  # --- a dead child that is deleted ------------------------------------------

  # The parent carries the child's death only because the child exists. Once an
  # operator deletes it, nothing in the subtree is dead.
  def test_deleting_the_only_dead_child_lets_the_parent_succeed
    parent, child = parent_of_a_dead_child
    child.status.delete
    promote('schedule')
    drain

    assert_equal %i[complete death success], events_of(parent).sort
    assert_empty dead_batches
  end

  def test_deleting_one_dead_child_keeps_the_parent_dead_while_another_is
    other = nil
    parent, child = parent_of_a_dead_child { other = recorded_batch(@queue) { push(Dying) } }
    child.status.delete
    promote('schedule')
    drain

    refute_includes events_of(parent), :success
    assert_equal [parent.bid, other.bid].sort, dead_batches.sort
  end

  def test_deleting_a_dead_child_keeps_a_parent_with_its_own_dead_job_dead
    parent, child = parent_of_a_dead_child { push(Dying) }
    child.status.delete
    promote('schedule')
    drain

    refute_includes events_of(parent), :success
    assert_equal [parent.bid], dead_batches
  end

  private

  def push(klass) = klass.set(queue: @queue).perform_async

  # What the reaper does after a SIGKILL that lands between the batch ack and the
  # list ACK: the finished job's payload goes back to its queue.
  def deliver_twice
    payload = redis('LINDEX', "queue:#{@queue}", 0)
    drain
    redis('LPUSH', "queue:#{@queue}", payload)
    drain
  end

  def parent_of_a_dead_child
    child = nil
    parent = recorded_batch(@queue) do
      Quiet.set(queue: @queue).perform_in(3600)
      child = recorded_batch(@queue) { push(Dying) }
      yield if block_given?
    end
    drain

    assert_includes events_of(parent), :death
    [parent, child]
  end
end
