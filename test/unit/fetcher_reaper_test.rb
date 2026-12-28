# frozen_string_literal: true

require_relative '../test_helper'
require 'securerandom'

# Drives Wurk::Fetcher::Reaper against real Redis. Each test owns a unique
# public queue + simulated private lists keyed to a dead/alive pid, so
# parallel runs never collide. The periodic thread is never started here —
# tests call the unguarded `reclaim!` for determinism; the locked `reap`
# and the loop lifecycle get their own focused cases.
#
# Spec: docs/target/sidekiq-pro.md §3.2.
class FetcherReaperTest < Wurk::Test::UnitCase
  parallelize_me!

  SHORT_GRACE = 0.3

  DEAD_PID = 999_999 # never a running pid in CI/dev

  # A queue of ticks a test can wait on: a Mutex+ConditionVariable pair, the
  # repo's own wait idiom (lib/wurk/client/buffered.rb), not a timed
  # Thread::Queue pop.
  class Mailbox
    def initialize
      @lock = ::Mutex.new
      @wake = ::ConditionVariable.new
      @items = []
    end

    def <<(item)
      @lock.synchronize do
        @items << item
        @wake.broadcast
      end
    end

    # The oldest item, or nil when none arrives within `timeout` seconds.
    def take(timeout: 0)
      deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + timeout
      @lock.synchronize do
        while @items.empty?
          remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          break if remaining <= 0

          @wake.wait(@lock, remaining)
        end
        @items.shift
      end
    end
  end

  # Linear fixture wiring, no branching.
  def setup
    super
    @ns           = "reaper-#{Process.pid}-#{object_id}"
    @queue_name   = "#{@ns}-q"
    @public_queue = Wurk::Keys.queue(@queue_name)
    @config       = Wurk::Configuration.new
    @config.logger = ::Logger.new(IO::NULL)
    @capsule = @config.default_capsule
    @capsule.queues = [@queue_name]
    @pool         = @capsule.redis_pool
    @host         = ENV['DYNO'] || Socket.gethostname
    # Salt every default jid so the global, 72h-TTL PoisonPill counter at
    # `super_fetch:recovered:<jid>` can't accumulate across runs and tip an
    # otherwise-recoverable job over the poison threshold.
    @salt         = SecureRandom.hex(8)
    @lock_key      = "#{Wurk::Fetcher::Reaper::LOCK_KEY}:#{@ns}"
    # grace: 0 — these cases seed a list and reclaim it in the same breath; the
    # idle-time guard has its own cases below.
    @reaper        = Wurk::Fetcher::Reaper.new(@config, interval: 1, lock_key: @lock_key,
                                                        grace: 0)
    # Keys created outside @public_queue (full-sweep tests use foreign queues);
    # the whole-keyspace scan would see leftovers from prior tests otherwise.
    @extra_keys    = []
    Wurk::Middleware::PoisonPill.reset!
  end

  def teardown
    Wurk::Middleware::PoisonPill.reset!
    @pool.with do |c|
      keys = c.call('KEYS', "#{@public_queue}*")
      c.call('DEL', *keys) unless keys.empty?
      c.call('DEL', @lock_key)
      c.call('DEL', *@extra_keys) unless @extra_keys.empty?
    end
    cleanup_dead_set
    cleanup_recovery_counters
    @config.reset_redis_pools!
  ensure
    super
  end

  # --- orphan reclamation ------------------------------------------------

  def test_reclaims_orphaned_private_list_back_to_public_queue
    seed_private_list(DEAD_PID, %w[a b c])
    drained = Wurk::Metrics::ProcessCounters.value(:reaper_drained)

    reclaimed = @reaper.reclaim!

    assert_equal 3, reclaimed
    assert_equal drained + 3, Wurk::Metrics::ProcessCounters.value(:reaper_drained)
    assert_equal 0, llen(private_list(DEAD_PID)), 'private list should be drained'
    assert_equal 3, llen(@public_queue), 'jobs should be back on the public queue'
  end

  def test_reclaimed_jobs_land_on_the_public_tail_for_prompt_rerun
    # A job already waiting at the head; reclaimed jobs must sit behind it on
    # the tail (RIGHT) so they are fetched next, matching #bulk_requeue.
    @pool.with { |c| c.call('LPUSH', @public_queue, payload('existing')) }
    seed_private_list(DEAD_PID, %w[recovered])

    @reaper.reclaim!

    # Fetch order is RIGHT (tail); the reclaimed job must be the tail element.
    assert_equal payload('recovered'), lindex(@public_queue, -1)
  end

  def test_does_not_reclaim_a_live_owners_private_list
    seed_private_list(Process.pid, %w[live]) # this very process is alive

    reclaimed = @reaper.reclaim!

    assert_equal 0, reclaimed
    assert_equal 1, llen(private_list(Process.pid)), 'a live owner keeps its in-flight jobs'
    assert_equal 0, llen(@public_queue)
  end

  def test_empty_when_no_private_lists_exist
    assert_equal 0, @reaper.reclaim!
  end

  # The sweep lock is shared by the fleet. A sweep scoped to what the winner
  # serves left a queue served by 1 process of 10 waiting for the lock to land on
  # that one: about 13 intervals, a quarter of an hour at the default.
  def test_a_periodic_sweep_reclaims_a_queue_this_process_does_not_serve
    other = Wurk::Keys.queue("#{@ns}-unserved")
    other_priv = "#{other}|#{@host}|#{DEAD_PID}|0"
    @extra_keys << other
    @pool.with { |c| c.call('RPUSH', other_priv, payload('x')) }

    assert_equal 1, @reaper.reap
    assert_equal 0, llen(other_priv)
    assert_equal 1, llen(other)
  ensure
    @pool.with { |c| c.call('DEL', other_priv) }
  end

  # --- super_fetch! recovery callback (Pro §3.1) -------------------------

  # A recovery block registered on the reaper's config fires once per orphan
  # reclaimed, with the raw job string and pill=nil (non-poison). This is the
  # end-to-end path: stranded private list → reaper sweep → callback.
  def test_recovery_callback_fires_with_job_string_on_reclaim
    recovered = []
    @config.super_fetch! { |jobstr, pill| recovered << [jobstr, pill] }
    seed_private_list(DEAD_PID, %w[one two])

    @reaper.reclaim!

    assert_equal [payload('one'), payload('two')].sort, recovered.map(&:first).sort
    assert(recovered.all? { |_, pill| pill.nil? }, 'a non-poison recovery passes pill=nil')
  end

  # On the poison path the same block receives a pill responding to
  # .jid/.klass/.count/.queue, so a `pill.jid`-style Pro initializer drops in.
  def test_recovery_callback_receives_pill_on_poison_kill
    jid = SecureRandom.hex(12)
    pill = nil
    @config.super_fetch! { |_jobstr, p| pill = p if p }
    # Three prior recoveries on record; this reclaim is the 4th → poison.
    Wurk.redis { |c| c.call('SET', recovery_key(jid), '3') }
    @pool.with { |c| c.call('RPUSH', private_list(DEAD_PID), payload('poison', jid: jid)) }

    @reaper.reclaim!

    refute_nil pill, 'a poison kill hands the recovery block a pill'
    assert_equal jid, pill.jid
    assert_equal 'ReaperTestJob', pill.klass
    assert_equal 4, pill.count
    assert_equal @queue_name, pill.queue
  ensure
    Wurk.redis { |c| c.call('DEL', recovery_key(jid)) }
  end

  # --- poison-pill cap ---------------------------------------------------

  def test_recovery_past_threshold_kills_to_dead_set_instead_of_requeue
    jid = SecureRandom.hex(12)
    job = payload('poison', jid: jid)
    # Three prior recoveries on record; this reclaim is the 4th → poison.
    Wurk.redis { |c| c.call('SET', recovery_key(jid), '3') }
    @pool.with { |c| c.call('RPUSH', private_list(DEAD_PID), job) }

    reclaimed = @reaper.reclaim!

    assert_equal 1, reclaimed
    assert_equal 0, llen(@public_queue), 'a poison job must not be re-queued'
    assert_equal 0, llen(private_list(DEAD_PID)), 'and must be drained from the private list'
    assert_includes dead_payloads, job, 'poison job belongs in the dead set'
  ensure
    Wurk.redis { |c| c.call('DEL', recovery_key(jid)) }
  end

  def test_under_threshold_recovery_requeues_and_bumps_counter
    jid = SecureRandom.hex(12)
    @pool.with { |c| c.call('RPUSH', private_list(DEAD_PID), payload('ok', jid: jid)) }

    @reaper.reclaim!

    assert_equal 1, llen(@public_queue)
    assert_equal 1, Wurk::Middleware::PoisonPill.recovery_count(jid)
  ensure
    Wurk.redis { |c| c.call('DEL', recovery_key(jid)) }
  end

  # --- liveness: cross-host ----------------------------------------------

  def test_cross_host_owner_with_live_heartbeat_is_skipped
    other_host = 'other-host.example'
    nonce = register_process(other_host, DEAD_PID, info: true)
    seed_private_list(DEAD_PID, %w[remote], host: other_host, nonce: nonce)

    reclaimed = @reaper.reclaim!

    assert_equal 0, reclaimed, 'a beating cross-host owner keeps its jobs'
  ensure
    unregister_process(other_host, DEAD_PID)
  end

  def test_cross_host_owner_without_info_hash_is_reclaimed
    other_host = 'other-host.example'
    nonce = register_process(other_host, DEAD_PID, info: false) # SET member, expired hash
    seed_private_list(DEAD_PID, %w[remote], host: other_host, nonce: nonce)

    reclaimed = @reaper.reclaim!

    assert_equal 1, reclaimed, 'a SET member whose heartbeat lapsed is dead'
  ensure
    unregister_process(other_host, DEAD_PID)
  end

  # A heartbeat under the same host:pid but a *different* incarnation is not
  # this list's owner: that process died, and its successor happens to occupy
  # the pid it used to hold.
  def test_cross_host_owner_with_a_heartbeat_from_another_incarnation_is_reclaimed
    other_host = 'other-host.example'
    register_process(other_host, DEAD_PID, info: true)
    seed_private_list(DEAD_PID, %w[remote], host: other_host, nonce: SecureRandom.hex(6))

    assert_equal 1, @reaper.reclaim!, 'the heartbeat has to match the full identity, not just host:pid'
  ensure
    unregister_process(other_host, DEAD_PID)
  end

  # --- K5: re-check before a heartbeat-judged drain ----------------------

  # A booting process claims before its first heartbeat lands. Its list was
  # touched a moment ago, so it is left alone however dead the snapshot says
  # the owner is.
  def test_a_recently_touched_heartbeat_orphan_is_left_alone
    key = seed_private_list(DEAD_PID, %w[booting], host: 'other-host.example', nonce: SecureRandom.hex(6))

    assert_equal 0, graced_reaper.reclaim!
    assert_equal 1, llen(key)
  end

  def test_the_full_sweep_honours_the_grace_too
    key = seed_private_list(DEAD_PID, %w[booting], host: 'other-host.example', nonce: SecureRandom.hex(6))

    assert_equal 0, graced_reaper.reclaim!
    assert_equal 1, llen(key)
  end

  # Our own incarnation is judged by kill(0), not a snapshot — no grace needed.
  def test_own_incarnation_skips_the_grace
    seed_private_list(DEAD_PID, %w[sibling])

    assert_equal 1, graced_reaper.reclaim!
  end

  # The first sweep only starts the clock; a sweep `grace` seconds later drains.
  def test_a_list_is_drained_once_its_grace_has_run_out
    key = seed_private_list(DEAD_PID, %w[stale], host: 'other-host.example', nonce: SecureRandom.hex(6))
    reaper = short_grace_reaper

    assert_equal 0, reaper.reclaim!, 'a list first seen orphaned this sweep is left alone'
    assert_equal 1, llen(key)

    sleep SHORT_GRACE + 0.05

    assert_equal 1, reaper.reclaim!
  end

  # A monitor polling LLEN refreshes a key's LRU clock. Reclaim must not care,
  # or a dead owner's jobs wait for as long as something is watching them.
  def test_reading_the_list_does_not_hold_off_its_reclaim
    key = seed_private_list(DEAD_PID, %w[watched], host: 'other-host.example', nonce: SecureRandom.hex(6))
    reaper = short_grace_reaper

    assert_equal 0, reaper.reclaim!
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SHORT_GRACE + 0.05
    llen(key) while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline

    assert_equal 1, reaper.reclaim!
  end

  # The sweep lock rotates between processes. A list this process started the
  # clock on is finished here, with no lock, or a fleet's reclaim would get
  # slower with its size.
  def test_a_settled_list_is_drained_without_winning_the_sweep_lock
    key = seed_private_list(DEAD_PID, %w[rotated], host: 'other-host.example', nonce: SecureRandom.hex(6))
    reaper = short_grace_reaper
    reaper.reclaim!
    @pool.with { |c| c.call('SET', @lock_key, 'someone-else', 'EX', 60) }
    sleep SHORT_GRACE + 0.05

    assert_equal 1, reaper.drain_settled
    assert_equal 0, llen(key)
  end

  def test_the_loop_wakes_for_a_grace_running_out_rather_than_a_whole_interval
    key = seed_private_list(DEAD_PID, %w[wake], host: 'other-host.example', nonce: SecureRandom.hex(6))
    reaper = Wurk::Fetcher::Reaper.new(@config, interval: 30, lock_key: @lock_key,
                                                grace: SHORT_GRACE)
    reaper.start
    sleep 0.05 # the loop is parked in its 30s wait when the sweep starts the grace
    reaper.reclaim!

    wait_until(timeout: 5) { llen(key).zero? }

    assert_equal 0, llen(key)
  ensure
    reaper&.stop
  end

  # The booting owner's case: by the time the clock runs out it has beaten,
  # and the heartbeat re-check spares it.
  def test_an_owner_that_beats_inside_the_grace_is_spared
    nonce = SecureRandom.hex(6)
    key = seed_private_list(DEAD_PID, %w[booting], host: 'other-host.example', nonce: nonce)
    identity = "other-host.example:#{DEAD_PID}:#{nonce}"
    @extra_keys << identity
    reaper = short_grace_reaper

    assert_equal 0, reaper.reclaim!
    @pool.with do |c|
      c.call('SADD', Wurk::Keys::PROCESSES, identity)
      c.call('HSET', identity, 'info', '{}')
    end
    sleep SHORT_GRACE + 0.05

    assert_equal 0, reaper.drain_settled, 'the loop thread re-checks the owner before draining'
    assert_equal 0, reaper.reclaim!
    assert_equal 1, llen(key)
  ensure
    @pool.with { |c| c.call('SREM', Wurk::Keys::PROCESSES, identity) }
  end

  def test_the_grace_memory_is_bounded
    grace = Wurk::Fetcher::OrphanGrace.new(60)
    Wurk::Fetcher::OrphanGrace::MEMORY.times { |i| grace.recent?("k#{i}", [:owner]) }

    assert grace.recent?('one-more', [:owner])
    assert_equal 1, grace.size
  end

  def test_no_grace_means_no_waiting
    grace = Wurk::Fetcher::OrphanGrace.new(0)

    refute grace.recent?('k', [:owner])
    assert_nil grace.next_due_in
  end

  def test_a_reclaim_moves_the_prometheus_counter
    seed_private_list(DEAD_PID, %w[counted])
    before = Wurk::Metrics::Prometheus.new(@config).render[/^wurk_reaper_reclaimed_total (\S+)/, 1].to_f

    assert_equal 1, @reaper.reclaim!

    after = Wurk::Metrics::Prometheus.new(@config).render[/^wurk_reaper_reclaimed_total (\S+)/, 1].to_f

    assert_in_delta before + 1, after
  end

  # --- SCAN cost ---------------------------------------------------------

  # One pass per sweep: a SCAN per served queue costs queues x keyspace / COUNT
  # round trips, which on a big keyspace is minutes of Redis time per sweep.
  def test_a_sweep_scans_the_keyspace_once_however_many_queues_it_serves
    @capsule.queues = Array.new(200) { |i| "#{@queue_name}-#{i}" }
    scans = count_scans

    @reaper.reclaim!

    assert_operator scans.call, :<=, (@pool.with { |c| c.call('DBSIZE') } / Wurk::Fetcher::Reaper::SCAN_COUNT) + 2
  ensure
    @capsule.queues = [@queue_name]
  end

  # Every swarm child, every USR1 replacement and every memory recycle boots a
  # Launcher: a lock-free boot sweep was one keyspace pass per process per deploy.
  # The process that loses the lock does not SCAN at all.
  def test_boot_sweeps_share_the_sweep_lock
    seed_private_list(DEAD_PID, %w[first])
    other = Wurk::Fetcher::Reaper.new(@config, grace: 0, lock_key: @lock_key)

    assert_equal 1, @reaper.boot_reclaim!
    seed_private_list(DEAD_PID, %w[second])
    scans = count_scans

    assert_equal 0, other.boot_reclaim!
    assert_equal 0, scans.call
    assert_equal 1, llen(private_list(DEAD_PID))
  end

  # --- reaped swarm child ------------------------------------------------

  # The parent knows the child is dead, so a live-looking owner (its heartbeat
  # hash still up) and a held sweep lock change nothing.
  def test_reclaim_exited_drains_the_named_childs_lists_by_exact_key
    seed_private_list(DEAD_PID, %w[a b])
    other_queue = "#{@queue_name}-other"
    other_list = "queue:#{other_queue}|#{@host}|#{DEAD_PID}|#{Wurk::Component::PROCESS_NONCE}|0"
    @extra_keys << other_list << "queue:#{other_queue}"
    @pool.with do |c|
      c.call('RPUSH', other_list, payload('c'))
      c.call('HSET', "#{@host}:#{DEAD_PID}:#{Wurk::Component::PROCESS_NONCE}", 'info', '{}')
      c.call('SET', @lock_key, 'other', 'EX', 30)
    end
    @extra_keys << "#{@host}:#{DEAD_PID}:#{Wurk::Component::PROCESS_NONCE}"

    assert_equal 3, @reaper.reclaim_exited(DEAD_PID, [@queue_name, other_queue, "#{@queue_name}-empty"])
    assert_equal 2, llen(@public_queue)
    assert_equal 1, llen("queue:#{other_queue}")
    assert_equal 0, llen(private_list(DEAD_PID))
  end

  def test_reclaim_exited_leaves_other_pids_alone
    seed_private_list(DEAD_PID, %w[a])

    assert_equal 0, @reaper.reclaim_exited(DEAD_PID - 1, [@queue_name])
    assert_equal 1, llen(private_list(DEAD_PID))
  end

  # `processes` carries no TTL, so a Redis restarted from a snapshot over 60s old
  # shows every live worker as a member with no hash until its next beat. Its jobs
  # are running: reading it as dead re-runs them all.
  def test_a_member_with_no_heartbeat_hash_still_waits_out_the_grace
    nonce = SecureRandom.hex(6)
    key = seed_private_list(DEAD_PID, %w[restarted], host: 'other-host.example', nonce: nonce)
    identity = "other-host.example:#{DEAD_PID}:#{nonce}"
    @pool.with { |c| c.call('SADD', Wurk::Keys::PROCESSES, identity) }

    assert_equal 0, graced_reaper.reclaim!
    assert_equal 1, llen(key)
  ensure
    @pool.with { |c| c.call('SREM', Wurk::Keys::PROCESSES, identity) }
  end

  # 25 CPU-bound jobs were measured holding a beat back 17.4s.
  def test_the_default_grace_outlasts_a_beat_held_back_by_busy_jobs
    assert_operator Wurk::Fetcher::Reaper::DEFAULT_GRACE, :>=, 30
  end

  # A swarm child's replacement shares its nonce, and the OS answers for the pid
  # in no time: this is what a child crash recovers in about a second on.
  def test_a_dead_sibling_of_this_process_tree_waits_for_no_grace
    key = seed_private_list(DEAD_PID, %w[sibling])

    assert_equal 1, Wurk::Fetcher::Reaper.new(@config, lock_key: @lock_key).reclaim!
    assert_equal 0, llen(key)
  end

  # --- liveness: same host, foreign PID namespace ------------------------

  # F2(a): a container restarting under a fixed hostname comes back in a fresh
  # pid namespace, where the dead owner's pid is likely taken again — here by
  # this very process. Trusting kill(0) on a hostname match alone strands those
  # jobs forever; the incarnation nonce is what tells the two apart.
  def test_same_host_dead_incarnation_is_reclaimed_even_when_its_pid_is_live
    seed_private_list(Process.pid, %w[stranded], nonce: SecureRandom.hex(6))

    assert_equal 1, @reaper.reclaim!, 'a foreign incarnation is not vouched for by a live local pid'
    assert_equal 1, llen(@public_queue)
  end

  # F2(b): two containers share the host's network namespace but not its pid
  # namespace, so the live owner's pid does not exist here. kill(0) would call
  # it dead and drain the list out from under a job that is still running.
  def test_same_host_foreign_incarnation_with_a_live_heartbeat_is_left_alone
    nonce = register_process(@host, unowned_pid, info: true)
    key = seed_private_list(unowned_pid, %w[in-flight], nonce: nonce)

    assert_equal 0, @reaper.reclaim!, 'a beating owner keeps its jobs whatever our pid namespace says'
    assert_equal 1, llen(key)
  ensure
    unregister_process(@host, unowned_pid)
  end

  # The fast path earns its keep: for our own incarnation the OS is
  # authoritative and outranks the heartbeat, so a SIGKILLed sibling is
  # reclaimed the moment the supervisor reaps it instead of 60s later when its
  # `info` hash finally lapses.
  def test_own_incarnation_is_reclaimed_on_a_dead_pid_despite_a_live_heartbeat
    register_process(@host, unowned_pid, info: true, nonce: Wurk::Component::PROCESS_NONCE)
    seed_private_list(unowned_pid, %w[sibling])

    assert_equal 1, @reaper.reclaim!, 'kill(0) decides for our own process tree'
  ensure
    unregister_process(@host, unowned_pid)
  end

  # Our nonce under someone else's host segment: whatever wrote that key, our
  # pid table has no standing to vouch for it, so the heartbeat decides — and
  # with none on record the list is an orphan however live the pid looks here.
  def test_own_nonce_under_a_foreign_host_still_goes_through_the_heartbeat
    seed_private_list(Process.pid, %w[elsewhere], host: 'other-host.example')

    assert_equal 1, @reaper.reclaim!, 'the fast path needs the host to match too, not just the nonce'
  end

  # A pre-nonce key names no incarnation, so the heartbeat is all there is to
  # go on and it can only be matched on the host:pid prefix of an identity.
  def test_pre_nonce_key_with_a_live_heartbeat_is_skipped
    register_process(@host, unowned_pid, info: true)
    key = seed_private_list(unowned_pid, %w[legacy], nonce: nil)

    assert_equal 0, @reaper.reclaim!, 'a beating pre-upgrade owner keeps its jobs'
    assert_equal 1, llen(key)
  ensure
    unregister_process(@host, unowned_pid)
  end

  # --- key parsing -------------------------------------------------------

  def test_ignores_malformed_private_list_keys
    @pool.with do |c|
      c.call('RPUSH', "#{@public_queue}|#{@host}|notapid|0", payload('bad'))
      c.call('RPUSH', "#{@public_queue}|#{@host}|#{DEAD_PID}|notanidx", payload('bad2'))
    end

    assert_equal 0, @reaper.reclaim!, 'non-numeric pid/idx suffixes are not reclaimable'
  end

  # The shape every current process writes. The pre-nonce shape the other
  # cases seed must keep reclaiming too — that is the rolling-upgrade window.
  def test_reclaims_a_nonce_keyed_private_list
    key = "#{@public_queue}|#{@host}|#{DEAD_PID}|#{Wurk::Component::PROCESS_NONCE}|0"
    @pool.with { |c| c.call('RPUSH', key, payload('n1'), payload('n2')) }

    assert_equal 2, @reaper.reclaim!, 'a nonce-keyed orphan is reclaimed'
    assert_equal 0, llen(key), 'private list drained'
  end

  # SecureRandom.hex can emit an all-digit nonce. Read as the pre-nonce shape
  # such a key yields the pid as the host and the nonce as the pid, so its
  # owner's heartbeat is looked up under an identity nobody registered and a
  # *live* owner gets drained out from under itself.
  def test_all_digit_nonce_still_resolves_the_live_owner
    register_process(@host, unowned_pid, info: true, nonce: '123456789012')
    key = seed_private_list(unowned_pid, %w[live], nonce: '123456789012')

    assert_equal 0, @reaper.reclaim!, 'a live owner is never reclaimed'
    assert_equal 1, llen(key), 'in-flight job left alone'
  ensure
    unregister_process(@host, unowned_pid)
  end

  # A bare Docker hostname is 12 hex chars, so ~1 in 175 hosts is all digits.
  # The scoped sweep splits the tail off a known public-queue prefix, so the
  # pre-nonce shape stays unambiguous even then.
  def test_reclaims_a_pre_nonce_private_list_from_an_all_digit_host
    key = "#{@public_queue}|123456789012|#{DEAD_PID}|0"
    @pool.with { |c| c.call('RPUSH', key, payload('legacy')) }

    assert_equal 1, @reaper.reclaim!, 'a pre-nonce orphan is reclaimable during the upgrade window'
    assert_equal 1, llen(@public_queue)
  end

  # --- cluster lock ------------------------------------------------------

  def test_reap_is_a_noop_when_the_lock_is_held_elsewhere
    seed_private_list(DEAD_PID, %w[a])
    @pool.with { |c| c.call('SET', @lock_key, 'other', 'EX', 30) }

    assert_equal 0, @reaper.reap, 'a process that loses the lock does not sweep'
    assert_equal 1, llen(private_list(DEAD_PID))
  end

  def test_reap_sweeps_when_the_lock_is_free
    seed_private_list(DEAD_PID, %w[a b])

    assert_equal 2, @reaper.reap
  end

  # A lock living a whole interval is still there at the winner's next tick, so a
  # sole survivor swept every second interval: 180s rather than 120s.
  def test_the_lock_lapses_before_the_winners_next_tick
    @reaper.reap

    assert_operator(@pool.with { |c| c.call('PTTL', @lock_key) }, :<, @reaper.interval * 1000 * 0.9)
  end

  # Each move takes one job off the list once, so however many sweeps reach a
  # list, a job's recovery is counted once.
  def test_two_sweeps_racing_over_a_list_count_each_recovery_once
    jobs = Array.new(20) { |i| "#{@ns}-race-#{i}" }
    payloads = jobs.map { |jid| Wurk.dump_json('class' => 'X', 'args' => [], 'jid' => jid) }
    @pool.with { |c| c.call('RPUSH', private_list(DEAD_PID), *payloads) }
    other = Wurk::Fetcher::Reaper.new(@config, lock_key: @lock_key, grace: 0)

    [@reaper, other].map { |reaper| Thread.new { reaper.reclaim! } }.each(&:join)

    assert_equal [1], jobs.map { |jid| Wurk::Middleware::PoisonPill.recovery_count(jid) }.uniq
  ensure
    @pool.with { |c| jobs&.each { |jid| c.call('DEL', "#{Wurk::Middleware::PoisonPill::KEY_PREFIX}#{jid}") } }
  end

  # --- lists of queues nobody here serves --------------------------------

  # A renamed or decommissioned queue, or a dead host's queue no survivor consumes.
  def test_reclaim_reclaims_orphan_in_an_unserved_queue
    foreign_q = Wurk::Keys.queue("#{@ns}-foreign")
    private_key = "#{foreign_q}|#{@host}|#{DEAD_PID}|0"
    @extra_keys.push(foreign_q, private_key)
    @pool.with { |c| c.call('RPUSH', private_key, payload('x'), payload('y')) }

    assert_equal 2, @reaper.reclaim!
    assert_equal 0, llen(private_key), 'orphan private list drained'
    assert_equal 2, llen(foreign_q), 'jobs re-queued onto the foreign public queue'
  end

  def test_reclaim_leaves_a_live_owners_list_untouched
    foreign_q = Wurk::Keys.queue("#{@ns}-live")
    # This very process — same incarnation, alive.
    private_key = "#{foreign_q}|#{@host}|#{Process.pid}|#{Wurk::Component::PROCESS_NONCE}|0"
    @extra_keys.push(foreign_q, private_key)
    @pool.with { |c| c.call('RPUSH', private_key, payload('z')) }

    assert_equal 0, @reaper.reclaim!, 'a live owner is never reclaimed'
    assert_equal 1, llen(private_key)
  end

  def test_reclaim_ignores_public_queues_and_malformed_keys
    @pool.with do |c|
      c.call('RPUSH', Wurk::Keys.queue("#{@ns}-plain"), payload('public')) # no pipe → not a private list
      c.call('RPUSH', "#{Wurk::Keys.queue("#{@ns}-bad")}|#{@host}|notapid|0", payload('bad'))
    end
    @extra_keys.push(Wurk::Keys.queue("#{@ns}-plain"), "#{Wurk::Keys.queue("#{@ns}-bad")}|#{@host}|notapid|0")

    assert_equal 0, @reaper.reclaim!
  end

  # The full sweep has its own parser (no known public-queue prefix to split
  # on), so the nonce shape needs its own case there.
  def test_reclaim_reclaims_a_nonce_keyed_orphan
    foreign_q = Wurk::Keys.queue("#{@ns}-nonced")
    private_key = "#{foreign_q}|#{@host}|#{DEAD_PID}|#{Wurk::Component::PROCESS_NONCE}|0"
    @extra_keys.push(foreign_q, private_key)
    @pool.with { |c| c.call('RPUSH', private_key, payload('x')) }

    assert_equal 1, @reaper.reclaim!
    assert_equal 1, llen(foreign_q), 'reclaimed onto the correctly-parsed public queue'
  end

  # The full sweep has no prefix to split on, so an all-digit host makes the
  # pre-nonce shape look like the nonce shape: read wide, `123456789012` is the
  # queue name's last segment and the queue name itself is gone. Such a list
  # holds a pre-upgrade process's in-flight jobs — it has to stay reclaimable.
  def test_reclaim_reclaims_a_pre_nonce_orphan_from_an_all_digit_host
    foreign_q = Wurk::Keys.queue("#{@ns}-legacy")
    private_key = "#{foreign_q}|123456789012|#{DEAD_PID}|0"
    @extra_keys.push(foreign_q, private_key)
    @pool.with { |c| c.call('RPUSH', private_key, payload('legacy')) }

    assert_equal 1, @reaper.reclaim!
    assert_equal 1, llen(foreign_q), 'reclaimed onto the queue the narrow reading recovers'
  end

  # Same host, current shape: the wide reading is the right one and must stay
  # preferred — read narrow, the job lands on `<queue>|123456789012`.
  def test_reclaim_reclaims_a_nonce_keyed_orphan_from_an_all_digit_host
    foreign_q = Wurk::Keys.queue("#{@ns}-digits")
    private_key = "#{foreign_q}|123456789012|#{DEAD_PID}|#{Wurk::Component::PROCESS_NONCE}|0"
    @extra_keys.push(foreign_q, private_key, "#{foreign_q}|123456789012")
    @pool.with { |c| c.call('RPUSH', private_key, payload('nonced')) }

    assert_equal 1, @reaper.reclaim!
    assert_equal 1, llen(foreign_q), 'reclaimed onto the queue the wide reading recovers'
  end

  # A `|` inside the queue name must still parse: the owner segments are taken
  # from the right, so the public queue is everything before host|pid|nonce|idx.
  def test_reclaim_tolerates_a_pipe_in_the_queue_name
    foreign_q = Wurk::Keys.queue("#{@ns}|piped")
    private_key = "#{foreign_q}|#{@host}|#{DEAD_PID}|0"
    @extra_keys.push(foreign_q, private_key)
    @pool.with { |c| c.call('RPUSH', private_key, payload('p')) }

    assert_equal 1, @reaper.reclaim!
    assert_equal 1, llen(foreign_q), 'reclaimed onto the correctly-parsed public queue'
  end

  # The one input the wide reading can swallow: a four-part (pre-nonce) key
  # behind a pipe-bearing queue name and an all-digit host. Read wide, the
  # queue truncates at its first pipe, the queue name's tail reads as the
  # host and the real pid lands in the nonce slot — and a pid is never
  # PROCESS_NONCE's 12-hex shape, which is what the wide_tail guard keys on.
  def test_parse_full_keeps_the_queue_of_a_pre_nonce_key_behind_a_pipe_bearing_queue
    key = 'queue:eu|jobs|123456789012|4242|0'

    parsed = Wurk::Fetcher::PrivateListKey.parse_full(key)

    assert_equal ['queue:eu|jobs', '123456789012', 4242, nil], parsed,
                 'both queue segments kept, host/pid read from the narrow tail'
  end

  # The misread end to end, dead owner: before the guard the job drained
  # onto the queue truncated at the first pipe — a queue nobody serves —
  # instead of the list's own public queue.
  def test_reclaim_reclaims_a_pre_nonce_orphan_behind_a_pipe_bearing_queue
    foreign_q = Wurk::Keys.queue("#{@ns}|legacy")
    truncated_q = "#{Wurk::Keys::QUEUE_PREFIX}#{@ns}"
    key = "#{foreign_q}|123456789012|#{DEAD_PID}|0"
    @extra_keys.push(foreign_q, truncated_q, key)
    @pool.with { |c| c.call('RPUSH', key, payload('legacy')) }

    assert_equal 1, @reaper.reclaim!
    assert_equal 1, llen(foreign_q), 'the job lands on the FULL queue name'
    assert_equal 0, llen(truncated_q), 'the queue truncated at the first pipe stays empty'
    assert_equal 0, llen(key), 'private list drained'
  end

  # Same shape, live owner: a pre-nonce heartbeat registered under the
  # all-digit host. Read wide, that heartbeat is looked up under an identity
  # nobody wrote ("<queue tail>:<host as pid>:<pid as nonce>") and the list
  # is drained out from under the job still in flight.
  def test_reclaim_leaves_a_live_pre_nonce_owner_behind_a_pipe_bearing_queue
    host = '123456789012'
    register_process(host, unowned_pid, info: true, nonce: nil)
    foreign_q = Wurk::Keys.queue("#{@ns}|live")
    key = "#{foreign_q}|#{host}|#{unowned_pid}|0"
    @extra_keys.push(foreign_q, key)
    @pool.with { |c| c.call('RPUSH', key, payload('in-flight')) }

    assert_equal 0, @reaper.reclaim!, 'a beating pre-nonce owner keeps its jobs'
    assert_equal 1, llen(key), 'in-flight job left alone'
  ensure
    unregister_process(host, unowned_pid)
  end

  # --- thread lifecycle --------------------------------------------------

  def test_start_is_idempotent_and_stop_joins
    refute_predicate @reaper, :running?
    first = @reaper.start
    second = @reaper.start

    assert_same first, second, 'start must not spawn a second thread'
    assert_predicate @reaper, :running?

    @reaper.stop

    refute_predicate @reaper, :running?
  end

  # stop while the loop is parked in wait_next: the CV signal wakes the thread,
  # which then sees @done and breaks (run_loop's `break if done?` THEN side).
  def test_stop_breaks_the_loop_once_it_is_parked_waiting
    reaper = Wurk::Fetcher::Reaper.new(@config, interval: 60, lock_key: "#{Wurk::Fetcher::Reaper::LOCK_KEY}:#{@ns}-park")
    thread = reaper.start
    wait_until { thread.status == 'sleep' } # parked on the ConditionVariable

    assert_equal 'sleep', thread.status, 'loop must be blocked in wait_next before we signal stop'

    reaper.stop

    refute_predicate reaper, :running?, 'a signalled, done loop must break and the thread join'
  end

  # The full-keyspace sweep is exactly the tick that outlasts a stop, and waiting
  # it out held the whole process teardown open past the swarm parent's shutdown
  # grace — which SIGKILLs the child mid-drain, the outcome this reaper exists to
  # recover from. Bounded at TimerLoop::JOIN_TIMEOUT like every other periodic
  # component.
  def test_stop_bounds_the_join_of_a_sweep_that_will_not_finish
    reaper = Wurk::Fetcher::Reaper.new(@config, interval: 60, lock_key: "#{Wurk::Fetcher::Reaper::LOCK_KEY}:#{@ns}-wedged")
    wedged = never_joins_thread
    reaper.instance_variable_set(:@thread, wedged)

    reaper.stop

    assert_equal [Wurk::TimerLoop::JOIN_TIMEOUT], wedged.joins, 'the join must carry a timeout'
    assert_same wedged, reaper.instance_variable_get(:@thread),
                'a straggler stays referenced so a restart cannot spawn a second sweep loop'
  end

  def test_stop_clears_the_thread_once_the_sweep_joins
    reaper = Wurk::Fetcher::Reaper.new(@config, interval: 60, lock_key: "#{Wurk::Fetcher::Reaper::LOCK_KEY}:#{@ns}-joins")
    reaper.start

    reaper.stop

    assert_nil reaper.instance_variable_get(:@thread)
  end

  # A stop whose bounded join timed out leaves its straggler referenced, so a
  # restart cannot start a second sweep loop alongside it. Once that straggler
  # has wound down, though, the reference is a dead thread — and `start` used
  # to hand that reference back and spawn nothing, so the reaper never swept
  # again for the life of the process. Silently: `start` returned a thread as
  # if it had worked, and `running?` said no.
  def test_start_after_a_stop_whose_join_timed_out_spawns_a_fresh_loop
    reaper = Wurk::Fetcher::Reaper.new(@config, interval: 60, lock_key: "#{Wurk::Fetcher::Reaper::LOCK_KEY}:#{@ns}-restart")
    straggler = never_joins_thread
    reaper.instance_variable_set(:@thread, straggler)

    reaper.stop

    assert_same straggler, reaper.instance_variable_get(:@thread), 'a straggler stays referenced'

    straggler.die # it reached its next sweep boundary and wound down
    thread = reaper.start

    refute_same straggler, thread, 'a dead straggler is not a sweep loop'
    assert_predicate thread, :alive?, 'the restart must spawn a live sweep loop'
    assert_predicate reaper, :running?
  ensure
    reaper&.stop
  end

  # A stop landing inside a sweep used to leave the loop working to the end of
  # the keyspace: stop() bounds its join at TimerLoop::JOIN_TIMEOUT and a
  # straggler sweep is deliberately left alive (still referenced, so a restart
  # cannot spawn a second loop alongside it) — but alive must not mean still
  # sweeping. A sweep that outlasts the bound keeps requeueing orphans and
  # holding the sweep locks into whatever runs next; in the suite a stray
  # `wurk-reaper` is exactly the leak ThreadLeakGuard waits out its 2s grace
  # for and then kills. The CI red that motivated this fix (run 40473764820,
  # job "compat (ruby 4.0, rails 8.1, valkey)") failed inside `rake test` with
  # its log admin-gated, so this case pins the mechanism itself, not that
  # run's recorded failure. stop is therefore honoured at the sweep's
  # own boundaries: the list already in flight finishes (its LMOVEs stay
  # applied — at-least-once), the next queue/list/page waits for the next
  # sweep or the next boot's reclaim.
  def test_stop_stops_the_sweep_at_the_next_list_boundary
    key_a = seed_private_list(DEAD_PID, %w[orphan-a], host: 'other-host.example', nonce: SecureRandom.hex(6))
    key_b = seed_private_list(DEAD_PID, %w[orphan-b], host: 'other-host.example', nonce: SecureRandom.hex(6))
    reaper = Wurk::Fetcher::Reaper.new(@config, interval: 1, lock_key: @lock_key,
                                                grace: 0)
    probed = slow_round_trips
    reaper.start
    wait_until { probed.call >= 1 } # inside the first orphan's grace check
    reaper.stop

    refute_predicate reaper, :running?
    assert_equal 1, llen(key_a) + llen(key_b),
                 'stop bounds the sweep to the list it had already begun draining'
  ensure
    reaper&.stop
  end

  # A short interval lets wait_next time out while @done is still false, so the
  # loop falls through to tick_once (run_loop's `break if done?` ELSE side, plus
  # wait_next's `unless @done` THEN side: it actually waited).
  def test_loop_ticks_when_the_wait_times_out_before_stop
    reaper = Wurk::Fetcher::Reaper.new(@config, interval: 0.05, lock_key: "#{Wurk::Fetcher::Reaper::LOCK_KEY}:#{@ns}-tick")
    ticks = Queue.new
    reaper.define_singleton_method(:reap) { ticks << :tick }

    reaper.start
    first = ticks.pop # blocks until the loop has tick_once'd at least once

    assert_equal :tick, first, 'a timed-out wait must lead to a tick_once'
  ensure
    reaper.stop
  end

  # K1 pattern: a Redis error in one sweep must not end the loop thread, or
  # orphans are never reclaimed again for the life of the process.
  #
  # CI run 41303800609, job "compat (ruby 3.2.11, rails 8.1, redis)", failed
  # this case on the Ruby 3.2 floor at the assertion "the sweep after the
  # failing one still ran": the tick was waited for with a timed
  # `Thread::Queue#pop(timeout:)` — the one timed wait in `lib/` that does
  # not use the repo's Mutex+ConditionVariable idiom (lib/wurk/client/buffered.rb,
  # lib/wurk/timer_loop.rb) — and the same wait, inside a raw thread, is where
  # that log's thread exceptions came from. The mailbox above is that idiom
  # now; the assertion, its 5s bound and its meaning are unchanged.
  def test_loop_survives_a_redis_error_and_sweeps_again
    reaper = Wurk::Fetcher::Reaper.new(@config, interval: 0.02, lock_key: "#{Wurk::Fetcher::Reaper::LOCK_KEY}:#{@ns}-err")
    ticks = Mailbox.new
    calls = 0
    reaper.define_singleton_method(:reap) do
      calls += 1
      raise RedisClient::ConnectionError, 'redis went away' if calls == 1

      ticks << calls
    end

    reaper.start

    assert_equal 2, ticks.take(timeout: 5), 'the sweep after the failing one still ran'
    assert_predicate reaper, :running?
  ensure
    reaper.stop
  end

  # K1, one step further: the sweep's error REPORT must not be able to end the
  # loop either. The report runs inside the tick's rescue, so a reporter that
  # raises (a logger that cannot write, an error handler that raises) used to
  # escape the raw loop thread and kill it — silently, since the thread sets
  # report_on_exception = false — and orphans were then never reclaimed again
  # for the life of the process.
  def test_the_sweep_loop_survives_a_raising_error_reporter
    reaper = Wurk::Fetcher::Reaper.new(@config, interval: 0.02, lock_key: "#{Wurk::Fetcher::Reaper::LOCK_KEY}:#{@ns}-report")
    ticks = Mailbox.new
    calls = 0
    reaper.define_singleton_method(:reap) do
      calls += 1
      raise RedisClient::ConnectionError, 'redis went away' if calls == 1

      ticks << calls
    end
    @config.define_singleton_method(:handle_exception) { |*| raise IOError, 'the log stream is closed' }

    _out, err = capture_io do
      reaper.start

      assert_equal 2, ticks.take(timeout: 5), 'the sweep after the failing one still ran'
    end

    assert_match(/error reporter raised IOError/, err)
    assert_predicate reaper, :running?
  ensure
    reaper.stop
  end

  # --- tick_once exception forwarding ------------------------------------

  # tick_once swallows a sweep error and forwards it via handle_exception when
  # the config supports it (the real Configuration does). THEN side of the
  # `@config.respond_to?(:handle_exception)` guard.
  def test_tick_once_forwards_a_sweep_error_when_config_can_handle_it
    @reaper.define_singleton_method(:reap) { raise 'sweep blew up' }

    # Must not propagate; the error is reported through the (NULL-logger) config.
    assert_nil(begin
      @reaper.send(:tick_once)
      nil
    rescue StandardError => e
      e
    end, 'a sweep error must be swallowed, not raised out of the loop')
  end

  # ELSE side: a config object with no #handle_exception. The rescue must still
  # swallow the error rather than blow up the loop thread. reap is stubbed to
  # raise before it touches Redis, so the bare config is never asked for a pool.
  def test_tick_once_swallows_a_sweep_error_when_config_cannot_handle_it
    bare = Object.new

    refute_respond_to bare, :handle_exception
    reaper = Wurk::Fetcher::Reaper.new(bare)
    reaper.define_singleton_method(:reap) { raise 'sweep blew up' }

    assert_nil reaper.send(:tick_once)
  end

  # --- wait_next short-circuit -------------------------------------------

  # When @done is already set, wait_next must return immediately without parking
  # on the ConditionVariable for the (deliberately huge) interval. ELSE side of
  # `@sleeper.wait(...) unless @done`.
  def test_wait_next_returns_immediately_when_already_done
    reaper = Wurk::Fetcher::Reaper.new(@config, interval: 3600, lock_key: "#{Wurk::Fetcher::Reaper::LOCK_KEY}:#{@ns}-done")
    reaper.instance_variable_set(:@done, true)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    reaper.send(:wait_next)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 1.0, 'a done reaper must not wait out the interval'
  end

  # --- multi-iteration SCAN ----------------------------------------------

  # More private lists than SCAN_COUNT forces each_private_list to loop on a
  # non-zero cursor (the `break if cursor == "0"` ELSE side). All lists belong
  # to this live process, so none are reclaimed but every page is scanned.
  def test_scan_pages_through_many_private_lists_without_reclaiming_live_ones
    count = Wurk::Fetcher::Reaper::SCAN_COUNT * 3
    seed_many_private_lists(count)

    assert_equal 0, @reaper.reclaim!, 'live-owned lists survive a multi-page scan'
    assert_equal count, scanned_private_list_count, 'every paged private list is still present'
  ensure
    delete_many_private_lists
  end

  # --- R3: unparseable private lists are reported, once ------------------

  def test_scoped_sweep_warns_once_per_unparseable_key
    key = "#{@public_queue}|sq|some-pro-identity"
    @pool.with { |c| c.call('LPUSH', key, payload('stranded')) }
    log = capture_reaper_log

    2.times { @reaper.reclaim! }

    assert_equal 1, log.string.scan(key).size, 'one WARN per key, not one per sweep'
    assert_includes log.string, 'WARN'
    assert_includes log.string, 'its 1 job(s) will not be recovered'
    assert_includes log.string, 'queue:<queue>|<host>|<pid>|<nonce>|<index>'
    assert_includes log.string, 'queue:<queue>|<host>|<pid>|<index>'
    assert_equal 1, llen(key), 'the list is reported, never touched'
  end

  def test_full_sweep_warns_about_an_unparseable_foreign_key
    key = Wurk::Keys.queue("#{@ns}-foreign|odd")
    @extra_keys << key
    @pool.with { |c| c.call('LPUSH', key, payload('stranded')) }
    log = capture_reaper_log

    2.times { @reaper.reclaim! }

    assert_equal 1, log.string.scan(key).size
  end

  # A public queue whose own name holds a `|` matches the same SCAN pattern.
  def test_a_public_queue_with_a_pipe_in_its_name_is_not_reported
    name = "#{@ns}-has|pipe"
    key = Wurk::Keys.queue(name)
    @extra_keys << key
    @pool.with do |c|
      c.call('LPUSH', key, payload('real-job'))
      c.call('SADD', Wurk::Keys::QUEUES_SET, name)
    end
    log = capture_reaper_log

    @reaper.reclaim!

    refute_includes log.string, key
  ensure
    @pool.with { |c| c.call('SREM', Wurk::Keys::QUEUES_SET, name) }
  end

  def test_unparseable_key_memory_is_bounded
    reporter = Wurk::Fetcher::UnparseableKeys.new(@config)
    log = capture_reaper_log
    key = "#{@public_queue}|odd"
    @pool.with { |c| c.call('LPUSH', key, payload('x')) }

    reporter.report(key)
    Wurk::Fetcher::UnparseableKeys::MEMORY.times { |i| reporter.instance_variable_get(:@reported) << "filler-#{i}" }
    reporter.report("#{key}-other")
    reporter.report(key)

    assert_equal 2, log.string.scan("#{key.inspect} looks like").size, 'a full memory forgets and reports again'
  end

  # The dedup memory is per process, not per fleet: two reporters — two worker
  # processes, or one worker and a fresh one — each log the key for themselves.
  def test_two_separate_reporters_each_log_the_same_unparseable_key
    key = "#{@public_queue}|sq|some-pro-identity"
    @pool.with { |c| c.call('LPUSH', key, payload('stranded')) }
    log = capture_reaper_log

    Wurk::Fetcher::UnparseableKeys.new(@config).report(key)
    Wurk::Fetcher::UnparseableKeys.new(@config).report(key)

    assert_equal 2, log.string.scan(key).size, 'no cross-process dedup: each worker reports for itself'
  end

  # A restart replaces the in-memory set with an empty one, so the same key is
  # reported again: the dedup memory does not outlive the process.
  def test_a_fresh_reporter_logs_the_key_again
    key = "#{@public_queue}|sq|some-pro-identity"
    @pool.with { |c| c.call('LPUSH', key, payload('stranded')) }
    log = capture_reaper_log
    reporter = Wurk::Fetcher::UnparseableKeys.new(@config)

    reporter.report(key)
    reporter.report(key)

    assert_equal 1, log.string.scan(key).size, 'one instance reports a key once'

    Wurk::Fetcher::UnparseableKeys.new(@config).report(key)

    assert_equal 2, log.string.scan(key).size, 'a fresh instance starts empty and reports the key again'
  end

  # The WARN line names its own scope, so an operator reading one line knows
  # the dedup is per process and that a restart reports the key again.
  def test_the_unparseable_warning_names_its_per_process_scope
    key = "#{@public_queue}|sq|some-pro-identity"
    @pool.with { |c| c.call('LPUSH', key, payload('stranded')) }
    log = capture_reaper_log
    scope = 'Reported once per process: every worker that sees the key logs it for itself, ' \
            'and it is reported again after a restart.'

    Wurk::Fetcher::UnparseableKeys.new(@config).report(key)

    assert_includes log.string, scope
  end

  private

  def capture_reaper_log
    io = StringIO.new
    @config.logger = ::Logger.new(io)
    io
  end

  # A pid this process can be sure is not running, distinct per test so the
  # heartbeat one test registers under it can never make a peer's orphan read
  # as live (the `processes` SET is global to the worker's Redis DB).
  def short_grace_reaper
    Wurk::Fetcher::Reaper.new(@config, interval: 1, lock_key: @lock_key,
                                       grace: SHORT_GRACE)
  end

  # A callable reporting how many SCANs the reaper's config has sent.
  def count_scans
    config = @config
    real = config.method(:redis)
    scans = 0
    config.define_singleton_method(:redis) do |**kw, &blk|
      real.call(**kw) do |conn|
        proxy = Object.new
        proxy.define_singleton_method(:call) do |*args|
          scans += 1 if args.first == 'SCAN'
          conn.call(*args)
        end
        proxy.define_singleton_method(:pipelined) { |&b| conn.pipelined(&b) }
        proxy.define_singleton_method(:call_once) { |*args| conn.call_once(*args) }
        blk.call(proxy)
      end
    end
    -> { scans }
  end

  # Delays every round trip the reaper's config makes, wide enough that a stop
  # issued once the first per-orphan owner re-check has begun lands mid-list
  # deterministically. Returns a callable reporting how many re-checks have
  # started.
  def slow_round_trips(delay = 0.3)
    config = @config
    real = config.method(:redis)
    probed = 0
    reporter = proc { probed }
    config.define_singleton_method(:redis) do |**kw, &blk|
      real.call(**kw) do |conn|
        proxy = Object.new
        proxy.define_singleton_method(:call) do |*args|
          probed += 1 if args.first == 'HGET'
          sleep delay
          conn.call(*args)
        end
        proxy.define_singleton_method(:pipelined) { |&b| conn.pipelined(&b) }
        proxy.define_singleton_method(:call_once) { |*args| conn.call_once(*args) }
        blk.call(proxy)
      end
    end
    reporter
  end

  def graced_reaper
    Wurk::Fetcher::Reaper.new(@config, interval: 1, lock_key: @lock_key)
  end

  def unowned_pid
    @unowned_pid ||= 990_000 + (object_id % 9_000)
  end

  # Stands in for a sweep still SCANning when the stop lands: `join` records the
  # timeout it was given and reports "not finished" (nil), exactly as a real
  # thread that outlives the bound does. Cheaper and more precise than waiting a
  # real JOIN_TIMEOUT out. `die` marks the straggler finished, the way the real
  # thread ends once it reaches its next sweep boundary.
  def never_joins_thread
    thread = Object.new
    joins = []
    alive = true
    thread.define_singleton_method(:joins) { joins }
    thread.define_singleton_method(:alive?) { alive }
    thread.define_singleton_method(:die) { alive = false }
    thread.define_singleton_method(:join) { |timeout| joins << timeout and nil }
    thread
  end

  def wait_until(timeout: 5.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    sleep(0.005) until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
  end

  def seed_many_private_lists(count)
    @pool.with do |c|
      count.times { |i| c.call('RPUSH', "#{private_list(Process.pid)}:#{i}", payload("p#{i}")) }
    end
  end

  def delete_many_private_lists
    @pool.with do |c|
      keys = c.call('KEYS', "#{private_list(Process.pid)}:*")
      c.call('DEL', *keys) unless keys.empty?
    end
  end

  def scanned_private_list_count
    @pool.with { |c| c.call('KEYS', "#{private_list(Process.pid)}:*").size }
  end

  def seed_private_list(pid, tokens, host: @host, nonce: Wurk::Component::PROCESS_NONCE)
    key = private_list(pid, host: host, nonce: nonce)
    @pool.with { |c| tokens.each { |t| c.call('RPUSH', key, payload(t)) } }
    key
  end

  # `nonce: nil` yields the pre-nonce shape a process running the previous
  # release would have written.
  def private_list(pid, host: @host, nonce: Wurk::Component::PROCESS_NONCE)
    return "#{@public_queue}|#{host}|#{pid}|0" if nonce.nil?

    "#{@public_queue}|#{host}|#{pid}|#{nonce}|0"
  end

  def payload(token, jid: nil)
    Wurk.dump_json('class' => 'ReaperTestJob', 'args' => [token],
                   'queue' => @queue_name, 'jid' => jid || "#{@salt}:#{token}")
  end

  def recovery_key(jid)
    "#{Wurk::Middleware::PoisonPill::KEY_PREFIX}#{jid}"
  end

  # Returns the nonce of the registered identity so a caller can key a private
  # list to the very process it just gave a heartbeat to.
  def register_process(host, pid, info:, nonce: SecureRandom.hex(6))
    identity = "#{host}:#{pid}:#{nonce}"
    @registered ||= {}
    @registered[[host, pid]] = identity
    Wurk.redis do |c|
      c.call('SADD', Wurk::Keys::PROCESSES, identity)
      c.call('HSET', identity, 'info', '{}') if info
    end
    nonce
  end

  def unregister_process(host, pid)
    identity = @registered&.delete([host, pid])
    return unless identity

    Wurk.redis do |c|
      c.call('SREM', Wurk::Keys::PROCESSES, identity)
      c.call('DEL', identity)
    end
  end

  def dead_payloads
    Wurk.redis { |c| c.call('ZRANGE', Wurk::Keys::DEAD, 0, -1) }
  end

  def cleanup_dead_set
    Wurk.redis do |c|
      mine = c.call('ZRANGE', Wurk::Keys::DEAD, 0, -1).select { |m| m.include?(@queue_name) }
      c.call('ZREM', Wurk::Keys::DEAD, *mine) unless mine.empty?
    end
  end

  def cleanup_recovery_counters
    Wurk.redis do |c|
      keys = c.call('KEYS', "#{Wurk::Middleware::PoisonPill::KEY_PREFIX}#{@salt}:*")
      c.call('DEL', *keys) unless keys.empty?
    end
  end

  def llen(key)
    @pool.with { |c| c.call('LLEN', key) }
  end

  def lindex(key, idx)
    @pool.with { |c| c.call('LINDEX', key, idx) }
  end
end
