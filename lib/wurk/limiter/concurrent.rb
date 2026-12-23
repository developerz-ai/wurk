# frozen_string_literal: true

module Wurk
  module Limiter
    # Atomic slot acquisition in a ZSET. Score = expiry epoch; the acquire
    # script first evicts expired slots (bumping the `reclaimed` metric)
    # then ZADDs if there's headroom (bumping the `held` metric).
    #
    # On exhaustion: retry loop with backoff. The spec says "blocks via
    # Redis stream XREAD" — that's a perf optimization; the visible
    # behavior is identical: blocks up to `wait_timeout` then OverLimit
    # (or silent return for `policy: :ignore`).
    class Concurrent < Base
      # Pause between two attempts, in seconds: a tenth of the time already waited,
      # within these bounds, give or take half. Growing it keeps a long queue of
      # waiters from polling Redis at full rate to the end; tying it to the wait
      # keeps a freed slot from sitting idle for longer than the caller would notice.
      # The spread is there because waiters turned away together would otherwise ask
      # together for as long as they wait.
      WAIT_SLEEP = 0.05
      WAIT_SLEEP_MAX = 0.25
      WAIT_SLEEP_SHARE = 0.1
      WAIT_SLEEP_SPREAD = (0.5..1.5)

      METRIC_FIELDS = %w[held held_time immediate waited wait_time overages reclaimed].freeze

      def type = :concurrent

      def size
        held_slots.first
      end

      # Uniform `{ used:, limit:, reset_at:, available? }` (#16) merged with
      # the concurrent-only metric counters (§1.5) the dashboard already
      # renders. Slots free on release rather than on a clock, so `reset_at`
      # is the soonest in-flight slot expiry (a worst-case "available by"),
      # or nil when idle.
      def status
        used, soonest_expiry = held_slots
        build_status(used: used, limit: @options[:limit], reset_at: soonest_expiry)
          .merge(metrics)
      end

      def within_limit(&block)
        raise ArgumentError, 'block required' unless block

        slot = random_id
        acquired_at = wait_for_slot(slot, monotime + @options[:wait_timeout])
        return unless acquired_at

        begin
          block.call
        ensure
          release(slot, acquired_at)
        end
      end

      protected

      def state_keys
        [state_key, stats_key]
      end

      private

      def metrics
        h = Wurk::Limiter.redis { |c| c.call('HGETALL', stats_key) }
        # redis-client returns either a flat array or a hash depending on
        # the server version — normalize once so callers always see a hash.
        h = h.each_slice(2).to_h if h.is_a?(Array)
        METRIC_FIELDS.to_h { |k| [k, (h[k] || '0').to_i] }
      end

      # Slots an acquire would respect, and the lowest of their expiry epochs (the
      # next one to free), nil when there is none.
      def held_slots
        held, soonest = lua(:limiter_concurrent_status, keys: [state_key], argv: [])
        expiry = soonest.to_f
        [held.to_i, expiry.negative? ? nil : expiry]
      end

      def state_key
        "lmtr-cs:#{@name}"
      end

      def stats_key
        "lmtr-stats:#{@name}"
      end

      # Retries until a slot frees up. Returns the monotonic acquire time, nil
      # when `policy: :ignore` gives up; raises OverLimit past `wait_timeout`.
      # A slot taken on the first attempt counts as `immediate`, any later one
      # as `waited` with its whole seconds in `wait_time`; the acquire script
      # books both, so a job costs two round trips: acquire and release.
      def wait_for_slot(slot, deadline)
        started = monotime
        waited = ''
        loop do
          return monotime if acquire(slot, waited)[0].to_i == 1
          return if @options[:policy] == :ignore

          waited = pause(started, deadline)
        end
      end

      # Returns the whole seconds waited so far.
      def pause(started, deadline)
        now = monotime
        raise OverLimit, self if now >= deadline

        seconds = ((now - started) * WAIT_SLEEP_SHARE).clamp(WAIT_SLEEP, WAIT_SLEEP_MAX) * rand(WAIT_SLEEP_SPREAD)
        sleep [deadline - now, seconds].min
        (monotime - started).to_i
      end

      def acquire(slot, waited)
        lua(:limiter_concurrent_acquire,
            keys: [state_key, stats_key],
            argv: [@options[:limit], @options[:lock_timeout], slot, ttl, waited])
      end

      # A ZREM that removes nothing means an acquirer already evicted our slot:
      # we outran `lock_timeout`, which is what `overages` counts. Exhausting
      # `wait_timeout` is a different event — it raises OverLimit and the server
      # middleware counts it in the job's `overrated` field.
      def release(slot, acquired_at)
        after_the_work('releasing a slot') do
          lua(:limiter_concurrent_release,
              keys: [state_key, stats_key],
              argv: [slot, (monotime - acquired_at).to_i, ttl])
        end
      end
    end
  end
end
