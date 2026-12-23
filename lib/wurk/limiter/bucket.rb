# frozen_string_literal: true

module Wurk
  module Limiter
    # Cardinal-boundary counter. Reset at the top of the unit (00:00 of
    # minute/hour/day). On exhaustion sleep until next boundary and retry;
    # OverLimit at once if that exceeds wait_timeout.
    class Bucket < Base
      def type = :bucket

      def initialize(name, **options)
        # Eager interval validation so a typo in `:fortnight` blows up at boot,
        # not at first call. Lazy validation defers failures to runtime.
        Limiter.interval_seconds(options[:interval], allow_integer: false)
        super
      end

      def size
        count_now.first
      end

      # used = this period's count; limit = count; reset_at = the next
      # cardinal boundary, when the counter rolls back to zero (#16).
      def status
        used, epoch = count_now
        build_status(used: used, limit: @options[:count], reset_at: (epoch + 1).to_f * interval_seconds)
      end

      def within_limit(used: 1, &block) # rubocop:disable Metrics/AbcSize
        raise ArgumentError, 'block required' unless block

        register_if_due
        deadline = monotime + @options[:wait_timeout]
        loop do
          ok, _current, secs_to_next = acquire(used)
          return block.call if ok.to_i == 1

          # Nothing frees up before the boundary, so a caller whose deadline comes
          # first (or whose charge no boundary has room for) would only park its
          # thread for `wait_timeout` to hear the same answer.
          remaining = deadline - monotime
          raise OverLimit, self if secs_to_next > remaining || used > @options[:count]

          sleep [0.05, secs_to_next].max.clamp(0.0, remaining)
        end
      end

      protected

      def state_keys
        # Bucket keys are per-epoch and self-expiring; reset wipes the
        # current epoch, the only one a caller could care about. Older
        # epochs already EXPIRE'd.
        [epoch_key(Wurk::Limiter.redis { |c| epoch_at(c.call('TIME')) })]
      end

      private

      # The epoch Redis is in, never the host: only that one's counter is in use.
      def epoch_at(time)
        time.first.to_i / interval_seconds
      end

      def epoch_key(epoch)
        "lmtr-b:#{@name}:#{epoch}"
      end

      # This epoch's count, and the epoch.
      def count_now
        Wurk::Limiter.redis do |c|
          epoch = epoch_at(c.call('TIME'))
          [c.call('GET', epoch_key(epoch)).to_i, epoch]
        end
      end

      def interval_seconds
        Limiter.interval_seconds(@options[:interval], allow_integer: false)
      end

      def acquire(used)
        # Resolve the epoch from the Redis clock (spec §1: timing from TIME, not
        # the client clock) and pass the single fully-qualified key. One declared
        # key is safe on both Redis Cluster (no CROSSSLOT) and Dragonfly (no
        # undeclared-key access) — see lua/limiter_bucket_acquire.lua (#91).
        # The counter expires two intervals out, not after the limiter's `ttl`:
        # that TTL is for the limiter's metadata, and an epoch counter is dead
        # the moment its epoch ends — 90 days of them is one key per epoch.
        #
        # The boundary distance keeps TIME's microseconds: whole seconds made a
        # :second bucket sleep a full 1.0s with the boundary 0.1s away. It is
        # returned from here, not from the script, because Redis truncates a
        # Lua number reply to an integer.
        Wurk::Limiter.redis do |c|
          secs, usecs = c.call('TIME').map(&:to_i)
          epoch = secs / interval_seconds
          remaining = ((epoch + 1) * interval_seconds) - secs - (usecs / 1_000_000.0)
          ok, current, = Wurk::Lua::Loader.eval_cached(
            c, :limiter_bucket_acquire,
            keys: ["lmtr-b:#{@name}:#{epoch}"],
            argv: [@options[:count], used, interval_seconds * 2, remaining]
          )
          [ok, current, remaining]
        end
      end
    end
  end
end
