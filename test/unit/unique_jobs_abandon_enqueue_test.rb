# frozen_string_literal: true

require_relative '../test_helper'

class UniqueJobsAbandonEnqueueTest < Wurk::Test::UnitCase
  def setup
    super
    digest = "uniquejobs:abandon-#{SecureRandom.hex(8)}"
    @keys = [digest, "#{digest}:QUEUED", "#{digest}:PRIMED", "#{digest}:LOCKED", "#{digest}:INFO",
             'uniquejobs:changelog', 'uniquejobs:digests', 'uniquejobs:expiring_digests']
  end

  def teardown
    Array(@blocked).each do |thread, client|
      client.close
      thread.kill
    end
  ensure
    super
  end

  def acquire(jid, limit: 2)
    invoke(:unique_jobs_queue_and_lock,
           [jid, 60_000, 'until_executed', limit, '', Time.now.to_f, 0, 'queue_and_lock.lua', "enqueue:#{jid}"])
  end

  def unlock(jid, limit: 2)
    invoke(:unique_jobs_unlock,
           [jid, 60_000, 'until_executed', limit, '', Time.now.to_f, 0, 'unlock.lua', 0, ''])
  end

  def enqueue_waiter(jid)
    invoke(:unique_jobs_queue, [jid, 60_000, 'until_executed', 2, '', Time.now.to_f, 0, 'queue.lua'])
  end

  def invoke(script, arguments)
    Wurk.redis { |connection| Wurk::Lua::Loader.eval_cached(connection, script, keys: @keys, argv: arguments) }
  end

  def abandon(jid, limit: 2)
    invoke(:unique_jobs_abandon_enqueue, [jid, "enqueue:#{jid}", limit.to_s])
  end

  def signals = Wurk.redis { |connection| connection.call('LRANGE', @keys[1], 0, -1) }

  # `count` clients parked in the BLMOVE of Locksmith#pop_queued. Joining one
  # answers what woke it, nil after 5 seconds.
  def blocked_waiters(count)
    @blocked = Array.new(count) do
      client = RedisClient.config(url: Wurk::Test.redis_url, reconnect_attempts: 0).new_client
      thread = Thread.new { client.blocking_call(6, 'BLMOVE', @keys[1], @keys[2], 'RIGHT', 'LEFT', 5) }
      thread.report_on_exception = false
      [thread, client]
    end
    wait_until { Wurk.redis { |c| c.call('INFO', 'clients') }[/^blocked_clients:(\d+)/, 1].to_i >= count }
    @blocked.map(&:first)
  end

  def wait_until
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until yield
      raise 'not reached within 5s' if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.005
    end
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
    assert_equal [nil, 'valid-second'], acquire('over-limit'), 'a refusal names the last to take a slot'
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

  # A signal wakes one waiter at a time, and only as many as the lock has slots
  # can use one: beyond that a halted push used to add one more each time.
  def test_abandons_keep_no_more_wake_signals_than_the_lock_has_slots
    { nil => 1, 0 => 1, 1 => 1, 3 => 3 }.each do |limit, slots|
      5.times do |i|
        assert_equal ["push-#{i}", 1], acquire("push-#{i}", limit: limit.to_i)
        assert_equal 1, abandon("push-#{i}", limit: limit)
      end

      assert_equal ['1'] * slots, signals, "lock_limit #{limit.inspect}"
      Wurk.redis { |connection| connection.call('DEL', *@keys) }
    end
  end

  def test_an_abandon_wakes_a_blocked_waiter_whatever_the_limit
    [nil, 0, 1, 3].each do |limit|
      acquire('holder', limit: limit.to_i)
      waiter, = blocked_waiters(1)
      abandon('holder', limit: limit)

      assert_equal '1', waiter.value, "lock_limit #{limit.inspect}"
      assert_empty signals, 'the waiter took the signal'
      Wurk.redis { |connection| connection.call('DEL', *@keys) }
    end
  end

  # The cap counts what is left in the list. A blocked waiter takes its signal as
  # it lands, so each freed slot still reaches one, whichever way it was freed.
  def test_every_freed_slot_wakes_one_blocked_waiter
    3.times { |i| acquire("holder-#{i}", limit: 3) }
    waiters = blocked_waiters(3)
    abandon('holder-0', limit: 3)
    unlock('holder-1', limit: 3)
    unlock('holder-2', limit: 3)

    assert_equal %w[1 1 1], waiters.map(&:value)
    assert_empty signals
  end
end
