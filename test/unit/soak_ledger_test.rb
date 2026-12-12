# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require_relative '../../bench/soak/ledger'

# The soak's verdict is only as good as its bookkeeping: a ledger that calls a
# lost jid balanced, or waves an unexplained duplicate through, proves nothing.
# Each case writes the lines the harness would and checks what the verdict
# makes of them.
class SoakLedgerTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    super
    @dir = Dir.mktmpdir('soak-ledger')
    @path = File.join(@dir, 'ledger.tsv')
  end

  def teardown
    FileUtils.rm_rf(@dir)
    super
  end

  def test_every_push_completed_once_is_balanced
    write %w[push 1.0 10 j1 plain], %w[run 1.1 20 j1 plain], %w[done 1.2 20 j1 plain]

    verdict = judge

    assert verdict[:balanced]
    assert_equal 1, verdict[:completed]
    assert_empty verdict[:lost]
  end

  def test_a_push_that_never_completed_is_lost
    write %w[push 1.0 10 j1 plain], %w[run 1.1 20 j1 plain]

    verdict = judge

    refute verdict[:balanced]
    assert_equal %w[j1], verdict[:lost]
  end

  def test_a_job_in_the_dead_set_is_reported_not_lost
    write %w[push 1.0 10 j1 limited]

    verdict = judge(dead: { 'j1' => 'rate_limited: limit reached' })

    assert verdict[:balanced]
    assert_equal({ 'j1' => 'rate_limited: limit reached' }, verdict[:dead])
  end

  def test_lossy_drops_show_up_as_lost
    write %w[push 1.0 10 j1 plain], %w[drop 1.1 20 j1 plain]

    verdict = judge

    refute verdict[:balanced]
    assert_equal 1, verdict[:lossy_drops]
    assert_equal %w[j1], verdict[:lost]
  end

  def test_a_second_completion_after_its_process_was_killed_is_the_deferred_ack_window
    write %w[push 1.0 10 j1 plain], %w[done 2.0 20 j1 plain], %w[chaos 2.5 10 20 kill9],
          %w[done 4.0 30 j1 plain]

    dups = judge[:duplicates]

    assert_equal 1, dups[:by_window].dig('deferred_ack', :count)
    assert_empty dups[:unattributed]
  end

  # The second completion came first, so a later kill cannot have swallowed
  # the first one's ACK.
  def test_a_kill_after_the_second_completion_does_not_explain_a_duplicate
    write %w[push 1.0 10 j1 plain], %w[done 2.0 20 j1 plain], %w[done 4.0 30 j1 plain],
          %w[chaos 5.0 10 20 kill9]

    verdict = judge

    refute verdict[:balanced]
    assert_equal %w[j1], verdict[:duplicates][:unattributed]
  end

  def test_a_kill_of_another_process_does_not_explain_a_plain_duplicate
    write %w[push 1.0 10 j1 plain], %w[done 2.0 20 j1 plain], %w[chaos 2.5 10 99 kill9],
          %w[done 4.0 30 j1 plain]

    verdict = judge

    refute verdict[:balanced]
    assert_equal %w[j1], verdict[:duplicates][:unattributed]
  end

  def test_a_duplicate_across_a_redis_outage_is_attributed_to_it
    write %w[push 1.0 10 j1 plain], %w[done 2.0 20 j1 plain], %w[outage_start 3.0 10],
          %w[outage_end 4.0 10], %w[done 40.0 20 j1 plain]

    assert_equal 1, judge[:duplicates][:by_window].dig('redis_outage', :count)
  end

  def test_a_scheduled_duplicate_near_any_kill_is_the_scheduler_lease
    write %w[push 1.0 10 j1 scheduled], %w[chaos 5.0 10 99 kill9], %w[done 20.0 20 j1 scheduled],
          %w[done 50.0 30 j1 scheduled]

    assert_equal 1, judge[:duplicates][:by_window].dig('scheduler_lease', :count)
  end

  def test_a_run_nobody_pushed_is_unledgered_unless_cron_fired_it
    write %w[run 1.0 20 jx plain], %w[done 1.1 20 jx plain], %w[run 1.0 20 jc cron], %w[done 1.1 20 jc cron]

    verdict = judge

    refute verdict[:balanced]
    assert_equal %w[jx], verdict[:unledgered]
    assert_equal({ fired: 1, completed: 1, completed_twice: 0 }, verdict[:cron])
  end

  def test_a_push_that_raised_but_ran_is_accepted_not_unledgered
    write %w[push_err 1.0 10 j1 plain RedisClient::ConnectionError], %w[run 2.0 20 j1 plain],
          %w[done 2.1 20 j1 plain]

    verdict = judge

    assert verdict[:balanced]
    assert_equal({ total: 1, accepted_anyway: 1 }, verdict[:push_errors])
  end

  def test_a_batch_without_its_success_callback_is_missing
    write %w[batch 1.0 10 b1 batch -], %w[batch 1.0 10 b2 batch b1], %w[cb 5.0 20 b2 success b1]

    verdict = judge

    refute verdict[:balanced]
    assert_equal %w[b1], verdict[:batches][:missing]
  end

  def test_a_parent_callback_before_its_child_is_out_of_order
    write %w[batch 1.0 10 b1 batch -], %w[batch 1.0 10 b2 batch b1], %w[cb 4.0 20 b1 success -],
          %w[cb 5.0 20 b2 success b1]

    verdict = judge

    refute verdict[:balanced]
    assert_equal %w[b1], verdict[:batches][:out_of_order]
  end

  def test_a_leaked_unique_push_is_not_balanced
    write %w[push 1.0 10 j1 unique], %w[push 1.0 10 j2 unique], %w[uniq_leak 1.0 10 j2 unique],
          %w[done 5.0 20 j1 unique], %w[done 5.0 20 j2 unique]

    verdict = judge

    refute verdict[:balanced]
    assert_equal({ rejected: 0, leaked: 1 }, verdict[:unique])
  end

  def test_reruns_count_attempts_beyond_the_first
    write %w[push 1.0 10 j1 retry], %w[run 1.1 20 j1 retry], %w[run 3.0 20 j1 retry], %w[done 3.1 20 j1 retry]

    assert_equal 1, judge[:reruns]
  end

  def test_ingest_keeps_a_partial_line_for_the_next_read
    File.write(@path, "push\t1.0\t10\tj1\tplain\t-\npush\t1.0\t10\tj2")
    book = WurkSoak::Ledger::Book.new(@path).ingest!

    assert_equal %w[j1], book.pushes.keys

    File.write(@path, "\tplain\t-\n", mode: 'a')
    book.ingest!

    assert_equal %w[j1 j2], book.pushes.keys
  end

  def test_record_appends_one_tab_separated_line_per_event
    saved = ENV.fetch('SOAK_LEDGER', nil)
    ENV['SOAK_LEDGER'] = @path
    WurkSoak::Ledger.record('push', 'j1', 'plain')
    WurkSoak::Ledger.record('chaos', 42, 'kill9', 'age=70')
    saved ? ENV['SOAK_LEDGER'] = saved : ENV.delete('SOAK_LEDGER')
    lines = File.readlines(@path, chomp: true).map { |l| l.split("\t") }

    assert_equal([%w[push j1 plain -], %w[chaos 42 kill9 age=70]], lines.map { |l| [l[0], *l[3..]] })
    assert_equal [::Process.pid.to_s], lines.map { |l| l[2] }.uniq
  end

  def test_retry_false_rejects_a_fifth_start_even_when_the_job_commits
    rows = [%w[push 1 1 j1 no_retry]]
    5.times { |index| rows << ['run', index + 2, 2, 'j1', 'no_retry'] }
    write(*rows, %w[commit 8 2 j1 no_retry], %w[done 9 2 j1 no_retry])

    refute judge[:balanced]
    assert_equal ['j1'], judge[:no_retry][:over_attempt_limit]
  end

  def test_retry_false_allows_four_starts_and_requires_its_commit_evidence
    rows = [%w[push 1 1 j1 no_retry]]
    4.times { |index| rows << ['run', index + 2, 2, 'j1', 'no_retry'] }
    write(*rows, %w[commit 7 2 j1 no_retry], %w[done 8 2 j1 no_retry])

    assert judge[:balanced]
    assert_equal 4, judge[:no_retry][:max_starts]
    assert_empty judge[:no_retry][:missing_commits]
  end

  def test_retry_false_completion_without_commit_evidence_is_not_balanced
    write %w[push 1 1 j1 no_retry], %w[run 2 2 j1 no_retry], %w[done 3 2 j1 no_retry]

    refute judge[:balanced]
    assert_equal ['j1'], judge[:no_retry][:missing_commits]
  end

  def test_native_digest_overlap_is_rejected_even_when_both_jobs_finish
    write %w[push 1 1 j1 native_runtime], %w[push 1 1 j2 native_runtime],
          %w[run 2 2 j1 native_runtime], %w[body_start 2 2 a1 native_runtime digest|j1],
          %w[run 3 3 j2 native_runtime],
          %w[body_start 3 3 a2 native_runtime digest|j2],
          %w[body_finish 4 2 a1 native_runtime digest|j1], %w[done 4 2 j1 native_runtime],
          %w[body_finish 5 3 a2 native_runtime digest|j2], %w[done 5 3 j2 native_runtime]

    refute judge[:balanced]
    assert_equal 1, judge[:native][:overlaps].size
  end

  def test_native_sequential_digest_runs_remain_balanced
    write %w[push 1 1 j1 native_until], %w[push 1 1 j2 native_until],
          %w[run 2 2 j1 native_until], %w[body_start 2 2 a1 native_until digest|j1],
          %w[body_finish 3 2 a1 native_until digest|j1], %w[done 3 2 j1 native_until],
          %w[run 4 3 j2 native_until], %w[body_start 4 3 a2 native_until digest|j2],
          %w[body_finish 5 3 a2 native_until digest|j2], %w[done 5 3 j2 native_until]

    assert judge[:balanced]
    assert_empty judge[:native][:overlaps]
    assert_equal 2, judge[:native][:attempts]
  end

  def test_native_unfinished_body_is_reported_as_unknown_not_assumed_finished
    write %w[push 1 1 j1 native_until], %w[run 2 2 j1 native_until],
          %w[body_start 2 2 a1 native_until digest|j1], %w[done 3 2 j1 native_until]

    refute judge[:balanced]
    assert_equal ['a1'], judge[:native][:unfinished]
  end

  def test_native_attempt_is_closed_by_confirmed_worker_reap_before_replay
    write %w[push 1 1 j1 native_runtime], %w[body_start 2 2 a1 native_runtime digest|j1],
          %w[run 2 2 j1 native_runtime], %w[chaos 3 1 2 kill9], %w[child_reaped 4 5 2 worker],
          %w[body_start 5 3 a2 native_runtime digest|j1], %w[run 5 3 j1 native_runtime],
          %w[done 6 3 j1 native_runtime], %w[body_finish 6 3 a2 native_runtime digest|j1]

    assert judge[:balanced]
    assert_equal ['a1'], judge[:native][:interrupted]
    assert_empty judge[:native][:overlaps]
  end

  def test_signaling_a_worker_without_reaping_it_does_not_close_its_attempt
    write %w[push 1 1 j1 native_runtime], %w[body_start 2 2 a1 native_runtime digest|j1],
          %w[run 2 2 j1 native_runtime], %w[chaos 3 1 2 kill9], %w[child_reaped 4 5 9 worker],
          %w[body_start 5 3 a2 native_runtime digest|j1], %w[run 5 3 j1 native_runtime],
          %w[done 6 3 j1 native_runtime], %w[body_finish 6 3 a2 native_runtime digest|j1]

    refute judge[:balanced]
    assert_equal ['a1'], judge[:native][:unfinished]
    assert_equal [%w[a1 a2 digest]], judge[:native][:overlaps]
  end

  def test_native_different_digests_can_overlap
    write %w[push 1 1 j1 native_runtime], %w[push 1 1 j2 native_runtime],
          %w[run 2 2 j1 native_runtime], %w[body_start 2 2 a1 native_runtime first|j1],
          %w[run 3 3 j2 native_runtime], %w[body_start 3 3 a2 native_runtime second|j2],
          %w[body_finish 4 2 a1 native_runtime first|j1], %w[done 4 2 j1 native_runtime],
          %w[body_finish 5 3 a2 native_runtime second|j2], %w[done 5 3 j2 native_runtime]

    assert judge[:balanced]
    assert_empty judge[:native][:overlaps]
  end

  def test_native_reschedule_accounts_for_the_actual_accepted_successor
    write %w[push 1 1 j1 native_runtime], %w[push 2 2 j2 native_runtime],
          %w[handoff 2 2 j1 native_runtime j2], %w[run 3 3 j2 native_runtime],
          %w[body_start 3 3 a2 native_runtime digest|j2],
          %w[body_finish 4 3 a2 native_runtime digest|j2], %w[done 4 3 j2 native_runtime]

    assert judge[:balanced]
    assert_equal 1, judge[:rescheduled][:count]
    assert_empty judge[:rescheduled][:invalid]
  end

  def test_retry_free_push_error_with_observed_starts_cannot_hide_the_fifth_attempt
    rows = [%w[push_err 1 1 j1 no_retry RedisClient::ConnectionError]]
    5.times { |index| rows << ['run', index + 2, 2, 'j1', 'no_retry'] }
    write(*rows, %w[commit 8 2 j1 no_retry], %w[done 9 2 j1 no_retry])

    refute judge[:balanced]
    assert_equal ['j1'], judge[:no_retry][:over_attempt_limit]
  end

  def test_native_handoff_replay_after_worker_death_accounts_for_both_successors
    write %w[push 1 1 j1 native_runtime], %w[push 2 2 j2 native_runtime],
          %w[handoff 2 2 j1 native_runtime j2], %w[chaos 3 1 2 kill9],
          %w[push 4 3 j3 native_runtime], %w[handoff 4 3 j1 native_runtime j3],
          %w[run 5 4 j2 native_runtime], %w[body_start 5 4 a2 native_runtime digest|j2],
          %w[body_finish 6 4 a2 native_runtime digest|j2], %w[done 6 4 j2 native_runtime],
          %w[run 7 4 j3 native_runtime], %w[body_start 7 4 a3 native_runtime digest|j3],
          %w[body_finish 8 4 a3 native_runtime digest|j3], %w[done 8 4 j3 native_runtime]

    assert judge[:balanced]
    assert_equal 2, judge[:rescheduled][:count]
    assert_equal 1, judge[:duplicates][:by_window].dig('deferred_ack', :count)
  end

  def test_native_second_successor_without_a_replay_window_fails
    write %w[push 1 1 j1 native_runtime], %w[push 2 2 j2 native_runtime],
          %w[handoff 2 2 j1 native_runtime j2], %w[push 4 3 j3 native_runtime],
          %w[handoff 4 3 j1 native_runtime j3], %w[done 6 4 j2 native_runtime],
          %w[done 8 4 j3 native_runtime]

    refute judge[:balanced]
    assert_equal ['j1'], judge[:duplicates][:unattributed]
  end

  def test_parent_callback_reenqueue_requires_confirmed_death_of_the_first_enqueuer
    write %w[batch 1 1 parent batch -], %w[cb_enqueue_attempt 2 2 callback1 success parent|child],
          %w[child_reaped 3 1 2 worker], %w[cb_enqueue_attempt 4 3 callback2 success parent|child],
          %w[cb 5 4 parent success -|callback1], %w[cb 6 4 parent success -|callback2]

    assert judge[:balanced]
    assert_equal 1, judge[:duplicates][:by_window].dig('batch_callback_reenqueue', :count)
  end

  def test_callback_reenqueue_does_not_excuse_running_either_callback_job_twice
    write %w[batch 1 1 parent batch -], %w[cb_enqueue_attempt 2 2 callback1 success parent|child],
          %w[child_reaped 3 1 2 worker], %w[cb_enqueue_attempt 4 3 callback2 success parent|child],
          %w[cb 5 4 parent success -|callback1], %w[cb 6 4 parent success -|callback2],
          %w[cb 7 4 parent success -|callback1]

    refute judge[:balanced]
    assert_equal ['parent'], judge[:duplicates][:unattributed]
    assert_equal 1, judge[:duplicates][:by_window].dig('batch_callback_reenqueue', :count)
  end

  def test_native_handoff_and_completion_for_same_job_require_replay_evidence
    write %w[push 1 1 j1 native_runtime], %w[push 2 2 j2 native_runtime],
          %w[handoff 2 2 j1 native_runtime j2], %w[done 4 3 j1 native_runtime],
          %w[done 5 3 j2 native_runtime]

    refute judge[:balanced]
    assert_equal ['j1'], judge[:duplicates][:unattributed]
  end

  def test_parent_callback_reenqueue_with_unrelated_source_job_is_unattributed
    write %w[batch 1 1 parent batch -], %w[cb_enqueue_attempt 2 2 callback1 success parent|child],
          %w[child_reaped 3 1 2 worker], %w[cb_enqueue_attempt 4 3 callback2 success parent|other],
          %w[cb 5 4 parent success -|callback1], %w[cb 6 4 parent success -|callback2]

    refute judge[:balanced]
    assert_equal ['parent'], judge[:duplicates][:unattributed]
  end

  def test_parent_callback_reenqueue_with_only_a_kill_request_is_unattributed
    write %w[batch 1 1 parent batch -], %w[cb_enqueue_attempt 2 2 callback1 success parent|child],
          %w[chaos 3 1 2 kill9], %w[cb_enqueue_attempt 4 3 callback2 success parent|child],
          %w[cb 5 4 parent success -|callback1], %w[cb 6 4 parent success -|callback2]

    refute judge[:balanced]
    assert_equal ['parent'], judge[:duplicates][:unattributed]
  end

  def test_native_handoff_does_not_hide_an_unrecorded_successor
    write %w[push 1 1 j1 native_runtime], %w[handoff 2 2 j1 native_runtime missing]

    refute judge[:balanced]
    assert_equal ['j1'], judge[:lost]
    assert_equal ['j1'], judge[:rescheduled][:invalid]
  end

  def test_native_handoff_cycles_do_not_hide_lost_jobs
    write %w[push 1 1 j1 native_runtime], %w[push 1 1 j2 native_runtime],
          %w[handoff 2 2 j1 native_runtime j2], %w[handoff 3 2 j2 native_runtime j1]

    refute judge[:balanced]
    refute_empty judge[:rescheduled][:invalid]
  end

  def test_native_overlap_uses_append_order_even_when_wall_clock_moves_backwards
    write %w[push 1 1 j1 native_runtime], %w[push 1 1 j2 native_runtime],
          %w[body_start 120 2 a1 native_runtime digest|j1], %w[body_start -120 3 a2 native_runtime digest|j2],
          %w[body_finish 121 2 a1 native_runtime digest|j1], %w[body_finish -119 3 a2 native_runtime digest|j2],
          %w[done 122 2 j1 native_runtime], %w[done -118 3 j2 native_runtime]

    refute judge[:balanced]
    assert_equal 1, judge[:native][:overlaps].size
  end

  def test_native_handoff_preserves_accepted_despite_push_error_evidence
    write %w[push_err 1 1 j1 native_runtime RedisClient::ConnectionError], %w[push 2 2 j2 native_runtime],
          %w[handoff 2 2 j1 native_runtime j2], %w[run 3 3 j2 native_runtime],
          %w[body_start 3 3 a2 native_runtime digest|j2],
          %w[body_finish 4 3 a2 native_runtime digest|j2], %w[done 4 3 j2 native_runtime]

    assert judge[:balanced]
    assert_empty judge[:rescheduled][:invalid]
  end

  def test_native_lost_successor_still_fails_the_existing_loss_verdict
    write %w[push 1 1 j1 native_runtime], %w[push 2 2 j2 native_runtime], %w[handoff 2 2 j1 native_runtime j2]

    refute judge[:balanced]
    assert_equal ['j2'], judge[:lost]
  end

  def test_native_body_instrumentation_cannot_be_removed_to_obtain_a_green_verdict
    write %w[push 1 1 j1 native_until], %w[run 2 2 j1 native_until], %w[done 3 2 j1 native_until]

    refute judge[:balanced]
    assert_equal ['j1'], judge[:native][:missing_evidence]
  end

  def test_native_scheduled_replay_keeps_the_existing_documented_lease_window
    write %w[push 1 1 j1 native_until], %w[run 2 2 j1 native_until],
          %w[body_start 2 2 a1 native_until digest|j1], %w[body_finish 3 2 a1 native_until digest|j1],
          %w[done 3 2 j1 native_until], %w[chaos 4 1 2 parent_kill9], %w[run 30 3 j1 native_until],
          %w[body_start 30 3 a2 native_until digest|j1], %w[body_finish 31 3 a2 native_until digest|j1],
          %w[done 31 3 j1 native_until]

    assert judge[:balanced]
    assert_equal 1, judge[:duplicates][:by_window].dig('scheduler_lease', :count)
  end

  private

  def write(*rows)
    File.write(@path, rows.map { |r| "#{(r + (['-'] * (6 - r.size))).join("\t")}\n" }.join)
  end

  def judge(dead: {})
    WurkSoak::Ledger::Verdict.new(WurkSoak::Ledger::Book.new(@path).ingest!, dead: dead).to_h
  end
end
