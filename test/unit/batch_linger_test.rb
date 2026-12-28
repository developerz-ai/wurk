# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'

# `linger = 0` asks for nothing to be kept of a batch that succeeded. Taken literally, it
# deleted the batch before its parent was told and before its callbacks ran: the parent
# waited for it until it expired, and a callback saw a batch with no parent and no counts.
class BatchLingerTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class Step
    include Wurk::Job

    sidekiq_options retry: 0

    class << self
      attr_accessor :failing
    end

    def perform(*) = (raise 'fails' if self.class.failing)
  end

  class Reader
    class << self
      attr_accessor :read
    end

    def on_success(status, _options) = self.class.read = [status.parent_bid, status.total]
  end

  def setup
    super
    @queue = "linger-#{Process.pid}-#{object_id}"
    Step.failing = false
    Reader.read = nil
    start_worker(@queue)
  end

  def test_a_child_that_keeps_nothing_still_finishes_its_parent
    parent, child = nested
    drain

    assert_equal %i[complete success], events_of(parent).sort
    assert_short_lived child
  end

  def test_a_child_that_keeps_nothing_lifts_its_death_from_the_parent
    Step.failing = true
    parent, child = nested
    drain

    assert_equal %i[complete death], events_of(parent).sort
    Step.failing = false
    Wurk::DeadSet.new.each(&:retry)
    drain

    assert_includes events_of(parent), :success
    assert_short_lived child
    assert_empty dead_batches
  end

  # The step workflow reopens `status.parent_bid` from here.
  def test_the_success_callback_can_still_read_the_batch
    parent, = nested
    drain

    assert_equal [parent.bid, 1], Reader.read
  end

  private

  def nested
    child = Wurk::Batch.new
    child.linger = 0
    child.callback_queue = @queue
    child.on(:success, Reader)
    parent = recorded_batch(@queue) do
      child.jobs { Step.set(queue: @queue).perform_async }
    end
    [parent, child]
  end

  def assert_short_lived(batch)
    ttls = batch_keys(batch.bid).map { |key| redis('TTL', key) }

    floor = Wurk::Batch::MIN_LINGER_SECONDS

    assert_equal 30, floor
    # 10 s of slack for a slow machine.
    assert_empty ttls.grep_v((floor - 10)..floor)
  end
end
