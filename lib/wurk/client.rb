# frozen_string_literal: true

require_relative 'job_util'
require_relative 'lua'
require_relative 'status'

module Wurk
  # Enqueue interface. Pipelined LPUSH / ZADD writes against the canonical
  # Sidekiq Redis schema — never change keys, JSON shape, or score format here:
  # wire-compat is sacred. Most apps enqueue through the {Wurk::Worker} DSL
  # (`MyJob.perform_async`), which routes here; reach for Client directly only to
  # push a raw job hash or to drive the bulk/scheduled path explicitly.
  #
  # @example Push a raw job hash
  #   Wurk::Client.new.push("class" => "MyJob", "args" => [1, 2], "queue" => "default")
  # @example Bulk enqueue in one round-trip
  #   Wurk::Client.new.push_bulk("class" => "MyJob", "args" => [[1], [2], [3]])
  #
  # Spec: docs/target/sidekiq-free.md §7.
  class Client # rubocop:disable Metrics/ClassLength
    include JobUtil

    # Sidekiq mirrors these exactly. Tests against the upstream parity suite
    # depend on the magic numbers, not just behavior.
    DEFAULT_BATCH_SIZE        = 1_000
    SCHEDULED_BATCH_SIZE      = 100
    SPREAD_INTERVAL_FLOOR     = 5

    # Batched (`bid`) payloads per EVALSHA pipeline. Ours, not Sidekiq's — it
    # has no batches. Sized to DEFAULT_BATCH_SIZE so no existing caller's
    # round-trip count moves: `push_bulk` already hands #raw_push at most that
    # many payloads, so its batched pipeline stays exactly one round trip.
    #
    # The cap is for the one path that isn't pre-sliced: `autoflush = true`
    # buffers a whole `Batch#jobs` block, so #flush_batched can be handed an
    # unbounded payload set. Unsliced that is one pipeline holding every
    # command and every reply in memory at once, and — Lua being atomic and
    # single-threaded — one uninterrupted server-side sweep that blocks every
    # other client for its duration. Same reasoning as the LIMIT on
    # RELIABLE_SCHEDULE_PROMOTE.
    BATCH_PIPELINE_SLICE      = 1_000

    # Thread-local slot holding the payloads of the current push whose Redis
    # write is confirmed applied. {Client::Buffered} subtracts them from the set
    # it re-buffers when a *later* phase of the same push loses the connection,
    # so an already-written job is never replayed into a second copy.
    # Thread-local because one Client instance serves every producer thread;
    # opened and closed by Buffered, the only reader, so an un-prepended Client
    # pays a single nil check per write phase.
    DELIVERED_KEY = :wurk_client_delivered

    # Thread-local write-progress marker for a caller that has to know whether
    # a failed push may already be in Redis — {API::Idempotency} opens it at
    # :clean around a produce request. #raw_push moves it to :attempted when a
    # write goes out and to :applied once one lands; nil (no caller watching)
    # costs one lookup per write phase.
    WRITE_STATE_KEY = :wurk_client_write_state

    PREPARING_ENQUEUE_KEY = :wurk_preparing_enqueue_claims
    ENQUEUE_GROUPS_KEY = :wurk_enqueue_groups
    private_constant :ENQUEUE_GROUPS_KEY

    NO_ARGS = [].freeze
    private_constant :NO_ARGS

    attr_accessor :redis_pool

    def initialize(pool: nil, config: nil, chain: nil)
      @config     = config || Wurk.configuration
      @redis_pool = pool
      @chain      = chain || @config.client_middleware
    end

    # Returns the chain (or a duplicate when a block is given, matching Sidekiq).
    def middleware
      return @chain unless block_given?

      copy = @chain.dup
      yield copy
      copy
    end

    # @param item [Hash] job payload; must carry `class` and `args`, may carry `at`, `queue`, `jid`, etc.
    # @return [String, nil] jid; nil when client middleware halts the push.
    def push(item)
      normed  = normalize_item(item)
      payload = prepare_with_enqueue_claims do
        result = invoke_chain(normed)
        verify_json(result) if result
        [result]
      end.first
      return nil unless payload

      buffered = push_with_enqueue_claims([payload])
      emit_enqueued([payload], buffered)
      payload['jid']
    end

    # #push in two halves, for a caller that pushes many jobs in one write
    # (JobSet#retry_all): #prepare_push runs one item through normalize →
    # middleware → verify, #push_prepared writes what came back. Internal.
    #
    # @return [Hash, nil] the payload to write; nil when middleware halted it.
    def prepare_push(item)
      prepare_with_enqueue_claims do
        payload = invoke_chain(normalize_item(item))
        verify_json(payload) if payload
        [payload]
      end.first
    end

    # One #raw_push for every payload, so they should share a queue, a batch
    # or none, and a schedule or none: anything else is several writes, and one
    # can land before another fails.
    # @return [Array<String>] jids
    def push_prepared(payloads, enqueue: nil)
      buffered = enqueue ? enqueue.call(payloads) : push_with_enqueue_claims(payloads)
      emit_enqueued(payloads, buffered)
      payloads.map { |payload| payload['jid'] }
    end

    # @param items [Hash] String keys only: class, args (Array<Array>), at?, spread_interval?, batch_size?, jid?
    # @return [Array<String, nil>] jids in submission order; nil entries mark middleware-halted jobs.
    def push_bulk(items)
      args = items['args']
      validate_bulk_shape!(items, args)
      return [] if args.empty?

      base      = bulk_base(items)
      reject_bulk_collapse!(base)
      at_values = expand_at(items, args.size)
      batch_sz  = items['batch_size'] || (at_values ? SCHEDULED_BATCH_SIZE : DEFAULT_BATCH_SIZE)
      flush_bulk(args, at_values, base, batch_sz)
    end

    # Marks an IterableJob as cancelled. Returns the Unix epoch timestamp written.
    # Field name + epoch-second value mirror Sidekiq::IterableJob#cancel! exactly.
    # TTL = CANCELLATION_PERIOD so other workers observe the flag well after
    # the dashboard click that issued the cancel.
    def cancel!(jid)
      raise ArgumentError, 'jid must be a non-empty String' if jid.nil? || jid.to_s.empty?

      ts = ::Process.clock_gettime(::Process::CLOCK_REALTIME).to_i
      pool.with do |conn|
        conn.call('HSET', "it-#{jid}", 'cancelled', ts)
        conn.call('EXPIRE', "it-#{jid}", Wurk::IterableJob::CANCELLATION_PERIOD)
      end
      ts
    end

    # Flush batched payloads (each carrying a `bid`) to Redis in one pipeline.
    # Public entry point for Wurk::Batch's autoflush buffer — see #push_batched
    # for the per-job BATCH_PUSH semantics it reuses.
    def flush_batched(payloads)
      return if payloads.empty?

      tracked_push(payloads)
    rescue ConnectionPool::TimeoutError, RedisClient::ConnectionError => e
      release_rejected_enqueue_payloads(payloads, e)
      raise
    end

    def self.abandon_rejected_enqueue(payload)
      return unless payload.instance_variable_get(:@wurk_enqueue_rejected)

      locksmith, token = payload.instance_variable_get(:@wurk_enqueue_claim)
      locksmith&.abandon_enqueue(token)
    rescue RedisClient::Error, ConnectionPool::TimeoutError, Wurk::UniqueJobs::Script::LuaError => e
      Wurk.logger.warn("Could not release a rejected enqueue claim: #{e.class}")
    end

    class << self
      def push(item)        = new.push(item)
      def push_bulk(items)  = new.push_bulk(items)
      def enqueue(klass, *) = klass.perform_async(*)

      def enqueue_to(queue, klass, *)
        klass.set(queue: queue.to_s).perform_async(*)
      end

      def enqueue_to_in(queue, interval, klass, *)
        klass.set(queue: queue.to_s).perform_in(interval, *)
      end

      def enqueue_in(interval, klass, *)
        klass.perform_in(interval, *)
      end

      # Thread-local pool override. Re-entrant calls are rejected — Sidekiq
      # raises here too, because nested `via` would silently shadow. The
      # begin/ensure guards the slot so a raise on entry doesn't clear the
      # outer caller's pool.
      def via(pool)
        raise ArgumentError, 'pool is required' if pool.nil?
        raise 'Wurk::Client.via is not re-entrant' if Thread.current[:wurk_via_pool]

        Thread.current[:wurk_via_pool] = pool
        begin
          yield
        ensure
          Thread.current[:wurk_via_pool] = nil
        end
      end
    end

    private

    # #push and #push_bulk verify at different points and both match Sidekiq
    # exactly: push walks the payload the chain handed back (sidekiq
    # client.rb:101 — normalize → middleware → verify → raw_push), bulk walks it
    # inside the innermost block (sidekiq client.rb:165). Push used to do both,
    # and since `strict_args_mode` defaults to :raise the second full recursive
    # args walk was never skipped.
    #
    # Bulk keeps its walk inside the block on purpose: a client middleware that
    # halts the job there short-circuits the walk, and hoisting it out would
    # raise on args that middleware was about to drop.
    def prepare_with_enqueue_claims(&)
      return yield unless defined?(Wurk::UniqueJobs::Middleware::Client)
      return yield if @chain.respond_to?(:exists?) && !@chain.exists?(Wurk::UniqueJobs::Middleware::Client)

      collect_enqueue_claims(&)
    end

    def collect_enqueue_claims
      previous = Thread.current[PREPARING_ENQUEUE_KEY]
      claims = []
      Thread.current[PREPARING_ENQUEUE_KEY] = claims
      payloads = yield
      payloads
    ensure
      Thread.current[PREPARING_ENQUEUE_KEY] = previous
      transfer_enqueue_claims(claims, payloads)
    end

    def transfer_enqueue_claims(claims, payloads)
      return if claims.empty?

      accepted = Array(payloads).compact.to_h { |payload| [[payload['jid'], payload['lock_digest']], payload] }
      claims.each do |locksmith, token|
        payload = accepted[[locksmith.job_id, locksmith.key.digest]]
        if payload
          payload.instance_variable_set(:@wurk_enqueue_claim, [locksmith, token])
          payload.instance_variable_set(:@wurk_enqueue_rejected, true)
        else
          abandon_enqueue_claim(locksmith, token)
        end
      end
    end

    def abandon_enqueue_claim(locksmith, token)
      locksmith.abandon_enqueue(token)
    rescue RedisClient::Error, ConnectionPool::TimeoutError, Wurk::UniqueJobs::Script::LuaError => e
      Wurk.logger.warn("Could not release a rejected enqueue claim: #{e.class}")
    end

    def push_with_enqueue_claims(payloads)
      raw_push(payloads)
    rescue ConnectionPool::TimeoutError, RedisClient::ConnectionError => e
      release_rejected_enqueue_payloads(payloads, e)
      raise
    end

    def release_rejected_enqueue_payloads(payloads, error)
      return unless error.instance_variable_get(:@wurk_rejected_enqueue_payloads).equal?(payloads)

      payloads.each do |payload|
        next if payload.instance_variable_get(:@wurk_enqueue_buffered)

        Wurk::Client.abandon_rejected_enqueue(payload)
      end
    end

    def invoke_chain(normed)
      @chain.invoke(normed['class'], normed, normed['queue'], pool) { normed }
    end

    def invoke_chain_verified(normed)
      @chain.invoke(normed['class'], normed, normed['queue'], pool) do
        verify_json(normed)
        normed
      end
    end

    def validate_bulk_shape!(items, args)
      raise ArgumentError, "Bulk items must be a Hash with 'class' and 'args' keys: `#{items}`" unless items.is_a?(Hash)

      symbol_keys = items.keys.grep(Symbol)
      # Symbol keys raise here exactly like #push does (spec §31.1) and are
      # never stringified, so every read below can rely on String keys only.
      raise ArgumentError, "Bulk push keys must be Strings: `#{symbol_keys.inspect}`" unless symbol_keys.empty?
      raise ArgumentError, "Bulk arguments must be an Array of Arrays: `#{args.inspect}`" unless valid_bulk_args?(args)
      raise ArgumentError, "Job 'jid' is only allowed with a single-job bulk" if explicit_jid?(items) && args.size > 1
      raise ArgumentError, "Cannot pass both 'at' and 'spread_interval'" if conflicting_schedule?(items)
    end

    def conflicting_schedule?(items)
      items.key?('at') && items.key?('spread_interval')
    end

    def valid_bulk_args?(args)
      args.is_a?(Array) && args.all?(Array)
    end

    def explicit_jid?(items)
      items.key?('jid')
    end

    def bulk_base(items)
      base = items.dup
      %w[args at spread_interval batch_size].each { |k| base.delete(k) }
      base
    end

    # Up front, before the first slice is written — a policy discovered halfway
    # through would leave the slices already flushed in Redis. Two lookups and no
    # allocation on the untouched path.
    #
    # `class_defaults_for` is the same resolution #normalize_item does per item,
    # so this sees a policy in exactly the cases the middleware would: a bulk
    # pushed by class *name* never merges class options at all, and so never
    # carries one. Spelled out in {Wurk::Collapse.reject_bulk!}.
    def reject_bulk_collapse!(base)
      key = Wurk::Collapse::OPTION
      Wurk::Collapse.reject_bulk!(base['class'], base[key] || class_defaults_for(base['class'])[key])
    end

    def flush_bulk(args, at_values, base, batch_size)
      jids = []
      args.each_slice(batch_size).with_index do |slice, slice_index|
        offset  = slice_index * batch_size
        ats     = at_values && at_values[offset, slice.size]
        payloads = prepare_with_enqueue_claims { build_bulk_payloads(slice, base, ats) }
        enqueue_bulk_payloads(payloads.compact)
        jids.concat(payloads.map { |p| p && p['jid'] })
      end
      jids
    end

    def enqueue_bulk_payloads(payloads)
      return if payloads.empty?

      buffered = push_with_enqueue_claims(payloads)
      emit_enqueued(payloads, buffered)
    end

    # Only `args` and `jid` differ between the jobs of a slice, so normalizing
    # runs once and each job is a merge over the result. A per-job `at` keeps
    # the full walk: the expiry and deadline stamps are measured from it.
    def build_bulk_payloads(slice, base, ats)
      if ats
        return slice.each_with_index.map do |job_args, idx|
          invoke_chain_verified(normalize_item(base.merge('args' => job_args, 'at' => ats[idx])))
        end
      end

      template = normalize_item(base.merge('args' => NO_ARGS))
      explicit_jid = base['jid']
      slice.map do |job_args|
        invoke_chain_verified(template.merge('args' => job_args, 'jid' => explicit_jid || SecureRandom.hex(12)))
      end
    end

    def expand_at(items, count)
      return expand_spread(items, count) unless items.key?('at')

      at = items['at']
      case at
      when Array
        raise ArgumentError, "'at' array size must match args" unless at.size == count
        raise ArgumentError, "'at' array must contain only Numeric values" unless at.all?(Numeric)

        at
      when Numeric
        Array.new(count, at)
      else
        raise ArgumentError, "'at' must be Numeric or Array<Numeric>"
      end
    end

    def expand_spread(items, count)
      return nil unless items.key?('spread_interval')

      spread = items['spread_interval']
      raise ArgumentError, "'spread_interval' must be positive Numeric" unless spread.is_a?(Numeric) && spread.positive?

      window = [spread.to_f, SPREAD_INTERVAL_FLOOR].max
      now    = ::Process.clock_gettime(::Process::CLOCK_REALTIME)
      Array.new(count) { now + (rand * window) }
    end

    # Inside a `Batch#jobs` block immediate batched pushes are accumulated in
    # the buffer rather than written; it flushes every N jobs (when autoflush
    # is an Integer) and Batch#jobs drains the remainder at block exit.
    # Scheduled (`at`) or non-batched payloads bypass the buffer.
    #
    # Adds happen one payload at a time so an `autoflush = N` actually bounds
    # the pipeline size — a bulk push of 100 with N=2 must flush 2/2/... not
    # 100 in one shot.
    #
    # Returns the payloads it did NOT get to Redis: always nil here, since a
    # plain Client either writes them all or raises. {Client::Buffered}
    # overrides the contract — the payloads it diverted into the outage buffer
    # come back so #push can keep them out of the enqueued metric.
    def raw_push(payloads)
      # Test modes short-circuit the Redis write (and the batch buffer): :fake
      # collects payloads in-memory, :inline runs them now. Client middleware
      # has already run by this point, matching Sidekiq.
      if ::Wurk::Testing.enabled?
        ::Wurk::Testing.dispatch_push(payloads)
        return nil
      end

      buffer = Thread.current[Wurk::Batch::BUFFER_KEY]
      return buffer_add(buffer, payloads) if buffer && payloads.all? { |p| p['bid'] && !p['at'] }

      # Claim-tracked pipelines are single-send, and the pool retries only while
      # it can establish that the block has not already written. If a reply
      # is lost, claim cleanup must treat that group as possibly delivered.
      tracked_push(payloads)
      nil
    end

    # The write itself, moving WRITE_STATE_KEY along for a caller watching it.
    def tracked_push(payloads)
      state = Thread.current[WRITE_STATE_KEY]
      Thread.current[WRITE_STATE_KEY] = :attempted if state == :clean
      checkout_and_push(payloads)
      Thread.current[WRITE_STATE_KEY] = :applied if state
    end

    def checkout_and_push(payloads)
      tagged = take_rejected_enqueue_payloads(payloads)
      entered = false
      pool.with do |conn|
        entered = true
        tagged ? dispatch_enqueue(conn, payloads, tagged) : atomic_push(conn, payloads)
      end
    rescue ConnectionPool::TimeoutError => e
      flag_rejected_enqueue_payloads(e, payloads, tagged) if tagged && !entered
      raise
    end

    def take_rejected_enqueue_payloads(payloads)
      tagged = nil
      payloads.each do |payload|
        next unless payload.instance_variable_get(:@wurk_enqueue_rejected)

        payload.instance_variable_set(:@wurk_enqueue_rejected, false)
        (tagged ||= []) << payload
      end
      tagged
    end

    def flag_rejected_enqueue_payloads(error, payloads, tagged)
      tagged.each { |payload| payload.instance_variable_set(:@wurk_enqueue_rejected, true) }
      error.instance_variable_set(:@wurk_rejected_enqueue_payloads, payloads)
    end

    def dispatch_enqueue(conn, payloads, tagged)
      previous = Thread.current[ENQUEUE_GROUPS_KEY]
      groups = initial_enqueue_groups(payloads)
      Thread.current[ENQUEUE_GROUPS_KEY] = groups
      initial_round_trips = conn.round_trips if tagged.any? && conn.respond_to?(:round_trips)
      atomic_push(conn, payloads)
    rescue RedisClient::ConnectionError => e
      flag_rejected_enqueue_payloads(
        e, payloads, rejected_enqueue_groups(groups, connection_refused_before_progress?(e, conn, initial_round_trips))
      )
      raise
    ensure
      Thread.current[ENQUEUE_GROUPS_KEY] = previous
    end

    def initial_enqueue_groups(payloads)
      payloads.each_with_object({}.compare_by_identity) { |payload, groups| groups[payload] = :unstarted }
    end

    def connection_refused_before_progress?(error, conn, initial_round_trips)
      error.is_a?(RedisClient::CannotConnectError) && initial_round_trips && conn.round_trips == initial_round_trips
    end

    def rejected_enqueue_groups(groups, all_rejected)
      tracked = groups.value?(:attempted) || groups.value?(:rejected)
      groups.filter_map do |payload, status|
        payload if status == :rejected || (status == :unstarted && (tracked || all_rejected))
      end
    end

    def enqueue_group(conn, payloads)
      groups = Thread.current[ENQUEUE_GROUPS_KEY]
      return yield unless groups

      members = attempted_enqueue_group(groups, payloads)
      initial_round_trips = conn.round_trips if members.any? && conn.respond_to?(:round_trips)
      yield
    rescue RedisClient::CannotConnectError
      if initial_round_trips && conn.round_trips == initial_round_trips
        members.each { |payload| groups[payload] = :rejected }
      end
      raise
    end

    def attempted_enqueue_group(groups, payloads)
      payloads.select { |payload| groups.key?(payload) }.each do |payload|
        groups[payload] = :attempted
        payload.instance_variable_set(:@wurk_enqueue_rejected, false)
      end
    end

    # Batch#jobs path: accumulate each non-scheduled batched payload into
    # the active buffer, flushing every N adds (when `buffer.ready?`).
    def buffer_add(buffer, payloads)
      payloads.each do |payload|
        buffer.add([payload])
        flush_batched(buffer.drain) if buffer.ready?
      end
      nil
    end

    def atomic_push(conn, payloads)
      if payloads.first['at']
        push_scheduled_split(conn, payloads)
      else
        push_immediate(conn, payloads)
      end
    end

    # Scheduled payloads split like push_immediate: a `bid`-carrying job (a
    # `perform_in` inside `batch.jobs`) must register into its batch at creation
    # via BATCH_SCHEDULE so `total`/`pending` move now — a bare ZADD would leave
    # the batch counters at zero and the empty-marker check would misfire. Plain
    # scheduled jobs take the bare ZADD. Separate pipelines for the same
    # NOSCRIPT-replay reason as push_immediate: a Lua NOSCRIPT surfaces only at
    # pipeline finalize, so a unified retry would replay the plain ZADD and
    # duplicate the scheduled entry.
    def push_scheduled_split(conn, payloads)
      batched, plain = payloads.partition { |j| j['bid'] }
      unless plain.empty?
        enqueue_group(conn, plain) { conn.pipelined { |pipe| push_scheduled(pipe, plain) } }
        mark_delivered(plain)
      end
      push_batched_scheduled_pipelined(conn, batched) unless batched.empty?
    end

    def enqueue_command(connection, *)
      return connection.call_once(*) if enqueue_single_send?(connection)

      connection.call(*)
    end

    def enqueue_single_send?(connection)
      Thread.current[ENQUEUE_GROUPS_KEY] && connection.respond_to?(:call_once)
    end

    def push_scheduled(conn, payloads)
      args = payloads.flat_map do |hash|
        [hash['at'].to_s, JobUtil.scheduled_member(hash)]
      end
      enqueue_command(conn, 'ZADD', 'schedule', *args)
    end

    # Plain SADD/LPUSH and Lua BATCH_PUSH must live in separate pipelines.
    # A `NOSCRIPT` from EVALSHA surfaces only at pipeline finalize — never
    # to `eval_cached`'s inline rescue — so an outer retry of a unified
    # pipeline would replay the already-applied plain commands and
    # duplicate non-batched enqueues. Splitting the phases means a Lua
    # script reload only replays the batched pipeline.
    def push_immediate(conn, payloads)
      now = now_in_millis
      batched, plain = payloads.partition { |j| j['bid'] }
      push_plain(conn, plain, now) unless plain.empty?
      push_batched_pipelined(conn, batched, now) unless batched.empty?
    end

    # One pipeline per BATCH_PIPELINE_SLICE payloads, each marked delivered the
    # moment its reply is in — same contract as push_plain_group, and for the
    # same reason: a slice that Redis already accepted must stay out of the
    # reliable_push ledger, or a later slice's failure would report it as
    # undelivered.
    def push_batched_pipelined(conn, batched, now)
      batched.each_slice(BATCH_PIPELINE_SLICE) do |slice|
        enqueue_group(conn, slice) do
          eval_batched_slice(conn) { |pipe, eval_method| push_batched(pipe, slice, now, eval_method: eval_method) }
        end
        mark_delivered(slice)
      end
    end

    # Same slicing and NOSCRIPT recovery as push_batched_pipelined, for the
    # scheduled batched path (BATCH_SCHEDULE instead of BATCH_PUSH).
    def push_batched_scheduled_pipelined(conn, batched)
      batched.each_slice(BATCH_PIPELINE_SLICE) do |slice|
        enqueue_group(conn, slice) do
          eval_batched_slice(conn) { |pipe, eval_method| push_batched_scheduled(pipe, slice, eval_method: eval_method) }
        end
        mark_delivered(slice)
      end
    end

    # Outside of test boots and `SCRIPT FLUSH` the rescue branch is dead
    # code; the swarm child's post-fork cache check (Loader.load_missing)
    # keeps the script cache hot for the life of the connection. The retry uses EVAL (source-embedded)
    # instead of EVALSHA so a freshly-loaded script can't race the retry and
    # NOSCRIPT a second time under heavy CI load (WorkerTest 3.4/7.2 flake).
    # `script_load_all` still primes the cache so the *next* pipeline returns
    # to the EVALSHA fast path.
    #
    # Replaying the slice is safe precisely because every command in it is the
    # same script: a flushed cache NOSCRIPTs all of them and applies none.
    # Recovery is per slice, so the slices already acknowledged above are never
    # re-sent. Mirrors Fetcher::Reliable#requeue_pipelined.
    def eval_batched_slice(conn)
      conn.pipelined { |pipe| yield(pipe, enqueue_single_send?(pipe) ? :eval_once : :eval_cached) }
    rescue RedisClient::CommandError => e
      raise unless e.message.to_s.start_with?('NOSCRIPT')

      Wurk::Lua::Loader.script_load_all(conn)
      conn.pipelined { |pipe| yield(pipe, enqueue_single_send?(pipe) ? :eval_once_with_source : :eval_with_source) }
    end

    # One pipeline per queue, marked delivered the moment its reply is in.
    # A push can die between groups — or land its whole plain phase and then
    # lose the connection in the batched phase above — and whatever Redis
    # already accepted must stay out of the reliable_push buffer; replaying it
    # would enqueue a second copy of a job that ran fine.
    #
    # The group in flight when the socket drops is ambiguous. Reliable push
    # can still replay ordinary jobs under its at-least-once contract. It
    # preserves native uniqueness claims and declines to replay their jobs.
    #
    # Cost is a round trip per distinct queue. The single-queue push — every
    # `perform_async`, every same-class `push_bulk` — still writes exactly the
    # one SADD + LPUSH pipeline it did before.
    #
    # `uniform_queue` short-circuits the common case (one job, or many jobs
    # all destined for the same queue) without paying for the `group_by`
    # Hash + per-group Array allocations; only a genuinely mixed-queue batch
    # falls through to grouping.
    def push_plain(conn, payloads, now)
      queue = uniform_queue(payloads)
      return push_plain_group(conn, queue, payloads, now) if queue

      payloads.group_by { |j| j['queue'] }.each { |q, jobs| push_plain_group(conn, q, jobs, now) }
    end

    def uniform_queue(payloads)
      first = payloads[0]['queue']
      return first if payloads.size == 1

      first if payloads.all? { |j| j['queue'] == first }
    end

    def push_plain_group(conn, queue, jobs, now)
      serialized = jobs.map do |j|
        j['enqueued_at'] = now
        Wurk.dump_json(j)
      end
      enqueue_group(conn, jobs) do
        conn.pipelined do |pipe|
          enqueue_command(pipe, 'SADD', 'queues', queue)
          pipe.call('LPUSH', "queue:#{queue}", *serialized)
          track_enqueued(pipe, jobs, now)
        end
      end
      mark_delivered(jobs)
    rescue RedisClient::CommandError => e
      mark_delivered(jobs) if lpush_applied?(e)
      raise
    end

    # A pipeline raises its first error reply only after reading every reply,
    # so a refused SADD or status row can sit next to an LPUSH that landed. The
    # jobs are in Redis then, and must stay out of a reliable_push replay. The
    # errors chain through `next_error` (redis-client >= 0.23); without it a
    # refused SADD hides LPUSH's outcome, so that case counts as not landed, as
    # does an error that names no command at all.
    def lpush_applied?(error)
      chained = error.respond_to?(:next_error)
      until error.nil?
        verb = Array(error.command).first.to_s.upcase
        return false if verb.empty? || verb == 'LPUSH' || (verb == 'SADD' && !chained)

        error = chained ? error.next_error : nil
      end
      true
    end

    # Ride the pipeline that is already open for the queue write, so a tracked
    # push costs the same round trip an untracked one does. An app that never
    # opts in pays one Hash lookup per payload here and appends nothing: the
    # plain push stays exactly the two commands (SADD + LPUSH) it has always
    # been, which is what `rake bench:command_count_tracked_off` asserts.
    #
    # The TTL is resolved once per group, and only when something is actually
    # tracked — an untracked push never reads the config at all.
    def track_enqueued(pipe, jobs, now)
      ttl = nil
      jobs.each do |job|
        next unless job['track']

        ttl ||= Wurk::Status.default_ttl(@config)
        Wurk::Status.enqueued(pipe, job, now, ttl: ttl)
      end
    end

    # Batched jobs route through BATCH_PUSH: increments b-<bid> total+pending,
    # SADDs jid into the live set, registers the queue, LPUSHes the payload —
    # all atomically. The Lua binds per-job KEYS, so grouping N jobs into one
    # EVALSHA isn't available; they ride one pipeline instead (the `conn` here
    # is always the pipeline #push_batched_pipelined opened), so the cost is
    # N commands and one round trip, not N round trips. `eval_method` is the
    # Wurk::Lua::Loader entry point (`:eval_cached` for the hot EVALSHA path,
    # `:eval_with_source` for the EVAL-source retry) — neither reads the reply,
    # which is what makes the pipelined form legal: `eval_cached`'s inline
    # NOSCRIPT rescue can't fire against a buffered call, so recovery is the
    # caller's finalize-time rescue.
    def push_batched(conn, payloads, now, eval_method: :eval_cached)
      payloads.each do |j|
        j['enqueued_at'] = now
        Wurk::Lua::Loader.public_send(
          eval_method,
          conn,
          :batch_push,
          keys: ["b-#{j['bid']}", "b-#{j['bid']}-jids", "queue:#{j['queue']}", 'queues',
                 "b-#{j['bid']}-died", 'dead-batches'],
          argv: [j['queue'], j['jid'], Wurk.dump_json(j), j['bid'], Wurk::Batch::DEFAULT_EXPIRY_SECONDS]
        )
      end
      # Same pipeline, so a batched tracked push keeps its one round trip too.
      # This slice is the one that gets replayed on NOSCRIPT (see
      # #eval_batched_slice); HSET + EXPIRE are idempotent, so a replay writes
      # the same row twice rather than double-counting anything.
      track_enqueued(conn, payloads, now)
    end

    # Scheduled batched jobs route through BATCH_SCHEDULE: the SADD-guarded
    # total/pending increment registers the job in its batch at creation, and
    # the ZADD defers it onto `schedule`. Payload is stripped of `at`/
    # `enqueued_at` exactly like push_scheduled — `enqueued_at` is stamped fresh
    # at promotion, never while the job sits scheduled (spec §7.1). Per-job
    # KEYS again, so one EVALSHA per job — pipelined by
    # #push_batched_scheduled_pipelined into one round trip per slice.
    def push_batched_scheduled(conn, payloads, eval_method: :eval_cached)
      payloads.each do |j|
        Wurk::Lua::Loader.public_send(
          eval_method,
          conn,
          :batch_schedule,
          keys: ['schedule', "b-#{j['bid']}", "b-#{j['bid']}-jids"],
          argv: [j['at'].to_s, Wurk.dump_json(j.except('enqueued_at', 'at')), j['jid'],
                 Wurk::Batch::DEFAULT_EXPIRY_SECONDS]
        )
      end
    end

    def pool
      @redis_pool || Thread.current[:wurk_via_pool] || @config.redis_pool
    end

    # Record a write Redis has acknowledged, for {Client::Buffered} to subtract
    # from what it re-buffers: one push spans several pipelines (plain vs
    # batched, immediate vs scheduled), and the ledger is what keeps a group
    # that already landed out of the buffer when a later group fails. It
    # accumulates across pool attempts and is never pruned — #raw_push claims no
    # apply-safety, and RedisPool refuses to replay such a block once one of its
    # round trips has completed, so the only replay left starts from an empty
    # ledger.
    def mark_delivered(payloads)
      Thread.current[DELIVERED_KEY]&.concat(payloads)
      Thread.current[WRITE_STATE_KEY] &&= :applied
    end

    # Best-effort `sidekiq.jobs.enqueued` counter — one increment per payload
    # that actually made it past middleware AND Redis. Tags follow the same
    # `worker:`/`queue:` shape as Wurk::Metrics::Statsd so dashboards built
    # for the server-side emissions work unchanged.
    #
    # `buffered` is what reliable_push swallowed into its outage buffer (see
    # #raw_push). Those payloads are not enqueued: the ring buffer may still
    # evict them, and the drain that does land one counts it then — so booking
    # them here would inflate the counter on an outage and double-count every
    # payload that later replays.
    #
    # Resolve the client once for the whole batch and bail before touching a
    # payload: unconfigured is the common case, and the tags below cost two
    # Strings and an Array per job for `increment` to immediately drop.
    def emit_enqueued(payloads, buffered = nil)
      return if Wurk::Metrics::Statsd.safe_client.nil?

      payloads = reject_by_identity(payloads, buffered) if buffered && !buffered.empty?
      payloads.each do |p|
        Wurk::Metrics::Statsd.increment(
          'jobs.enqueued',
          tags: ["worker:#{p['class']}", "queue:#{p['queue']}"]
        )
      end
    end

    # Set difference by object identity — `==` would fold two jobs carrying the
    # same fields into one. Both sides are always the very Hash objects this
    # push built, so identity is both exact and cheaper than hashing them.
    def reject_by_identity(payloads, excluded)
      seen = {}.compare_by_identity
      excluded.each { |p| seen[p] = true }
      payloads.reject { |p| seen.key?(p) }
    end
  end
end
