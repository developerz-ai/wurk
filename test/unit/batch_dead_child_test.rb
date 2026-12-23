# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/batch_events'
require_relative '../support/command_spy'
require_relative '../support/inline_worker'

# A parent marked dead by one of its children. What lifts the mark is that child
# coming back (or being deleted), so that is the only time worth reading every
# sibling's flag. Read at each sibling's drain, it costs a parent of K children K
# reads K times over. Counted, not timed.
class BatchDeadChildTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class Quiet
    include Sidekiq::Job

    def perform(*); end
  end

  def setup
    super
    @queue = "bdc-#{Process.pid}-#{object_id}"
    start_worker(@queue)
  end

  def test_a_healthy_child_costs_the_same_beside_few_siblings_as_beside_many
    few, many = [3, 30].map { |siblings| cost_of_a_healthy_drain(siblings) }

    assert_equal few, many
  end

  # The same step in the opt-in recovery planner, for a child enrolled in it.
  def test_a_healthy_planned_child_costs_the_same_beside_few_siblings_as_beside_many
    few, many = [3, 30].map { |siblings| cost_of_a_healthy_drain(siblings, planned: true) }

    assert_equal few, many
  end

  def test_the_last_dead_child_to_recover_lets_the_parent_succeed
    parent, children = parent_of(3)
    children.first(2).each { |child| kill(child) }
    ack(children.last)

    children.first(2).each do |child|
      assert_equal '1', death_mark(parent), 'a child is still dead'
      push_again(child)
      ack(child)
    end

    assert_nil death_mark(parent)
    drain

    assert_includes events_of(parent), :success
  end

  def test_a_planned_child_that_recovers_lifts_the_mark_too
    parent, children = parent_of(2)
    enrol_in_planner(children.first)
    kill(children.first)
    ack(children.last)

    assert_equal '1', death_mark(parent)
    push_again(children.first)
    ack(children.first)

    assert_nil death_mark(parent)
  end

  # Deleted last, after every sibling has drained: no drain is left to notice.
  def test_deleting_the_dead_child_after_its_siblings_finished_lets_the_parent_succeed
    parent, children = parent_of(3)
    kill(children.first)
    children.drop(1).each { |child| ack(child) }
    drain
    children.first.status.delete
    drain

    assert_includes events_of(parent), :success
    assert_empty dead_batches
  end

  # Deleted first: the siblings' drains no longer look, so the delete has to.
  def test_deleting_the_dead_child_before_its_siblings_finish_lets_the_parent_succeed
    parent, children = parent_of(3)
    kill(children.first)
    children.first.status.delete
    children.drop(1).each { |child| ack(child) }
    drain

    assert_includes events_of(parent), :success
    assert_empty dead_batches
  end

  private

  def cost_of_a_healthy_drain(siblings, planned: false)
    _parent, children = parent_of(siblings + 1)
    kill(children.first)
    enrol_in_planner(children.last) if planned
    counted { ack(children.last) }
  end

  # The jobs are never run by the worker here: the tests ack them one by one.
  def parent_of(count)
    children = []
    parent = recorded_batch(@queue) do
      count.times { children << Wurk::Batch.new.tap { |child| child.jobs { push_one } } }
    end
    redis('DEL', "queue:#{@queue}")
    [parent, children]
  end

  def push_one = Sidekiq::Client.push('class' => Quiet, 'args' => [], 'queue' => @queue)
  def jid_of(child) = (live(child) + redis('SMEMBERS', "b-#{child.bid}-died")).first
  def death_mark(batch) = redis('HGET', "b-#{batch.bid}", 'death')

  def kill(child)
    Wurk::Batch::DeathHandler.call({ 'bid' => child.bid, 'jid' => jid_of(child) }, RuntimeError.new('boom'))
  end

  # What the dead set's Retry does with the entry it took out.
  def push_again(child)
    Sidekiq::Client.push('class' => Quiet, 'args' => [], 'queue' => @queue, 'jid' => jid_of(child),
                         'bid' => child.bid, 'created_at' => 1)
    redis('DEL', "queue:#{@queue}")
  end

  def ack(child)
    middleware = Wurk::Batch::ServerMiddleware.new
    middleware.config = Wurk.configuration
    middleware.call(nil, { 'bid' => child.bid, 'jid' => jid_of(child) }, @queue) { nil }
  end

  def enrol_in_planner(child)
    redis('HSET', "b-#{child.bid}", 'callbacks', '[]', '_wurk_ack_protocol', 'success-v1',
          '_wurk_callback_protocol', 'v1', '_wurk_callback_planner', 'v1', '_wurk_callback_revision', '0')
  end

  def counted
    spy = Wurk::Test::CommandSpy.new(Wurk.redis_pool)
    Thread.current[:wurk_capsule] = spy
    yield
    spy.count
  ensure
    Thread.current[:wurk_capsule] = nil
  end
end
