# frozen_string_literal: true

module Wurk
  module Limiter
    # Leaky bucket: drain rate = bucket_size / drain ops/sec. Stored as a
    # HASH of `{level, last}` — Lua compares level vs bucket_size after
    # leaking elapsed * drain_per_sec.
    class Leaky < Base
      WAIT_SLEEP = 0.05

      def type = :leaky

      def size
        level_now.first
      end

      # used = current fill level; limit = bucket_size; reset_at = when the
      # steady drip has freed a slot (only meaningful while full), else nil (#16).
      # Full means no room for one more whole unit, which is what an acquire asks
      # for: the level itself is below the size again an instant after it filled.
      def status
        level, now = level_now
        cap = @options[:bucket_size]
        excess = level + 1 - cap
        reset_at = excess.positive? ? now + (excess / drain_per_sec) : nil
        build_status(used: level, limit: cap, reset_at: reset_at).merge(available?: !excess.positive?)
      end

      def within_limit(&block)
        raise ArgumentError, 'block required' unless block

        deadline = monotime + @options[:wait_timeout]
        loop do
          ok, _level = acquire
          return block.call if ok.to_i == 1

          remaining = deadline - monotime
          raise OverLimit, self if remaining <= 0

          sleep [remaining, WAIT_SLEEP].min
        end
      end

      protected

      def state_keys
        [state_key]
      end

      private

      def state_key
        "lmtr-l:#{@name}"
      end

      # The level as the next acquire will see it, and the Redis clock it was read
      # at. The stored one dates from the last acquire. Nothing is written back.
      def level_now
        (level, last), now = read_with_time('HMGET', state_key, 'level', 'last')
        [drained(level.to_f, now - (last || now).to_f), now]
      end

      def drained(level, elapsed)
        (level - ([elapsed, 0.0].max * drain_per_sec)).clamp(0.0, nil)
      end

      def drain_interval_seconds
        case @options[:drain]
        when Symbol
          Limiter.interval_seconds(@options[:drain], allow_integer: false)
        when Integer
          raise ArgumentError, "drain must be > 0 (got #{@options[:drain]})" unless @options[:drain].positive?

          @options[:drain]
        else
          raise ArgumentError, "drain must be Symbol or Integer (got #{@options[:drain].class})"
        end
      end

      # bucket_size / drain → ops per second. A zero/negative bucket_size would
      # silently produce a non-positive rate (and a 1/0 in `status` reset_at);
      # fail fast at the boundary so callers see the bad config, not a NaN.
      def drain_per_sec
        rate = @options[:bucket_size].to_f / drain_interval_seconds
        return rate if rate.positive?

        raise ArgumentError,
              "drain_per_sec must be > 0 (bucket_size=#{@options[:bucket_size]}, drain=#{@options[:drain]})"
      end

      def acquire
        lua(:limiter_leaky_acquire,
            keys: [state_key],
            argv: [@options[:bucket_size], drain_per_sec, ttl])
      end
    end
  end
end
