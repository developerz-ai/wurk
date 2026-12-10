# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../bench/soak/pressure_sampler'
require_relative '../../bench/soak/pressure_evidence'
require_relative '../../bench/soak/chaos'

# A deterministic probe boundary models drain/refill timing. Native refusal,
# restoration and the observed allocator-dependent drain case have separate proofs.
class SoakPressureSamplerTest < Wurk::Test::UnitCase
  def test_drain_becomes_visible_and_refill_restores_the_next_sample
    state = { refused: true, now: 0.0, refills: 0 }
    sampler = sampler_for(state) do
      state[:refills] += 1
      state[:refused] = true
      { 'writes' => 1, 'bytes' => 256 }
    end
    receipt = sampler.call(duration: 2) do |sample|
      state[:refused] = false if sample.fetch('scheduled_offset_seconds').zero?
    end

    assert_equal 1, state.fetch(:refills)
    assert_equal(%w[refused accepted refused], receipt.fetch('samples').map { |sample| sample.fetch('initial') })
    assert(receipt.fetch('samples').all? { |sample| sample.fetch('final') == 'refused' })
  end

  def test_missing_refill_cannot_hide_a_writable_sample
    state = { refused: true, now: 0.0 }
    sampler = sampler_for(state) { { 'writes' => 0, 'bytes' => 0 } }
    receipt = sampler.call(duration: 2) do |sample|
      state[:refused] = false if sample.fetch('scheduled_offset_seconds').zero?
    end

    assert_equal 'accepted', receipt.fetch('samples').last.fetch('final')
    assert_equal 2, receipt.fetch('samples').size
    assert_operator receipt.fetch('sample_window_seconds'), :<, 2
  end

  def test_budget_exhaustion_remains_unproved_and_stops_sampling
    state = { refused: false, now: 0.0 }
    sampler = sampler_for(state) { raise WurkSoak::PressureSampler::BudgetExceeded, 'exhausted' }
    receipt = sampler.call(duration: 2)

    assert_equal 'unproved', receipt.fetch('samples').first.fetch('final')
    assert_equal 'exhausted', receipt.fetch('samples').first.fetch('error')
    assert_equal 1, receipt.fetch('samples').size
  end

  def test_initial_refill_time_does_not_shorten_the_span_between_refusal_observations
    state = { refused: false, now: 0.0 }
    sampler = sampler_for(state) do
      state[:now] += 0.25
      state[:refused] = true
      { 'writes' => 1, 'bytes' => 256 }
    end
    receipt = sampler.call(duration: 2)
    samples = receipt.fetch('samples')

    assert_equal([0, 1.25, 2.25], samples.map { |sample| sample.fetch('scheduled_offset_seconds') })
    assert_operator samples.last.fetch('observed_offset_seconds') - samples.first.fetch('finished_offset_seconds'),
                    :>=, 2
  end

  private

  def sampler_for(state, &refill)
    sampler = WurkSoak::PressureSampler.new(nil, refill:, cap_bytes: 32 * 1024 * 1024, cap_started_at: 0)
    sampler.define_singleton_method(:monotonic) { state.fetch(:now) }
    sampler.define_singleton_method(:sleep) { |seconds| state[:now] += seconds }
    sampler.define_singleton_method(:probe) { |_key| state.fetch(:refused) ? 'refused' : 'accepted' }
    sampler
  end
end

class SoakPressureFailureTest < Wurk::Test::UnitCase
  class FailedSampler
    def id = 'failed-owned-window'
    def receipt = { 'samples' => [] }
    def call = raise(RedisClient::ConnectionError, 'synthetic probe EOF')
  end

  class FailedRestore
    def port = 1234

    def with_store_full
      yield FailedSampler.new
    ensure
      raise 'synthetic restore ownership failure'
    end
  end

  def test_partial_window_preserves_probe_and_restore_errors_without_becoming_complete
    previous = ENV.fetch('SOAK_LEDGER', nil)
    Dir.mktmpdir('pressure-failure') do |directory|
      ENV['SOAK_LEDGER'] = File.join(directory, 'ledger.tsv')
      chaos = WurkSoak::Chaos.new(swarm: nil, redis: FailedRestore.new, ops: ['store_full'], interval: 1)
      error = assert_raises(RuntimeError) { chaos.store_full }
      book = WurkSoak::Ledger::Book.new(ENV.fetch('SOAK_LEDGER')).ingest!
      result = WurkSoak::PressureEvidence.new(book.pressure_events, expected_windows: 1).call
      failure = result.fetch(:failed_windows).first

      assert_equal 'synthetic restore ownership failure', error.message
      classes = failure.fetch('errors').map { |cause| cause.fetch('class') }

      assert_equal %w[RuntimeError RedisClient::ConnectionError], classes
      refute result.fetch(:sampled_refusal_complete)
      assert_equal 0, result.fetch(:completed_windows)
      refute failure.fetch('error_chain_truncated')
    end
  ensure
    previous ? ENV['SOAK_LEDGER'] = previous : ENV.delete('SOAK_LEDGER')
  end
end
