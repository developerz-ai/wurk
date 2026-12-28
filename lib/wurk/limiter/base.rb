# frozen_string_literal: true

require 'json'
require 'digest'
require 'securerandom'

module Wurk
  module Limiter
    # Shared base for every limiter type: name / options / reset / delete /
    # fingerprint and the metadata registration. Each subclass supplies the
    # rest of the §1.5 introspection contract — `type`, `size`, `status`,
    # `within_limit(...) { ... }` — plus the `state_keys` reset/delete clear.
    #
    # `status` is uniform across types (#16): `{ used:, limit:, reset_at:,
    # available? }`. Subclasses supply the three values via `build_status`;
    # Concurrent additionally merges its metric counters.
    class Base
      MIN_TTL = 86_400

      # When the metadata has to be written next, on #monotime's clock; nil for never.
      # An object of its own, so that a frozen limiter (they are often constants) can
      # still renew it.
      Registration = Struct.new(:due_at)
      private_constant :Registration

      attr_reader :name, :options

      # `register:` defaults true so constructing a limiter publishes its
      # metadata + `lmtr-list` membership. The dashboard reconstructs limiters
      # purely to read `status` on a GET, so it passes `register: false` to
      # keep introspection side-effect-free.
      def initialize(name, register: true, **options)
        unless name.is_a?(String) && NAME_PATTERN.match?(name)
          raise ArgumentError, "limiter name must match #{NAME_PATTERN.inspect} (got #{name.inspect})"
        end

        # Spec §1.2: ttl floor of 24h. Anything tighter risks losing the
        # metadata hash mid-job and orphaning slots that read it. Raised to
        # the floor rather than rejected: Sidekiq Ent accepts any ttl, so an
        # app passing a short one must keep booting after the gem swap.
        ttl = [(options[:ttl] || DEFAULT_TTL).to_i, MIN_TTL].max

        @name = name.dup.freeze
        # redis-client takes no ActiveSupport::Duration, and `ttl: 2.weeks` is how
        # Enterprise's own documentation passes one.
        @options = options.transform_values { |value| JobUtil.plain_seconds(value) }.merge(ttl: ttl)
        @registration = Registration.new
        register_or_defer if register
      end

      def reset
        keys = state_keys
        Wurk::Limiter.redis do |c|
          keys.each { |k| c.call('DEL', k) }
        end
      end

      def delete
        keys = state_keys + [meta_key]
        Wurk::Limiter.redis do |c|
          keys.each { |k| c.call('DEL', k) }
          c.call('SREM', LIST_KEY, @name)
        end
      end

      # Stable fingerprint for the limiter — Sidekiq 8.0+ switched from
      # SHA1 → SHA256 (~10% larger encoding). Web UI groups limiters by
      # this so that interpolated names (`stripe-#{user_id}`) get a single
      # row per shape.
      def fingerprint
        Digest::SHA256.hexdigest("#{type}|#{@name}|#{JSON.dump(serializable_options)}")
      end

      protected

      # Assemble the uniform status hash. `available?` is derived: an
      # unlimited (nil) limit is always available; otherwise headroom remains
      # while `used < limit`. `reset_at` is an epoch-seconds Float (or nil
      # when the type has no clock-driven reset).
      def build_status(used:, limit:, reset_at:)
        { used: used, limit: limit, reset_at: reset_at,
          available?: limit.nil? || used < limit }
      end

      def meta_key
        "lmtr:#{@name}"
      end

      def serializable_options
        @options.transform_values do |v|
          case v
          when Proc then '<proc>'
          when Symbol, Numeric, String, true, false, nil then v
          else v.to_s
          end
        end
      end

      # Metadata HSET + EXPIRE + `lmtr-list` SADD in a single round trip. The
      # script also gates the SADD on the metadata being newly written, so a
      # per-job construction (`stripe-#{user_id}`) stops rewriting a set that
      # grows one member per name — see limiter_register.lua for why that gate
      # is only safe while it is atomic with the HSET.
      def register!
        Wurk::Limiter.redis do |c|
          Wurk::Lua::Loader.eval_cached(
            c, :limiter_register,
            keys: [meta_key, LIST_KEY],
            argv: [@name, type.to_s, JSON.dump(serializable_options), fingerprint, ttl]
          )
        end
      end

      # Limiters are commonly built at class load, and a Redis that is LOADING, out
      # of memory or briefly gone must not turn `require` into a process exit. The
      # metadata is only what the dashboard lists; the limit itself lives in the
      # limiter's own keys, so the next operation can finish the job.
      #
      # It is written again half way through its ttl, or a limiter built once and used
      # for months would drop off the dashboard: using one renews its own keys only.
      def register_or_defer
        @registration.due_at = monotime + (ttl / 2)
        register!
      rescue ::RedisClient::Error, ::ConnectionPool::TimeoutError => e
        @registration.due_at = 0
        Wurk.logger.warn { "Wurk limiter #{@name.inspect} not registered yet (#{e.class}: #{e.message}); will retry" }
      end

      # For every operation to call first; a clock reading unless it is time. Never due
      # for a limiter built with `register: false`.
      def register_if_due
        due_at = @registration.due_at
        register_or_defer if due_at && monotime >= due_at
      end

      def ttl
        @options[:ttl]
      end

      # Stable random slot id (Concurrent) / nonce (Window). 16 hex chars
      # = 8 bytes — wide enough to avoid collision under any realistic
      # burst and short enough to keep ZSET memory bounded.
      def random_id
        SecureRandom.hex(8)
      end

      # A wait is a duration: measured on the wall clock, an NTP step ends it early
      # or stretches it by the size of the step.
      def monotime
        ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      end

      # Runs what a limiter still owes Redis once the caller's block has done its
      # work. A failure here is reported and not raised: the job would be retried and
      # the work done twice, over a slot that expires by itself or an estimate that
      # stays unsettled.
      def after_the_work(step)
        yield
      rescue ::RedisClient::Error, ::ConnectionPool::TimeoutError => e
        Wurk.configuration.handle_exception(e, { context: "limiter #{@name}: #{step}" })
        nil
      end

      def lua(name, keys:, argv:)
        register_if_due
        Wurk::Limiter.redis { |c| Wurk::Lua::Loader.eval_cached(c, name, keys: keys, argv: argv) }
      end

      # The reply to one read, and Redis's time when it was made. Every limiter decides
      # on that clock, so nothing it reports may be worked out on the host's.
      def read_with_time(*command)
        reply, (seconds, micros) = Wurk::Limiter.redis do |c|
          c.pipelined do |pipe|
            pipe.call(*command)
            pipe.call('TIME')
          end
        end
        [reply, seconds.to_i + (micros.to_i / 1_000_000.0)]
      end
    end
  end
end
