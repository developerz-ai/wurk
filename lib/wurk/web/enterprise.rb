# frozen_string_literal: true

require_relative '../limiter'
require_relative '../client'

module Wurk
  class Web
    # Web UI Ent-feature surface (spec: docs/target/sidekiq-ent.md §9.1).
    # Each tab — Limits, Periodic, Historical — gets a small helper module
    # that the API controller delegates to. The data fabric lives here so
    # the controller stays a thin JSON shim and so library users wanting
    # the same operations programmatically (cron management scripts,
    # operator REPL, etc.) have a single entry point.
    #
    # Wurk ships these free; no license gate, no env flag.
    module Enterprise
      # Limits tab — list every registered limiter, filter by name, expose
      # reset + delete. List/metrics already render via `Wurk::Limiter::Base`;
      # this wrapper adds the name filter documented in §1.2.0+.
      module Limits
        module_function

        # Names per sweep round trip. Bounds both halves: the probe's pipeline
        # (whose replies the client buffers) and the removal script, which is
        # atomic — an unbatched pass over a set that leaked for months would
        # block every other Redis client for its whole length. A healthy set
        # fits in one slice, so the common case still costs one probe.
        SWEEP_BATCH = 512

        # @return [Array<String>] live limiter names, optionally filtered to
        #   those whose name contains the case-insensitive substring `filter`.
        #
        # Listing is also the sweep. `lmtr-list` membership has no TTL of its
        # own while `lmtr:<name>` expires with the limiter's ttl, so every
        # interpolated name (`stripe-#{user_id}`) the spec blesses would leave a
        # permanent member behind. Names whose metadata is gone are dropped from
        # the SET and from the result, so the dashboard also stops rendering a
        # row with nothing behind it. The liveness probe rides along with the
        # SMEMBERS the listing already pays for — both are O(set) — and once the
        # sweep has run the set is back down to live limiters.
        #
        # A read-only dashboard is a viewer, so it filters the dead names out of
        # what it returns but leaves the SET alone: GET must not write.
        def list(filter: nil, sweep: !Wurk::Web.config.read_only?)
          members = Wurk.redis(idempotent: true) { |c| c.call('SMEMBERS', Wurk::Limiter::LIST_KEY) }
          filtered((sweep ? sweep(members) : live(members)).sort, filter)
        end

        # Drop the names whose metadata is gone, return the ones still live.
        def sweep(names)
          names.each_slice(SWEEP_BATCH).flat_map { |slice| sweep_slice(slice) }
        end

        def live(names)
          names.each_slice(SWEEP_BATCH).flat_map { |slice| partition_live(slice).first }
        end

        def sweep_slice(names)
          live, dead = partition_live(names)
          sweep_batch(dead) unless dead.empty?
          live
        end

        def partition_live(names)
          flags = Wurk.redis(idempotent: true) do |c|
            c.pipelined { |pipe| names.each { |n| pipe.call('EXISTS', meta_key(n)) } }
          end
          names.partition.with_index { |_, i| flags[i].to_i == 1 }
        end

        # Claims apply-safety, unlike ProcessSet's comparable prune: the script
        # re-decides liveness inside its own atomic step, so a replay can only
        # remove names that are still dead.
        def sweep_batch(names)
          Wurk.redis(idempotent: true) do |c|
            Wurk::Lua::Loader.eval_cached(
              c, :limiter_list_sweep,
              keys: [Wurk::Limiter::LIST_KEY, *names.map { |n| meta_key(n) }],
              argv: names
            )
          end
        end

        def metadata(name)
          raw = Wurk.redis(idempotent: true) { |c| c.call('HGETALL', meta_key(name)) }
          raw.is_a?(Array) ? raw.each_slice(2).to_h : raw
        end

        # Liveness probes per process, at most one per this many seconds.
        PROBE_INTERVAL = 60.0
        @probe_lock = ::Mutex.new
        @probe = nil

        # The dashboard's listing: `count` live limiters from `offset` of the
        # sorted, filtered names, each `[name, metadata]`, and how many names
        # there are. #list probes every member's metadata (an EXISTS each) on
        # every call; here that probe — and, with `sweep`, the removal of the
        # dead — runs at most once per PROBE_INTERVAL per process, and pages in
        # between pay one SMEMBERS and one pipelined HGETALL for their rows.
        # The cost of that: a limiter whose metadata expired since the last
        # probe counts in `total` and is left off its page, and a name the
        # probe found dead and that registers again stays hidden until the
        # next probe.
        #
        # @return [Array(Integer, Array<Array(String, Hash)>)]
        def page(filter:, offset:, count:, sweep: !Wurk::Web.config.read_only?)
          members = Wurk.redis(idempotent: true) { |c| c.call('SMEMBERS', Wurk::Limiter::LIST_KEY) }
          names = filtered((members - known_dead(members, sweep)).sort, filter)
          [names.size, metadata_rows(names[offset, count] || [])]
        end

        def filtered(names, filter)
          return names if filter.nil? || filter.to_s.empty?

          needle = filter.to_s.downcase
          names.select { |n| n.downcase.include?(needle) }
        end

        # Names the last probe of this pool found dead, probing (and sweeping)
        # again once PROBE_INTERVAL has passed.
        def known_dead(members, sweep)
          pool = Wurk.redis_pool
          now = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          @probe_lock.synchronize do
            probe = @probe
            return probe[:dead] if probe && probe[:pool].equal?(pool) && now - probe[:at] < PROBE_INTERVAL

            dead = members - (sweep ? sweep(members) : live(members))
            @probe = { pool: pool, at: now, dead: dead }
            dead
          end
        end

        def metadata_rows(names)
          return [] if names.empty?

          raws = Wurk.redis(idempotent: true) do |c|
            c.pipelined { |pipe| names.each { |n| pipe.call('HGETALL', meta_key(n)) } }
          end
          names.zip(raws).filter_map do |name, raw|
            meta = raw.is_a?(Array) ? raw.each_slice(2).to_h : raw
            [name, meta] unless meta.empty?
          end
        end

        # Forgets the last probe, so the next #page probes. For tests.
        def reset_probe!
          @probe_lock.synchronize { @probe = nil }
        end

        def meta_key(name)
          "lmtr:#{name}"
        end

        # Stats-key reset: drops every `lmtr-stats:` / state key for the
        # named limiter while keeping its metadata + LIST membership so the
        # row remains in the UI. Mirrors the §1.5 `#reset` surface — the
        # name is wire-compat, so the trailing-? rule doesn't apply here.
        def reset(name)
          limiter = rebuild(name)
          # Reconstruct the limiter and delegate: only the type itself knows
          # its state keys. A bucket's counter lives at `lmtr-b:<name>:<epoch>`,
          # so the bare-prefix DEL below never touched it.
          limiter ? limiter.reset : reset_by_prefix(name)
          true
        end

        # Read-only reconstruction (`register: false`) from the persisted
        # metadata. Returns nil when the meta HASH is gone or malformed — the
        # name a caller holds came from a page `list` rendered earlier, and the
        # metadata can expire between the two.
        def rebuild(name)
          meta = metadata(name)
          return nil if meta.nil? || meta.empty?

          options = meta['options'] ? ::JSON.parse(meta['options']) : {}
          Wurk::Limiter.build(name, meta['type'], options)
        rescue StandardError
          nil
        end

        # Metadata-less fallback: wipe every type's un-suffixed state key.
        def reset_by_prefix(name)
          Wurk.redis do |c|
            %W[lmtr-cs:#{name} lmtr-w:#{name} lmtr-l:#{name}
               lmtr-p:#{name} lmtr-stats:#{name}].each { |k| c.call('DEL', k) }
          end
        end
      end

      # Periodic tab — list/pause/unpause/enqueue-now/history. The list view
      # reuses `Wurk::Cron::LoopSet`; mutating actions write directly to the
      # `loops:{lid}` HASH so they're idempotent and crash-safe.
      module Periodic
        module_function

        def list
          Wurk::Cron::LoopSet.new
        end

        def fetch(lid)
          Wurk::Cron::LoopSet.new.fetch(lid)
        end

        # The rows the Cron page lists: every loop, then every native
        # sidekiq-cron entry (`Wurk::SidekiqCron::WebRows`) when that is loaded.
        def rows(now = ::Time.now)
          loops = list.map { |lp| Wurk::Api::Serializers.cron_row(lp, now.to_i) }
          sidekiq_cron? ? loops + Wurk::SidekiqCron::WebRows.rows(now) : loops
        end

        def pause(lid)
          return Wurk::SidekiqCron::WebRows.pause(lid) if sidekiq_cron_row?(lid)

          set_paused(lid, '1')
        end

        def unpause(lid)
          return Wurk::SidekiqCron::WebRows.unpause(lid) if sidekiq_cron_row?(lid)

          set_paused(lid, '0')
        end

        # Spec §2.4 "enqueue-now": pushes a one-off run exactly as a tick would
        # (Cron::Loop#job_item) — the worker's sidekiq_options, under the loop's
        # own queue/retry. Returns the new jid, or nil
        # when the loop doesn't exist.
        def enqueue_now(lid)
          return Wurk::SidekiqCron::WebRows.enqueue_now(lid) if sidekiq_cron_row?(lid)

          loop_obj = fetch(lid)
          return nil unless loop_obj

          Wurk::Client.new.push(loop_obj.job_item)
        end

        # Spec §8.0.1+: per-loop history list at `loop-history:{lid}`. Each
        # entry is a `[fired_at, jid]` tuple (LPUSH'd by the poller).
        def history(lid)
          return Wurk::SidekiqCron::WebRows.history(lid) if sidekiq_cron_row?(lid)

          loop_obj = fetch(lid)
          return [] unless loop_obj

          loop_obj.history
        end

        def set_paused(lid, value) # rubocop:disable Naming/PredicateMethod
          loop_obj = fetch(lid)
          return false unless loop_obj

          Wurk.redis { |c| c.call('HSET', "#{Wurk::Cron::LOOP_PREFIX}#{lid}", 'paused', value) }
          true
        end

        def sidekiq_cron?
          !defined?(Wurk::SidekiqCron).nil? && Wurk::SidekiqCron.active?
        end

        def sidekiq_cron_row?(lid)
          sidekiq_cron? && Wurk::SidekiqCron::WebRows.id?(lid)
        end
      end

      # Historical tab — per-class and per-queue gauges over a recent window.
      # The minute / 10-minute HASH layout comes from `Wurk::Metrics::History`;
      # the class-level `Query.for_job` / `Query.top_jobs` (Metrics::DashboardSeries)
      # already do the fan-out. The wrapper here is a stable entry point so the
      # controller doesn't reach into `Query` directly.
      module Historical
        module_function

        # Per-class time series. Pass exactly one of `minutes:` / `hours:`.
        # Returns `[{at: Time, p:, f:, ms:}, …]` ordered oldest→newest.
        def for_job(klass, minutes: nil, hours: nil, now: ::Time.now)
          Wurk::Metrics::Query.for_job(klass, minutes: minutes, hours: hours, now: now)
        end

        # Global top-N rollup. Wraps `Query.top_jobs` and keeps the wire
        # shape of `[[class_name, {p:, f:, ms:}], ...]`. `hours:` reads the
        # 10-minute buckets instead of the per-minute ones.
        def top(minutes: 60, hours: nil, class_filter: nil)
          Wurk::Metrics::Query.top_jobs(minutes: minutes, hours: hours, class_filter: class_filter)
        end

        # Cluster-total time-series for the dashboard charts. `bucket` is
        # '1m'/'5m'/'1h'; `window` is in seconds (clamped to the bucket's
        # retention). Returns `[{at:, p:, f:, ms:}, …]` oldest→newest.
        def history(bucket, window:, now: ::Time.now)
          Wurk::Metrics::Query.history(bucket, window, now: now)
        end

        # Per-queue size/latency gauge time-series for the Historical tab.
        # `bucket` is '1m'/'5m'/'1h'; `window` is in seconds (clamped to the
        # bucket's retention). `queues:` narrows to one queue (else every live
        # queue). Returns `[{name:, points: [{at:, size:, latency:}, …]}, …]`.
        def queue_history(bucket, window:, queues: nil, now: ::Time.now)
          Wurk::Metrics::Query.queue_history(bucket, window, queues: queues, now: now)
        end

        # Depth of all queues together over the same window: `[{at:, size:}, …]`.
        def queue_depths(bucket, window:, now: ::Time.now)
          Wurk::Metrics::Query.queue_depths(bucket, window, now: now)
        end

        # Ent §5.3 Historical snapshots from the `history:metrics` stream,
        # oldest→newest. Returns `[{at:, processed:, failures:, …}, …]`.
        def snapshots(limit: Wurk::History::STREAM_DEFAULT_LIMIT)
          Wurk::History.recent(limit: limit)
        end
      end
    end
  end
end
