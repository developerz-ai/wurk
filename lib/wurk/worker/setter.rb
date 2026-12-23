# frozen_string_literal: true

require 'date'
require_relative '../job/options'
require_relative '../job_util'

module Wurk
  module Worker
    # Aliased as `Sidekiq::Job::Setter`. Per-call option carrier returned
    # by `Worker.set(opts)`. Holds string-keyed overrides and exposes the
    # same `perform_*` surface as the worker class itself.
    #
    # `set(sync: true)` makes `perform_async` and `perform_in` run the job here
    # and now through `perform_inline`, as in Sidekiq.
    #
    # Spec: docs/target/sidekiq-free.md §6.3 (Sidekiq::Job::Setter).
    class Setter
      include Wurk::JobUtil

      def initialize(klass, opts)
        @klass = klass
        @opts = normalize_opts(opts)
      end

      def set(options)
        @opts.merge!(normalize_opts(options))
        self
      end

      def perform_async(*args)
        return perform_inline(*args) if @opts['sync']

        @klass.client_push(@opts.merge('class' => @klass, 'args' => args))
      end

      # Explicit synchronous execution. Runs the payload through the real client
      # AND server middleware chains rather than calling `perform` directly:
      # unique-job locks are taken by the client chain and released only by the
      # server chain (bypassing both leaked every lock until its TTL), and batch
      # callbacks fire from server middleware. Mirrors Sidekiq's Setter#perform_inline,
      # including its return contract — nil when middleware halts the job, else true.
      def perform_inline(*args)
        config = Wurk.configuration
        item = normalize_item(@opts.merge('class' => @klass, 'args' => args))
        pushed = config.client_middleware.invoke(item['class'], item, item['queue'], config.redis_pool) do
          verify_json(item)
          item
        end
        return nil unless pushed

        # Round-trip through JSON so the job sees exactly the arguments a real
        # worker would after the payload has crossed Redis.
        run_job(Wurk.load_json(Wurk.dump_json(item)), config)
      end
      alias perform_sync perform_inline

      def perform_in(interval, *args)
        ts = absolute_at(interval)
        return perform_inline(*args) if @opts['sync']

        item = @opts.merge('class' => @klass, 'args' => args)
        item['at'] = ts if ts && ts > now_seconds
        @klass.client_push(item)
      end
      alias perform_at perform_in

      def perform_bulk(args, **opts)
        merged = @opts.merge(opts.transform_keys(&:to_s)).merge(
          'class' => @klass,
          'args' => args
        )
        # Mirror client_push: a per-call `set(pool:)` or `set(client_class:)`
        # selects where the bulk goes and is removed so it never persists
        # (normalize_item strips the class-level ones re-merged into each payload).
        pool = merged.delete('pool') || Wurk::Client.via_pool || @klass.get_sidekiq_options['pool']
        picked = { client_class: merged.delete('client_class') }.compact
        @klass.build_client(pool, **picked).push_bulk(merged)
      end

      private

      def run_job(msg, config)
        instance = @klass.new
        instance.jid = msg['jid']
        instance.bid = msg['bid'] if instance.respond_to?(:bid=)
        ran = config.server_middleware.invoke(instance, msg, msg['queue']) do
          instance.perform(*msg['args'])
          true
        end
        ran ? true : nil
      end

      # Sidekiq's `Setter#at` rule, shared by `perform_in`/`perform_at` and
      # `set(wait:)`/`set(wait_until:)`: a number below 1e9 is seconds from now,
      # anything at or above it is already an epoch timestamp. A Date/DateTime
      # is converted through #to_time — stock Ruby gives DateTime no #to_f.
      # Strings are refused rather than read through #to_f, where `"soon"`
      # would silently mean "now".
      def absolute_at(interval)
        seconds = interval_seconds(interval)
        seconds < Wurk::Worker::SCHEDULED_THRESHOLD ? now_seconds + seconds : seconds
      end

      # #is_a?, not `case`: ActiveSupport::Duration answers is_a?(Numeric) but
      # Module#=== reads the real class, so `when Numeric` refuses `5.minutes`.
      def interval_seconds(interval)
        return interval.to_f if interval.is_a?(::Numeric) || interval.is_a?(::Time)
        return interval.to_time.to_f if interval.is_a?(::Date)

        raise ArgumentError, "interval must be Numeric, Time or DateTime, got #{interval.class}"
      end

      # Time.now rather than the raw clock: a host's freeze_time, travel_to or
      # Timecop has to govern when a scheduled job comes due. ~160ns dearer per
      # call, on a path that goes on to spend a Redis round trip.
      def now_seconds
        ::Time.now.to_f
      end

      # Lifts wait/wait_until → at; stringifies keys. As Sidekiq's Setter:
      # `wait_until` wins over `wait`, and a nil one means no delay.
      def normalize_opts(opts)
        result = opts.transform_keys(&:to_s)
        wait_until = result.delete('wait_until')
        wait = result.delete('wait')
        interval = wait_until || wait
        return result if interval.nil?

        # Sidekiq drops `at` when the target is not in the future, so
        # set(wait: 0) / an elapsed wait_until enqueues immediately
        # instead of parking in the schedule ZSET for up to a poll tick.
        ts = absolute_at(interval)
        result['at'] = ts if ts > now_seconds
        result
      end
    end
  end
end
