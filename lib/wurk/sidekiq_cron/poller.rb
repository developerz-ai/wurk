# frozen_string_literal: true

require_relative '../component'
require_relative '../timer_loop'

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

      CLAIM_LOOKUP_BATCH = 100

      class InvalidEntry < Wurk::Error; end

      def initialize(config)
        @config = config
        @timer = TimerLoop.new(SidekiqCron.configuration.cron_poll_interval.to_i)
        @thread = nil
        @wake_mutex = ::Mutex.new
        @recheck_leader = false
        @missed_slots = {}
        @invalid_reported = {}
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
        prune_observations(jobs)
        valid_jobs = []
        jobs.each do |job|
          next report_invalid(job) unless job.valid?

          @invalid_reported.delete([job.namespace, job.name])
          valid_jobs << job
          job.test_and_enqueue_for_time!(now)
        rescue StandardError => e
          handle_exception(e, { context: 'sidekiq-cron-poller', name: job.name, namespace: job.namespace })
        end
        observe_missed(valid_jobs, now)
        jobs
      end

      private

      def prune_observations(jobs)
        keys = jobs.to_h { |job| [[job.namespace, job.name], true] }
        @invalid_reported.keep_if { |key, _| keys.key?(key) }
        @observation_mutex.synchronize { @missed_slots.keep_if { |key, _| keys.key?(key) } }
      end

      # An enabled entry the gem may run and this cannot, most often a `cron` only
      # fugit reads. Said once per process for each problem, not on every poll.
      def report_invalid(job)
        key = [job.namespace, job.name]
        problem = job.errors.join('; ')
        return if job.disabled? || @invalid_reported[key] == problem

        @invalid_reported[key] = problem
        namespace, name = key
        message = "[sidekiq-cron] entry=#{name.inspect} namespace=#{namespace.inspect} will not run: #{problem}"
        logger.warn(message)
        handle_exception(InvalidEntry.new(message), { context: 'sidekiq-cron-poller', name:, namespace: })
      end

      def observe_missed(jobs, now)
        candidates = jobs.filter_map do |job|
          slot = job.missed_slot(now)
          [job, slot] if slot && !observed_miss?(job, slot)
        rescue StandardError => e
          handle_exception(e, { context: 'sidekiq-cron-missed-observation', name: job.name, namespace: job.namespace })
          nil
        end
        candidates.each_slice(CLAIM_LOOKUP_BATCH) { |slice| observe_unclaimed(slice, now) }
      end

      def observe_unclaimed(slice, now)
        claims = ::Sidekiq.redis do |conn|
          conn.pipelined do |pipe|
            slice.each { |job, slot| pipe.zscore(job.job_enqueued_key, slot.iso8601) }
          end
        end
        slice.zip(claims).each do |(job, slot), claim|
          next unless claim.nil?
          next unless first_missed_observation?(job, slot)

          report_missed(job, slot, now)
        end
      rescue StandardError => e
        handle_exception(e, { context: 'sidekiq-cron-missed-observation' })
      end

      def observed_miss?(job, slot)
        @observation_mutex.synchronize { @missed_slots[[job.namespace, job.name]] == slot.to_i }
      end

      def report_missed(job, slot, now)
        Metrics::Cron.missed
        Metrics::Cron.log(logger, :warn,
                          "[sidekiq-cron] missed grace entry=#{job.name.inspect} namespace=#{job.namespace.inspect} " \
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
