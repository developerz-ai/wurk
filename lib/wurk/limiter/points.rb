# frozen_string_literal: true

module Wurk
  module Limiter
    # Token-bucket with explicit `estimate:` per call. Refills at
    # `refill_per_second` capped at `initial_points`. Failure mode is
    # immediate (spec §1.4 — no sleep loop). The block is invoked with a
    # `Handle` so user code may refund/over-charge via `handle.points_used`.
    class Points < Base
      class Handle
        def initialize(limiter, estimate)
          @limiter = limiter
          @estimate = estimate
        end

        # Positive delta returns points to the bucket; negative records an
        # under-estimate. Either way, clamped to [0, cap].
        def points_used(actual)
          delta = @estimate - actual
          @limiter.send(:refund, delta)
        end
      end

      def type = :points

      # Apply refill on read so the size matches what the *next* acquire
      # would see. Stored balance only updates on acquire/refund; without
      # this, a fully-refilled bucket reports stale low numbers.
      def size
        balance_now.first
      end

      # used = points consumed (cap − available); limit = the cap; reset_at =
      # when the bucket refills to full, or nil when already full (#16).
      def status
        cap = @options[:initial].to_f
        available, now = balance_now
        used = cap - available
        refill = @options[:refill].to_f
        reset_at = available < cap && refill.positive? ? now + ((cap - available) / refill) : nil
        build_status(used: used, limit: cap, reset_at: reset_at)
      end

      def within_limit(estimate:, &block)
        raise ArgumentError, 'block required' unless block
        raise ArgumentError, 'estimate must be positive' if estimate <= 0

        ok, _remaining = acquire(estimate)
        raise OverLimit, self unless ok.to_i == 1

        handle = Handle.new(self, estimate)
        block.call(handle)
      end

      protected

      def state_keys
        [state_key]
      end

      private

      def state_key
        "lmtr-p:#{@name}"
      end

      # The balance as the next acquire will see it, and the Redis time it holds for.
      def balance_now
        cap = @options[:initial].to_f
        (points, last), now = read_with_time('HMGET', state_key, 'points', 'last')
        return [cap, now] if points.nil?

        elapsed = [now - (last || now).to_f, 0.0].max
        [[cap, points.to_f + (elapsed * @options[:refill].to_f)].min, now]
      end

      def acquire(estimate)
        lua(:limiter_points_acquire,
            keys: [state_key],
            argv: [@options[:initial], @options[:refill], estimate, ttl])
      end

      # The new balance, or nil when Redis did not take the adjustment.
      def refund(delta)
        after_the_work('settling points') do
          lua(:limiter_points_refund,
              keys: [state_key],
              argv: [delta, @options[:initial], ttl, @options[:refill]]).to_f
        end
      end
    end
  end
end
