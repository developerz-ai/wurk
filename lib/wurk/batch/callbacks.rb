# frozen_string_literal: true

require 'json'
require_relative '../lua'
require_relative 'callback_recovery/planner'

module Wurk
  class Batch
    # Raised by `Callbacks.enqueue_callbacks` once every callback for the event
    # has been attempted and at least one could not be enqueued, so the caller
    # leaves the event's dedup marker unwritten and the next fire retries it.
    #
    # `errors` holds what refused each of them. `store_not_serving?` is true when a
    # store that was not serving caused one, which is what `Callbacks.retrying`
    # waits out.
    class CallbackEnqueueError < StandardError
      attr_reader :errors

      def initialize(message = nil, errors: [])
        super(message)
        @errors = errors
      end

      def store_not_serving? = errors.any? { |error| Callbacks.store_not_serving?(error) }
    end

    # The callbacks one re-drive (Callbacks.retrying) has already enqueued, so
    # a retry after a partial enqueue does not push the ones that landed again.
    # Thread-local and scoped to the outermost re-drive.
    module PushedCallbacks
      KEY = :wurk_batch_callbacks_pushed

      module_function

      def tracking
        owner = Thread.current[KEY].nil?
        Thread.current[KEY] ||= Set.new
        yield
      ensure
        Thread.current[KEY] = nil if owner
      end

      # Yields each item this re-drive has not landed yet; the block returns
      # the push's error or nil. Returns the errors.
      def push_each(bid, event, items)
        pushed = Thread.current[KEY]
        items.each_with_index.filter_map do |item, index|
          key = [bid, event, index]
          next if pushed&.include?(key)

          error = yield item
          pushed << key if pushed && error.nil?
          error
        end
      end
    end

    # Fires batch callbacks (`:success`, `:complete`, `:death`) by enqueuing
    # them as ordinary jobs on the batch's `callback_queue`.
    #
    # Callback wrapper job: Wurk::Batch::CallbackJob — given a target spec
    # ("Klass" or "Klass#method") and options hash, it instantiates and
    # invokes on_<event> (or the named method) with the Status snapshot.
    #
    # A child batch's `:complete` and `:success` callback jobs are enqueued
    # *into its parent batch* (their payload carries the parent's `bid`), so
    # they are live jids of the parent: the parent cannot drain until they
    # have run. That is what makes the spec §2.9 step workflow work —
    # `step1_done` reopens the parent and adds `step2` before the parent can
    # fire. A callback job that fails counts against the parent like any of
    # its jobs (a death suppresses the parent's `:success`). `:death`
    # callbacks stay outside: they fire while the child is still running, and
    # a notification must not hold or poison the parent.
    module Callbacks
      module_function

      # In-process re-drive for the fire and ack paths. Nothing else re-drives
      # a fire once the job that drained the batch has acked, so a transient
      # Redis error there would otherwise strand the callbacks for good.
      REDRIVE_ATTEMPTS = 3
      REDRIVE_BACKOFF = 0.05

      # How long a worker-side ack or fire waits out a store that is not
      # serving, in seconds. The quick re-drive above covers a blip; a Redis
      # restart does not fit in it — a server loading its dataset answers
      # LOADING at once, so all three attempts fail inside 150ms. Giving up
      # there is the one exit that loses callbacks: the job returns, is ACKed
      # off its private list, and nothing fires the drained batch again. Waiting
      # is safe on every other exit — a process killed or shut down mid-wait
      # leaves the job in its private list, and the reclaimed re-run re-drives
      # the fire — and costs nothing, since the thread could not fetch or ACK
      # without the store either. Bounded so a store that never comes back
      # is still reported rather than parking the thread for good.
      STORE_OUTAGE_BUDGET = 300
      STORE_OUTAGE_BACKOFF = 1.0

      # A command the server refused because it is not serving yet, as opposed
      # to one it refused on its merits. Out-of-memory is deliberately absent:
      # nothing bounds how long it lasts.
      STORE_NOT_SERVING = /\A(?:LOADING|BUSY|CLUSTERDOWN|MASTERDOWN|READONLY|TRYAGAIN)\b/

      # Runs on the post-state of a batch script that moved a member out of the
      # live jids or pending-children set (see the gate note heading
      # lua/batch_ack_success.lua). Fires `:complete` once both sets are empty, and
      # `:success` when pending is also 0 and nothing in the subtree is dead;
      # then hands the drain to the parent.
      #
      # Spec §2.4: child `:complete`/`:success` fire before the parent's, so a
      # parent whose own jobs are done while a child batch is still running
      # waits here (kids > 0); the child's `propagate_to_parent` re-enters with
      # the parent's fresh state when it finishes.
      def maybe_fire(bid, pending:, live:, kids:)
        return unless live.zero? && kids.zero?

        planner, complete_marker = CallbackRecovery::Planner.drain_state(bid)
        return CallbackRecovery::Planner.new(pool: Wurk.redis_pool).call(bid) if planner == 'v1'

        fire_complete(bid, marked: complete_marker.to_i == 1)
        succeeded = pending.zero? && !subtree_dead?(bid)
        fire_success(bid) if succeeded
        propagate_to_parent(bid)
        # Last: the hash this lets expire names the parent, and telling the parent may
        # have to wait out a store that is down.
        apply_linger(bid) if succeeded
      end

      # Yields the attempt number (0-based) and retries a StandardError up to
      # REDRIVE_ATTEMPTS times in total, re-raising the last one. Every block
      # handed to it is idempotent: the ack scripts are SREM/SADD-guarded and
      # the fires are marker-guarded.
      #
      # With an `outage_budget`, failures caused by a store that is not serving
      # are retried until that many seconds have passed, and do not count
      # against REDRIVE_ATTEMPTS (see STORE_OUTAGE_BUDGET).
      #
      # A retry after a partial enqueue pushes only the callbacks that failed
      # (PushedCallbacks).
      def retrying(attempts: REDRIVE_ATTEMPTS, outage_budget: 0)
        attempt = 0
        counted = 0
        deadline = monotonic + outage_budget
        PushedCallbacks.tracking do
          yield attempt
        rescue StandardError => e
          attempt += 1
          outage = outage_budget.positive? && store_not_serving?(e)
          counted += 1 unless outage
          raise if outage ? monotonic >= deadline : counted >= attempts

          sleep(outage ? [REDRIVE_BACKOFF * attempt, STORE_OUTAGE_BACKOFF].min : REDRIVE_BACKOFF * counted)
          retry
        end
      end

      def store_not_serving?(error)
        case error
        when CallbackEnqueueError then error.store_not_serving?
        when ::RedisClient::ConnectionError, ::ConnectionPool::TimeoutError then true
        when ::RedisClient::CommandError then STORE_NOT_SERVING.match?(error.message.to_s)
        else false
        end
      end

      def monotonic = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)

      # Fired from Wurk::Batch::DeathHandler whenever a death makes the died
      # set go non-empty: the first death, or the first re-death after every
      # dead jid was manually retried back into the live set (#212 — that
      # retry's BATCH_PUSH cleared the death mark). The mark — durable `death`
      # flag, `death_at`, `dead-batches` membership — is (re-)applied before
      # the dedup guard so it is restored on re-death; the callback enqueue
      # and parent cascade stay behind the guard so `:death` is enqueued at
      # most once per batch.
      #
      # That claim-before-enqueue ordering is kept deliberately, against the
      # enqueue-before-mark rule `fire_complete` explains: everything that
      # makes the batch *look* dead is already persisted above the guard, so a
      # crash in the window costs the notification while `Status`, the
      # dashboard and `subtree_dead?` all still see a dead batch. `:complete`
      # and `:success` have no such fallback — the callback is their whole
      # signal — and this claim additionally gates `cascade_death`, which
      # would otherwise re-walk the ancestor chain on every re-invocation. An
      # enqueue that *raises* is different from a crash: the claim is handed
      # back so the caller's re-drive fires `:death` again.
      def fire_death(bid)
        record_event(bid, 'death_at')
        index_dead(bid)
        return unless dedup_set(bid, 'death')

        begin
          enqueue_callbacks(bid, 'death')
        rescue CallbackEnqueueError
          Wurk.redis { |conn| conn.call('DEL', "b-#{bid}-death") }
          raise
        end
        cascade_death(bid)
      end

      # Index the batch as dead and bound the set in the same round trip. The
      # score stays `Time.now.to_f` (wire format, spec §2.8); `Batch.trim_index`
      # reads it as the epoch seconds it is. See there for why the set needs a
      # trim at all — only `Status#delete` and the death-recovery ZREM ever
      # remove a member, and neither runs for a batch left to expire.
      def index_dead(bid)
        Wurk.redis do |conn|
          conn.pipelined do |pipe|
            pipe.call('ZADD', 'dead-batches', Time.now.to_f.to_s, bid)
            Batch.trim_index(pipe, 'dead-batches')
          end
        end
      end

      # A child's death means the parent — and every ancestor — can never
      # fully succeed, so `:death` propagates up the parent chain. The
      # recursion bottoms out at the root (empty parent_bid); fire_death's own
      # dedup_set guard makes each ancestor's `:death` fire exactly once even
      # under racing children.
      def cascade_death(bid)
        parent_bid = parent_bid_for(bid)
        return if parent_bid.nil? || parent_bid.empty?

        fire_death(parent_bid)
      end

      # `:complete` and `:success` mark their dedup key *after* the enqueue,
      # never before (F16): a claim-then-enqueue ordering turns a crash in
      # between into callbacks nobody ever enqueues. Enqueuing first makes the
      # durable side effect happen before the marker that suppresses it, and an
      # enqueue that raised leaves the marker unwritten so the re-drive (the
      # caller's `retrying`, or a reclaimed re-run of the draining job) fires
      # the event again.
      #
      # The accepted direction is a duplicate over a lost callback: callback
      # jobs retry like any other job and must already be idempotent (spec
      # §2.4, §12 "Callback retries"), so firing one twice is a cost the app
      # is required to absorb, while losing one silently strands the batch.
      # Concurrent duplicates are confined to re-drives: the fire gate admits
      # exactly one caller per drain transition.
      #
      # `record_event` stays ahead of the enqueue: the callback job reads a
      # Status snapshot and must see `complete_at`/`success_at` already set.
      def fire_complete(bid, marked: dedup_marked?(bid, 'complete'))
        return if marked

        record_event(bid, 'complete_at')
        enqueue_callbacks(bid, 'complete')
        dedup_set(bid, 'complete')
      end

      # Same enqueue-then-mark ordering as fire_complete.
      def fire_success(bid)
        return if dedup_marked?(bid, 'success')

        record_event(bid, 'success_at')
        emit_duration_metric(bid)
        enqueue_callbacks(bid, 'success')
        dedup_set(bid, 'success')
      end

      # Pro statsd metric (spec §9.3): wall-clock seconds from batch creation to
      # full success. `created_at` shares the CLOCK_REALTIME epoch we record it
      # with. No-op without a dogstatsd client.
      #
      # Strictly best-effort: a raise here would abort `fire_success` ahead of
      # the enqueue for the sake of a metric. Swallow and log instead.
      def emit_duration_metric(bid)
        created = Wurk.redis { |conn| conn.call('HGET', "b-#{bid}", 'created_at') }
        return if created.nil? || created.to_s.empty?

        seconds = ::Process.clock_gettime(::Process::CLOCK_REALTIME) - created.to_f
        Wurk::Metrics::Statsd.distribution('batch.duration_dist', seconds)
      rescue StandardError => e
        Wurk.logger.warn("batch #{bid}: duration metric emit failed: #{e.class}: #{e.message}")
        nil
      end

      # Post-success retention: a succeeded batch no longer coordinates any
      # jobs, so its keys expire after the per-batch `linger` override (else
      # 24h) instead of the 30d pending TTL. Mirrors Sidekiq Pro §2.8.
      #
      # After `fire_success`: it shortens `b-<bid>-success` too, which only holds
      # once the marker exists (`dedup_set`'s 30d `EX` would otherwise create it
      # outside the window).
      def apply_linger(bid)
        linger  = Wurk.redis { |conn| conn.call('HGET', "b-#{bid}", 'linger') }.to_s
        seconds = linger.empty? ? Batch::POST_SUCCESS_EXPIRY_SECONDS : [linger.to_i, Batch::MIN_LINGER_SECONDS].max
        expire  = Batch.keys_for(bid).map { |key| ['EXPIRE', key, seconds] }
        Wurk.redis { |conn| conn.pipelined { |pipe| expire.each { |command| pipe.call(*command) } } }
      end

      # True once `b-<bid>-<event>` exists, i.e. an enqueue pass for `event`
      # has completed. The read-side half of the enqueue-then-mark ordering in
      # `fire_complete`/`fire_success`.
      def dedup_marked?(bid, event)
        Wurk.redis { |conn| conn.call('EXISTS', "b-#{bid}-#{event}") }.to_i == 1
      end

      # Writes `b-<bid>-<event>`, the marker that `event`'s callbacks have been
      # enqueued. Returns true when this call created it, false when it was
      # already there.
      #
      # Two usages, deliberately different: `fire_death` calls it *before* its
      # enqueue and treats the return as a claim (at most once); `fire_complete`
      # and `fire_success` call it *after* theirs and ignore the return, gating
      # on `dedup_marked?` instead. SET NX keeps both safe under racing acks.
      def dedup_set(bid, event)
        Wurk.redis do |conn|
          ok = conn.call('SET', "b-#{bid}-#{event}", '1', 'NX', 'EX', Batch::CALLBACK_NOTIFY_TTL)
          ok == 'OK'
        end
      end

      # The HSET resurrects the hash when a callback fires for a batch whose keys
      # already expired, so the write is followed by an NX stamp — without it the
      # resurrected hash would have no clock at all. NX leaves a live batch's
      # expiry, and the shorter post-success `linger` window, untouched.
      def record_event(bid, field)
        now = ::Process.clock_gettime(::Process::CLOCK_REALTIME)
        Wurk.redis do |conn|
          conn.pipelined do |pipe|
            pipe.call('HSET', "b-#{bid}", field, now.to_s, field.delete_suffix('_at'), '1')
            pipe.call('EXPIRE', "b-#{bid}", Batch::DEFAULT_EXPIRY_SECONDS, 'NX')
          end
        end
      end

      # True once `:death` has fired for this batch — from one of its own
      # jobs dying or from a descendant's death cascading up. Suppresses
      # `:success`, which must never fire after any death in the subtree.
      #
      # Reads the durable `death` field on `b-<bid>` (written by `record_event`),
      # not the `b-<bid>-death` dedup key — the dedup key has its own 30d TTL
      # and can expire while an ancestor batch is still open, after which a
      # late `maybe_fire` would wrongly emit `:success`.
      def death_fired?(bid)
        Wurk.redis { |conn| conn.call('HGET', "b-#{bid}", 'death') } == '1'
      end

      # A batch's subtree is still dead while it carries the durable death
      # mark OR any direct child does — deaths cascade up the parent chain,
      # so a dead descendant keeps every ancestor's child marked. This gates
      # `:success`, which must never fire while a job in the subtree is
      # terminally dead (spec §2.4). The child check matters for the brief
      # window where a batch with both its own dead job and a dead child has
      # its OWN dead job retried to success: BATCH_PUSH (#212) clears that
      # batch's own mark when its died set drains, but the child subtree is
      # still dead, so `death_fired?` alone would wrongly let `:success` fire.
      def subtree_dead?(bid)
        death_fired?(bid) || any_child_dead?(bid)
      end

      # Recovery counterpart to cascade_death (#226). When a descendant's
      # last dead job is manually retried back to success, the descendant
      # clears its OWN death mark (#212, in BATCH_PUSH) — but every ancestor
      # was marked by the death *cascade*, not by a jid in its own died set,
      # so nothing there ever clears them. Re-evaluated when a child that was
      # dead drains (lift_death_from_parent) or is deleted (Status#delete):
      # drop the durable death mark and `dead-batches` membership once the
      # batch's own died set is empty AND no child still carries a death mark. The `b-<bid>-death` notify dedup
      # key is deliberately left intact, so a later re-death re-marks the batch
      # (fire_death restores the flag before its own dedup guard) without ever
      # re-enqueuing `:death`.
      def clear_death_on_recovery(bid)
        return unless death_fired?(bid)
        return if any_child_dead?(bid)

        Wurk.redis do |conn|
          Wurk::Lua::Loader.eval_cached(conn, :batch_clear_death,
                                        keys: ["b-#{bid}", "b-#{bid}-died", 'dead-batches'], argv: [bid])
        end
      end

      # Only the drain of a child that died and came back can have lifted the
      # last death: BATCH_PUSH cleared its `death` and left its `death_at`. Any
      # other child skips the read of every sibling's flag, which one dead child
      # among K would otherwise cost K times over.
      def lift_death_from_parent(bid, parent_bid)
        death, death_at = Wurk.redis { |conn| conn.call('HMGET', "b-#{bid}", 'death', 'death_at') }
        clear_death_on_recovery(parent_bid) if death_at && death != '1'
      end

      # Two round trips however many kids: the death flags are read in one
      # pipeline rather than one HGET per kid.
      def any_child_dead?(bid)
        Wurk.redis do |conn|
          kids = conn.call('SMEMBERS', "b-#{bid}-kids")
          next false if kids.empty?

          flags = conn.pipelined { |pipe| kids.each { |kid| pipe.call('HGET', "b-#{kid}", 'death') } }
          flags.include?('1')
        end
      end

      # Per-callback rescue: one bad spec or a transient enqueue failure must
      # not keep the remaining callbacks for this event from being attempted.
      # Each failure reaches the error handlers; once all were attempted, any
      # failure raises so the caller does not write the event's marker.
      def enqueue_callbacks(bid, event)
        items = callback_items(bid, event)
        errors = PushedCallbacks.push_each(bid, event, items) { |item| push_callback(bid, event, item) }
        return if errors.empty?

        raise CallbackEnqueueError.new("batch #{bid}: #{errors.size} #{event} callback(s) failed to enqueue",
                                       errors: errors)
      end

      def callback_items(bid, event)
        callbacks, queue, parent_bid = callback_specs_for(bid)
        parent_bid = nil if event == 'death'
        callbacks.filter_map do |(cb_event, target, options)|
          next unless cb_event == event

          item = callback_item(bid, target, event, options, queue)
          item['bid'] = parent_bid if parent_bid
          item
        end
      end

      # The error that kept the callback job from being enqueued, or nil.
      def push_callback(bid, event, item)
        Batch.with_thread_batch(nil, nil) { Wurk::Client.push(item) }
        nil
      rescue StandardError => e
        Wurk.configuration.handle_exception(
          e, { context: "batch #{bid}: #{event} callback #{item['args'][1].inspect} enqueue failed", bid: bid }
        )
        e
      end

      def callback_specs_for(bid)
        callbacks_json, queue, parent_bid = Wurk.redis do |conn|
          conn.call('HMGET', "b-#{bid}", 'callbacks', 'callback_queue', 'parent_bid')
        end
        queue = 'default' if queue.nil? || queue.empty?
        parent_bid = nil if parent_bid.nil? || parent_bid.empty?
        [parse_callbacks(callbacks_json), queue, parent_bid]
      end

      def parse_callbacks(raw)
        return [] if raw.nil? || raw.empty?

        JSON.parse(raw)
      rescue JSON::ParserError
        []
      end

      # Pushed (by push_callback) with the batch thread-locals cleared: a
      # fire can run on a thread that is inside some other batch's `#jobs`
      # block (a hold released at the end of a nested block), and the client
      # middleware would otherwise stamp that batch's bid over the parent bid
      # — or the buffer would swallow the push until that block exits.
      def callback_item(bid, target, event, options, queue)
        {
          'class' => 'Wurk::Batch::CallbackJob',
          'args' => [bid, target, event, options],
          'queue' => queue,
          'retry' => true
        }
      end

      # When a child batch drains (by success or death), drop it from the
      # parent's pending children and re-evaluate the parent with the state
      # BATCH_KID_DONE read atomically alongside the SREM. A re-run of the
      # child (a reclaimed job, a re-drive) removes nothing but still reports
      # the parent's state, so a parent fire lost to a crash is re-driven too.
      #
      # A recovered child may have lifted the last death from the parent's
      # subtree — clear the parent's cascaded mark first, so the parent's
      # `:success` can fire whenever it next drains (here, or when this
      # child's callback jobs ack into it).
      def propagate_to_parent(bid)
        parent_bid = parent_bid_for(bid)
        return if parent_bid.nil? || parent_bid.empty?

        lift_death_from_parent(bid, parent_bid)
        pending, live, kids = Wurk.redis do |conn|
          Wurk::Lua::Loader.eval_cached(
            conn, :batch_kid_done,
            keys: ["b-#{parent_bid}", "b-#{parent_bid}-jids", "b-#{parent_bid}-pkids"], argv: [bid]
          )
        end
        maybe_fire(parent_bid, pending: pending.to_i, live: live.to_i, kids: kids.to_i)
      end

      def parent_bid_for(bid)
        Wurk.redis { |conn| conn.call('HGET', "b-#{bid}", 'parent_bid') }
      end
    end
  end
end
