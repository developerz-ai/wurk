# frozen_string_literal: true

require_relative '../component'
require_relative '../timer_loop'
require_relative '../metrics/cron'

module Wurk
  module SidekiqCron
    # Fires due sidekiq-cron entries every `cron_poll_interval` seconds. The
    # Launcher runs one in every process, and only the cluster leader's ticks
    # do anything (`dear-leader`, as the periodic loops).
    #
    # The leader is the cheap half of exactly-once, not the guarantee: a leader
    # handover, or a sidekiq-cron gem pod still polling during a rollout, can
    # reach the same occurrence, and each entry's `:enqueued` ZADD lets exactly
    # one of them push it (Job#should_enqueue?).
    class Poller
      include Component

      def initialize(config)
        @config = config
        @timer = TimerLoop.new(SidekiqCron.configuration.cron_poll_interval.to_i)
        @thread = nil
        @wake_mutex = ::Mutex.new
        @recheck_leader = false
        @missed_slots = {}
        @observation_mutex = ::Mutex.new
      end

      def start
        return @thread if @thread

        @timer.reset
        @thread = safe_thread('sidekiq-cron-poller') do
          migrate
          @leader_checked_at = nil
          @timer.wake if leader?
          @timer.run { tick }
        end
      end

      # Cleared only on a confirmed join, as the other leader-gated loops: a
      # tick still in flight would push next to the next leader's first one.
      def terminate
        @timer.terminate
        @thread = nil if @thread&.join(TimerLoop::JOIN_TIMEOUT)
      end

      # Never scan the registry on the lease-renewal thread.
      def leadership_gained
        @wake_mutex.synchronize { @recheck_leader = true }
        @timer.wake
      end

      def tick(now = ::Time.now.utc)
        recheck = @wake_mutex.synchronize do
          pending = @recheck_leader
          @recheck_leader = false
          pending
        end
        @leader_checked_at = nil if recheck
        return unless leader?

        enqueue(now)
      rescue StandardError => e
        handle_exception(e, { context: 'sidekiq-cron-poller' })
      end

      # One pass over every entry, bypassing the leader gate. Rescued per
      # entry, so one that raises on every poll cannot starve the rest.
      def enqueue(now = ::Time.now.utc)
        jobs = Job.all('*')
        keys = jobs.to_h { |job| [[job.namespace, job.name], true] }
        @observation_mutex.synchronize { @missed_slots.keep_if { |key, _| keys.key?(key) } }
        jobs.each do |job|
          next unless job.valid?

          observe_missed(job, now)
          job.test_and_enqueue_for_time!(now)
        rescue StandardError => e
          handle_exception(e, { context: 'sidekiq-cron-poller', name: job.name, namespace: job.namespace })
        end
      end

      private

      def observe_missed(job, now)
        slot = job.missed_slot(now)
        return unless slot

        return unless first_missed_observation?(job, slot)

        Metrics::Cron.missed
        logger.warn("[sidekiq-cron] missed grace entry=#{job.name.inspect} namespace=#{job.namespace.inspect} " \
                    "slot=#{slot.iso8601} observed_at=#{now.iso8601}; occurrence not backfilled")
      end

      def first_missed_observation?(job, slot)
        key = [job.namespace, job.name]
        epoch = slot.to_i
        @observation_mutex.synchronize do
          next false if @missed_slots[key] == epoch

          @missed_slots[key] = epoch
          true
        end
      end

      # The gem does this as its poller starts; off the boot path here, so a
      # Redis blip costs the migration one boot, not the process.
      def migrate
        Job.migrate_old_jobs_if_needed!
      rescue StandardError => e
        handle_exception(e, { context: 'sidekiq-cron-migrate' })
      end
    end
  end
end
