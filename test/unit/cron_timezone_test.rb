# frozen_string_literal: true

require_relative '../test_helper'
require 'active_support'
require 'active_support/time'
require 'tzinfo'

# The zone a periodic loop runs in: UTC unless the app says otherwise, by
# `mgr.tz =` or `tz:`, in any documented form. Read back from Redis throughout,
# because that is the loop the leader fires.
class CronTimezoneTest < Wurk::Test::UnitCase
  class ZoneJob
    include Sidekiq::Job
  end

  RAILS_NAME = 'Eastern Time (US & Canada)'
  FORMS = {
    iana_string: -> { 'America/New_York' },
    rails_name_string: -> { RAILS_NAME },
    active_support_by_iana_name: -> { ::ActiveSupport::TimeZone['America/New_York'] },
    active_support_by_rails_name: -> { ::ActiveSupport::TimeZone[RAILS_NAME] },
    tzinfo_timezone: -> { ::TZInfo::Timezone.get('America/New_York') }
  }.freeze
  SETTERS = {
    mgr_tz: lambda { |mgr, zone|
      mgr.tz = zone
      mgr.register('0 9 * * *', ZoneJob.name)
    },
    tz_option: ->(mgr, zone) { mgr.register('0 9 * * *', ZoneJob.name, tz: zone) }
  }.freeze
  # 09:00 in New York on the days either side of both 2026 clock changes.
  NINE_IN_NEW_YORK = {
    Time.utc(2026, 3, 7, 6) => [Time.utc(2026, 3, 7, 14), Time.utc(2026, 3, 8, 13)],
    Time.utc(2026, 10, 31, 6) => [Time.utc(2026, 10, 31, 13), Time.utc(2026, 11, 1, 14)]
  }.freeze

  def setup
    super
    @log = StringIO.new
    @original_logger = Wurk.configuration.logger
    Wurk.configuration.logger = ::Logger.new(@log)
  end

  def teardown
    Wurk.configuration.logger = @original_logger
  ensure
    super
  end

  FORMS.each do |form, zone|
    SETTERS.each do |setter, register|
      define_method(:"test_#{form}_by_#{setter}_keeps_local_time_across_dst") do
        lid = register.call(Wurk::Cron::Manager.new, zone.call).lid

        NINE_IN_NEW_YORK.each { |from, expected| assert_equal expected, next_two(lid, from) }
        assert_empty @log.string
      end
    end
  end

  # What every other process reads, some of them without ActiveSupport to
  # translate a Rails name with.
  def test_the_stored_zone_is_always_the_iana_name
    stored = FORMS.values.map do |zone|
      lid = Wurk::Cron::Manager.new.register('0 9 * * *', ZoneJob.name, tz: zone.call).lid
      Wurk.redis { |c| c.call('HGET', "loops:#{lid}", 'tz') }
    end

    assert_equal ['America/New_York'], stored.uniq
  end

  # Rails' table maps a few names tzinfo has too ("UTC" to "Etc/UTC"): those are
  # stored, listed and exported as they were written.
  def test_a_name_tzinfo_knows_is_stored_as_written
    %w[UTC Etc/UTC Asia/Singapore].each do |name|
      assert_equal name, Wurk::Cron::Loop.new(schedule: '0 9 * * *', klass: ZoneJob.name, tz: name).tz_name
    end
  end

  # Until the app next boots, Redis holds what the version before this one wrote.
  def test_a_loop_stored_under_a_rails_name_runs_in_that_zone
    lid = Wurk::Cron::Manager.new.register('0 9 * * *', ZoneJob.name).lid
    Wurk.redis { |c| c.call('HSET', "loops:#{lid}", 'tz', RAILS_NAME) }

    assert_equal [Time.utc(2026, 3, 7, 14), Time.utc(2026, 3, 8, 13)], next_two(lid, Time.utc(2026, 3, 7, 6))
  end

  # ---- UTC is the default, whatever the process's own zone ------------------

  def test_no_tz_is_utc_even_when_the_process_has_a_zone
    with_env_tz('America/Los_Angeles') do
      lid = Wurk::Cron::Manager.new.register('0 9 * * *', ZoneJob.name).lid

      assert_equal [Time.utc(2026, 3, 7, 9), Time.utc(2026, 3, 8, 9)], next_two(lid, Time.utc(2026, 3, 7, 6))
    end
  end

  def test_a_process_zone_the_loops_do_not_use_is_said_once_at_info
    with_env_tz('America/Los_Angeles') { apply_two_loops_without_tz_and_one_with }

    lines = @log.string.lines.grep(%r{America/Los_Angeles})

    assert_equal 1, lines.size, @log.string
    assert_match(/INFO.*2 .*UTC/, lines.first)
    refute_match(/WARN|ERROR/, @log.string)
  end

  def test_a_utc_process_or_loops_with_a_zone_say_nothing
    [nil, '', 'UTC', 'Etc/UTC'].each { |zone| with_env_tz(zone) { apply_two_loops_without_tz_and_one_with } }
    with_env_tz('America/Los_Angeles') do
      apply { |mgr| mgr.register('0 9 * * *', ZoneJob.name, tz: 'Europe/Berlin') }
    end

    assert_empty @log.string
  end

  # ---- an unknown zone ------------------------------------------------------

  # Unique per test: the zone lookup, and so its warning, is cached per process.
  def test_an_unknown_zone_is_named_with_its_loop_when_registered
    zone = "Mars/Base#{object_id}"

    apply { |mgr| mgr.register('0 9 * * *', ZoneJob.name, tz: zone) }

    assert_unknown_zone_reported(zone)
  end

  def test_an_unknown_zone_still_fires_on_utc_and_is_named_once
    zone = "Mars/Dome#{object_id}"
    lid = Wurk::Cron::Manager.new.register('* * * * *', ZoneJob.name).lid
    Wurk.redis { |c| c.call('HSET', "loops:#{lid}", 'tz', zone) }
    poller = Wurk::Cron::Poller.new(Wurk.configuration)
    poller.define_singleton_method(:leader?) { true }

    2.times do
      Wurk.redis { |c| c.call('HSET', "loops:#{lid}", 'nf', (Time.now.to_i / 60 * 60).to_s) }
      Wurk.redis { |c| c.call('HDEL', "loops:#{lid}", 'lf') }
      poller.tick
    end

    fired = Wurk.redis { |c| c.call('LLEN', 'queue:default') }

    assert_equal 2, fired
    assert_unknown_zone_reported(zone)
  end

  private

  def assert_unknown_zone_reported(zone)
    lines = @log.string.lines.grep(/#{Regexp.escape(zone)}/)

    assert_equal 1, lines.size, @log.string
    assert_includes lines.first, ZoneJob.name
    assert_includes lines.first, 'UTC'
  end

  def next_two(lid, from)
    loop_obj = Wurk::Cron::LoopSet.new.fetch(lid)
    first = loop_obj.next_fire_at(from.to_i)
    [first, loop_obj.next_fire_at(first)].map { |epoch| Time.at(epoch).utc }
  end

  # As Launcher#boot applies a `config.periodic` block.
  def apply
    mgr = Wurk::Cron::Manager.new(Wurk.configuration, deferred: true)
    yield mgr
    mgr.apply!
  end

  def apply_two_loops_without_tz_and_one_with
    apply do |mgr|
      mgr.register('0 9 * * *', ZoneJob.name)
      mgr.register('0 10 * * *', ZoneJob.name)
      mgr.register('0 11 * * *', ZoneJob.name, tz: 'Europe/Berlin')
    end
  end

  def with_env_tz(zone)
    previous = ENV.fetch('TZ', nil)
    ENV['TZ'] = zone
    yield
  ensure
    ENV['TZ'] = previous
  end
end
