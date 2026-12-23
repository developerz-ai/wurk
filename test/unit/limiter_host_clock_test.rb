# frozen_string_literal: true

require_relative '../test_helper'

# Every limiter decides on Redis's clock, so what it reports has to be read on that
# clock too. A host 90 seconds ahead read the counter of the wrong minute: a full
# bucket showed as empty, and Reset cleared a key nobody was using.
class LimiterHostClockTest < Wurk::Test::UnitCase
  AHEAD = 90

  LIMITERS = {
    bucket: ->(name) { Wurk::Limiter.bucket(name, 5, :minute, wait_timeout: 0) },
    window: ->(name) { Wurk::Limiter.window(name, 5, :minute, wait_timeout: 0) },
    leaky: ->(name) { Wurk::Limiter.leaky(name, 5, :day, wait_timeout: 0) },
    points: ->(name) { Wurk::Limiter.points(name, 5, 0.01) },
    concurrent: ->(name) { Wurk::Limiter.concurrent(name, 5, wait_timeout: 0, lock_timeout: 60) }
  }.freeze

  LIMITERS.each do |type, build|
    [AHEAD, -AHEAD].each do |offset|
      define_method("test_a_full_#{type}_reads_full_on_a_host_#{offset}s_off") do
        away_from_the_minute
        limiter = build.call(limiter_name)
        full(limiter) do
          status = with_host_clock(offset) { limiter.status }

          assert_in_delta 5, status[:used], 0.1
          # Points trickle back all the time, so there is always some fraction left.
          refute status[:available?] unless type == :points

          assert_in_delta limiter.status[:reset_at], status[:reset_at], 5, 'reset_at is a time on the same clock'
        end
      end
    end

    define_method("test_reset_clears_a_#{type}_on_a_host_ahead_of_redis") do
      away_from_the_minute
      limiter = build.call(limiter_name)
      full(limiter) do
        with_host_clock(AHEAD) { limiter.reset }

        assert(use(limiter) { true })
      end
    end
  end

  private

  def limiter_name = "clock-#{Process.pid}-#{object_id}"

  # Yields with every unit of `limiter` in use.
  def full(limiter, units = 5, &block)
    return yield if units.zero?
    return use(limiter) { full(limiter, units - 1, &block) } if limiter.type == :concurrent

    units.times { use(limiter) { nil } }
    yield
  end

  def use(limiter, &)
    limiter.type == :points ? limiter.within_limit(estimate: 1, &) : limiter.within_limit(&)
  end

  # The minute may not turn between filling a limiter and reading it.
  def away_from_the_minute
    seconds, = Wurk.redis { |conn| conn.call('TIME') }
    left = 60 - (seconds.to_i % 60)
    sleep left + 0.1 if left < 5
  end

  # Process-wide, which is safe here: a test class has its worker to itself.
  def with_host_clock(offset)
    singleton = ::Time.singleton_class
    original = ::Time.method(:now)
    singleton.define_method(:now) { |*args, **options| original.call(*args, **options) + offset }
    yield
  ensure
    singleton.define_method(:now) { |*args, **options| original.call(*args, **options) }
  end
end
