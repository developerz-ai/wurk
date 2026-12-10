# frozen_string_literal: true

module WurkSoak
  # The soak registers one fixed every-minute loop. Only a slot whose grace
  # ended before fleet shutdown can be judged missing.
  class CronSlots
    EVERY_MINUTE = 60
    OUTCOMES = %i[accepted ran skipped].freeze

    def initialize(started_at:, stopped_at:, grace:, events:)
      unless started_at.is_a?(Integer) && stopped_at.is_a?(Integer) && stopped_at >= started_at &&
             grace.is_a?(Numeric) && grace.finite? && grace.positive?
        raise ArgumentError, 'invalid cron observation window'
      end

      @first_slot = (started_at.div(EVERY_MINUTE) + 1) * EVERY_MINUTE
      @stopped_at = stopped_at
      @mature_at = stopped_at - grace
      @events = events.group_by { |event| validated_slot(event) }
    end

    def call
      expected = slots_through(@mature_at)
      report = { expected:, within_grace: slots_through(@stopped_at) - expected,
                 fired: [], skipped: [], missing: [], conflicts: [] }
      expected.each { |slot| report.fetch(classify(@events.fetch(slot, []))) << slot }
      report.fetch(:within_grace).each do |slot|
        report.fetch(:conflicts) << slot if classify(@events.fetch(slot, [])) == :conflicts
      end
      report[:balanced] = report.fetch(:missing).empty? && report.fetch(:conflicts).empty?
      report
    end

    private

    def slots_through(last) = @first_slot.step(last.floor, EVERY_MINUTE).to_a

    def validated_slot(event)
      slot = event.fetch(:slot)
      outcome = event.fetch(:outcome)
      unless slot.is_a?(Integer) && (slot % EVERY_MINUTE).zero? && OUTCOMES.include?(outcome)
        raise ArgumentError, 'invalid cron slot evidence'
      end
      if outcome != :skipped && (!event[:jid].is_a?(String) || event[:jid].empty?)
        raise ArgumentError, 'a cron enqueue or run must carry its job ID'
      end

      slot
    end

    def classify(events)
      skips, jobs = events.partition { |event| event.fetch(:outcome) == :skipped }
      jids = jobs.map { |event| event.fetch(:jid) }.uniq
      return :conflicts if jids.size > 1 || (jids.any? && skips.any?)
      return :fired if jids.any?
      return :skipped if skips.any?

      :missing
    end
  end
end
