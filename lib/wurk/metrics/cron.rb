# frozen_string_literal: true

require_relative 'process_counters'
require_relative 'statsd'

module Wurk
  module Metrics
    # Returned JIDs are API acceptance, including reliable-push buffering;
    # these counters make no durable-delivery or successful-execution claim.
    module Cron
      SCHEDULER = 'sidekiq_cron'
      OUTCOMES = %w[accepted refused unknown_class].freeze
      PHASES = %w[push bookkeeping].freeze

      def self.outcome(outcome)
        ProcessCounters.increment([:cron_enqueue_outcomes, [SCHEDULER, outcome]])
        emit('cron.enqueue_outcomes', tags: ["scheduler:#{SCHEDULER}", "outcome:#{outcome}"])
      end

      def self.error(phase)
        ProcessCounters.increment([:cron_errors, [SCHEDULER, phase]])
        emit('cron.errors', tags: ["scheduler:#{SCHEDULER}", "phase:#{phase}"])
      end

      # Diagnostics must never turn an accepted/refused enqueue into a new
      # failure. Reporting a broken sink through that same logger can recurse.
      def self.log(logger, level, *, &)
        logger.public_send(level, *, &)
      rescue StandardError
        nil
      end

      def self.missed
        ProcessCounters.increment([:cron_missed_grace, SCHEDULER])
        emit('cron.missed_grace', tags: ["scheduler:#{SCHEDULER}"])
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
