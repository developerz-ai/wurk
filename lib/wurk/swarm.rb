# frozen_string_literal: true

require 'monitor'

require_relative 'component'
require_relative 'fetcher/reliable'
require_relative 'capsule'
require_relative 'keys'
require_relative 'swarm/child_boot'
require_relative 'swarm/backoff'
require_relative 'swarm/crash_watch'
require_relative 'swarm/restart'
require_relative 'swarm/orphan_guard'
require_relative 'swarm/liveness'
require_relative 'swarm/memory_watch'
require_relative 'swarm/prefork'
require_relative 'swarm/restart_counters'

module Wurk
  # Parent supervisor. Forks N children per the worker topology, monitors
  # PIDs, relays signals, respawns crashed children with per-slot exponential
  # backoff, handles rolling restart on SIGUSR1, recycles RSS-bloated children,
  # replaces children whose heartbeat has stopped moving (Swarm::Liveness), and
  # gives up, loudly, on a fleet that cannot stay up (Swarm::CrashWatch).
  #
  # The supervise loop never sleeps on behalf of a respawn or a restart: crash
  # backoff is tracked as per-slot due-times (Swarm::Backoff) and rolling
  # restart / recycle run as a non-blocking state machine (Swarm::Restart)
  # advanced one phase per tick. TERM/INT is therefore honored within a tick
  # regardless of restart or backoff state.
  #
  # Boot ordering (must be exact — see docs/idea/03-process-model.md):
  #   1. Host app boots fully; eager loads done.
  #   2. Railtie `after_initialize` fires.
  #   3. `boot` closes parent-side connections (Redis, ActiveRecord).
  #   4. `boot` forks N children.
  #   5. Each child reconnects DB + opens a fresh Redis pool, then
  #      installs its own signal handlers and starts the Launcher.
  #   6. Parent calls `supervise` to enter the wait/relay loop.
  #
  # Signals (see docs/idea/04-signals.md):
  #   TERM/INT  → `shutdown`           (graceful drain; aborts any restart)
  #   TSTP      → relay TSTP           (quiet — stop fetching; one-way, no resume)
  #   USR1      → `rolling_restart`    (zero-downtime cycle)
  class Swarm # rubocop:disable Metrics/ClassLength
    include Component

    SUPERVISE_TICK = 0.2
    RESPAWN_BACKOFF = 1.0
    HEARTBEAT_WAIT = 30
    DEFAULT_SHUTDOWN_TIMEOUT = 25

    # The supervisor's own Redis pool: one connection, disjoint from every
    # capsule pool. Post-boot the parent's only Redis use is the heartbeat probe
    # (`heartbeat_seen?`) — one SISMEMBER per restart tick — and routing it
    # through the capsule main pool reopened, at capsule size (>= 10), the very
    # sockets step 3 had just closed; the next respawn/restart fork then
    # inherited them. Dedicated and torn down before every fork, so no child
    # ever sees a parent socket. What it asks can wait for the next tick, so it
    # takes no backoff: against a stalled Redis that held the supervise loop, and with it a
    # TERM, for 18 seconds a probe.
    SUPERVISOR_POOL_SIZE = 1
    SUPERVISOR_POOL_NAME = 'swarm-supervisor'

    # Poll budget for the post-SIGKILL reap sweep (250ms). Deliberately far
    # shorter than any drain deadline — it runs after the fleet is already dead
    # and races a kernel teardown measured in microseconds.
    HARD_KILL_REAP_ATTEMPTS = 25
    HARD_KILL_REAP_INTERVAL = 0.01

    # Children each hard_shutdown after their own drain deadline (bulk_requeue
    # + a 3s ensure window + heartbeat cleanup); the parent must not SIGKILL
    # them mid-tail, so its own wait always extends past theirs by this much.
    SHUTDOWN_GRACE = 5

    # How often the drain re-relays TERM to whatever is still in the child
    # table. A child forked in the instant before the drain can miss the first
    # one outright: from `Process.fork` returning in the child until ChildBoot
    # resets the inherited traps, the PARENT's handler is what a TERM finds
    # there, and it writes the signal into the parent's self-pipe (or, once
    # `fork_child` has dropped that pipe, into nothing) instead of stopping the
    # child. The child then boots clean, drains nothing, and `wait_for_children`
    # burns its whole budget before `hard_kill_stragglers` SIGKILLs it — taking
    # its in-flight jobs with it. The window is the `_fork` hook chain
    # (ActiveSupport's ForkTracker and friends all run child-side before
    # `Process.fork` returns), so it widens with load: measured 10.5s drains
    # against a 2.6s baseline once that chain is slowed. No child-side fix can
    # close it — the window precedes any code the child controls — so the
    # supervisor repeats itself instead. Re-sending is safe: by the second pass
    # the child owns its handler, TERM to a child already draining is a no-op,
    # and the pids come from the child table, where an exited child is a zombie
    # until reaped and so can never be a recycled pid.
    RETERM_INTERVAL = 1.0

    # Quiet has the same blind spot: a TSTP relayed into that window is
    # written to the inherited (now inert) parent trap and dropped, and the
    # child boots fetching mid-maintenance. Once quieted, the supervisor keeps
    # re-relaying TSTP on this cadence for the rest of its life — quiet is
    # one-way and idempotent in the child, so repeats cost one syscall each.
    REQUIET_INTERVAL = RETERM_INTERVAL

    # How long after a failed reclaim the next ones are left to the periodic sweep.
    # With Redis stalled an attempt takes seconds, on the thread that reaps, respawns
    # and signals, and a fleet that stops or crashes together would pay that once per
    # child.
    RECLAIM_PAUSE = 10

    # USR2 is relayed (log reopen) — without a trap, a logrotate config that
    # signals the master pid would hit USR2's default disposition and kill the
    # whole swarm. TTIN likewise: its default disposition stops the
    # supervisor, so a thread-dump request is relayed to the children instead.
    SWARM_SIGNALS = { 'TERM' => :term, 'INT' => :term, 'TSTP' => :tstp, 'USR1' => :usr1, 'USR2' => :usr2,
                      'TTIN' => :ttin }.freeze

    # Still passed on to children that are draining.
    RELAYED_WHILE_STOPPING = %w[TTIN USR2].freeze

    # What ChildBoot exits with when Redis itself was unreachable. The parent
    # reads it to tell an outage (keep waiting) from a broken release (give up).
    # 75 is EX_TEMPFAIL.
    REDIS_UNAVAILABLE_EXIT_STATUS = 75

    # A crash streak this long logs at ERROR instead of WARN.
    CRASH_STREAK_ERROR_AT = 3

    # Reported through `handle_exception` when every slot has crashed young for
    # `swarm_crash_exit_after` seconds. Never raised.
    class CrashLoop < ::StandardError; end

    attr_reader :topology

    # `heartbeat_timeout:` — seconds a child's heartbeat may stand still before
    # it is replaced (Swarm::Liveness). Defaults to `config.swarm_heartbeat_timeout`,
    # then 60; false or 0 turns supervision off.
    #
    # `exit_on_crash_loop:` — the standalone runner passes true so a fleet that
    # cannot stay up drains and lets `crash_looped?` decide the exit status. A
    # swarm co-hosted in a web process only reports: an orchestrator watches the
    # web server, and a broken worker must not take HTTP down with it.
    def initialize(topology:, config: Wurk.configuration, memory_limit: config.memory_limit_kb, # rubocop:disable Metrics/AbcSize
                   shutdown_timeout: DEFAULT_SHUTDOWN_TIMEOUT, heartbeat_timeout: config.swarm_heartbeat_timeout,
                   crash_exit_after: config.swarm_crash_exit_after, exit_on_crash_loop: false)
      @topology = topology
      @config = config
      @shutdown_timeout = shutdown_timeout
      # One reentrant lock covers the child table AND the restart machine: they
      # are mutually recursive (Restart#advance calls back into `describe` and
      # `spawn`, which read and write `@children`), so separate locks would be
      # taken in opposite orders — enqueue holds children→restart, advance holds
      # restart→children — and deadlock. Monitor's reentrancy is what lets those
      # callbacks re-enter. Never held across a sleep: `wait_for_children` and
      # the supervise tick sleep outside it.
      @lock = ::Monitor.new
      @children = {}
      @assignments = []
      @owner_pid = nil
      @stopping = false
      @shutdown_requested = false
      @quieted = false
      @requiet_at = 0
      @respawn_backoff = Backoff.new(base: RESPAWN_BACKOFF)
      @crash_watch = CrashWatch.new(exit_after: crash_exit_after, young_within: Backoff::RESET_AFTER)
      @exit_on_crash_loop = exit_on_crash_loop
      @crash_looped = false
      @restart_counters = nil
      @title_program = nil
      @restart = build_restart
      @liveness = build_liveness(heartbeat_timeout)
      @memory_watch = build_memory_watch(memory_limit)
      @orphan_reaper = Fetcher::Reaper.new(config)
      @reclaim_paused_until = nil
      init_fork_unsafe_handles
    end

    # `install_signals:` is false in tests so the integration suite can
    # drive `shutdown` / `rolling_restart` directly without poisoning the
    # test process's signal handlers.
    #
    # Traps go in BEFORE fork_children: a TERM landing in the (previously
    # post-fork) window between fork and trap installation left the parent on
    # its default disposition — it died instantly and orphaned live, fetching
    # children. Installed first, the trap queues the TERM and the supervise
    # loop drains it (relaying to children) even if it arrives mid-boot.
    #
    # `prepare_for_fork!` stays after `close_parent_sockets`: it materializes
    # the slot-independent config so every child inherits it copy-on-write, and
    # none of what it touches opens a socket — anything that did would land
    # back on the wrong side of step 3. `settle_memory_before_fork` comes last,
    # after every parent allocation, so the compaction covers them; it opens no
    # socket either.
    #
    # Nothing that talks to Redis belongs between steps 3 and 4. #101 boot-audit: a pre-fork
    # `SCRIPT LOAD` was tried here (the cache is server-global, so one upload
    # could serve the whole fleet) and MEASURED SLOWER — `bench:swarm_boot`
    # 152 -> 95 i/s, a 36.7% regression. Step 3 has just closed every parent
    # socket, so the upload has to open its own connection, and it lands
    # serially ahead of the first fork: ~2ms of a ~10ms boot, on every child's
    # path. Re-measured in 2026-10 (a parent PING before step 3, warming the
    # client code the children inherit): still slower. The children reconnect
    # in parallel and check the cache in their own first round trip
    # (ChildBoot#validate_redis!).
    def boot(install_signals: true)
      raise 'Wurk::Swarm already booted' unless @assignments.empty?
      raise ArgumentError, 'Topology has no slots' if @topology.empty?

      Cron.tick_interval(@config) # refused here, not by each child in turn

      @assignments = @topology.assignments.freeze
      @owner_pid = ::Process.pid
      @title_program = ::File.basename($PROGRAM_NAME) if install_signals
      install_signal_handlers if install_signals
      close_parent_sockets
      @config.prepare_for_fork!
      settle_memory_before_fork
      fork_children
      update_proctitle
      child_pids
    end

    # A snapshot, not the live table. Callers read this off the supervise
    # thread, which inserts (respawn, restart) and deletes (reap) on every tick;
    # handing out the live Hash lets them iterate it mid-mutation.
    def children
      @lock.synchronize { @children.dup }
    end

    def supervise
      return unless owner?

      until done?
        supervise_tick
        sleep SUPERVISE_TICK
      end
    end

    def shutdown(timeout: @shutdown_timeout)
      return unless owner?

      @stopping = true
      @lock.synchronize { @restart.abort }
      relay_signal('TERM')
      wait_for_children(timeout + SHUTDOWN_GRACE)
      hard_kill_stragglers
      close_supervisor_pool
      close_signal_pipe
      @restart_counters&.close
    end

    # Cross-thread drain request: raise a flag the supervise loop observes on
    # its next tick instead of draining on the caller's thread. `shutdown`
    # walks and clears the child table that the supervise thread is
    # concurrently mutating (reap, respawn, restart), so two threads inside it
    # race. Every caller that isn't the supervise thread — rails_boot's
    # `at_exit`, which fires on the host's main thread — comes through here.
    def request_shutdown
      @shutdown_requested = true
    end

    # Only the process that forked the children may supervise or signal them.
    # A forked child inherits this object along with the host's `at_exit` hooks
    # — and rails_boot registers one that drains the swarm — so ChildBoot's
    # `exit` reaches a full drain inside the child. There `@children` holds the
    # child's SIBLINGS, not its own children: unguarded, that TERMs them, stalls
    # the whole shutdown timeout waiting on PIDs it can never reap, then SIGKILLs
    # whatever survived.
    def owner?
      ::Process.pid == @owner_pid
    end

    # True once this swarm gave up on a crash loop; the caller owns the exit.
    def crash_looped?
      @crash_looped
    end

    # TSTP quiet is one-way and GLOBAL (spec §21.3): it must survive respawns
    # and memory recycles, or a quieted-but-crashed child's replacement would
    # resume fetching mid-maintenance. The flag makes every future fork boot
    # already-quieted (see ChildBoot start_quiet).
    def quiet_swarm
      @quieted = true
      @requiet_at = monotonic + REQUIET_INTERVAL
      relay_signal('TSTP')
    end

    # SIGUSR1: queue every live child for the rolling-restart state machine,
    # which replaces one slot at a time (spawn replacement → await its
    # heartbeat → TERM the old child → await its drain) without blocking the
    # supervise thread, so TERM stays responsive throughout the cycle.
    def rolling_restart
      @lock.synchronize { @restart.enqueue(@children.keys, :rolling) }
    end

    private

    # The handles the parent must never let cross a fork: the signal self-pipe
    # (an inherited trap would write into the PARENT's supervise loop) and the
    # supervisor's Redis socket. Grouped because they share one rule — opened in
    # the parent, dropped before or at every fork by `close_supervisor_pool` and
    # `close_signal_pipe`.
    def init_fork_unsafe_handles
      @signal_read = nil
      @signal_write = nil
      @supervisor_pool = nil
    end

    # One pass of the supervise loop, rescued as a whole: this loop is the only
    # thing that reaps, respawns and relays for the life of the fleet, so an
    # error escaping it (a Redis blip in a probe, an unexpected errno) must not
    # end it — embedded, the supervisor thread would die and crashed children
    # would never be respawned again.
    def supervise_tick
      drain_signals
      shutdown if @shutdown_requested && !@stopping
      reap_children
      spawn_due_respawns
      advance_restart unless @stopping
      check_liveness unless @stopping
      check_crash_loop unless @stopping
      requiet_children
      @memory_watch&.tick(child_ages)
      update_proctitle
    rescue StandardError => e
      handle_exception(e, { context: 'swarm-supervise' })
    end

    # A swarm that owns its signals owns its process, so it titles it after the
    # binary that started it: `wurkswarm myapp [3 of 3 processes]`, or
    # `sidekiqswarm …`. docs/target/ does not give Enterprise's parent title, so
    # this one is Wurk's own. One co-hosted in a web server leaves the host's
    # title alone.
    # Children replace the inherited title on their first beat.
    def update_proctitle
      return unless @title_program

      title = "#{@title_program} #{@config[:tag] || default_tag} " \
              "[#{child_pids.size} of #{@assignments.size} processes]"
      $PROGRAM_NAME = title unless title == $PROGRAM_NAME
    end

    def advance_restart
      @lock.synchronize { @restart.advance }
    end

    def child_pids
      @lock.synchronize { @children.keys }
    end

    def child_meta(pid)
      @lock.synchronize { @children[pid] }
    end

    def any_children?
      @lock.synchronize { !@children.empty? }
    end

    def build_restart
      Restart.new(Restart::Config.new(
                    spawn: method(:spawn_child),
                    kill: method(:safe_kill),
                    heartbeat: method(:heartbeat_seen?),
                    describe: ->(pid) { child_meta(pid) },
                    respawn: ->(idx) { @respawn_backoff.fail(idx, lifetime: 0.0) },
                    now: method(:monotonic),
                    logger: logger,
                    heartbeat_wait: HEARTBEAT_WAIT,
                    drain_timeout: @shutdown_timeout + SHUTDOWN_GRACE,
                    backoff: Backoff.new(base: RESPAWN_BACKOFF),
                    restarted: ->(reason) { @restart_counters&.record_restart(reason) }
                  ))
    end

    def build_memory_watch(limit_kb)
      return nil unless limit_kb

      MemoryWatch.new(limit_kb: limit_kb, metric: @config.memory_limit_metric, logger: logger,
                      recycle: ->(pid) { @lock.synchronize { @restart.enqueue([pid], :recycle) } })
    end

    # `{ pid => [seconds since fork, slot index] }` for every child in the table.
    def child_ages
      now = monotonic
      @lock.synchronize { @children.transform_values { |meta| [now - meta[:spawned_at], meta[:index]] } }
    end

    def build_liveness(configured)
      timeout = Liveness.timeout_from(configured)
      return nil unless timeout

      Liveness.new(Liveness::Config.new(
                     beats: method(:child_beats),
                     kill: method(:safe_kill),
                     now: method(:monotonic),
                     logger: logger,
                     timeout: timeout,
                     kill_after: @shutdown_timeout + SHUTDOWN_GRACE,
                     boot_grace: HEARTBEAT_WAIT
                   ))
    end

    # Quiet and an in-flight restart/recycle pause judging (see Liveness): the
    # former is maintenance an operator asked for, the latter already owns the
    # slots it is churning.
    def check_liveness
      return unless @liveness

      paused = @quieted || !@lock.synchronize { @restart.idle? }
      @liveness.tick(child_pids, paused: paused)
    end

    # Between steps 3 and 4, once per swarm (a respawn forks from a parent that
    # may be serving requests, where a full compaction is a pause they feel).
    def settle_memory_before_fork
      Prefork.run(periodic: @config.periodic_manager)
      @memory_watch&.warn_if_unreadable
    end

    # Step 3.
    def close_parent_sockets
      @config.reset_redis_pools!
      close_active_record_pool
    end

    # The later-fork form of step 3. Co-hosted, the parent is a live web process
    # whose threads may already hold these pools: a terminal shutdown here raised
    # PoolShuttingDownError in their `perform_async`. Idle sockets still close, so
    # the child inherits none of them.
    def close_idle_parent_sockets
      @config.reload_redis_pools!
      close_active_record_pool
    end

    def close_active_record_pool
      return unless defined?(::ActiveRecord::Base)

      ::ActiveRecord::Base.connection_handler.clear_active_connections!
      ::ActiveRecord::Base.connection_handler.flush_idle_connections!
    rescue StandardError => e
      logger.warn { "swarm: ActiveRecord close failed: #{e.class}: #{e.message}" }
    end

    # Step 4.
    #
    # #101 boot-audit: measured, not assumed. Instrumented an 8-child boot
    # against real Redis — `close_supervisor_pool` costs ~0.01-0.07ms per
    # call (a nil-checked ivar write plus, at most, a disconnect on an
    # already-torn-down pool); `Process.fork` itself is ~1-2ms/child and
    # dominates the loop entirely. Hoisting the close out of the loop would
    # save microseconds against a multi-millisecond fork syscall — not worth
    # losing the "must run before the first fork" invariant's current
    # per-fork enforcement. Left sequential; re-measure with
    # `bin/rake bench:swarm_boot` before revisiting.
    def fork_children
      @restart_counters = RestartCounters.open(logger: logger)
      @assignments.each_index { |idx| spawn_child(@assignments[idx], idx) }
    end

    # Fork one child for the slot and record its spawn time so crash backoff can
    # tell a crash-loop (short-lived) from a healthy child that finally died.
    # Returns the child PID; never returns in the child (ChildBoot exits).
    def spawn_child(slot, idx)
      pid = fork_child(slot, idx)
      @lock.synchronize { @children[pid] = { slot: slot, index: idx, spawned_at: monotonic } }
      pid
    end

    # Capture the parent PID BEFORE forking and hand it to the child: read
    # from the parent, it is race-free even if the parent dies the instant
    # after fork (getppid in the child could already return the reaper). The
    # child's OrphanGuard compares live getppid against it.
    #
    # Step 3 runs again here, not only in `boot`: every later respawn /
    # rolling-restart / recycle fork happens after the parent has had time to
    # reopen sockets — the heartbeat probe reopens the supervisor pool, and a
    # railtie parent is a live web process whose enqueues reopen the capsule
    # and web pools. A child inheriting those shares the parent's socket (and,
    # over `rediss://`, its TLS session — the child's close sends close_notify
    # on the parent's live connection). A socket a host thread has checked out
    # at this instant is inherited regardless; the child never uses it.
    def fork_child(slot, idx)
      parent_pid = ::Process.pid
      close_idle_parent_sockets
      close_supervisor_pool
      pid = ::Process.fork
      return pid if pid

      # Drop the parent's self-pipe first: the inherited traps still write to
      # it, so a signal landing in the window before ChildBoot resets them
      # would surface in the PARENT's supervise loop (an operator TERMing one
      # child pid would drain the whole swarm). Dropped, the trap write no-ops.
      close_signal_pipe
      ChildBoot.new(@config, slot, idx, parent_pid: parent_pid, start_quiet: @quieted,
                                        fleet_size: @assignments.size, restart_counters: @restart_counters).run
      exit 0 # unreachable; ChildBoot exits explicitly
    end

    # Self-pipe pattern (same as Wurk::CLI): the trap only writes the signal
    # name to a pipe — no Thread::Queue#push, which takes a mutex a trap can
    # deadlock against. The supervise loop polls the read end each tick.
    def install_signal_handlers
      @signal_read, @signal_write = ::IO.pipe
      SWARM_SIGNALS.each_key do |sig|
        ::Signal.trap(sig) { emit_signal(sig) }
      rescue ArgumentError
        # Platform without this signal (e.g. some JRuby builds) — skip it.
        nil
      end
    end

    # Both FDs, once. The traps stay installed and keep firing after a drain, so
    # clear the ivars BEFORE closing: `emit_signal` then writes to nothing
    # instead of a dead FD, and a `drain_signals` loop mid-tick (TERM handled,
    # asking for the next buffered signal) stops instead of reading a closed
    # pipe. Called on shutdown and, in the child, immediately after fork.
    def close_signal_pipe
      read = @signal_read
      write = @signal_write
      @signal_read = @signal_write = nil
      read&.close
      write&.close
    end

    # Non-blocking self-pipe write from trap context: a blocking `puts` could
    # stall signal delivery if the pipe fills. `exception: false` returns
    # :wait_writable instead of raising when full (drop the coalescible
    # duplicate); a closed pipe during shutdown is ignored too.
    #
    # The owner check is what keeps ONE child's signal from draining the whole
    # fleet. A forked child inherits both this trap and the parent's live pipe,
    # and `fork_child` cannot drop them until `Process.fork` RETURNS — the
    # `_fork` hook chain runs child-side before that, so there is a window
    # where an operator's `kill <child_pid>` writes TERM into the PARENT's
    # supervise loop and drains every sibling. Measured: with that chain slowed
    # the way a loaded box does, TERMing a single child killed the supervisor
    # and all of it. Comparing pids instead closes it with no window at all —
    # the inherited trap is inert in the child from its first instruction,
    # because `@owner_pid` was stamped before the fork.
    def emit_signal(sig)
      return unless owner?

      @signal_write&.write_nonblock("#{sig}\n", exception: false)
    rescue ::IOError, ::Errno::EPIPE, ::Errno::EBADF
      nil
    end

    def drain_signals
      return unless @signal_read

      while (sig = read_pending_signal)
        case SWARM_SIGNALS[sig]
        when :term then shutdown
        when :tstp then quiet_swarm
        when :usr1 then rolling_restart
        when :usr2
          reopen_logs
          relay_signal('USR2')
        when :ttin then relay_signal('TTIN')
        end
      end
    end

    # One buffered line per pending signal, non-blocking (wait_readable(0)).
    # nil once the pipe is drained, ending the loop for this tick. Reads through
    # a local because the pipe can vanish mid-drain: a buffered TERM runs
    # `shutdown`, which closes it, and the loop then asks for the next signal.
    def read_pending_signal
      read = @signal_read
      return nil unless read&.wait_readable(0)

      read.gets&.strip
    end

    def reopen_logs
      log = @config.logger
      log.reopen if log.respond_to?(:reopen)
    rescue StandardError => e
      warn "wurk: USR2 log reopen failed, still writing to the previous log: #{e.class}: #{e.message}"
    end

    # Reap every exited child this tick (not one), so a fleet-wide death
    # recovers in parallel rather than one child per SUPERVISE_TICK.
    #
    # Waits on the KNOWN pids, one by one — never `wait2(-1)`. Embedded
    # (`RailsBoot.boot_swarm`) the supervisor shares a process with the host
    # app, and a wildcard wait consumes the exit status of ANY child: a Puma
    # worker, a `system`/`Open3`/`spawn` subprocess. The host's own
    # `Process.wait` then fails with ECHILD and its subprocess bookkeeping
    # breaks. A pid the swarm did not fork is never its business.
    def reap_children
      child_pids.each { |pid| reap_child(pid) }
    end

    # ECHILD on a pid the swarm forked means someone else already reaped it —
    # an embedded host with its own wildcard reaper is exactly the mirror of the
    # bug above. Retire the slot with an unknown status rather than skip it: the
    # child is gone either way, and leaving the entry in the table wedges the
    # slot forever (never respawned because it still looks alive, never reaped
    # because there is nothing left to reap).
    def reap_child(pid)
      reaped, status = ::Process.wait2(pid, ::Process::WNOHANG)
      on_child_exit(pid, status) if reaped
    rescue Errno::ECHILD
      on_child_exit(pid, nil)
    end

    def on_child_exit(pid, status)
      meta = @lock.synchronize { retire_child(pid, status) }
      reclaim_child_lists(pid, meta[:slot]) if meta && !redis_outage?(status)
    end

    def retire_child(pid, status)
      meta = @children.delete(pid)
      return unless meta

      reason = @liveness&.terminating?(pid) ? :liveness : :crash
      @liveness&.forget(pid)
      @memory_watch&.forget(pid)
      return meta if @restart.claim_exit(pid)

      if @stopping
        logger.info { "swarm: child #{pid} exited (#{exit_reason(status)})" }
      else
        schedule_respawn(pid, status, meta, reason)
      end
      meta
    end

    # A reaped child holds nothing any more: a drained one emptied its
    # private lists itself and costs one pipelined LLEN here, a SIGKILLed or
    # crashed one has its in-flight jobs back on their queues now rather than
    # when a sibling's sweep comes round. Outside the lock, since it talks to
    # Redis. The sockets it opens close before the next fork (#fork_child).
    # A child that exited for want of Redis never fetched, and is skipped. A
    # failure here leaves the lists to the periodic sweep, as before.
    def reclaim_child_lists(pid, slot)
      return if @reclaim_paused_until && monotonic < @reclaim_paused_until

      moved = @orphan_reaper.reclaim_exited(pid, child_queue_names(slot), pool: supervisor_pool)
      logger.info { "swarm: returned #{moved} job(s) held by child #{pid} to their queues" } if moved.positive?
    rescue StandardError => e
      @reclaim_paused_until = monotonic + RECLAIM_PAUSE
      handle_exception(e, { context: 'swarm-reclaim' })
    ensure
      @restart_counters&.record_reclaims
    end

    # What ChildBoot#apply_slot_to_config makes of the default capsule, parsed
    # the same way, plus every other capsule as configured.
    def child_queue_names(slot)
      slot_capsule = Capsule.new('default', @config).tap { |c| c.queues = slot.queues }
      others = @config.capsules.except('default').values
      [slot_capsule, *others].flat_map(&:queues).uniq
    end

    # Arm the slot's backoff instead of sleeping the supervise thread; the next
    # due tick respawns it. A child that lived past the reset window counts as a
    # fresh failure (base delay), so only a genuine crash-loop escalates toward
    # the cap.
    def schedule_respawn(pid, status, meta, reason = :crash)
      @restart_counters&.record_restart(reason)
      idx = meta[:index]
      lifetime = monotonic - meta[:spawned_at]
      delay = @respawn_backoff.fail(idx, lifetime: lifetime)
      streak = @crash_watch.record(idx, lifetime: lifetime, now: monotonic, excused: redis_outage?(status))
      level = streak >= CRASH_STREAK_ERROR_AT ? :error : :warn
      logger.public_send(level) do
        "swarm: child #{pid} died (#{exit_reason(status)}); respawning slot #{idx} in #{delay}s " \
          "(crash streak #{streak})"
      end
    end

    # A signaled child has no exit status: `SIGKILL` is the kernel's OOM killer more
    # often than an operator, `SIGSEGV` a native extension.
    def exit_reason(status)
      return "status=#{status&.exitstatus}" unless status.respond_to?(:signaled?) && status.signaled?

      "killed by SIG#{::Signal.signame(status.termsig) || status.termsig}"
    end

    def redis_outage?(status)
      status&.exitstatus == REDIS_UNAVAILABLE_EXIT_STATUS
    end

    # A child still up past the young window ends its slot's streak; a slot
    # whose child never dies young again must stop counting toward the exit.
    def check_crash_loop
      now = monotonic
      @lock.synchronize { @children.each_value { |meta| @crash_watch.settled(meta[:index], now - meta[:spawned_at]) } }
      @restart_counters&.crash_streak = @crash_watch.max_streak
      return unless @crash_watch.due?(@assignments.each_index.to_a, now)

      give_up_on_crash_loop
    end

    def give_up_on_crash_loop
      message = "every swarm slot has crashed within #{Backoff::RESET_AFTER.to_i}s of boot for " \
                "#{@crash_watch.exit_after.to_i}s; see the child crash reports above"
      logger.error { "swarm: #{message}#{'; exiting' if @exit_on_crash_loop}" }
      handle_exception(CrashLoop.new(message), { context: 'swarm-crash-loop' })
      @crash_watch.rearm(monotonic)
      return unless @exit_on_crash_loop

      @crash_looped = true
      shutdown
    end

    # Respawn any slot whose backoff window has elapsed. Runs every tick; a
    # no-op until a scheduled respawn comes due.
    def spawn_due_respawns
      return if @stopping

      @assignments.each_index do |idx|
        next unless @respawn_backoff.pending?(idx) && @respawn_backoff.ready?(idx)

        respawn_slot(idx)
      end
    end

    # Consume the backoff only after the fork lands. A fork/resource failure
    # (EAGAIN, ENOMEM) must neither drop the pending respawn nor escape the
    # supervise loop: on failure we re-arm the backoff and leave the slot
    # pending so the next due tick retries instead of hot-looping.
    def respawn_slot(idx)
      spawn_child(@assignments[idx], idx)
      @respawn_backoff.consume(idx)
    rescue StandardError => e
      delay = @respawn_backoff.fail(idx)
      logger.warn { "swarm: respawn of slot #{idx} failed (#{e.class}: #{e.message}); retrying in #{delay}s" }
    end

    def requiet_children
      return unless @quieted && !@stopping

      now = monotonic
      return if now < @requiet_at

      @requiet_at = now + REQUIET_INTERVAL
      relay_signal('TSTP')
    end

    def relay_signal(sig)
      child_pids.each { |pid| safe_kill(pid, sig) }
    end

    # The one place the supervisor signals a child: relay_signal,
    # hard_kill_stragglers and the restart machine's `kill:` callback all funnel
    # through here, so the owner check covers every path at a single choke point.
    def safe_kill(pid, sig)
      return unless owner?

      ::Process.kill(sig, pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end

    def wait_for_children(timeout)
      deadline = monotonic + timeout
      reterm_at = monotonic + RETERM_INTERVAL
      while monotonic < deadline && any_children?
        reap_children
        relay_while_stopping
        if monotonic >= reterm_at
          relay_signal('TERM')
          reterm_at = monotonic + RETERM_INTERVAL
        end
        sleep 0.1
      end
    end

    # The drain is when an operator asks what is stuck, and the supervise loop that
    # reads signals is the thread waiting here. TERM and USR1 have nothing to add to
    # a shutdown under way.
    def relay_while_stopping
      while (sig = read_pending_signal)
        reopen_logs if sig == 'USR2'
        relay_signal(sig) if RELAYED_WHILE_STOPPING.include?(sig)
      end
    end

    # Kill and forget atomically: a child landing in the table between the walk
    # and the clear would be dropped from it without ever being signalled —
    # untracked and still alive.
    #
    # SIGKILL only schedules the teardown; the pid stays a zombie until someone
    # waits on it, and this is the swarm's last reap — `shutdown` has already
    # left the supervise loop behind. Standalone the exiting process hands its
    # zombies to init, but embedded (`RailsBoot.boot_swarm`) the host lives on
    # and carries one zombie per straggler for the rest of its life. The sweep
    # runs on the pids taken under the lock but outside it: it sleeps, and the
    # child table is never held across a sleep.
    def hard_kill_stragglers
      killed = @lock.synchronize do
        stragglers = @children.dup
        stragglers.each_key { |pid| safe_kill(pid, 'KILL') }
        @children.clear
        stragglers
      end
      reap_killed(killed.keys).each { |pid| reclaim_child_lists(pid, killed[pid][:slot]) }
    end

    # Bounded and best-effort: SIGKILL is asynchronous, so poll rather than
    # block on a pid that may be wedged in uninterruptible sleep. A straggler
    # still unreaped when the budget runs out is dropped exactly as before —
    # the drain must not stall on it.
    # Returns the pids it reaped.
    def reap_killed(pids)
      pending = pids
      HARD_KILL_REAP_ATTEMPTS.times do
        pending = pending.reject { |pid| reaped?(pid) }
        break if pending.empty?

        sleep HARD_KILL_REAP_INTERVAL
      end
      pids - pending
    end

    def reaped?(pid)
      !::Process.wait2(pid, ::Process::WNOHANG).nil?
    rescue Errno::ECHILD
      true
    end

    # Has the child written its first heartbeat yet? One non-blocking SISMEMBER,
    # polled by the restart state machine each tick. Identity is
    # `<hostname>:<pid>:<nonce>`; PROCESS_NONCE is set when Component loads in
    # the parent and inherited by every fork, so the parent computes a child's
    # identity from its PID alone. A Redis blip returns false (not seen yet) so a
    # transient error can't crash the supervisor — the restart deadline still
    # forces progress.
    def heartbeat_seen?(pid)
      supervisor_pool.with { |c| c.call('SISMEMBER', Keys::PROCESSES, child_identity(pid)) } == 1
    rescue StandardError
      false
    end

    # Each child's last `beat` field, one pipeline for the whole fleet. Raises
    # on a Redis error on purpose: Liveness must tell "unreadable" from "no
    # beat" (an expired identity hash answers nil).
    def child_beats(pids)
      beats = supervisor_pool.with(idempotent: true) do |conn|
        conn.pipelined { |pipe| pids.each { |pid| pipe.call('HGET', child_identity(pid), 'beat') } }
      end
      pids.zip(beats).to_h
    end

    def child_identity(pid)
      "#{hostname}:#{pid}:#{Component::PROCESS_NONCE}"
    end

    def supervisor_pool
      @supervisor_pool ||= @config.new_redis_pool(SUPERVISOR_POOL_SIZE, SUPERVISOR_POOL_NAME, conn_attempts: 1)
    end

    # ConnectionPool#shutdown is terminal, so the reference has to go with the
    # socket — the next probe rebuilds. Cleared before disconnecting so a raise
    # mid-teardown can't leave a shut-down pool wired up, which would make every
    # later probe raise PoolShuttingDownError instead of reconnecting.
    def close_supervisor_pool
      pool = @supervisor_pool
      @supervisor_pool = nil
      pool&.disconnect!
    rescue StandardError => e
      logger.warn { "swarm: supervisor pool close failed: #{e.class}: #{e.message}" }
    end

    def monotonic
      ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
    end

    def done?
      @stopping && !any_children?
    end
  end
end
