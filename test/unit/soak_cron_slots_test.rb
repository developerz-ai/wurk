# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../bench/soak/cron_slots'

class SoakCronSlotsTest < Wurk::Test::UnitCase
  def test_mature_slots_require_exact_fire_or_skip_evidence
    events = [
      { slot: 60, outcome: :accepted, jid: 'j1' },
      { slot: 60, outcome: :ran, jid: 'j1' },
      { slot: 120, outcome: :skipped },
      { slot: 240, outcome: :ran, jid: 'j4' }
    ]
    report = WurkSoak::CronSlots.new(started_at: 1, stopped_at: 250, grace: 30, events:).call

    assert_equal [60, 120, 180], report.fetch(:expected)
    assert_equal [180], report.fetch(:missing)
    assert_equal [240], report.fetch(:within_grace)
    refute report.fetch(:balanced)
  end

  def test_a_skip_and_two_distinct_accepted_jobs_are_never_collapsed
    events = [
      { slot: 60, outcome: :accepted, jid: 'j1' }, { slot: 60, outcome: :accepted, jid: 'j2' },
      { slot: 120, outcome: :skipped }, { slot: 120, outcome: :ran, jid: 'j3' }
    ]
    report = WurkSoak::CronSlots.new(started_at: 1, stopped_at: 178, grace: 30, events:).call

    assert_equal [60, 120], report.fetch(:conflicts)
    refute report.fetch(:balanced)
  end

  def test_a_start_proves_a_push_landed_without_an_enqueue_ack
    events = [{ slot: 120, outcome: :ran, jid: 'j2' }]
    report = WurkSoak::CronSlots.new(started_at: 60, stopped_at: 151, grace: 30, events:).call

    assert_equal [120], report.fetch(:fired)
    assert report.fetch(:balanced)
  end

  def test_conflicts_are_reported_even_before_the_grace_deadline
    events = [{ slot: 120, outcome: :accepted, jid: 'j1' }, { slot: 120, outcome: :ran, jid: 'j2' }]
    report = WurkSoak::CronSlots.new(started_at: 60, stopped_at: 125, grace: 30, events:).call

    assert_equal [120], report.fetch(:within_grace)
    assert_equal [120], report.fetch(:conflicts)
    assert_empty report.fetch(:missing)
    refute report.fetch(:balanced)
  end
end
