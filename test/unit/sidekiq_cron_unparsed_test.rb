# frozen_string_literal: true

require_relative '../test_helper'
require 'tempfile'
require 'sidekiq/cron'

# A sidekiq-cron entry whose `cron` the gem's fugit runs and Wurk may not. The
# forms fugit documents for month ends and nth weekdays run; anything still not
# understood is said out loud, because the gem would have fired it.
class SidekiqCronUnparsedTest < Wurk::Test::UnitCase
  class Tick
    include Sidekiq::Job

    sidekiq_options queue: 'unparsed'
  end

  # From fugit 1.12.1 (sidekiq-cron 2.4's parser): cron, a time, the next three
  # occurrences after it and the one before it (- when over 60 days back), all UTC.
  FUGIT = <<~ROWS.lines.map { |row| row.chomp.split('|').map(&:strip) }.freeze
    0 0 L * *             | 2026-01-30 12:00 | 2026-01-31 00:00, 2026-02-28 00:00, 2026-03-31 00:00 | 2025-12-31 00:00
    0 0 last * *          | 2028-02-27 03:00 | 2028-02-29 00:00, 2028-03-31 00:00, 2028-04-30 00:00 | 2028-01-31 00:00
    0 0 -7-L * *          | 2026-01-30 12:00 | 2026-01-31 00:00, 2026-02-22 00:00, 2026-02-23 00:00 | 2026-01-30 00:00
    0 9 1,L * *           | 2028-02-27 03:00 | 2028-02-29 09:00, 2028-03-01 09:00, 2028-03-31 09:00 | 2028-02-01 09:00
    0 0 L 2 *             | 2026-01-30 12:00 | 2026-02-28 00:00, 2027-02-28 00:00, 2028-02-29 00:00 | -
    0 5 * * 1#1           | 2026-01-30 12:00 | 2026-02-02 05:00, 2026-03-02 05:00, 2026-04-06 05:00 | 2026-01-05 05:00
    0 5 * * mon#1         | 2028-02-27 03:00 | 2028-03-06 05:00, 2028-04-03 05:00, 2028-05-01 05:00 | 2028-02-07 05:00
    0 5 * * 1#5           | 2026-01-30 12:00 | 2026-03-30 05:00, 2026-06-29 05:00, 2026-08-31 05:00 | 2025-12-29 05:00
    0 7 * * 5#-1          | 2026-01-30 12:00 | 2026-02-27 07:00, 2026-03-27 07:00, 2026-04-24 07:00 | 2026-01-30 07:00
    0 7 * * 5#last        | 2028-02-27 03:00 | 2028-03-31 07:00, 2028-04-28 07:00, 2028-05-26 07:00 | 2028-02-25 07:00
    0 23 * * mon#2,tue    | 2026-01-30 12:00 | 2026-02-03 23:00, 2026-02-09 23:00, 2026-02-10 23:00 | 2026-01-27 23:00
    0 12 15 * 1#1         | 2026-01-30 12:00 | 2026-02-02 12:00, 2026-02-15 12:00, 2026-03-02 12:00 | 2026-01-15 12:00
    0 0 9 * * *           | 2026-01-30 12:00 | 2026-01-31 09:00, 2026-02-01 09:00, 2026-02-02 09:00 | 2026-01-30 09:00
    00 09 * * *           | 2026-01-30 12:00 | 2026-01-31 09:00, 2026-02-01 09:00, 2026-02-02 09:00 | 2026-01-30 09:00
    0 0 -2 * *            | 2026-01-30 12:00 | 2026-02-27 00:00, 2026-03-30 00:00, 2026-04-29 00:00 | 2026-01-30 00:00
    0 0 28-L * *          | 2026-01-30 12:00 | 2026-01-31 00:00, 2026-02-28 00:00, 2026-03-28 00:00 | 2026-01-30 00:00
    0 5 * * 1#-2          | 2026-01-30 12:00 | 2026-02-16 05:00, 2026-03-23 05:00, 2026-04-20 05:00 | 2026-01-19 05:00
    0 6 * * mon-wed,FRI#L | 2026-01-30 12:00 | 2026-02-02 06:00, 2026-02-03 06:00, 2026-02-04 06:00 | 2026-01-30 06:00
  ROWS

  BAD = 'every day at 5pm'

  def setup
    super
    Wurk::SidekiqCron.reset!
    @log = StringIO.new
    @logger = Sidekiq.logger
    Sidekiq.logger = ::Logger.new(@log)
    @handlers = Wurk.configuration.error_handlers.dup
    @reports = []
    Wurk.configuration.error_handlers.replace([->(error, context, _cfg = nil) { @reports << [error, context] }])
  end

  def teardown
    Sidekiq.logger = @logger
    Wurk.configuration.error_handlers.replace(@handlers)
    Wurk::SidekiqCron.reset!
  ensure
    super
  end

  # ---- the forms fugit documents -------------------------------------------

  FUGIT.each_with_index do |(cron, from, following, before), index|
    define_method(:"test_fugit_form_#{index}_fires_when_the_gem_would") do
      schedule = Wurk::SidekiqCron::Schedule.new("#{cron} UTC")
      time = utc(from)
      found = Array.new(3) { (time = schedule.next_time(time)).strftime('%F %H:%M') }

      assert_equal following.split(', '), found, cron
      assert_equal utc(before), schedule.previous_time(utc(from), 60 * 86_400), cron unless before == '-'
    end
  end

  # 07:00 in New York is 12:00 UTC in February and 11:00 in March.
  def test_the_last_friday_keeps_its_zone
    schedule = Wurk::SidekiqCron::Schedule.new('0 7 * * fri#L America/New_York')
    first = schedule.next_time(Time.utc(2026, 1, 30, 12))

    assert_equal [Time.utc(2026, 2, 27, 12), Time.utc(2026, 3, 27, 11)], [first, schedule.next_time(first)]
  end

  # A seconds field that asks for more than one run a minute is not the same
  # schedule without it.
  def test_only_a_literal_zero_seconds_field_is_dropped
    ['*/5 * * * * *', '30 0 9 * * *', '* * * * * *'].each do |cron|
      assert_raises(ArgumentError, cron) { Wurk::SidekiqCron::Schedule.new(cron) }
    end
  end

  # Ent's 5-field crontab has no such forms, and docs/periodic-jobs.md says so.
  def test_periodic_loops_do_not_gain_the_fugit_forms
    ['0 0 L * *', '0 5 * * 1#1', '0 0 9 * * *'].each do |cron|
      assert_raises(ArgumentError, cron) { Wurk::Cron::Parser.new(cron) }
    end
  end

  # ---- never dropped silently ----------------------------------------------

  def test_an_entry_the_gem_stored_and_wurk_cannot_read_is_reported_once_and_never_pushed
    store('from_the_gem', BAD)
    poller = Wurk::SidekiqCron::Poller.new(Wurk.configuration)

    3.times { |minute| poller.enqueue(Time.now.utc + (minute * 60)) }

    assert_equal 1, @reports.size, @reports.inspect
    assert_equal 'from_the_gem', @reports.first.last[:name]
    assert_includes @reports.first.first.message, BAD
    assert_equal 1, warnings_naming('from_the_gem').size, @log.string
    assert_includes warnings_naming('from_the_gem').first, BAD
    assert_equal 0, redis('LLEN', 'queue:unparsed')
  end

  # Edited to something else unreadable, it is a new problem.
  def test_an_entry_changed_to_another_unreadable_schedule_is_reported_again
    poller = Wurk::SidekiqCron::Poller.new(Wurk.configuration)
    [BAD, BAD, '*/5 * * * * *'].each do |cron|
      store('edited', cron)
      poller.enqueue(Time.now.utc)
    end

    assert_equal 2, @reports.size
  end

  def test_a_disabled_entry_is_not_reported
    store('off', BAD, status: 'disabled')
    Wurk::SidekiqCron::Poller.new(Wurk.configuration).enqueue(Time.now.utc)

    assert_empty @reports
    assert_empty warnings_naming('off')
  end

  # Apps call load_from_hash! from an initializer and rarely read the errors it
  # returns.
  def test_loading_an_unreadable_entry_warns_as_well_as_returning_the_error
    errors = Sidekiq::Cron::Job.load_from_hash!({ 'good' => entry('0 9 * * *'), 'bad' => entry(BAD) })

    assert_equal ['bad'], errors.keys
    assert_equal ['good'], Sidekiq::Cron::Job.all.map(&:name)
    assert_equal 1, warnings_naming('bad').size, @log.string
    assert_includes warnings_naming('bad').first, BAD
  end

  def test_the_startup_schedule_file_warns_about_an_unreadable_entry
    Tempfile.create(%w[schedule .yml]) do |file|
      file.write({ 'nightly' => entry(BAD) }.to_yaml)
      file.flush
      Sidekiq::Cron.configure { |c| c.cron_schedule_file = file.path }

      Wurk::SidekiqCron::ScheduleLoader.on_startup
    end

    assert_equal 1, warnings_naming('nightly').size, @log.string
  end

  # The report asks for the entry to be fixed or removed, so removing it has to
  # work: `destroy` looked the entry up through `find`, which hides an invalid one.
  def test_an_unreadable_entry_can_be_destroyed
    store('stuck', BAD)

    assert Sidekiq::Cron::Job.destroy('stuck')
    assert_equal [0, []], [redis('EXISTS', 'cron_job:default:stuck'), redis('SMEMBERS', 'cron_jobs:default')]
  end

  # Saved before the gem had namespaces. It could not be moved, so it must not be
  # forgotten either.
  def test_an_unreadable_entry_without_a_namespace_is_kept_and_warned_about
    redis('SADD', 'cron_jobs', 'cron_job:ancient')
    redis('HSET', 'cron_job:ancient', 'name', 'ancient', 'klass', Tick.name, 'cron', BAD)

    Sidekiq::Cron::Job.migrate_old_jobs_if_needed!

    assert_equal ['cron_job:ancient'], redis('SMEMBERS', 'cron_jobs')
    assert_equal 1, warnings_naming('ancient').size, @log.string
  end

  def test_an_unreadable_entry_dropped_from_the_schedule_file_is_removed
    store('gone', BAD, source: 'schedule')

    Sidekiq::Cron::Job.load_from_hash!({ 'kept' => entry('0 9 * * *') }, source: 'schedule')

    assert_equal ['cron_job:default:kept'], redis('SMEMBERS', 'cron_jobs:default')
  end

  private

  def utc(text) = Time.strptime("#{text} +0000", '%Y-%m-%d %H:%M %z').utc
  def entry(cron) = { 'cron' => cron, 'class' => Tick.name }
  def redis(*command) = Wurk.redis { |c| c.call(*command) }
  def warnings_naming(name) = @log.string.lines.grep(/WARN/).grep(/\b#{name}\b/)

  # As the gem's `Job#save` leaves it.
  def store(name, cron, status: 'enabled', source: 'dynamic')
    redis('SADD', 'cron_jobs:default', "cron_job:default:#{name}")
    redis('HSET', "cron_job:default:#{name}", 'name', name, 'namespace', 'default', 'klass', Tick.name, 'cron', cron,
          'status', status, 'source', source, 'args', '[]', 'active_job', '0', 'last_enqueue_time', '',
          'message', JSON.generate('class' => Tick.name, 'queue' => 'unparsed', 'args' => []))
  end
end
