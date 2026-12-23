# frozen_string_literal: true

require_relative 'process_counters'
require_relative 'statsd'

module Wurk
  module Metrics
    # Returned JIDs are API acceptance, including reliable-push buffering;
    # these counters make no durable-delivery or successful-execution claim.
    # Shared by native sidekiq-cron and `config.periodic`, told apart by the
    # `scheduler` label.
    module Cron
      SCHEDULER = 'sidekiq_cron'
      PERIODIC = 'periodic'
      SCHEDULERS = [SCHEDULER, PERIODIC].freeze
      OUTCOMES = %w[accepted refused unknown_class].freeze
      PHASES = %w[push bookkeeping].freeze

      def self.outcome(outcome, scheduler: SCHEDULER)
        ProcessCounters.increment([:cron_enqueue_outcomes, [scheduler, outcome]])
        emit('cron.enqueue_outcomes', tags: ["scheduler:#{scheduler}", "outcome:#{outcome}"])
      end

      def self.error(phase, scheduler: SCHEDULER)
        ProcessCounters.increment([:cron_errors, [scheduler, phase]])
        emit('cron.errors', tags: ["scheduler:#{scheduler}", "phase:#{phase}"])
      end

      # Diagnostics must never turn an accepted/refused enqueue into a new
      # failure. Reporting a broken sink through that same logger can recurse.
      def self.log(logger, level, *, &)
        logger.public_send(level, *, &)
      rescue StandardError
        nil
      end

      def self.missed(scheduler: SCHEDULER)
        ProcessCounters.increment([:cron_missed_grace, scheduler])
        emit('cron.missed_grace', tags: ["scheduler:#{scheduler}"])
      end

      # The SDK also reports its own failures; that error handler/logger can
      # raise too. Keep this boundary local to cron's optional exporter.
      def self.emit(metric, tags:)
        Statsd.increment(metric, tags: tags)
      rescue StandardError
        nil
      end
      private_class_method :emit
    end
  end
end
