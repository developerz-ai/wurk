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
        Statsd.increment('cron.enqueue_outcomes', tags: ["scheduler:#{SCHEDULER}", "outcome:#{outcome}"])
      end

      def self.error(phase)
        ProcessCounters.increment([:cron_errors, [SCHEDULER, phase]])
        Statsd.increment('cron.errors', tags: ["scheduler:#{SCHEDULER}", "phase:#{phase}"])
      end

      def self.missed
        ProcessCounters.increment([:cron_missed_grace, SCHEDULER])
        Statsd.increment('cron.missed_grace', tags: ["scheduler:#{SCHEDULER}"])
      end
    end
  end
end
