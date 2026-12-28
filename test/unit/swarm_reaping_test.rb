# frozen_string_literal: true

require_relative '../test_helper'

# Which PIDs the supervisor may wait on, and what it must never leave behind.
# Both halves only bite when the supervisor shares a process with a host app
# (`RailsBoot.boot_swarm` runs the supervise loop on a background thread of the
# web process): a wildcard `wait2(-1)` steals the host's own subprocess exit
# statuses, and a SIGKILLed straggler nobody waits on stays a zombie for the
# life of a host that outlives the swarm.
#
# Fork-free — `fork_child` hands back fake PIDs and `Process.wait2` is stubbed —
# so the wiring is asserted deterministically. Real-fork proof:
# test/integration/swarm_supervision_test.rb.
#
# The ECHILD case below is pinned against a STUB, so it is NOT covered by a
# real fork: the proof that the supervisor really meets an OS-generated ECHILD
# is that file's test_supervise_retires_a_slot_whose_pid_was_reaped_elsewhere,
# where a real child is reaped out of band and the kernel's own answer is
# what the supervisor's Process.wait2 hits.
class SwarmReapingTest < Wurk::Test::UnitCase
  parallelize_me!

  SLOTS = 3

  Status = ::Struct.new(:exitstatus)

  # Fake PIDs, so kills are recorded rather than delivered: 40_001 may well name
  # a real, unrelated process on this box.
  class ReapTestSwarm < Wurk::Swarm
    attr_reader :killed

    def initialize(**kwargs)
      super
      @fake_pid = 40_000
      @killed = []
    end

    private

    def fork_child(_slot, _idx)
      @fake_pid += 1
    end

    def safe_kill(pid, sig)
      @killed << [pid, sig]
    end
  end

  # Fork-free AND clock-free: `sleep` advances a fake monotonic clock instead of
  # the runner, so a ten-second drain resolves in microseconds and the re-TERM
  # cadence is read off exact times rather than a stopwatch. `exit_after` is how
  # many polls the fake children survive — nil means they never drain, which is
  # exactly the child that missed its TERM.
  class DrainClockSwarm < ReapTestSwarm
    attr_reader :relays
    attr_accessor :exit_after

    def initialize(**kwargs)
      super
      @clock = 0.0
      @relays = []
      @polls = 0
    end

    private

    def monotonic = @clock

    def sleep(seconds)
      @clock += seconds
      0
    end

    def reap_children
      @polls += 1
      @lock.synchronize { @children.clear } if exit_after && @polls >= exit_after
    end

    def relay_signal(sig)
      @relays << [monotonic, sig]
    end
  end

  # The parent's own worst case, the budget `shutdown` hands the drain.
  DRAIN_BUDGET = 10.0

  def setup
    super
    @config = Wurk::Configuration.new
    @config.logger = ::Logger.new(IO::NULL)
  end

  # --- reap only what the swarm forked -----------------------------------

  def test_reap_children_waits_only_on_pids_the_swarm_forked
    swarm = boot_swarm
    waited = []

    with_stubbed_wait2(still_running(waited)) { swarm.send(:reap_children) }

    assert_equal swarm.children.keys.sort, waited.sort,
                 'the supervisor must wait on its own children by pid, never on -1'
  end

  # The per-pid wait still has to feed the crash-respawn scheduler the exit it
  # observed — the wildcard form used to be what delivered the pid.
  def test_reap_children_routes_an_observed_exit_to_the_respawn_scheduler
    swarm = boot_swarm
    dead, meta = swarm.children.first

    with_stubbed_wait2(exits(dead, 9)) { swarm.send(:reap_children) }

    refute_includes swarm.children.keys, dead
    assert respawn_pending?(swarm, meta[:index]), 'an observed crash must arm the slot for respawn'
  end

  # ECHILD on a pid the swarm forked means someone else already reaped it — an
  # embedded host running its own wildcard reaper is the exact mirror of the bug
  # this suite pins. Skipping it would wedge the slot forever: never respawned
  # (it still looks alive), never reaped (there is nothing left to reap).
  def test_reap_children_retires_a_slot_another_reaper_already_took
    swarm = boot_swarm
    stolen, meta = swarm.children.first

    with_stubbed_wait2(echild_for(stolen)) { swarm.send(:reap_children) }

    refute_includes swarm.children.keys, stolen, 'a pid reaped elsewhere must not stay in the child table'
    assert respawn_pending?(swarm, meta[:index]), 'the slot it held must be refilled'
  end

  # Each attempt holds the supervise thread. Measured with Redis stopped: a drain with
  # a 10s budget took 32s for six children.
  def test_one_failed_reclaim_spares_the_other_children_that_exit_with_it
    swarm = boot_swarm
    attempts = reclaims_failing(swarm)

    with_stubbed_wait2(reaps_everything([])) { swarm.send(:reap_children) }

    assert_empty swarm.children
    assert_equal 1, attempts.size
  end

  def test_a_reclaim_does_not_wait_out_the_pool_retries
    @config.redis = { url: 'redis://127.0.0.1:1' }
    retried = []
    @config.on_redis_error { |info| retried << info[:retried] }

    boot_swarm.send(:reclaim_child_lists, 1, topology.slots.first)

    assert_equal [false], retried
  end

  def test_reclaiming_resumes_once_the_pause_is_over
    swarm = boot_swarm(DrainClockSwarm)
    attempts = reclaims_failing(swarm)
    swarm.send(:reclaim_child_lists, 1, topology.slots.first)
    swarm.send(:reclaim_child_lists, 2, topology.slots.first)
    swarm.send(:sleep, Wurk::Swarm::RECLAIM_PAUSE)
    swarm.send(:reclaim_child_lists, 3, topology.slots.first)

    assert_equal [1, 3], attempts
  end

  # --- leave no zombie behind ---------------------------------------------

  def test_hard_kill_stragglers_reaps_what_it_killed_before_forgetting
    swarm = boot_swarm
    stragglers = swarm.children.keys
    waited = []

    with_stubbed_wait2(reaps_everything(waited)) { swarm.send(:hard_kill_stragglers) }

    assert_equal stragglers.sort, swarm.killed.map(&:first).sort
    assert_equal stragglers.sort, waited.sort, 'a SIGKILLed straggler left unwaited stays a zombie'
    assert_empty swarm.children
  end

  # SIGKILL is asynchronous, so the sweep retries — but a pid wedged in
  # uninterruptible sleep must not hold the drain open. The budget is spent and
  # the table cleared regardless.
  def test_hard_kill_stragglers_gives_up_on_a_pid_that_never_reaps
    swarm = boot_swarm
    attempts = 0
    never_reaps = lambda do |_pid, _flags|
      attempts += 1
      nil
    end

    with_stubbed_wait2(never_reaps) { swarm.send(:hard_kill_stragglers) }

    assert_equal SLOTS * Wurk::Swarm::HARD_KILL_REAP_ATTEMPTS, attempts, 'the sweep must be bounded'
    assert_empty swarm.children, 'an unreapable straggler must still be forgotten'
  end

  # --- the drain repeats itself -------------------------------------------

  # A child forked in the instant before the drain never sees the first TERM:
  # until ChildBoot resets them, the PARENT's traps are what a signal finds in
  # the fresh child, and they route it into the parent's self-pipe instead of
  # stopping it. Unanswered, that child costs the whole drain budget and then
  # takes a SIGKILL with its in-flight jobs still on it. Reproduced against a
  # real fork by slowing the `_fork` hook chain the way a loaded box does: a
  # 10.5s drain where the baseline is 2.6s.
  def test_drain_re_terms_a_child_that_missed_the_first_one
    swarm = drain_swarm

    swarm.send(:wait_for_children, DRAIN_BUDGET)

    assert_operator swarm.relays.size, :>, 1,
                    'a child still alive mid-drain must be TERMed again, not just waited on'
    assert_in_delta (DRAIN_BUDGET / Wurk::Swarm::RETERM_INTERVAL).floor, swarm.relays.size, 1,
                    'the repeat must be paced by RETERM_INTERVAL, not sent on every poll'
  end

  # The repeat is for the child that missed the signal, not a second TERM for
  # everyone: a fleet that drains inside the first interval is never re-signalled.
  def test_drain_does_not_re_term_children_that_answered_the_first_one
    swarm = drain_swarm
    swarm.exit_after = 1

    swarm.send(:wait_for_children, DRAIN_BUDGET)

    assert_empty swarm.relays, 'children that drained promptly must not be signalled twice'
  end

  private

  def topology
    Wurk::Topology.flat(count: SLOTS, queues: ['default'], concurrency: 1)
  end

  def boot_swarm(klass = ReapTestSwarm)
    swarm = klass.new(topology: topology, config: @config)
    swarm.boot(install_signals: false)
    swarm
  end

  def drain_swarm = boot_swarm(DrainClockSwarm)

  # The pids whose lists the parent tried to reclaim from a Redis that is away.
  def reclaims_failing(swarm)
    attempts = []
    swarm.instance_variable_get(:@orphan_reaper).define_singleton_method(:reclaim_exited) do |pid, _queues, **|
      attempts << pid
      raise RedisClient::CannotConnectError, 'down'
    end
    attempts
  end

  def respawn_pending?(swarm, idx)
    swarm.instance_variable_get(:@respawn_backoff).pending?(idx)
  end

  # --- Process.wait2 stand-ins (pid, flags) -> nil | [pid, status] ---------

  def still_running(log)
    lambda do |pid, _flags|
      log << pid
      nil
    end
  end

  def exits(dead, code)
    ->(pid, _flags) { pid == dead ? [pid, Status.new(code)] : nil }
  end

  def echild_for(stolen)
    lambda do |pid, _flags|
      raise Errno::ECHILD if pid == stolen

      nil
    end
  end

  def reaps_everything(log)
    lambda do |pid, _flags|
      log << pid
      [pid, Status.new(nil)]
    end
  end

  # Minitest 6 dropped minitest/mock; this hand-rolled stub swaps Process.wait2
  # for `replacement`, mirroring swarm_test.rb's fork stub. `parallelize_me!` is
  # a no-op (test_helper.rb), so this class's tests run serially in their own
  # forked worker and nothing else in the process waits while it is installed.
  def with_stubbed_wait2(replacement)
    sc = ::Process.singleton_class
    original = ::Process.method(:wait2)
    sc.define_method(:wait2) { |*args| replacement.call(*args) }
    yield
  ensure
    sc.define_method(:wait2) { |*a| original.call(*a) }
  end
end
