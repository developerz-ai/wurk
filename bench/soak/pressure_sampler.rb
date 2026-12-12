# frozen_string_literal: true

require 'securerandom'

module WurkSoak
  # Refusal is sampled, never inferred from the configured memory limit. A
  # successful initial probe is visible even when bounded refill repairs it.
  class PressureSampler
    class BudgetExceeded < StandardError; end

    INTERVAL = 1.0
    MAX_GAP = 2.0
    MAX_DURATION = 60

    attr_reader :id, :receipt

    def initialize(control, refill:, cap_bytes:, cap_started_at:, window_id: SecureRandom.hex(10))
      @control = control
      @refill = refill
      @cap_started_at = cap_started_at
      @id = window_id
      @receipt = { 'id' => @id, 'cap_bytes' => cap_bytes, 'sample_interval_seconds' => INTERVAL,
                   'max_allowed_gap_seconds' => MAX_GAP, 'continuous_refusal_proven' => false, 'samples' => [] }
    end

    def call(duration: 20)
      unless duration.is_a?(Integer) && duration.positive? && duration <= MAX_DURATION
        raise ArgumentError, "pressure duration must be positive and <= #{MAX_DURATION} seconds"
      end

      @receipt['requested_seconds'] = duration
      started = monotonic
      @receipt['sample_start_after_cap_seconds'] = started - @cap_started_at
      first_finished = 0
      (0..(duration / INTERVAL).ceil).each do |index|
        scheduled = index.zero? ? 0 : first_finished + (index * INTERVAL)
        remaining = started + scheduled - monotonic
        sleep remaining if remaining.positive?
        sample = observe(index, started, scheduled)
        @receipt.fetch('samples') << sample
        first_finished = sample.fetch('probe_finished_offset_seconds') if index.zero?
        yield sample if block_given?
        break unless sample.fetch('final') == 'refused'
      end
      @receipt['sample_window_seconds'] = monotonic - started
      @receipt
    end

    private

    def observe(index, started, scheduled)
      key = "soak:pressure:#{@id}:probe:#{index}"
      sample = { 'scheduled_offset_seconds' => scheduled, 'observed_offset_seconds' => monotonic - started }
      sample['initial'] = probe(key, started, sample)
      sample['refill'] = @refill.call if sample['initial'] == 'accepted'
      sample['final'] = sample['initial'] == 'refused' ? 'refused' : probe(key, started, sample)
      sample['finished_offset_seconds'] = monotonic - started
      sample
    rescue BudgetExceeded => e
      sample.merge('final' => 'unproved', 'error' => e.message, 'finished_offset_seconds' => monotonic - started)
    end

    def probe(key, started, sample)
      sample['probe_started_offset_seconds'] = monotonic - started
      begin
        @control.call('SET', key, 'new')
        'accepted'
      rescue RedisClient::CommandError => e
        raise unless e.message.match?(/out of memory|\AOOM/i)

        'refused'
      ensure
        sample['probe_finished_offset_seconds'] = monotonic - started
      end
    ensure
      @control.call('DEL', key)
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
