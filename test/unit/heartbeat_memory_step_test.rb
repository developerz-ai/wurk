# frozen_string_literal: true

require_relative '../test_helper'

# Wurk::Heartbeat::MemoryStep on the figures a beat hands it.
class HeartbeatMemoryStepTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    super
    @log = StringIO.new
    config = Wurk::Configuration.new
    config.logger = ::Logger.new(@log, formatter: ->(severity, _, _, message) { "#{severity} #{message}\n" })
    @step = Wurk::Heartbeat::MemoryStep.new(config)
    @work = Wurk::Processor::SharedWorkState.new
  end

  def test_a_jump_names_the_jobs_in_flight_with_their_elapsed_time
    beat(785)
    start('t1', 'ReportJob', 'a1', ago: 37)
    beat(4809)

    assert_equal 1, lines.size
    assert_match(/\AWARN RSS jumped to 4809 MB .* never held more than 785 MB/, lines.first)
    assert_match(/Running now: ReportJob jid=a1 \(started 3[78]s ago\)\. .* ended since: none\./, lines.first)
    assert_includes lines.first, 'in between: 0. Any of these jobs may have allocated it, or none.'
  end

  def test_an_active_job_goes_by_its_own_class
    beat(500)
    start('t1', 'Sidekiq::ActiveJob::Wrapper', 'a1', 'wrapped' => 'InvoiceJob')
    beat(1500)

    assert_includes lines.first, 'InvoiceJob jid=a1'
    refute_includes lines.first, 'Wrapper'
  end

  def test_arguments_never_reach_the_log
    beat(500)
    start('t1', 'ReportJob', 'a1', 'args' => ['hunter2'])
    beat(1500)

    refute_includes @log.string, 'hunter2'
  end

  # A beat that fails takes no new sample, so the last one outlives its jobs for as
  # long as Redis is away.
  def test_a_sample_does_not_hold_the_payload_of_a_job
    start('t1', 'ReportJob', 'a1', 'args' => ['hunter2'])
    beat(500)
    held = (@step.instance_variables - [:@config]).map { |name| @step.instance_variable_get(name) }.inspect

    assert_includes held, 'ReportJob'
    refute_includes held, 'hunter2'
  end

  # Blaming only what is still running would name an innocent job.
  def test_a_job_that_ended_since_the_last_beat_is_named_too
    start('t1', 'ReportJob', 'a1', ago: 12)
    beat(500)
    start('t1', 'NextJob', 'b2')
    beat(1500)

    assert_match(/Running now: NextJob jid=b2 \(started \ds ago\)\./, lines.first)
    assert_match(/ended since: ReportJob jid=a1 \(started 1[23]s ago\)\. .* in between: 0\./, lines.first)
  end

  # An interrupted job goes to the end of the queue the same thread fetches from next.
  def test_a_second_run_of_the_same_job_is_not_the_first_one
    start('t1', 'ReportJob', 'a1')
    beat(500)
    start('t1', 'ReportJob', 'a1')
    beat(1500)

    assert_match(/Running now: ReportJob jid=a1 .* ended since: ReportJob jid=a1 .* in between: 0\./, lines.first)
  end

  def test_jobs_that_came_and_went_between_the_beats_are_counted
    beat(500)
    3.times { |i| @work.track('t1', payload: '{}', run_at: i) { nil } }
    beat(1500)

    assert_match(/Running now: none\. .* ended since: none\. Started and ended in between: 3\./, lines.first)
  end

  def test_a_plateau_is_reported_once_and_so_is_a_level_reached_again
    [500, 1500, 1500, 1510, 600, 1500].each { |mb| beat(mb) }

    assert_equal 1, lines.size
  end

  def test_a_second_jump_above_the_first_is_reported
    [500, 1500, 3000].each { |mb| beat(mb) }

    assert_equal 2, lines.size
  end

  def test_boot_warm_up_and_slow_growth_stay_quiet
    beat(700)
    (720..4000).step(200) { |mb| beat(mb) }

    assert_empty lines
  end

  def test_a_large_process_needs_a_quarter_more
    beat(4000)
    beat(4900)

    assert_empty lines

    beat(6200)

    assert_equal 1, lines.size
  end

  def test_an_unreadable_rss_is_not_a_starting_point
    beat(0)
    beat(900)
    beat(0)
    beat(905)

    assert_empty lines
  end

  private

  def beat(megabytes) = @step.observe(megabytes * 1024, *@work.snapshot)

  def start(tid, klass, jid, ago: 0, **extra)
    payload = Wurk.dump_json({ 'class' => klass, 'jid' => jid, 'args' => [], **extra })
    @work.set(tid, queue: 'default', payload: payload, run_at: Time.now.to_i - ago)
  end

  def lines = @log.string.lines
end
