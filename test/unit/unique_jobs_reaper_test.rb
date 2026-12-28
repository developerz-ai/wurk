# frozen_string_literal: true

require_relative '../test_helper'

# The native orphan reaper: a lock goes only when no job anywhere still carries
# its digest, the run is bounded, and one process in a mixed fleet runs it.
class UniqueJobsReaperTest < Wurk::Test::UnitCase
  def setup
    super
    Wurk::UniqueJobs.reset!
    Wurk::UniqueJobs.config.reaper_timeout = 10
    @old = Time.now.to_f - 3600
    Wurk::UniqueJobs::Orphans::PrimedSweep.cursor = '0'
  end

  def teardown
    Wurk::UniqueJobs::Orphans::Manager.stop
    Wurk::UniqueJobs.reset!
  ensure
    super
  end

  def lock(digest, score: @old, jid: SecureRandom.hex(12))
    Wurk.redis do |c|
      c.call('SET', digest, jid)
      c.call('HSET', "#{digest}:LOCKED", jid, score)
      c.call('ZADD', 'uniquejobs:digests', score, digest)
    end
  end

  def payload(digest, created_at: (@old * 1000).to_i)
    Wurk.dump_json('class' => 'X', 'jid' => SecureRandom.hex(12), 'args' => [], 'lock_digest' => digest,
                   'created_at' => created_at)
  end

  def digests = Wurk.redis { |c| c.call('ZRANGE', 'uniquejobs:digests', 0, -1) }
  def reap = Wurk::UniqueJobs::Orphans::Reaper.call

  # `count` locks of jobs waiting in the retry set, oldest first.
  def hold_live_locks(count)
    count.times do |i|
      lock("uniquejobs:live#{i}", score: @old + i)
      Wurk.redis { |c| c.call('ZADD', 'retry', Time.now.to_f + 60 + i, payload("uniquejobs:live#{i}")) }
    end
  end

  def with_reaper_constant(name, value)
    reaper = Wurk::UniqueJobs::Orphans::Reaper
    before = reaper.const_get(name)
    reaper.send(:remove_const, name)
    reaper.const_set(name, value)
    yield
  ensure
    reaper.send(:remove_const, name)
    reaper.const_set(name, before)
  end

  def test_reaps_a_lock_no_job_holds
    lock('uniquejobs:orphan')

    assert_equal 1, reap
    assert_empty digests
    assert_empty(Wurk.redis { |c| c.call('KEYS', 'uniquejobs:orphan*') })
  end

  # Its job is pushed when the nodes it depends on are done, maybe hours after it took the lock.
  def test_keeps_the_lock_of_a_job_waiting_in_a_flow
    flow = Wurk::Flow.new do |f|
      f.job(Wurk::Batch::Empty, depends_on: f.job(Wurk::Batch::Empty), lock_digest: 'uniquejobs:step')
    end
    flow.run
    Wurk.redis { |c| c.call('DEL', 'queue:default') }
    lock('uniquejobs:step')

    assert_equal 0, reap

    Wurk::Flow.abandon(flow.fid)

    assert_equal 1, reap
  end

  def test_keeps_a_lock_younger_than_the_timeout
    lock('uniquejobs:fresh', score: Time.now.to_f)

    assert_equal 0, reap
    assert_equal ['uniquejobs:fresh'], digests
  end

  def test_keeps_every_lock_a_job_still_carries
    %w[queued scheduled retrying private running].each { |name| lock("uniquejobs:#{name}") }
    Wurk.redis do |c|
      c.call('SADD', 'queues', 'default')
      c.call('LPUSH', 'queue:default', payload('uniquejobs:queued'))
      c.call('ZADD', 'schedule', Time.now.to_f + 60, payload('uniquejobs:scheduled'))
      c.call('ZADD', 'retry', Time.now.to_f + 60, payload('uniquejobs:retrying'))
      # A dead worker's private list: in no public queue until it is reclaimed.
      c.call('LPUSH', 'queue:default|dead-host|999999|0123456789ab|0', payload('uniquejobs:private'))
      c.call('SADD', 'processes', 'host:1:abc')
      work = { 'queue' => 'default', 'payload' => payload('uniquejobs:running:RUN'), 'run_at' => @old }
      c.call('HSET', 'host:1:abc:work', 'tid', Wurk.dump_json(work))
    end
    lock('uniquejobs:gone')

    assert_equal 1, reap
    assert_equal %w[uniquejobs:private uniquejobs:queued uniquejobs:retrying uniquejobs:running uniquejobs:scheduled],
                 digests.sort
  end

  # A lock that ran out by its TTL leaves its digest in the index. A push that takes it
  # anew while the reaper is still reading must not lose the lock to that old entry.
  def test_a_lock_taken_again_during_the_run_is_left_alone
    Wurk.redis do |c|
      c.call('ZADD', 'uniquejobs:digests', @old, 'uniquejobs:unlocked')
      c.call('ZADD', 'uniquejobs:expiring_digests', @old, 'uniquejobs:expired')
    end
    reaper = Wurk::UniqueJobs::Orphans::Reaper.new
    judged = []
    push_again = ->(digests) { digests.each { |d| lock(judged.push(d).last, score: Time.now.to_f, jid: 'new') } }
    %i[orphans expired_digests].each { |read| reaper.define_singleton_method(read) { push_again.call(super()) } }
    reaped = reaper.call

    assert_equal %w[uniquejobs:expired uniquejobs:unlocked], judged.sort, 'precondition: both were judged free'
    judged.each { |digest| assert_equal ['new'], Wurk::UniqueJobs::Lock.new(digest).locked_jids, digest }
    assert_equal 0, reaped
  end

  # The gem keeps every lock while any job created after the cutoff runs.
  def test_a_recently_created_running_job_keeps_every_lock
    lock('uniquejobs:orphan')
    Wurk.redis do |c|
      c.call('SADD', 'processes', 'host:1:abc')
      work = { 'payload' => payload('uniquejobs:other', created_at: (Time.now.to_f * 1000).to_i), 'run_at' => @old }
      c.call('HSET', 'host:1:abc:work', 'tid', Wurk.dump_json(work))
    end

    assert_equal 0, reap
  end

  def test_an_unreadable_payload_counts_every_string_in_it
    lock('uniquejobs:maybe')
    Wurk.redis do |c|
      c.call('SADD', 'queues', 'default')
      c.call('LPUSH', 'queue:default', '{"lock_digest":"uniquejobs:maybe", truncated')
    end

    assert_equal 0, reap
  end

  def test_expired_until_expired_digests_go_too
    Wurk.redis do |c|
      c.call('ZADD', 'uniquejobs:expiring_digests', @old, 'uniquejobs:expired')
      c.call('ZADD', 'uniquejobs:expiring_digests', Time.now.to_f + 600, 'uniquejobs:live')
      c.call('SET', 'uniquejobs:expired', 'j')
    end

    assert_equal 1, reap
    assert_equal(['uniquejobs:live'], Wurk.redis { |c| c.call('ZRANGE', 'uniquejobs:expiring_digests', 0, -1) })
  end

  def test_a_run_reaps_at_most_reaper_count
    Wurk::UniqueJobs.config.reaper_count = 3
    5.times { |i| lock("uniquejobs:o#{i}") }

    assert_equal 3, reap
    assert_equal 2, digests.size
  end

  # Locks that jobs still hold, all older than the orphan: with as many of them
  # as one run may delete, the orphan behind them was never reached, on this run
  # or any later one, and its job stayed blocked.
  def test_live_locks_ahead_of_an_orphan_do_not_hide_it
    Wurk::UniqueJobs.config.reaper_count = 3
    hold_live_locks(5)
    2.times { |i| lock("uniquejobs:orphan#{i}", score: @old + 60) }

    assert_equal 2, reap
    assert_empty digests.grep(/orphan/)
    assert_equal 5, digests.size
  end

  def test_an_orphan_a_page_of_live_locks_later_is_reached
    Wurk::UniqueJobs.config.reaper_count = 3
    with_reaper_constant(:PAGE, 4) do
      hold_live_locks(9)
      lock('uniquejobs:orphan', score: @old + 60)

      assert_equal 1, reap
      assert_equal 9, digests.size
    end
  end

  # The limit counts orphans, wherever they sit between live locks.
  def test_a_run_past_live_locks_still_stops_at_reaper_count
    Wurk::UniqueJobs.config.reaper_count = 3
    hold_live_locks(4)
    5.times { |i| lock("uniquejobs:orphan#{i}", score: @old + 60 + i) }

    assert_equal 3, reap
    assert_equal %w[uniquejobs:orphan3 uniquejobs:orphan4], digests.grep(/orphan/)
    assert_equal 2, reap
  end

  # Reading where the jobs are can outlast reaper_timeout on its own. The first
  # page is judged anyway, or such a run would never delete anything.
  def test_a_run_past_its_deadline_still_judges_the_first_page
    Wurk::UniqueJobs.config.reaper_timeout = 0
    lock('uniquejobs:orphan')

    assert_equal 1, reap
  end

  # Busy queues: skipped, as the gem skips them.
  def test_skips_the_run_when_the_queues_are_very_full
    lock('uniquejobs:orphan')
    Wurk.redis do |c|
      c.call('SADD', 'queues', 'big')
      c.call('LPUSH', 'queue:big', *Array.new(1_001) { |i| "{\"jid\":\"#{i}\"}" })
    end

    assert_equal 0, reap
  end

  # A schedule and retry set past the bound: skipped too, rather than read
  # whole twice. The bound is lowered here, not filled to 100k.
  def test_skips_the_run_when_the_schedule_and_retry_sets_are_very_full
    reaper = Wurk::UniqueJobs::Orphans::Reaper
    bound = reaper::MAX_SORTED_SET_SIZE
    reaper.send(:remove_const, :MAX_SORTED_SET_SIZE)
    reaper.const_set(:MAX_SORTED_SET_SIZE, 3)
    lock('uniquejobs:orphan')
    Wurk.redis do |c|
      2.times { |i| c.call('ZADD', 'schedule', i, payload("uniquejobs:s#{i}")) }
      2.times { |i| c.call('ZADD', 'retry', i, payload("uniquejobs:r#{i}")) }
    end

    assert_equal 0, reap
    Wurk.redis { |c| c.call('ZREM', 'retry', c.call('ZRANGE', 'retry', 0, 0).first) }

    assert_equal 1, reap
  ensure
    reaper.send(:remove_const, :MAX_SORTED_SET_SIZE)
    reaper.const_set(:MAX_SORTED_SET_SIZE, bound)
  end

  # One reaper per fleet: the key the gem's reaper holds, so a gem pod and a
  # native pod never both reap.
  def test_one_process_holds_the_reaper_key
    manager = Wurk::UniqueJobs::Orphans::Manager
    Wurk.redis { |c| c.call('SET', 'uniquejobs:reaper', Time.now.to_i - 5, 'EX', 600) }
    lock('uniquejobs:orphan')

    assert_equal 0, manager.tick, 'reaped while another process held the key'
    Wurk.redis { |c| c.call('DEL', 'uniquejobs:reaper') }

    assert_equal 1, manager.tick
    assert_operator Wurk.redis { |c| c.call('TTL', 'uniquejobs:reaper') }, :>, 600
  ensure
    manager.instance_variable_set(:@owner, false)
  end

  def test_none_reaper_never_starts
    Wurk::UniqueJobs.config.reaper = :none

    assert_nil Wurk::UniqueJobs::Orphans::Manager.start
  end

  # Hand-off lists a Wurk before 1.23 left without a TTL: a lock never taken
  # is in no digest set, so only this sweep meets them. It gives them the
  # hand-off TTL and touches nothing else: a held lock, a PRIMED list that
  # already expires, and the lock's other keys keep what they had.
  def test_gives_unbounded_primed_lists_a_ttl_and_leaves_live_locks_alone
    lock('uniquejobs:live:RUN', score: Time.now.to_f)
    Wurk.redis do |c|
      c.call('RPUSH', 'uniquejobs:leaked:RUN:PRIMED', 'a-jid')
      c.call('RPUSH', 'uniquejobs:leaked2:PRIMED', '1')
      c.call('RPUSH', 'uniquejobs:handoff:RUN:PRIMED', 'b-jid')
      c.call('PEXPIRE', 'uniquejobs:handoff:RUN:PRIMED', 5_000)
      c.call('HSET', 'uniquejobs:not-a-list:PRIMED', 'f', 'v')
    end
    handoff_before = Wurk.redis { |c| c.call('PTTL', 'uniquejobs:handoff:RUN:PRIMED') }

    reap

    Wurk.redis do |c|
      %w[uniquejobs:leaked:RUN:PRIMED uniquejobs:leaked2:PRIMED].each do |key|
        assert_operator c.call('PTTL', key), :>, 0, key
        assert_operator c.call('PTTL', key), :<=, Wurk::UniqueJobs::Locksmith::PRIMED_TTL_MS
      end
      handoff_after = c.call('PTTL', 'uniquejobs:handoff:RUN:PRIMED')

      assert_operator handoff_after, :<=, handoff_before, 'an expiring hand-off keeps its TTL'
      assert_operator handoff_after, :>, handoff_before - 2_000, 'an expiring hand-off keeps its TTL'
      assert_equal(-1, c.call('PTTL', 'uniquejobs:not-a-list:PRIMED'), 'a key that is not a list is left alone')
      assert_equal(-1, c.call('PTTL', 'uniquejobs:live:RUN'))
      assert_equal(-1, c.call('PTTL', 'uniquejobs:live:RUN:LOCKED'))
      assert_equal ['uniquejobs:live:RUN'], digests
      c.call('DEL', 'uniquejobs:not-a-list:PRIMED')
    end
  end

  # A prefix's glob characters match only themselves: `ap*` must not reach
  # `app:...:PRIMED`, a list some other code owns.
  def test_the_sweep_matches_the_lock_prefix_literally
    Wurk::UniqueJobs.config.lock_prefix = 'ap*'
    Wurk.redis do |c|
      c.call('RPUSH', 'app:events:PRIMED', 'x')
      c.call('RPUSH', 'ap*:d:PRIMED', 'y')
    end

    Wurk::UniqueJobs::Orphans::PrimedSweep.new.call

    Wurk.redis do |c|
      assert_equal(-1, c.call('PTTL', 'app:events:PRIMED'))
      assert_operator c.call('PTTL', 'ap*:d:PRIMED'), :>, 0
      c.call('DEL', 'app:events:PRIMED', 'ap*:d:PRIMED')
    end
  end
end
