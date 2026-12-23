# frozen_string_literal: true

require_relative '../component'
require_relative '../client/buffered'
require_relative '../fetcher/reliable'
require_relative '../lua'
require_relative 'orphan_guard'
require_relative 'test_mode_guard'

module Wurk
  class Swarm
    # Step 5 of the boot ordering. Runs inside each forked child:
    #   * reset signal traps inherited from the parent,
    #   * open a fresh Redis pool (ActiveRecord reconnects by its own fork hook),
    #   * apply the slot's queues + concurrency to the default capsule,
    #   * install child signal handlers (TERM/INT drain, TSTP quiet,
    #     USR2 reopen logs, TTIN dump threads),
    #   * launch the Wurk::Launcher and block until shutdown.
    #
    # Kept separate from Wurk::Swarm so the parent supervisor stays
    # focused on PID supervision (SRP).
    class ChildBoot
      include Component

      # How soon a finished drain is noticed: this holds up every child's exit.
      DRAIN_POLL = 0.05
      STORE_NOT_SERVING = /\A(?:(?:LOADING|BUSY|CLUSTERDOWN|MASTERDOWN|READONLY|OOM|MISCONF)\b|ERR Out of memory)/

      REPLAYED_SIGNALS = %w[TSTP USR2].freeze
      # TTIN is trapped because its default disposition STOPS the process: an
      # operator's `kill -TTIN <child>` asking for a thread dump would suspend
      # the worker instead.
      CHILD_SIGNALS = { 'TERM' => :term, 'INT' => :term, 'TSTP' => :tstp, 'USR2' => :usr2, 'TTIN' => :ttin }.freeze

      # `parent_pid` is captured by the swarm before it forks (race-free) and
      # threaded through so OrphanGuard can tell "still supervised" from
      # "reparented after the supervisor died". Defaults to the live parent for
      # the non-swarm callers (tests) that construct a ChildBoot directly.
      # `start_quiet:` — the swarm was TSTP-quieted before this child was
      # forked (respawn/recycle during maintenance); boot the launcher already
      # quieted so the replacement doesn't resume fetching. Delivered as a
      # constructor flag, not a post-fork TSTP: a signal landing before this
      # child resets its traps hits the parent's inherited (inert) handler and
      # is dropped — the supervisor's TSTP re-relay is only the backstop.
      # `fleet_size:` — slots in the swarm's topology, published to
      # Health.fleet_size so this child's health listener (if it wins the
      # port) can judge /ready on the whole swarm, not just itself.
      # `restart_counters:` — the parent's Swarm::RestartCounters, read by this
      # child's health listener for `wurk_swarm_child_restarts_total`.
      def initialize(config, slot, index, parent_pid: ::Process.ppid, start_quiet: false, fleet_size: nil,
                     restart_counters: nil)
        @config = config
        @restart_counters = restart_counters
        @slot = slot
        @index = index
        @fleet_size = fleet_size
        @parent_pid = parent_pid
        @start_quiet = start_quiet
        @signal_read = nil
        @signal_write = nil
        @pending = {}
      end

      def run # rubocop:disable Metrics/AbcSize
        reset_inherited_signals
        reconnect_after_fork
        @config.reopen_in_forked_child
        Wurk.server = true
        TestModeGuard.enforce!(@config.logger)
        Wurk::Health.fleet_size = @fleet_size
        Wurk::Health.swarm_counters = @restart_counters
        # :fork runs in each child after our internal AR/Redis reconnect and
        # before fetching, so apps can reopen sockets / restart threads /
        # reconnect non-fork-safe libs (Ent §7.4). It never fires in the parent
        # (which only forks + supervises). Like :startup, the child's forked
        # copy of the bucket is cleared after dispatch, so siblings fire theirs.
        fire_boot_event(:fork)
        apply_slot_to_config
        # :startup must fire in each worker child before its managers spin up
        # (Sidekiq contract, reraise: true). The parent supervisor never runs
        # jobs, so the non-swarm CLI path fires it once per process — for the
        # swarm, each child fires it here. Its own forked copy of the bucket is
        # cleared after, so siblings still fire their own.
        fire_boot_event(:startup, reraise: true)
        run_launcher
        exit 0
      rescue StandardError, ::Wurk::Shutdown => e
        @config.logger.error { "swarm child ##{@index} (#{::Process.pid}) crashed: #{e.class}: #{e.message}" }
        report_crash(e)
        exit(redis_unavailable?(e) ? Swarm::REDIS_UNAVAILABLE_EXIT_STATUS : 1)
      end

      private

      # A lifecycle hook's failure was already reported by `fire_event`, and a
      # Shutdown is not a fault. Everything else (a Launcher that would not boot,
      # a bad slot, the Redis probe) would otherwise only ever reach the log.
      def fire_boot_event(event, **)
        fire_event(event, **)
      rescue StandardError
        @reported_by_lifecycle_event = true
        raise
      end

      def report_crash(error)
        return if error.is_a?(::Wurk::Shutdown) || @reported_by_lifecycle_event

        @config.handle_exception(error, { context: 'swarm-child-boot', slot: @index })
      end

      # Unreachable, or up and unable to serve yet. Both pass without a new
      # release, so neither may count toward the crash-loop exit. Matched on the
      # message as well as the class: Dragonfly answers some of these as a plain
      # error (`ERR Out of memory`, `LOADING Dragonfly is loading...`).
      def redis_unavailable?(error)
        return true if error.is_a?(::RedisClient::ConnectionError) || error.is_a?(::ConnectionPool::TimeoutError)

        error.is_a?(::RedisClient::CommandError) && error.message.match?(STORE_NOT_SERVING)
      end

      # Boot the launcher and block until shutdown. Joining the signal-dispatch
      # thread means the child can't fall through to `exit 0` mid-drain. Orphan
      # protection is armed right AFTER launcher.run — the TERM handler is in
      # place (so pdeathsig / the watchdog drain gracefully) and the managers
      # are up (so a self-TERM can't race launcher.run). A parent that died
      # during boot is still caught immediately: the watchdog's first getppid
      # check sees the reparent and drains at once.
      #
      # A start_quiet launcher is quieted before it runs, not after: its
      # processors start fetching the moment the managers start, so a quiet
      # landing after `run` let every job claimed in between run mid-maintenance.
      # Quieted first, each processor exits before its first fetch.
      def run_launcher
        launcher = Wurk::Launcher.new(@config)
        install_signal_handlers(launcher)
        launcher.quiet if @start_quiet
        launcher.run
        arm_orphan_guard
        @dispatcher.join
      end

      def arm_orphan_guard
        @orphan_guard = OrphanGuard.new(@parent_pid, logger: @config.logger)
        @watchdog = @orphan_guard.arm
      end

      # Parent installed traps for TERM/INT/TSTP — the child needs its own
      # behavior, not the parent's. USR2 too: the child owns log-reopen.
      #
      # DEFAULT suits only TERM and INT. The boot window (reconnect, `:fork` /
      # `:startup` hooks) runs before install_signal_handlers, and in it a relayed
      # quiet would SUSPEND the child — a stopped worker holding its slot — while
      # logrotate's USR2 would kill it. Both are recorded instead and replayed once
      # the real handlers are in place. Storing into a hash whose key exists is all
      # a trap may safely do here.
      def reset_inherited_signals
        %w[TERM INT].each { |s| ::Signal.trap(s, 'DEFAULT') }
        REPLAYED_SIGNALS.each do |s|
          @pending[s] = false
          ::Signal.trap(s) { @pending[s] = true }
        end
        # A genuine no-op in the child (rolling restart is the parent's job) —
        # trap it empty so a stray USR1 can't fall through to default
        # termination. Must NOT log: Logger synchronizes writes and would
        # deadlock if the trap fired mid-write.
        ::Signal.trap('USR1') { nil }
      rescue ArgumentError
        nil
      end

      def reconnect_after_fork
        @config.reset_redis_pools!
        # The reliable_push outage buffer, its drainer thread and its mutexes
        # are process-global and were copied wholesale from the parent. The
        # Process._fork hook normally beats us to it (making this a no-op) —
        # the explicit call keeps the swarm path deterministic and ordered
        # after the pool reset, so a re-armed drainer can only ever see the
        # child's own pool.
        Wurk::Client::Buffered.reset_after_fork!
        validate_redis!
        # No ActiveRecord call here. Rails' own fork hook discards the inherited
        # pools and rebuilds them on first use from the config the parent set; a
        # bare `establish_connection` instead re-derived the config from the
        # environment and silently switched a host's custom database or pool.
        #
        # The dogstatsd client is memoized at the class level (Statsd.client),
        # so without a reset every child would share the parent's UDP socket
        # and thread-locals instead of building its own after fork.
        Wurk::Metrics::Statsd.reset!
      end

      # Prove the child's fresh Redis socket reaches a live server before it
      # starts fetching, through RedisPool#with, which owns the retry+backoff
      # (production incident #101), so a transient blip during boot rides out
      # instead of racing straight into a dead pool. A check that still fails
      # past the wrapper's retries propagates and crashes the child (the swarm
      # respawns it) rather than booting a worker that can't reach Redis.
      #
      # The probe is the Lua cache check itself (Loader.load_missing): its
      # `SCRIPT EXISTS` round trip proves the socket as well as a PING would,
      # and against a warm server cache it is the only round trip. Idempotent
      # (SCRIPT LOAD is), so a cold cache's second trip may be replayed too.
      #
      # #101 boot-audit: hoisting the upload into the parent (one server-global
      # `SCRIPT LOAD` for the whole fleet) was measured and REJECTED — see
      # Swarm#boot. Children reconnect in parallel, so the check they pay here
      # overlaps; the parent's would have been serial, ahead of every fork.
      def validate_redis!
        @config.redis_pool.with(idempotent: true) { |conn| Wurk::Lua::Loader.load_missing(conn) }
      end

      def apply_slot_to_config
        cap = @config.default_capsule
        cap.queues = @slot.queues
        cap.concurrency = @slot.concurrency
        # Fetcher defaulting + lazy-ivar materialization now happens in
        # Configuration#freeze! (Capsule#prepare!), called by Launcher#run
        # below — for every entry point, not just the swarm.
      end

      # Self-pipe pattern (same as Wurk::CLI / Wurk::Swarm): the trap only
      # writes the signal name to a pipe — never Thread::Queue#push, whose
      # mutex a trap can deadlock against.
      def install_signal_handlers(launcher)
        @signal_read, @signal_write = ::IO.pipe
        CHILD_SIGNALS.each_key do |sig|
          ::Signal.trap(sig) { emit_signal(sig) }
        rescue ArgumentError
          nil
        end
        @dispatcher = Thread.new { dispatch_signals(launcher) }
        @pending.each { |sig, received| emit_signal(sig) if received }
      end

      # Non-blocking self-pipe write from trap context: a blocking `puts` could
      # stall the TERM drain if the pipe ever filled. `exception: false` returns
      # :wait_writable instead of raising when full (the queued duplicate
      # coalesces); a closed pipe during shutdown is ignored too.
      def emit_signal(sig)
        @signal_write.write_nonblock("#{sig}\n", exception: false)
      rescue ::IOError, ::Errno::EPIPE, ::Errno::EBADF
        nil
      end

      # Serves signals until TERM/INT, then drains. run_launcher joins this thread,
      # so the main child thread can't `exit 0` mid-drain. Otherwise quiet would
      # flip launcher.stopping? true and the main thread would race past the
      # unfinished managers.
      def dispatch_signals(launcher)
        loop do
          @signal_read.wait_readable
          sig = @signal_read.gets&.strip
          return if sig.nil?
          return drain(launcher) if CHILD_SIGNALS[sig] == :term

          handle_signal(sig, launcher)
        end
      end

      # launcher.stop blocks on the managers' drain, so it gets a thread of its own:
      # a TTIN must still get its thread dump from a drain that is not finishing. A
      # second TERM or a TSTP has nothing to add to a stop under way.
      def drain(launcher)
        stopping = stop_in_background(launcher)
        while stopping.alive?
          next unless @signal_read.wait_readable(DRAIN_POLL)

          sig = @signal_read.gets&.strip
          break if sig.nil?

          handle_signal(sig, launcher) if %i[ttin usr2].include?(CHILD_SIGNALS[sig])
        end
        stopping.join
      end

      # A failed stop is raised by the join above, not printed from its thread.
      def stop_in_background(launcher)
        ::Thread.new do
          ::Thread.current.name = 'wurk-child-stop'
          ::Thread.current.report_on_exception = false
          launcher.stop
        end
      end

      def handle_signal(sig, launcher)
        case CHILD_SIGNALS[sig]
        when :tstp then launcher.quiet
        when :usr2 then reopen_logs
        when :ttin then launcher.dump_threads
        end
      end

      def reopen_logs
        log = @config.logger
        log.reopen if log.respond_to?(:reopen)
      rescue StandardError => e
        warn "wurk: USR2 log reopen failed, still writing to the previous log: #{e.class}: #{e.message}"
      end
    end
  end
end
