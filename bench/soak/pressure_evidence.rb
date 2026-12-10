# frozen_string_literal: true

require 'json'
require_relative 'pressure_sampler'

module WurkSoak
  # Evaluates the raw samples shared by the report and the workflow. Gaps are
  # explicitly unobserved; even a complete sample sequence proves no continuity.
  class PressureEvidence
    def self.for_run(opts, book, verdict)
      return unless opts[:backend] == 'dragonfly' && opts[:chaos].include?('store_full')

      expected = book.chaos.count { |event| event.kind == 'store_full' }
      result = new(book.pressure_events, expected_windows: expected).call
      verdict[:balanced] &&= result.fetch(:sampled_refusal_complete)
      result
    end

    def initialize(events, expected_windows:, minimum_seconds: 20)
      @events = events
      @expected_windows = expected_windows
      @minimum_seconds = minimum_seconds
    end

    def call
      starts = @events.select { |event| event.event == 'store_pressure_start' }.map(&:id)
      endings = @events.select { |event| event.event == 'store_pressure_end' }
      failures = @events.filter_map do |event|
        JSON.parse(event.extra) if event.event == 'store_pressure_failed'
      end
      windows = endings.map { |event| evaluate(JSON.parse(event.extra), event.id) }
      { sampled_refusal_complete: matching_windows?(starts, endings, windows, failures),
        evidence: 'sampled_write_refusal', continuous_refusal_proven: false,
        expected_windows: @expected_windows, started_windows: starts.size, completed_windows: endings.size,
        windows: windows, failed_windows: failures }
    end

    private

    def matching_windows?(starts, endings, windows, failures)
      identifiers = endings.map(&:id)
      [failures.empty?, @expected_windows.positive?, starts.size == @expected_windows, starts.uniq == starts,
       identifiers.sort == starts.sort, identifiers.uniq == identifiers,
       windows.all? { |window| window.fetch('sampled_refusal_complete') }].all?
    end

    def evaluate(window, identifier)
      samples = window.fetch('samples')
      duration = window.fetch('requested_seconds')
      offsets = samples.map { |sample| sample.fetch('finished_offset_seconds') }
      intervals = offsets.each_cons(2).map { |left, right| [left, right] }
      gaps = intervals.map { |left, right| right - left }
      sample_start = window.fetch('sample_start_after_cap_seconds')
      head = sample_start + (offsets.first || duration)
      tail = window.fetch('cap_observed_seconds') - sample_start - (offsets.last || 0)
      complete = [window.fetch('id') == identifier, valid_policy?(window), valid_samples?(samples, offsets),
                  complete_coverage?(samples, window, offsets, gaps)].all?
      window.merge('sampled_refusal_complete' => complete, 'between_final_probes_seconds' => intervals,
                   'max_sample_gap_seconds' => gaps.max, 'uncovered_head_seconds' => head,
                   'probe_span_lower_bound_seconds' => probe_span(samples),
                   'uncovered_tail_seconds' => [tail, 0].max,
                   'writable_observations_seconds' => writable_offsets(samples))
    end

    def valid_policy?(window)
      duration = window.fetch('requested_seconds')
      [duration >= @minimum_seconds, duration <= PressureSampler::MAX_DURATION,
       window.fetch('sample_interval_seconds') == PressureSampler::INTERVAL,
       window.fetch('max_allowed_gap_seconds') == PressureSampler::MAX_GAP,
       window.fetch('cap_observed_seconds') >= duration, window.fetch('restored') == true].all?
    end

    def complete_coverage?(samples, window, offsets, gaps)
      duration = window.fetch('requested_seconds')
      sample_start = window.fetch('sample_start_after_cap_seconds')
      head = sample_start + (offsets.first || duration)
      tail = window.fetch('cap_observed_seconds') - sample_start - (offsets.last || 0)
      [samples.size == (duration / PressureSampler::INTERVAL).ceil + 1, sample_start >= 0,
       head.between?(0, PressureSampler::MAX_GAP), tail.between?(0, PressureSampler::MAX_GAP),
       probe_span(samples) >= duration, (gaps.max || Float::INFINITY) <= PressureSampler::MAX_GAP].all?
    end

    def valid_samples?(samples, offsets)
      [offsets.all? { |offset| offset.is_a?(Numeric) && offset.finite? && offset >= 0 },
       offsets.each_cons(2).all? { |left, right| right >= left },
       samples.each_with_index.all? { |sample, index| valid_sample?(sample, index, offsets.first || 0) }].all?
    end

    def valid_sample?(sample, index, first_finished)
      scheduled = index.zero? ? 0 : first_finished + (index * PressureSampler::INTERVAL)
      [sample.fetch('final') == 'refused', %w[accepted refused].include?(sample.fetch('initial')),
       sample.fetch('scheduled_offset_seconds') == scheduled,
       sample.fetch('observed_offset_seconds') >= sample.fetch('scheduled_offset_seconds'),
       sample.fetch('finished_offset_seconds') >= sample.fetch('observed_offset_seconds')].all?
    end

    def probe_span(samples)
      return 0 if samples.empty?

      samples.last.fetch('observed_offset_seconds') - samples.first.fetch('finished_offset_seconds')
    end

    def writable_offsets(samples)
      samples.filter_map do |sample|
        sample.fetch('observed_offset_seconds') if sample.fetch('initial') == 'accepted'
      end
    end
  end
end

if __FILE__ == $PROGRAM_NAME
  require_relative 'ledger'

  book = WurkSoak::Ledger::Book.new(ARGV.fetch(0)).ingest!
  expected = book.chaos.count { |event| event.kind == 'store_full' }
  result = WurkSoak::PressureEvidence.new(book.pressure_events, expected_windows: expected).call
  puts JSON.pretty_generate(result)
  exit(result.fetch(:sampled_refusal_complete) ? 0 : 1)
end
