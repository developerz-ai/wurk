# frozen_string_literal: true

require_relative '../test_helper'

# When the periodic poller ticks, and what an operator can see of each tick.
# The wall clock and the poller's wait are both injected: the real run loop, claim
# and push run against real Redis, an hour of ticks in well under a second.
class CronPollerTickTest < Wurk::Test::UnitCase
  class MinuteJob
    include Sidekiq::Job
  end

  class RefuseAll
    def call(*) = nil
  end

  class FailAll
    def call(*) = raise('no pushes today')
  end

  # Stands in for the poller's condition variable: each wait moves the clock on by
  # what was asked for plus `late`, the time a real tick and wakeup add, and the
  # run loop ends after `waits` of them.
  class SteppedWait
    attr_reader :intervals

    def initialize(clock, waits:, late: 0)
      @clock = clock
      @waits = waits
      @late = late
      @intervals = []
    end

    def bind(poller) = tap { poller.instance_variable_set(:@sleeper, self) && @poller = poller }

    def wait(_mutex, interval)
      @intervals << interval
      @clock.now += interval + @late
      @poller.instance_variable_set(:@done, true) if @intervals.size >= @waits
    end

    def signal = nil
  end

  Clock = Struct.new(:now)

  MINUTE = Time.at(1_800_000_000 / 60 * 60)
  # Late enough to spread a fleet's leader checks, far from the next minute.
  LATEST_TICK_SECOND = 15

  def setup
    super
    @log = StringIO.new
    @original_logger = Wurk.configuration.logger
    Wurk.configuration.logger = ::Logger.new(@log)
    Wurk::Metrics::ProcessCounters.reset!
  end

  def teardown
    [RefuseAll, FailAll].each { |klass| Wurk.configuration.client_middleware.remove(klass) }
    Wurk.configuration.logger = @original_logger
  ensure
    super
  end

  # ---- ticks follow the minute ---------------------------------------------

  # A tick came 60s after the last one *ended*, so its second of the minute crept
  # forward, and the minute it crept over was dropped with nothing logged: one run
  # of an every-minute job every few days.
  def test_an_every_minute_loop_runs_every_minute_however_late_each_tick_is
    register('* * * * *')
    ticks = run_ticks(from: MINUTE + 58.5, count: 40, late: 0.05)

    minutes = ((ticks.last.to_i / 60) - (ticks.first.to_i / 60)) + 1

    assert_equal minutes, queued
  end

  # Whatever second the process booted at used to be the second every job fired at.
  def test_ticks_land_just_after_the_minute
    ticks = run_ticks(from: MINUTE + 37.2, count: 10, late: 0.05)
    seconds = ticks.map { |tick| tick.to_f % 60 }

    assert_operator seconds.max, :<, LATEST_TICK_SECOND, seconds.inspect
    assert_equal ticks.size, ticks.map { |tick| tick.to_i / 60 }.uniq.size, 'one tick a minute, never two'
  end

  # Every process checks the leader lock as it ticks, so a fleet must not do it in
  # one instant.
  def test_a_fleet_does_not_tick_in_the_same_instant
    firsts = Array.new(30) { run_ticks(from: MINUTE + 20, count: 1).first }

    assert_operator firsts.map { |tick| tick.to_f.round(3) }.uniq.size, :>, 20
    assert_equal [(MINUTE.to_i / 60) + 1], firsts.map { |tick| tick.to_i / 60 }.uniq, 'the spread crossed the minute'
  end

  # Winning the lock ticks at once, at any second. The next tick is back on the
  # minute, not a whole interval later.
  def test_the_tick_after_a_leadership_win_is_back_on_the_minute
    ticks = run_ticks(from: MINUTE + 41, count: 2, woken: true)

    assert_equal MINUTE + 41, ticks.first
    assert_equal (MINUTE.to_i / 60) + 1, ticks.last.to_i / 60
  end

  # A tick that starts at :58 and ends past the minute still has this process's own
  # offset ahead of it. Waiting for the one after left a loop that had never fired,
  # and so has no mark to be late by, without its occurrence and without a log line.
  def test_a_tick_that_ends_before_its_offset_does_not_skip_the_minute
    due = (MINUTE + 60).utc
    register("#{due.min} #{due.hour} * * *")
    ticks = run_ticks(from: due - 2, count: 2, woken: true, takes: 3, offset: 4.0)

    assert_equal [due - 2, due + 4], ticks
    assert_equal 1, queued
  end

  # ---- an interval that cannot be used --------------------------------------

  def test_a_quoted_interval_is_a_number
    assert_equal 30, poller_with('30').instance_variable_get(:@tick_interval)
    assert_in_delta 0.5, poller_with('0.5').instance_variable_get(:@tick_interval)
  end

  # 0 used to end the poller's thread in a process that looked healthy.
  def test_an_unusable_interval_is_refused_by_name
    [0, -5, '0', 'soon', '', Float::NAN, Float::INFINITY, [60], true].each do |value|
      error = assert_raises(ArgumentError, value.inspect) { poller_with(value) }

      assert_includes error.message, 'cron_tick_interval'
      assert_includes error.message, value.inspect
    end
  end

  # Left to the children it would be a crash loop.
  def test_a_swarm_refuses_an_unusable_interval_before_it_forks
    topology = Wurk::Topology.flat(count: 1, queues: ['default'], concurrency: 1)
    swarm = Wurk::Swarm.new(topology: topology, config: config_with(0))
    swarm.define_singleton_method(:fork_child) { |*| raise 'forked' }

    assert_match(/cron_tick_interval/, assert_raises(ArgumentError) { swarm.boot(install_signals: false) }.message)
  end

  # A tick 70s behind its mark fires once and moves the mark past the occurrence
  # in between. That one is not run (no backfill), but it was not said either.
  def test_an_occurrence_a_late_tick_passes_over_is_logged
    lid = register('* * * * *')
    mark(lid, MINUTE)

    at(MINUTE + 70) { leader_poller.tick }

    assert_equal 1, queued
    assert_match(/missed tick lid=#{lid} .*skipped=1 /, @log.string)
  end

  # ---- counted, like native sidekiq-cron -----------------------------------

  def test_periodic_fires_are_counted_by_outcome
    tick_due('* * * * *')
    Wurk.configuration.client_middleware.add(RefuseAll)
    tick_due('* * * * *')
    Wurk.configuration.client_middleware.remove(RefuseAll)
    tick_due('* * * * *', klass: 'NoSuchPeriodicJob')

    %w[accepted refused unknown_class].each do |outcome|
      assert_metric "wurk_cron_enqueue_outcomes_total{scheduler=\"periodic\",outcome=\"#{outcome}\"} 1"
    end
  end

  def test_a_failed_periodic_push_is_counted
    Wurk.configuration.client_middleware.add(FailAll)
    tick_due('* * * * *')

    assert_metric 'wurk_cron_errors_total{scheduler="periodic",phase="push"} 1'
  end

  def test_missed_periodic_occurrences_are_counted
    lid = register('0 * * * *')
    mark(lid, MINUTE - (MINUTE.to_i % 3600))

    at(MINUTE - (MINUTE.to_i % 3600) + 1800) { leader_poller.tick }

    assert_metric 'wurk_cron_missed_grace_total{scheduler="periodic"} 1'
  end

  # Both schedulers are there at 0 before anything fires, or an alert on one would
  # start from a series that does not exist.
  def test_every_cron_series_exists_before_the_first_fire
    assert_equal cron_series('sidekiq_cron') + cron_series('periodic'), cron_metrics
  end

  # Names, labels and values an existing dashboard reads.
  def test_periodic_fires_leave_the_native_sidekiq_cron_series_alone
    2.times { Wurk::Metrics::Cron.outcome('accepted') }
    Wurk::Metrics::Cron.error('bookkeeping')
    Wurk::Metrics::Cron.missed
    tick_due('* * * * *')

    assert_equal cron_series('sidekiq_cron', accepted: 2, bookkeeping: 1, missed: 1),
                 cron_metrics.grep(/scheduler="sidekiq_cron"/).sort
  end

  private

  def register(cron, klass: MinuteJob.name) = Wurk::Cron::Manager.new.register(cron, klass).lid
  def mark(lid, time) = Wurk.redis { |c| c.call('HSET', "loops:#{lid}", 'nf', time.to_i.to_s) }
  def queued = Wurk.redis { |c| c.call('LLEN', 'queue:default') }

  def tick_due(cron, klass: MinuteJob.name)
    mark(register(cron, klass: klass), MINUTE)
    at(MINUTE + 1) { leader_poller.tick }
  end

  def cron_metrics
    lines = Wurk::Metrics::Prometheus.new(Wurk.configuration).render.lines.map(&:chomp).grep(/\Awurk_cron_/)
    lines.sort_by { |line| [line[/scheduler="(\w+)"/, 1] == 'periodic' ? 1 : 0, line] }
  end

  def cron_series(scheduler, accepted: 0, bookkeeping: 0, missed: 0)
    label = "scheduler=\"#{scheduler}\""
    [%(wurk_cron_enqueue_outcomes_total{#{label},outcome="accepted"} #{accepted}),
     %(wurk_cron_enqueue_outcomes_total{#{label},outcome="refused"} 0),
     %(wurk_cron_enqueue_outcomes_total{#{label},outcome="unknown_class"} 0),
     %(wurk_cron_errors_total{#{label},phase="bookkeeping"} #{bookkeeping}),
     %(wurk_cron_errors_total{#{label},phase="push"} 0),
     %(wurk_cron_missed_grace_total{#{label}} #{missed})]
  end

  def assert_metric(line)
    assert_includes Wurk::Metrics::Prometheus.new(Wurk.configuration).render.lines.map(&:chomp), line
  end

  def config_with(interval) = Wurk::Configuration.new.tap { |config| config[:cron_tick_interval] = interval }
  def poller_with(interval) = Wurk::Cron::Poller.new(config_with(interval))

  def leader_poller
    Wurk::Cron::Poller.new(Wurk.configuration).tap { |poller| poller.define_singleton_method(:leader?) { true } }
  end

  # The times the poller's own run loop ticks at, from `from`; a tick lasts `takes`.
  def run_ticks(from:, count:, late: 0, woken: false, takes: 0, offset: nil)
    clock = Clock.new(from)
    poller = leader_poller
    poller.instance_variable_set(:@tick_offset, offset) if offset
    waits = woken ? count : count + 1
    wait = SteppedWait.new(clock, waits: waits, late: late).bind(poller)
    poller.instance_variable_set(:@woken, woken)
    ticks = []
    tick = poller.method(:tick)
    poller.define_singleton_method(:tick) do
      ticks << clock.now
      tick.call
      clock.now += takes
    end
    at(clock) { poller.send(:run_loop) }

    assert_equal waits, wait.intervals.size
    ticks
  end

  def at(time)
    original = Time.method(:now)
    Time.define_singleton_method(:now) { time.is_a?(Clock) ? time.now : time }
    yield
  ensure
    Time.define_singleton_method(:now, original)
  end
end
