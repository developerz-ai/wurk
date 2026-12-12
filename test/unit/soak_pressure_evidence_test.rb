# frozen_string_literal: true

require_relative '../test_helper'
require 'open3'
require_relative '../../bench/soak/ledger'
require_relative '../../bench/soak/pressure_evidence'
require_relative '../../bench/soak/run'

class SoakPressureEvidenceTest < Wurk::Test::UnitCase
  def test_a_complete_sequence_reports_samples_and_explicit_between_probe_gaps
    result = evaluate(window)
    details = result.fetch(:windows).first

    assert result.fetch(:sampled_refusal_complete)
    refute result.fetch(:continuous_refusal_proven)
    assert_equal 20, details.fetch('between_final_probes_seconds').size
    assert_in_delta 1.03, details.fetch('max_sample_gap_seconds')
    assert_empty details.fetch('writable_observations_seconds')
    assert_in_delta 0.12, details.fetch('uncovered_tail_seconds')
    assert_in_delta 0.07, details.fetch('uncovered_head_seconds')
  end

  def test_boot_refuses_a_previous_runs_ledger
    Dir.mktmpdir('pressure-old-ledger') do |dir|
      path = File.join(dir, 'ledger.tsv')
      File.write(path, 'previous evidence')
      runner = WurkSoak::Run.allocate
      runner.instance_variable_set(:@out, dir)

      assert_raises(Errno::EEXIST) { runner.send(:boot) }
      assert_equal 'previous evidence', File.read(path)
    end
  end

  def test_cap_duration_without_samples_is_not_refusal_evidence
    result = WurkSoak::PressureEvidence.new([], expected_windows: 1).call

    refute result.fetch(:sampled_refusal_complete)
    assert_empty result.fetch(:windows)
  end

  def test_an_accepted_final_probe_refuses_a_green_window
    data = window
    data.fetch('samples')[10]['final'] = 'accepted'

    refute evaluate(data).fetch(:sampled_refusal_complete)
  end

  def test_repaired_writable_samples_remain_visible_without_claiming_continuity
    data = window
    data.fetch('samples')[10]['initial'] = 'accepted'
    data.fetch('samples')[10]['refill'] = { 'writes' => 3, 'bytes' => 528_640 }
    result = evaluate(data)

    assert result.fetch(:sampled_refusal_complete)
    assert_equal [10.03], result.fetch(:windows).first.fetch('writable_observations_seconds')
    refute result.fetch(:continuous_refusal_proven)
  end

  def test_a_long_unobserved_gap_is_incomplete_even_with_twenty_one_refusals
    data = window
    data.fetch('samples').drop(10).each do |sample|
      sample['observed_offset_seconds'] += 2.1
      sample['finished_offset_seconds'] += 2.1
      sample['probe_started_offset_seconds'] += 2.1
      sample['probe_finished_offset_seconds'] += 2.1
    end
    data['cap_observed_seconds'] = 23
    result = evaluate(data)

    refute result.fetch(:sampled_refusal_complete)
    assert_operator result.fetch(:windows).first.fetch('max_sample_gap_seconds'), :>, 2
  end

  def test_unsampled_cap_setup_and_trailing_time_cannot_be_hidden_by_a_complete_sample_count
    late = window.merge('sample_start_after_cap_seconds' => 3, 'cap_observed_seconds' => 23.2)
    trailing = window.merge('cap_observed_seconds' => 23.2)

    refute evaluate(late).fetch(:sampled_refusal_complete)
    refute evaluate(trailing).fetch(:sampled_refusal_complete)
  end

  def test_two_endpoint_refusals_do_not_prove_the_unsampled_middle
    data = window
    data['samples'] = data.fetch('samples').values_at(0, 20)

    refute evaluate(data).fetch(:sampled_refusal_complete)
  end

  def test_missing_completion_duplicate_window_and_failed_restoration_refuse_completion
    data = window
    start = event('store_pressure_start')
    ending = event('store_pressure_end', data)

    refute WurkSoak::PressureEvidence.new([start], expected_windows: 1).call.fetch(:sampled_refusal_complete)
    refute WurkSoak::PressureEvidence.new([start, ending, ending],
                                          expected_windows: 1).call.fetch(:sampled_refusal_complete)
    data['restored'] = false

    refute evaluate(data).fetch(:sampled_refusal_complete)
  end

  def test_incremental_book_preserves_start_and_raw_sample_receipt
    Dir.mktmpdir('pressure-book') do |dir|
      path = File.join(dir, 'ledger.tsv')
      File.write(path, "store_pressure_start\t1\t1\towned\tstore_full\t-\n")
      book = WurkSoak::Ledger::Book.new(path).ingest!
      File.open(path, 'a') { |file| file.puts("store_pressure_end\t2\t1\towned\tstore_full\t#{JSON.generate(window)}") }
      book.ingest!
      result = WurkSoak::PressureEvidence.new(book.pressure_events, expected_windows: 1).call

      assert result.fetch(:sampled_refusal_complete)
      assert_equal 21, result.fetch(:windows).first.fetch('samples').size
    end
  end

  def test_workflow_verifier_recomputes_samples_from_the_raw_ledger
    Dir.mktmpdir('pressure-cli') do |dir|
      path = File.join(dir, 'ledger.tsv')
      prefix = "chaos\t1\t1\tport\tstore_full\t20\nstore_pressure_start\t1\t1\towned\tstore_full\t-\n"
      verifier = File.expand_path('../../bench/soak/pressure_evidence.rb', __dir__)
      File.write(path, prefix + "store_pressure_end\t2\t1\towned\tstore_full\t#{JSON.generate(window)}\n")
      output, status = Open3.capture2e(RbConfig.ruby, verifier, path)

      assert_predicate status, :success?
      assert JSON.parse(output).fetch('sampled_refusal_complete')
      File.write(path, "chaos\t1\t1\tport\tstore_full\t20\nstore_full_end\t21\t1\tport\tstore_full\t20\n")
      output, status = Open3.capture2e(RbConfig.ruby, verifier, path)

      refute_predicate status, :success?
      refute JSON.parse(output).fetch('sampled_refusal_complete')
    end
  end

  def test_sampled_refusal_cannot_clear_an_existing_missing_callback_verdict
    events = [event('store_pressure_start'), event('store_pressure_end', window)]
    chaos = WurkSoak::Ledger::Event.new('chaos', 1, 1, 'port', 'store_full', '20')
    book = Struct.new(:chaos, :pressure_events).new([chaos], events)
    opts = { backend: 'dragonfly', chaos: ['store_full'] }
    verdict = { balanced: false, batches: { missing: ['known-parent-callback'] }, lost: [] }
    result = WurkSoak::PressureEvidence.for_run(opts, book, verdict)

    assert result.fetch(:sampled_refusal_complete)
    refute verdict.fetch(:balanced)
    assert_equal ['known-parent-callback'], verdict.fetch(:batches).fetch(:missing)
  end

  private

  def evaluate(data)
    events = [event('store_pressure_start'), event('store_pressure_end', data)]
    WurkSoak::PressureEvidence.new(events, expected_windows: 1).call
  end

  def event(name, data = nil)
    WurkSoak::Ledger::Event.new(name, 1, 1, 'owned', 'store_full', data ? JSON.generate(data) : '-')
  end

  def window
    { 'id' => 'owned', 'requested_seconds' => 20, 'sample_interval_seconds' => 1.0,
      'max_allowed_gap_seconds' => 2.0, 'cap_observed_seconds' => 20.2, 'restored' => true,
      'sample_start_after_cap_seconds' => 0.05,
      'samples' => (0..20).map do |index|
        scheduled = index.zero? ? 0 : index + 0.02
        { 'scheduled_offset_seconds' => scheduled, 'observed_offset_seconds' => scheduled + 0.01,
          'finished_offset_seconds' => scheduled + 0.02, 'probe_started_offset_seconds' => scheduled + 0.01,
          'probe_finished_offset_seconds' => scheduled + 0.02, 'initial' => 'refused', 'final' => 'refused' }
      end }
  end
end
