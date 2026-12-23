# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require 'wurk/unique'

# A pipe reads its upstream's stored result, and `status_retention = 0` deletes that
# result the moment the job succeeds. Such a chain ran its first link and then broke,
# every time; it is refused before anything is written, like a pipe from an untracked
# or an encrypted node.
class FlowChainRetentionTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker

  class Fetch
    include Wurk::Job

    def perform(*) = 'fetched'
  end

  class UniqueFetch < Fetch
    sidekiq_options unique_for: 600
  end

  class Store
    include Wurk::Job

    class << self
      attr_accessor :stored
    end

    def perform(value) = self.class.stored = value
  end

  def setup
    super
    @queue = "retention-#{Process.pid}-#{object_id}"
    @retention = Wurk.configuration[:status_retention]
    Store.stored = nil
    start_worker(@queue)
  end

  def teardown
    Wurk.configuration[:status_retention] = @retention
  ensure
    super
  end

  def test_a_chain_is_refused_when_results_are_deleted_on_success
    Wurk.configuration[:status_retention] = 0
    flow = chain
    error = assert_raises(Wurk::Flow::InvalidGraph) { flow.run }

    assert_match(/status_retention/, error.message, 'the message names the setting to change')
    assert_equal 0, redis('EXISTS', Wurk::Keys.flow(flow.fid))
    assert_empty queued(@queue)
  end

  # The refusal names a setting to change. The flow has to run once it is changed, and
  # not be told that a job which never existed is a duplicate.
  def test_a_refused_chain_leaves_no_unique_lock_behind
    Wurk::Unique.enable!
    Wurk.configuration[:status_retention] = 0
    assert_raises(Wurk::Flow::InvalidGraph) { chain(UniqueFetch).run }

    assert_empty redis('KEYS', 'unique:*')
    Wurk.configuration[:status_retention] = 60
    chain(UniqueFetch).run
    drain

    assert_equal 'fetched', Store.stored
  ensure
    Wurk::Unique.disable!
  end

  def test_a_flow_without_a_pipe_does_not_care
    Wurk.configuration[:status_retention] = 0
    queue = @queue
    flow = Wurk::Flow.new { |f| f.job(Fetch, queue: queue, depends_on: f.job(Fetch, queue: queue)) }
    flow.callback_queue = @queue
    flow.run
    drain

    assert_equal 'succeeded', redis('HGET', Wurk::Keys.flow(flow.fid), 'state')
  end

  def test_a_chain_runs_with_any_other_retention
    Wurk.configuration[:status_retention] = 60
    chain.run
    drain

    assert_equal 'fetched', Store.stored
  end

  private

  def chain(first = Fetch)
    queue = @queue
    flow = Wurk::Flow.chain do |c|
      c.job(first, queue: queue)
      c.job(Store, queue: queue)
    end
    flow.callback_queue = @queue
    flow
  end
end
