# frozen_string_literal: true

require_relative '../test_helper'

class UniqueJobsAbandonEnqueueTest < Wurk::Test::UnitCase
  def setup
    super
    digest = "uniquejobs:abandon-#{SecureRandom.hex(8)}"
    @keys = [digest, "#{digest}:QUEUED", "#{digest}:PRIMED", "#{digest}:LOCKED", "#{digest}:INFO",
             'uniquejobs:changelog', 'uniquejobs:digests', 'uniquejobs:expiring_digests']
  end

  def acquire(jid)
    invoke(:unique_jobs_queue_and_lock,
           [jid, 60_000, 'until_executed', 2, '', Time.now.to_f, 0, 'queue_and_lock.lua', "enqueue:#{jid}"])
  end

  def enqueue_waiter(jid)
    invoke(:unique_jobs_queue, [jid, 60_000, 'until_executed', 2, '', Time.now.to_f, 0, 'queue.lua'])
  end

  def invoke(script, arguments)
    Wurk.redis { |connection| Wurk::Lua::Loader.eval_cached(connection, script, keys: @keys, argv: arguments) }
  end

  def abandon(jid)
    invoke(:unique_jobs_abandon_enqueue, [jid, "enqueue:#{jid}"])
  end

  def abandoned_pair
    %w[aborted-first aborted-second].each do |jid|
      assert_equal [jid, 1], acquire(jid)
      assert_equal 1, abandon(jid)
    end
  end

  def test_abandoned_enqueue_signals_do_not_reduce_synchronous_lock_limit_capacity
    abandoned_pair

    assert_equal ['valid-first', 1], acquire('valid-first')
    assert_equal ['valid-second', 1], acquire('valid-second')
    assert_nil acquire('over-limit')
    assert_equal(%w[valid-first valid-second], Wurk.redis { |connection| connection.call('HKEYS', @keys[3]).sort })
    assert_equal(%w[1 1], Wurk.redis { |connection| connection.call('LRANGE', @keys[1], 0, -1) })
  end

  def test_abandoned_enqueue_signals_do_not_replace_real_waiter_capacity
    abandoned_pair

    assert_equal 'waiter-first', enqueue_waiter('waiter-first')
    assert_equal 'waiter-second', enqueue_waiter('waiter-second')
    assert_equal 'waiter-second', enqueue_waiter('over-limit')
    assert_equal(%w[waiter-second waiter-first 1 1], Wurk.redis do |connection|
      connection.call('LRANGE', @keys[1], 0, -1)
    end)
  end

  def test_abandonment_does_not_remove_a_queued_waiter_or_its_remaining_wait
    assert_equal ['holder', 1], acquire('holder')
    assert_equal 'waiter', enqueue_waiter('waiter')

    assert_equal 1, abandon('holder')
    assert_equal(%w[1 waiter], Wurk.redis { |connection| connection.call('LRANGE', @keys[1], 0, -1) })
    assert_operator Wurk.redis { |connection| connection.call('PTTL', @keys[1]) }, :>, 5000
  end
end
