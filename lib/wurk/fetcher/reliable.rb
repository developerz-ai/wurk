# frozen_string_literal: true

require_relative '../component'
require_relative '../pid_cache'
require_relative '../keys'
require_relative '../lua'
require_relative '../fetcher'
require_relative 'capped'
require_relative 'many_queues'
require_relative 'at_maxmemory'

module Wurk
  class Fetcher
    # Default fetcher. Each public queue is paired with a per-process
    # private list (`queue:<name>|<host>|<pid>|<nonce>|<idx>`); a job is moved
    # atomically from the public tail to the private head via LMOVE, and
    # stays there until the Processor explicitly ACKs (LREM). SIGKILL
    # between fetch and ack leaves the job in the private list, where the
    # next boot of this process reclaims it via bulk_requeue.
    #
    # The ACK does not take a round trip of its own: it is held here and
    # pipelined in front of the next fetch's LMOVE, so a worker draining a busy
    # queue costs one round trip per job in total. See #flush_pending_acks for
    # the paths that must send a held ACK before they stop fetching, and
    # docs/idea/parity-divergences.md for the window that widens.
    #
    # Priority handling: walk queues_cmd in order with a non-blocking claim —
    # an LMOVE on the first queue, then one fetch_first script call over all
    # the others (ManyQueues) — then fall back to a blocking BLMOVE
    # on the first queue so an empty poll doesn't spin Redis. BLMOVE has no
    # multi-key form, so blocking on a single queue is the best Redis gives us:
    # a job landing on a later queue while every thread is parked waits for
    # the next pass, at most one block timeout. The block
    # timeout defaults to TIMEOUT (2s) and is overridable per the Pro
    # super_fetch §3.3 `config.fetch_poll_interval` knob.
    #
    # Spec: docs/target/sidekiq-pro.md §3 (super_fetch, §3.3 poll interval),
    # docs/target/sidekiq-free.md §15 (TIMEOUT=2).
    class Reliable < Fetcher # rubocop:disable Metrics/ClassLength
      include Component
      # Global per-queue concurrency, as a decorator over #walk. Prepended
      # rather than mixed in so there stays exactly one copy of the uncapped
      # fetch loop — Capped#walk hands straight back to `super` for an install
      # that caps nothing, which is a stronger guarantee that the unconfigured
      # path is unchanged than a second loop kept in step by hand.
      prepend Capped
      include ManyQueues
      include AtMaxmemory

      # Default BLMOVE block timeout; overridable via config.fetch_poll_interval.
      TIMEOUT = 2

      # How long a fetcher may answer from its own copy of the `paused` SET
      # before re-reading it. Deliberately equal to the default poll interval:
      # a worker parked in BLMOVE already cannot observe a pause until that
      # block returns, so caching the busy path for the same window leaves the
      # fleet's worst-case pause latency where it was. A constant, never a
      # config knob — see
      # docs/plans/2026/08/06/101-faster-than-sidekiq/00-semantics-signoff.md.
      PAUSED_TTL = 2

      # The clock that cache is timed on, read once per fetch. A TTL in seconds
      # does not need CLOCK_MONOTONIC's nanoseconds, and that clock is a real
      # syscall wherever the kernel's clocksource has no vDSO read (hpet, some
      # hypervisors), while the coarse one is a vDSO read everywhere Linux has
      # it. It lags by up to its resolution, which the cache deadline gives back
      # (PAUSED_CLOCK_SLACK), so the cache still never outlives PAUSED_TTL.
      PAUSED_CLOCK =
        defined?(::Process::CLOCK_MONOTONIC_COARSE) ? ::Process::CLOCK_MONOTONIC_COARSE : ::Process::CLOCK_MONOTONIC
      PAUSED_CLOCK_SLACK = ::Process.clock_getres(PAUSED_CLOCK)

      # Backoff for the quieted short-circuit. Manager#quiet terminates the
      # shared fetcher before it terminates the processors, and Processor#run
      # loops on its *own* flag — so in that window every processor would spin
      # on an instant nil. Kept below Manager::PAUSE_TIME, which #stop sleeps
      # immediately after #quiet, so this pause adds no drain latency.
      QUIET_PAUSE = 0.05

      # Class-level: the name is a pure function of the public queue and this
      # process's identity, and both the fetcher and the Reaper need it (the
      # fetcher's units carry the string #queue_keys built for them, so nothing
      # on the hot path calls this per job). Index defaults to 0 — we run one
      # fetcher per capsule today.
      # Multi-processor topology (one private list per processor slot) is a
      # future Manager concern.
      #
      # The nonce marks the incarnation. host+pid alone is ambiguous once PID
      # namespaces are in play: a restarted container reuses both, so the
      # reaper's `kill(0)` liveness check would read a dead owner's list as
      # live (jobs stranded) or a live owner's as dead (job run twice). Keys
      # written before the nonce existed stay reclaimable — PrivateListKey
      # accepts both shapes. `pid:` lets a swarm parent name a reaped child's
      # lists (Reaper#reclaim_exited).
      def self.private_queue_name(public_queue, index = 0, pid: ::Process.pid)
        "#{public_queue}|#{Component.hostname}|#{pid}|#{Component::PROCESS_NONCE}|#{index}"
      end

      # Guards the generation bump only. Fetchers read the counter without it —
      # a torn read is impossible for an Integer reference, and a fetcher that
      # misses a bump by microseconds picks it up on its next pass.
      PAUSED_GENERATION_LOCK = Mutex.new

      # Thread variable holding the unit this thread claimed and has not settled;
      # what Fetcher::SelfReconcile reads to tell a running job from a stranded
      # one. A thread variable, not `Thread#[]`: those are per fiber, and a job
      # running inside a Fiber would read as holding nothing.
      CLAIM_KEY = :wurk_fetcher_claim

      @paused_generation = 0

      class << self
        # Every fetcher in this process caches the paused SET against this
        # counter, so bumping it expires all of them at once.
        attr_reader :paused_generation

        # Queue#pause!/#unpause! call this. Without it a host app that pauses a
        # queue from inside a job would keep watching its own workers drain that
        # queue for up to PAUSED_TTL — the one staleness the sign-off refuses.
        def invalidate_paused_cache!
          PAUSED_GENERATION_LOCK.synchronize { @paused_generation += 1 }
        end
      end

      def initialize(capsule)
        super()
        @config = capsule
        @done = false
        @paused = nil
        @paused_generation = nil
        @paused_expires_at = 0.0
        @pending_acks = {}
        @pending_lock = ::Mutex.new
        @queue_keys = {}
        @queue_keys_pid = ::Process.pid
        @queue_keys_lock = ::Mutex.new
        @prefixed_queues = nil
        @prefixed_source = nil
        @claim_keys = nil
        @strict_unpaused = nil
        @rest_empty_until = 0.0
        @oom_reported_at = nil
      end

      # Take custody of a finished job's LREM instead of sending it now. One
      # slot per processor thread: a capsule shares a single fetcher across its
      # processors, and each thread's fetch → execute → ACK cycle is strictly
      # sequential, so a thread only ever writes its own slot. The lock is for
      # the flush paths, which drain every slot from a different thread.
      #
      # The slot holds a list rather than a single unit because a failed flush
      # can hand an older ACK back to a thread that has already deferred a newer
      # one (see #restore_pending_acks). Everywhere else it holds exactly one,
      # and the array is reused empty rather than reallocated per job.
      def defer_ack(uow)
        @pending_lock.synchronize { (@pending_acks[::Thread.current] ||= []) << uow }
      end

      # Send every held ACK now, in one pipeline of its own.
      #
      # Called from every path that stops fetching — nothing else would send
      # them — and from #bulk_requeue, where it is a correctness requirement
      # rather than an optimization: a finished job whose LREM is still pending
      # is not in Manager#hard_shutdown's in-flight list, so the requeue Lua's
      # guard would still find its payload, RPUSH it onto the public
      # queue, and run it a second time on every graceful shutdown.
      def flush_pending_acks
        pending = claim_pending_acks
        # A thread whose ACK already rode a fetch leaves its queue behind empty;
        # dropping the hash those queues lived in is also how the entry of a
        # processor thread that has since died is reclaimed.
        return if pending.each_value.all?(&:empty?)

        begin
          # Apply-safe for the same reason the piggybacked copy is: a replayed
          # LREM finds the payload already gone and removes nothing, and the
          # counter DEL is idempotent by definition. Claiming it buys the drain
          # path the full connection-blip backoff.
          config.redis(idempotent: true) do |conn|
            conn.pipelined { |pipe| pending.each_value { |uows| uows.each { |uow| uow.write_ack(pipe) } } }
          end
        # Shutdown is Manager#hard_shutdown cutting a stalled flush short; its own
        # flush, at the end, is what sends these.
        rescue StandardError, Wurk::Shutdown
          restore_pending_acks(pending)
          raise
        end
      end

      # Every pass that yields no job has to cost wall-clock time: Processor#run
      # drives `process_one` in a bare `until @done` loop with no pause of its
      # own, so any nil returned instantly turns N processor threads into a hot
      # loop. The blocking BLMOVE pays that cost on the normal empty-queue path;
      # the two short-circuits below have to pay it themselves.
      def retrieve_work
        if @done
          flush_pending_acks
          sleep QUIET_PAUSE
          return nil
        end

        queues = queues_cmd
        # Nothing fetchable — every queue paused, or none configured. Back off a
        # full poll interval rather than re-running queues_cmd as fast as the CPU
        # allows. Mirrors Sidekiq's BasicFetch guard, upstream #4825.
        if queues.empty?
          flush_pending_acks
          sleep poll_interval
          return nil
        end

        walk(queues)
      rescue RedisClient::OutOfMemoryError => e
        claim_at_maxmemory(queues, e)
      end

      # The units whose ACK is waiting here for a fetch to ride. A snapshot, for
      # Fetcher::SelfReconcile.
      def held_acks
        @pending_lock.synchronize { @pending_acks.values.flatten }
      end

      # Called on shutdown for jobs the Processor couldn't finish in time.
      # Atomically moves each still-private UoW back to its public queue via
      # the RELIABLE_REQUEUE Lua (guarded RPUSH, then LREM): the job leaves the
      # per-process private list and reappears on the public queue in one hop,
      # so it's visible immediately after a deploy instead of waiting for the
      # next boot's reaper. The guard makes the move idempotent against the
      # cross-thread `job`-read race in Manager#hard_shutdown — a Processor
      # that ACKed in that window is a no-op (LREM misses, RPUSH skipped), so a
      # finished job is never resurrected. Sidekiq Pro super_fetch §3 retains
      # in-flight in the private list until the next boot; we prefer the
      # immediate move so a rolling deploy recovers work without a restart.
      def bulk_requeue(in_progress)
        # First and unconditional — see #flush_pending_acks. Deliberately not
        # rescued: if the ACKs could not be sent we would be requeueing jobs
        # whose completion we failed to record. Leaving them in the private
        # list for the next boot's reaper is the safer of the two.
        flush_pending_acks
        return if in_progress.nil? || in_progress.empty?

        config.redis { |conn| requeue_pipelined(conn, in_progress) }
      rescue RedisClient::OutOfMemoryError => e
        requeue_past_maxmemory(in_progress, e)
      end

      # Prefixed queue keys (`queue:<name>`) in fetch order. Strict mode
      # preserves declaration order and, with nothing paused, hands back the
      # prebuilt array as-is — the steady-state fetch allocates nothing here,
      # matching Sidekiq's own strict path (fetch.rb:79-87); with a queue
      # paused it hands back one filtered array per paused-cache refresh
      # (#strict_unpaused). Random/weighted shuffle each call — `@queues` is
      # pre-expanded by weight in Capsule#queues=, so uniform shuffle yields
      # weighted fairness — then trim duplicates and paused queues in place on
      # that fresh array. The result is frozen only when it is reused across
      # passes; ManyQueues#claim_keys keys its cache on that.
      def queues_cmd
        paused = paused_keys
        keys, distinct = prefixed_queues
        return paused.empty? ? keys : strict_unpaused(keys, paused) if config.mode == :strict

        keys = keys.shuffle
        keys.uniq! unless distinct
        keys.reject! { |key| paused.include?(key) } unless paused.empty?
        keys
      end

      # Quiet hook (Manager#quiet). Flips the drain flag so retrieve_work
      # short-circuits: once quieted, no processor can pull a fresh UoW, even
      # one sitting in the between-jobs window (Processor#run only re-checks its
      # own @done between iterations). Quiet is one-way — matches Sidekiq TSTP
      # (spec §21.3), there is no un-terminate.
      #
      # Which is exactly why it flushes: after this, retrieve_work short-circuits
      # for good, so an ACK held here would otherwise sit until shutdown.
      def terminate
        @done = true
        flush_pending_acks
      rescue StandardError => e
        # Runs on the Manager's thread mid-shutdown, where a raise would skip
        # the rest of the quiet path. The ACKs are back in their slots, so the
        # next flush point (Processor's ensure) retries them.
        handle_exception(e, { context: 'Error flushing pending acks' })
      end

      private

      # Capsule doesn't define handle_exception (it's a Configuration method);
      # override Component's delegation so error handlers fire.
      def handle_exception(ex, ctx = {})
        config.config.handle_exception(ex, ctx)
      end

      # Non-blocking pass over the fetchable queues, then the blocking
      # fall-through. The pending ACK rides the first LMOVE and only the first.
      # By the time we fall through to BLMOVE this thread is holding nothing —
      # which is the point, since a blocking call can't join a pipeline and
      # would strand the ACK for a whole poll interval.
      #
      # The first queue is always a bare LMOVE, so the busy-first-queue steady
      # state (and the one-queue capsule `rake bench` gates) costs exactly what
      # it did. Only a miss there pays for the rest — see ManyQueues.
      def walk(queues)
        ack = take_pending_ack
        uow = lmove(queues.first, ack)
        uow ||= claim_rest(queues) if queues.size > 1
        uow || blmove(queues.first)
      end

      # Exactly one, even when a failed flush left this thread holding two: the
      # walk is one fetch and one pipeline, and the rest go out on the next.
      def take_pending_ack
        @pending_lock.synchronize { @pending_acks[::Thread.current]&.shift }
      end

      def claim_pending_acks
        @pending_lock.synchronize do
          held = @pending_acks
          @pending_acks = {}
          held
        end
      end

      # Put a failed flush's ACKs back rather than drop them: an LREM that is
      # never sent leaves a finished job in the private list for the next boot's
      # reaper to reclaim and run again.
      #
      # Prepended per thread rather than merged by thread: the flush runs while
      # the processors keep working, so a thread we claimed an ACK from may have
      # finished another job and deferred a second one meanwhile. Keeping only
      # one of the two re-runs whichever job lost.
      def restore_pending_acks(pending)
        @pending_lock.synchronize do
          pending.each do |thread, uows|
            next if uows.empty?

            (@pending_acks[thread] ||= []).unshift(*uows)
          end
        end
      end

      # One pipelined RELIABLE_REQUEUE EVALSHA per UoW; the flushed-script-cache
      # replay is Lua::Loader.pipelined_eval's.
      def requeue_pipelined(conn, in_progress)
        Wurk::Lua::Loader.pipelined_eval(conn) do |pipe, eval_method|
          in_progress.each do |uow|
            Wurk::Lua::Loader.public_send(
              eval_method, pipe, :reliable_requeue,
              keys: [queue_keys(uow.queue).first, uow.queue],
              argv: [uow.job]
            )
          end
        end
      end

      # SMEMBERS of the `paused` SET, at most once per PAUSED_TTL per fetcher
      # instead of once per fetch pass — on a busy queue that was a full round
      # trip per job spent re-confirming a set that is empty for almost every
      # install. Returns a Set for O(1) lookup against the (often
      # weighted-expanded) queue list.
      #
      # Members are unprefixed on the wire (Sidekiq Pro's `paused` SET, which we
      # never touch); the cache stores them prefixed because the only reader
      # tests them against the `queue:<name>` keys it is about to LMOVE, and
      # prefixing here is once per TTL instead of once per queue per pass.
      #
      # Monotonic clock (PAUSED_CLOCK), so an NTP step can't pin the cache open.
      # Per instance, so it dies with the fetcher and can never cross a fork.
      #
      # Processor threads share one fetcher and race here. The loser pays a
      # second SMEMBERS and overwrites with an equally fresh read; @paused is
      # published before the freshness stamps so a reader that trusts the stamps
      # can never see the value they don't belong to.
      def paused_keys
        generation = self.class.paused_generation
        now = ::Process.clock_gettime(PAUSED_CLOCK)
        return @paused if @paused_generation == generation && now < @paused_expires_at

        members = config.redis(idempotent: true) { |conn| conn.call('SMEMBERS', Keys::PAUSED_SET) }
        @paused = members.to_set { |q| "#{Keys::QUEUE_PREFIX}#{q}" }
        @paused_generation = generation
        @paused_expires_at = now + PAUSED_TTL - PAUSED_CLOCK_SLACK
        @paused
      end

      # The strict list minus `paused`, rebuilt only when either input is a new
      # object: the paused cache publishes a fresh Set per refresh (PAUSED_TTL)
      # and Capsule#queues= a fresh list, so identity is the whole check. One
      # frozen triple, for the reason #prefixed_queues publishes one.
      def strict_unpaused(keys, paused)
        cached = @strict_unpaused
        return cached[2] if cached && cached[0].equal?(keys) && cached[1].equal?(paused)

        filtered = keys.reject { |key| paused.include?(key) }.freeze
        @strict_unpaused = [keys, paused, filtered].freeze
        filtered
      end

      # `[queue:<name> for every queue this capsule serves, whether those are
      # all distinct]` — a weighted list repeats each queue once per weight.
      # Rebuilt only when Capsule#queues= swaps the list in — it always
      # allocates a fresh array, so identity is the whole check. One frozen pair,
      # published before the source it came from, so a reader that trusts the
      # source can never see a list built from a different one.
      def prefixed_queues
        source = config.queues
        return @prefixed_queues if @prefixed_source.equal?(source)

        queues = source.map { |q| "#{Keys::QUEUE_PREFIX}#{q}".freeze }.freeze
        @prefixed_queues = [queues, queues.uniq.size == queues.size].freeze
        @prefixed_source = source
        @prefixed_queues
      end

      # What a fetch derives from a public queue key: this process's private
      # list for it (a `gethostname` syscall plus a five-part interpolation), the
      # unprefixed name the Processor tags the job with, and the LMOVE between
      # the two. All pure functions of the queue and this process's identity, so
      # they cost one build per queue rather than one per job. The LMOVE goes
      # out by `call_v`: `call` re-collects its arguments into a fresh Array and
      # a keyword Hash on every job, through two layers of client decorators.
      #
      # Rebuilt when the pid moves: a fetcher materialized before a fork would
      # otherwise keep claiming into a private list stamped with the parent's
      # pid, which the Reaper reads as owned by a live process — so nothing this
      # child leaves behind would ever be reclaimed.
      #
      # Processor threads share one fetcher and read this without a lock, so a
      # miss publishes a new Hash instead of changing the one they are reading.
      def queue_keys(public_q)
        cached = @queue_keys[public_q] if @queue_keys_pid == PidCache.pid
        cached || add_queue_keys(public_q)
      end

      # Every queue the capsule serves, on the first miss: one copy of the cache,
      # not one per queue. Under a lock, so that processors starting together
      # wait for that build rather than each repeat it. The pid is published last:
      # a reader that trusts it can never see the parent's Hash.
      def add_queue_keys(public_q)
        @queue_keys_lock.synchronize do
          pid = PidCache.pid
          known = @queue_keys_pid == pid ? @queue_keys : {}
          missing = (prefixed_queues.first | [public_q]).reject { |key| known.key?(key) }
          @queue_keys = known.merge(missing.to_h { |key| [key, build_queue_keys(key)] })
          @queue_keys_pid = pid
          @queue_keys[public_q]
        end
      end

      def build_queue_keys(public_q)
        priv = self.class.private_queue_name(public_q).freeze
        [priv, public_q.delete_prefix(Keys::QUEUE_PREFIX).freeze,
         ['LMOVE', public_q, priv, 'RIGHT', 'LEFT'].freeze].freeze
      end

      # Both LMOVE forms claim apply-safety, so fetch keeps the full
      # connection-blip backoff the F5 split otherwise takes away: a move that
      # applied but whose reply was lost leaves the job in *this* process's
      # private list, un-ACKed — byte-for-byte the state a SIGKILL between fetch
      # and ack leaves behind, which the next boot's Reaper already reclaims. The
      # replay then pulls a different job; nothing duplicates and nothing is
      # lost, at worst one job waits out this process's lifetime.
      # A replayed ACK is a no-op (LREM removes nothing the second time, DEL is
      # already done), so folding it in costs the retry nothing.
      def lmove(public_q, ack = nil)
        priv, name, command = queue_keys(public_q)
        job = config.redis(idempotent: true) do |conn|
          if ack
            conn.pipelined do |pipe|
              ack.write_ack(pipe)
              pipe.call_v(command)
            end.last
          else
            conn.call_v(command)
          end
        end
        job ? unit_of_work(public_q, priv, name, job) : nil
      rescue StandardError, Wurk::Shutdown
        # The ACK left its slot but never reached Redis. Hand it back so a
        # later flush still retires the job — otherwise a finished job sits in
        # the private list until the next boot's reaper runs it again.
        defer_ack(ack) if ack
        raise
      end

      # `timeout` overrides the block window for a caller that has a reason to
      # come back sooner than a poll interval; Capped#wait_capped shortens it
      # while a capped queue is sitting at capacity. nil keeps today's default.
      def blmove(public_q, timeout = nil)
        priv, name = queue_keys(public_q)
        timeout ||= poll_interval
        # Dedicated fetch pool, not the main one: a parked BLMOVE holds its slot
        # for the whole block window, so routing it here keeps idle fetchers from
        # starving the main pool's background loops (#101). redis-client's
        # connection_timeout helper (connection_mixin.rb:87-93) adds config.read_timeout
        # to the blocking call timeout, ensuring the socket read timeout won't fire
        # while BLMOVE is legitimately blocked.
        job = config.fetch_redis(idempotent: true) do |conn|
          conn.blocking_call(timeout, 'BLMOVE', public_q, priv, 'RIGHT', 'LEFT', timeout)
        end
        job ? unit_of_work(public_q, priv, name, job) : nil
      end

      # Both fetch paths hand the unit every string its Processor and its ACK
      # will need, so neither re-derives one per job.
      def unit_of_work(public_q, priv, name, job)
        uow = UnitOfWork.claimed(public_q, name, priv, job, config, self)
        ::Thread.current.thread_variable_set(CLAIM_KEY, uow)
        uow
      end

      # BLMOVE block timeout for an empty poll. `config.fetch_poll_interval`
      # (Pro super_fetch §3.3) overrides the TIMEOUT default; nil → TIMEOUT.
      def poll_interval
        config.fetch_poll_interval || TIMEOUT
      end
    end
  end
end

# At the bottom, not the top: the file reopens the class defined above, so a
# require before that definition would create it with the wrong superclass.
require_relative 'unit_of_work'
