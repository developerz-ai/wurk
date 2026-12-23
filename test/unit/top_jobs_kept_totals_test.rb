# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/command_spy'

# Query.top_jobs keeps the sum of the buckets that no longer change and reads the
# newest ones on every call. The oracle is a plain read of every bucket.
class TopJobsKeptTotalsTest < Wurk::Test::UnitCase
  CLASSES = %w[Alpha::A Alpha::B Beta].freeze

  def setup
    super
    # What is kept belongs to a pool, and every case here starts from an empty DB.
    Wurk.configuration.reset_redis_pools!
    @random = Random.new(Minitest.seed)
    @now = Time.utc(2026, 5, 21, 14, 37, 12)
  end

  def teardown
    Thread.current[:wurk_capsule] = nil
  ensure
    super
  end

  def test_matches_a_full_read_on_both_sides_of_the_ten_minute_boundary
    seed(hours: 30)
    # Same bucket, its last second, the next bucket, then far enough for buckets
    # read as open at first to have closed.
    [0, 5, 167, 168, 169, 768, 6_000].each do |later|
      now = @now + later

      2.times { assert_equal full_read(24, now), totals(hours: 24, now: now), "#{later}s later" }
      add(now, 'Beta', 1)
    end
  end

  # A process keeps the counts of a failed flush and writes them later.
  def test_a_late_count_in_a_bucket_still_open_shows_at_once
    seed(hours: 30)
    totals(hours: 24)
    (0..7).each do |back|
      add(@now - (back * 600), 'Beta', 1)

      assert_equal full_read(24, @now), totals(hours: 24), "#{back} buckets back"
    end
  end

  # Nothing writes this late in normal running. If something does, the change is
  # missing until the next bucket opens, and then it is counted once.
  def test_a_later_change_to_a_closed_bucket_shows_when_the_next_bucket_opens
    seed(hours: 30)
    before = totals(hours: 24)
    add(@now - (8 * 600), 'Beta', 5)

    assert_equal before, totals(hours: 24), 'read again only when the window moves'
    next_bucket = @now + 168

    assert_equal full_read(24, next_bucket), totals(hours: 24, now: next_bucket)
  end

  def test_windows_and_filters_do_not_mix
    seed(hours: 200)
    2.times do
      [24, 168, 9].each { |hours| assert_equal full_read(hours, @now), totals(hours: hours) }

      assert_equal %w[Alpha::A Alpha::B], totals(hours: 24, class_filter: 'Alpha').keys.sort
      assert_equal totals(hours: 9), totals(minutes: 540)
    end
  end

  def test_a_caller_that_changes_its_rows_changes_nothing_kept
    seed(hours: 30)
    totals(hours: 24).each_value { |sums| sums[:p] += 1_000 }

    assert_equal full_read(24, @now), totals(hours: 24)
  end

  def test_a_repeated_poll_reads_only_the_open_buckets
    seed(hours: 30)
    spy = Wurk::Test::CommandSpy.new(Wurk.redis_pool)
    Thread.current[:wurk_capsule] = spy
    costs = [{ hours: 24 }, { hours: 720 }, { minutes: 480 }, { hours: 1 }].map do |window|
      Array.new(2) do
        before = spy.count
        totals(**window)
        spy.count - before
      end
    end

    assert_equal [[144, 8], [4_320, 8], [480, 80], [6, 6]], costs
  end

  # Another server's totals are never served for this one.
  def test_a_new_pool_starts_from_nothing
    seed(hours: 30)
    totals(hours: 24)
    Wurk.redis { |c| Wurk::Test.flush!(c) }
    Wurk.configuration.reset_redis_pools!

    assert_empty totals(hours: 24)
  end

  def test_any_number_of_windows_keeps_a_few
    seed(hours: 30)
    kept = Wurk::Metrics::DashboardSeries::CLOSED_TOTALS
    (10..40).each { |hours| totals(hours: hours) }

    assert_equal Wurk::Metrics::DashboardSeries::ClosedTotals::WINDOWS, kept.instance_variable_get(:@kept).size
    assert_equal full_read(10, @now), totals(hours: 10)
  end

  private

  def totals(now: @now, **) = Wurk::Metrics::Query.top_jobs(now: now, **).to_h

  # Every bucket of the window, summed here.
  def full_read(hours, now)
    sums = Hash.new { |hash, klass| hash[klass] = { p: 0, f: 0, ms: 0 } }
    (0...(hours * 6)).each do |back|
      Wurk.redis { |c| c.call('HGETALL', bucket(now - (back * 600))) }.each do |field, value|
        klass, kind = field.split('|')
        sums[klass][kind.to_sym] += value.to_i
      end
    end
    sums
  end

  # Random counts in one bucket out of three, so classes come and go.
  def seed(hours:)
    (0...(hours * 6)).each do |back|
      next unless @random.rand(3).zero?

      CLASSES.sample(@random.rand(1..3), random: @random).each do |klass|
        add(@now - (back * 600), klass, @random.rand(1..9))
      end
    end
  end

  def add(time, klass, count)
    Wurk.redis do |c|
      c.pipelined do |pipe|
        { 'p' => count, 'f' => count / 3, 'ms' => count * 10 }.each do |kind, n|
          pipe.call('HINCRBY', bucket(time), "#{klass}|#{kind}", n)
        end
      end
    end
  end

  def bucket(time) = Wurk::Metrics::History.ten_minute_key(time)
end
