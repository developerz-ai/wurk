# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'

# A job killed inside `batch.jobs` leaves its hold (`hold:<jid>`) in the live set
# of its batch. The hold's own release only ever comes from a later run that
# enters the block again; a run that finds the work done and returns, or a job the
# poison brake buries, never does. So the job's own outcome has to release it, or
# the batch waits for a block nobody will ever close.
class BatchStaleHoldTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class Quiet
    include Wurk::Job

    def perform(*); end
  end

  class Dying
    include Wurk::Job

    sidekiq_options retry: false

    def perform(*) = raise('dies')
  end

  # Re-enters its own batch the way §2.6 documents, adding one sibling.
  class Growing
    include Wurk::Job

    def perform(queue)
      batch.jobs { Quiet.set(queue: queue).perform_async }
    end
  end

  def setup
    super
    @queue = "hold-#{Process.pid}-#{object_id}"
    start_worker(@queue)
  end

  def test_a_re_run_that_skips_the_block_still_lets_the_batch_finish
    jid = nil
    batch = recorded_batch(@queue) { jid = Quiet.set(queue: @queue).perform_async }
    leave_hold(batch, jid)
    drain

    assert_empty live(batch), 'the hold of the finished job is still in the live set'
    assert_equal [1, 0, 0], counters(batch)
    assert_equal %i[complete success], events_of(batch).sort
  end

  def test_a_job_that_dies_with_its_hold_out_still_completes_the_batch
    jid = nil
    batch = recorded_batch(@queue) { jid = Dying.set(queue: @queue).perform_async }
    leave_hold(batch, jid)
    drain

    assert_empty live(batch), 'the hold of the dead job is still in the live set'
    assert_equal [1, 1, 0], counters(batch), 'a dead job stays pending, its hold does not'
    assert_equal %i[complete death], events_of(batch).sort
  end

  # The other direction: a job may only release its own hold.
  def test_a_finished_job_leaves_another_jobs_hold_alone
    batch = recorded_batch(@queue) { Quiet.set(queue: @queue).perform_async }
    leave_hold(batch, 'someone-else')
    drain

    assert_equal ['hold:someone-else'], live(batch)
    assert_empty events_of(batch)
  end

  def test_a_re_run_that_enters_the_block_again_counts_the_hold_once
    jid = nil
    batch = recorded_batch(@queue) { jid = Growing.set(queue: @queue).perform_async(@queue) }
    leave_hold(batch, jid)
    drain

    assert_equal [2, 0, 0], counters(batch)
    assert_equal %i[complete success], events_of(batch).sort
  end

  private

  # What a SIGKILL inside the block leaves: the hold taken, nothing released.
  def leave_hold(batch, jid)
    Wurk.redis do |conn|
      Wurk::Lua::Loader.eval_cached(conn, :batch_hold, keys: ["b-#{batch.bid}", "b-#{batch.bid}-jids"],
                                                       argv: ["hold:#{jid}", Wurk::Batch::DEFAULT_EXPIRY_SECONDS])
    end
  end
end
