# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/reference_cron'
require 'tzinfo'

# What a crontab string means and when it next fires: number parsing, the cost
# and correctness of the next-fire search, and the repeated hour of a DST
# fall-back.
class CronScheduleTest < Wurk::Test::UnitCase
  class NeverJob
    include Sidekiq::Job
  end

  class OverBudget < StandardError; end

  # A zone that counts the clock conversions a search asks of it and gives up at
  # `budget`, so a search that walks years minute by minute fails at once instead
  # of taking half a minute to.
  class MeteredZone
    attr_reader :conversions

    def initialize(name, budget)
      @zone = ::TZInfo::Timezone.get(name)
      @budget = budget
      @conversions = 0
    end

    def utc_to_local(time)
      @conversions += 1
      raise OverBudget, "gave up after #{@budget} zone conversions" if @conversions > @budget

      @zone.utc_to_local(time)
    end
  end

  # ---- numbers are decimal -------------------------------------------------

  # `Integer("09")` reads a leading zero as octal: 08 and 09 raised at boot, and
  # 010 quietly meant 8.
  def test_a_leading_zero_is_decimal
    assert_equal [[0], [9]], minutes_and_hours('00 09 * * *')
    assert_equal [[5], [8]], minutes_and_hours('05 08 * * 1-5')
    assert_equal [[0], [10]], minutes_and_hours('0 010 * * *')
    assert_equal [[0, 20, 40], [8, 9, 10]], minutes_and_hours('*/020 08-010 * * *')
  end

  def test_other_number_bases_and_separators_are_refused
    accepted = ['0 0x5 * * *', '1_0 * * * *', '0 0b11 * * *', '+5 * * * *'].select { |cron| parses?(cron) }

    assert_empty accepted, 'none of these is a crontab number'
  end

  # A boot that stops on a bad schedule has to say which one: the message was
  # `invalid value for Integer(): "MON"` and nothing else.
  def test_a_bad_field_is_named_with_its_expression
    error = assert_raises(ArgumentError) { Wurk::Cron::Parser.new('0 9 * * MON') }

    assert_includes error.message, 'day-of-week'
    assert_includes error.message, '0 9 * * MON'
  end

  # ---- the next-fire search ------------------------------------------------

  ZONES = %w[Etc/UTC America/New_York Europe/Berlin Australia/Lord_Howe Asia/Kolkata America/Caracas].freeze
  SAMPLE = 400
  HORIZON = 400 * 86_400
  # Weighted so most schedules fire within days, with a few a year apart.
  FIELD_POOL = [
    %w[* 0 30 */5 */15 7 0,30 10-20 5/20 1-59/7],
    %w[* * 0 1 2 3 1,2 */2 */6 9-17 0-3 23 8/4],
    %w[* * * * * 1 15 31 1,15 */2 1-7 28-31],
    %w[* * * * * * * 1 3,11 */3],
    %w[* * * * * 1-5 1 0 7 5-7 0,6 */2]
  ].freeze
  DST_EDGES = [[2026, 3, 8], [2026, 11, 1], [2026, 3, 29], [2026, 10, 25], [2026, 4, 4], [2026, 10, 3]].freeze

  # Passes before and after the search is rewritten; it is what lets it be.
  def test_the_search_agrees_with_a_minute_by_minute_walk
    random = Random.new(20_261_223)
    mismatches = Array.new(SAMPLE) { random_case(random) }.filter_map do |cron, name, from|
      zone = ::TZInfo::Timezone.get(name)
      expected = Wurk::Test::ReferenceCron.new(cron).next_after(from, zone, within: HORIZON)
      next if expected.nil?

      actual = Wurk::Cron::Parser.new(cron).next_fire_at(from, zone)
      "#{cron} #{name} after #{from}: expected #{expected}, got #{actual.inspect}" unless actual == expected
    end

    assert_empty mismatches
  end

  RARE = {
    '0 0 1 1 *' => [Time.utc(2027, 1, 1, 6), Time.utc(2028, 1, 1, 5)],
    '0 0 29 2 *' => [Time.utc(2028, 3, 1), Time.utc(2032, 2, 29, 5)],
    '30 6 4 7 *' => [Time.utc(2026, 7, 4, 11), Time.utc(2027, 7, 4, 10, 30)],
    '0 0 31 2 *' => [Time.utc(2026, 1, 1), nil]
  }.freeze

  # A yearly schedule took 525,000 conversions to find and one that never matches
  # 2.1 million (30 CPU seconds), on the leader's tick and on every row of the
  # dashboard's Cron page.
  RARE.each_with_index do |(cron, (from, expected)), index|
    define_method(:"test_a_rare_schedule_is_found_without_walking_every_minute_#{index}") do
      zone = MeteredZone.new('America/New_York', 2_000)

      found = Wurk::Cron::Parser.new(cron).next_fire_at(from.to_i, zone)

      if expected
        assert_equal expected.to_i, found, cron
      else
        assert_nil found, cron
      end
    end
  end

  # `0 0 31 2 *` is the usual way to write "never on a schedule, only by hand".
  # The leader repeated the whole search on every tick.
  def test_a_schedule_that_never_matches_is_not_searched_on_every_tick
    loop_obj = Wurk::Cron::Manager.new.register('0 0 31 2 *', NeverJob.name)
    searches = 0
    # The parser is shared per expression, so the stub must not outlive the test.
    parser = loop_obj.parser
    parser.define_singleton_method(:next_fire_at) { |*| (searches += 1) && nil }
    poller = Wurk::Cron::Poller.new(Wurk.configuration)
    poller.define_singleton_method(:leader?) { true }
    base = Time.now

    3.times { |tick| at(base + (tick * 60)) { poller.tick } }

    assert_equal 1, searches
  ensure
    parser&.singleton_class&.send(:remove_method, :next_fire_at)
  end

  # ---- the repeated hour of a fall-back ------------------------------------

  # docs/periodic-jobs.md: a fixed-hour schedule fires once. The guard compared
  # only the next minute with the last, so a schedule with two minutes in the
  # hour ran the whole repeated hour again.
  def test_a_fixed_hour_with_several_minutes_does_not_repeat_the_fold
    assert_equal %w[01:00-0400 01:30-0400], fold_fires('0,30 1 * * *', 'America/New_York')
    assert_equal %w[01:00-0400 01:15-0400 01:30-0400 01:45-0400], fold_fires('*/15 1 * * *', 'America/New_York')
  end

  def test_a_range_of_hours_does_not_repeat_the_fold
    clock_times = fold_fires('0,30 0-22 * * *', 'America/New_York').map { |fire| fire[0, 5] }

    assert_equal clock_times.uniq, clock_times
  end

  # Lord Howe turns back 30 minutes, not an hour.
  def test_a_half_hour_fold_is_not_repeated
    fires = fold_fires('35,50 1 * * *', 'Australia/Lord_Howe', Time.utc(2026, 4, 4, 13), Time.utc(2026, 4, 4, 18))

    assert_equal %w[01:35+1100 01:50+1100], fires
  end

  # An hour field of `*` is a cadence, not a time of day: both hours are real.
  def test_an_every_hour_schedule_keeps_both_hours
    one_oclock = fold_fires('0,30 * * * *', 'America/New_York').select { |fire| fire.start_with?('01:') }

    assert_equal %w[01:00-0400 01:30-0400 01:00-0500 01:30-0500], one_oclock
  end

  private

  def minutes_and_hours(cron) = Wurk::Cron::Parser.new(cron).fields.first(2).map { |values| values.to_a.sort }

  def parses?(cron)
    Wurk::Cron::Parser.new(cron)
    true
  rescue ArgumentError
    false
  end

  # Half the starting points sit within a day of a clock change.
  def random_case(random)
    day = random.rand < 0.5 ? DST_EDGES.sample(random: random) : [2026 + random.rand(2), random.rand(1..12), 1]
    [FIELD_POOL.map { |pool| pool.sample(random: random) }.join(' '), ZONES.sample(random: random),
     Time.utc(*day).to_i - 43_200 + random.rand(172_800)]
  end

  # Every fire a poller ticking once a minute would make, on the zone's clock.
  def fold_fires(cron, zone_name, from = Time.utc(2026, 11, 1, 4), upto = Time.utc(2026, 11, 2, 4))
    zone = ::TZInfo::Timezone.get(zone_name)
    loop_obj = Wurk::Cron::Loop.new(schedule: cron, klass: NeverJob.name, tz: zone)
    fires = []
    slot = loop_obj.next_fire_at(from.to_i - 1)
    while slot && slot < upto.to_i
      fires << zone.utc_to_local(Time.at(slot).utc).strftime('%H:%M%z')
      slot = loop_obj.next_fire_after(slot)
    end
    fires
  end

  def at(time)
    original = Time.method(:now)
    Time.define_singleton_method(:now) { time }
    yield
  ensure
    Time.define_singleton_method(:now, original)
  end
end
