# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'

# `complete?` answers the question the `:complete` callback answers, and that
# callback waits for the child batches (spec §2.4). A parent whose own jobs are
# done while a child still runs is not complete, in any of the views of it.
class BatchRunningChildStatusTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class Quiet
    include Wurk::Job

    def perform(*); end
  end

  def setup
    super
    @queue = "child-#{Process.pid}-#{object_id}"
    start_worker(@queue)
    @parent = recorded_batch(@queue) do
      Quiet.set(queue: @queue).perform_async
      @child = recorded_batch(@queue) { Quiet.set(queue: @queue).perform_in(3600) }
    end
    drain
  end

  def test_the_parent_is_not_complete_while_the_child_runs
    assert_empty events_of(@parent), 'precondition: the parent has not fired'
    refute_predicate @parent.status, :complete?
  end

  def test_the_polling_data_and_the_listing_row_agree
    refute @parent.status.data['complete'], '#data'
    refute @parent.status.summary['complete'], '#summary'
    refute listing_row(@parent)['complete'], 'BatchSet#snapshot'
  end

  def test_join_waits_for_the_child
    joined = Thread.new { @parent.status.join }

    assert_nil joined.join(Wurk::Batch::Status::JOIN_POLL_INTERVAL / 2), 'join returned with a child still running'
    promote('schedule')
    drain

    assert joined.join(10), 'join never returned once the child was done'
  ensure
    joined&.kill
  end

  def test_the_parent_is_complete_once_the_child_is
    promote('schedule')
    drain

    assert_predicate @parent.status, :complete?
    assert @parent.status.data['complete']
    assert listing_row(@parent)['complete']
  end

  private

  def listing_row(batch)
    _size, rows = Wurk::BatchSet.new.snapshot(0, 50)
    rows.find { |row| row['bid'] == batch.bid } || flunk("batch #{batch.bid} is not listed")
  end
end
