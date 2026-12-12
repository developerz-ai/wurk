# frozen_string_literal: true

require_relative 'pressure_sampler'

module WurkSoak
  # Coordinates bounded pressure writes and restores the original memory limit.
  module DragonflyPressure
    PRESSURE_LIMIT = 32 * 1024 * 1024
    PRESSURE_WRITE_BUDGET = 512
    PRESSURE_BYTE_BUDGET = 96 * 1024 * 1024
    PRESSURE_STEPS = { 524_288 => 128, 4096 => 140, 256 => 128 }.freeze

    def with_store_full(on_attempt: nil)
      window_id = SecureRandom.hex(10)
      on_attempt&.call(window_id)
      verify_running_owner
      control = client
      limit = control.call('CONFIG', 'GET', 'maxmemory').fetch('maxmemory')
      control.call('CONFIG', 'SET', 'maxmemory', PRESSURE_LIMIT.to_s)
      cap_started = monotonic
      pressure_keys = []
      budget = { writes: 0, bytes: 0 }
      fill_until_refused(control, pressure_keys, budget)
      refill = -> { fill_until_refused(control, pressure_keys, budget) }
      sampler = PressureSampler.new(control, refill:, cap_bytes: PRESSURE_LIMIT, cap_started_at: cap_started,
                                             window_id:)
      yield sampler
    ensure
      sampler.receipt['cap_observed_seconds'] = monotonic - cap_started if sampler
      restore_maxmemory(control, limit, pressure_keys)
      sampler.receipt['restored'] = true if sampler
    end

    private

    def fill_until_refused(control, keys, budget, deadline: monotonic + PressureSampler::MAX_GAP)
      before = budget.dup
      prefix = "soak:pressure:#{SecureRandom.hex(10)}"
      PRESSURE_STEPS.each do |size, attempts|
        payload = 'x' * size
        refused = attempts.times.any? do
          if monotonic >= deadline
            raise PressureSampler::BudgetExceeded, 'pressure refill exceeded its sample time budget'
          end

          key = "#{prefix}:#{keys.size}"
          if budget.fetch(:writes) >= PRESSURE_WRITE_BUDGET || budget.fetch(:bytes) + size > PRESSURE_BYTE_BUDGET
            raise PressureSampler::BudgetExceeded, 'pressure refill exhausted its write/byte budget'
          end

          budget[:writes] += 1
          budget[:bytes] += size
          keys << key
          begin
            control.call('SET', key, payload)
            false
          rescue RedisClient::CommandError => e
            raise unless e.message.match?(/out of memory|\AOOM/i)

            true
          end
        end
        raise PressureSampler::BudgetExceeded, "Dragonfly accepted all #{size}-byte pressure writes" unless refused
      end
      { 'writes' => budget.fetch(:writes) - before.fetch(:writes),
        'bytes' => budget.fetch(:bytes) - before.fetch(:bytes) }
    end

    def restore_maxmemory(control, limit, keys)
      return unless limit

      verify_running_owner
      control.call('CONFIG', 'SET', 'maxmemory', limit)
      keys&.each_slice(32) { |slice| control.call('DEL', *slice) }
    ensure
      control&.close
    end
  end
end
