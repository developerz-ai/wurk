# frozen_string_literal: true

require_relative '../test_helper'

# When a limiter writes the metadata the dashboard lists it by. Built at class load it
# must not turn a Redis that is down, LOADING or out of memory into a failed `require`,
# which is a process exit at boot; and built once and used for months, it must not drop
# off the dashboard when that metadata reaches its ttl.
class LimiterDeferredRegisterTest < Wurk::Test::UnitCase
  def setup
    super
    @name = "defer-#{Process.pid}-#{object_id}"
    Wurk::Limiter.reset_config!
    @good = Wurk::RedisPool.new(size: 2, url: Wurk::Test.redis_url, timeout: 2, name: 'defer')
    @good.with { |c| Wurk::Lua::Loader.script_load_all(c) }
  end

  def teardown
    Wurk::Limiter.reset_config!
    @good&.disconnect!
    @bad&.disconnect!
  ensure
    super
  end

  DAY = 86_400

  def test_construction_survives_unreachable_redis_and_registers_on_first_use
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    server.close
    @bad = Wurk::RedisPool.new(size: 1, url: "redis://127.0.0.1:#{port}/0", timeout: 1, name: 'defer-bad')
    Wurk::Limiter.config.redis = @bad

    limiter = Wurk::Limiter.concurrent(@name, 1, wait_timeout: 0)

    Wurk::Limiter.config.redis = @good
    ran = false
    limiter.within_limit { ran = true }

    assert ran
    assert_equal(1, @good.with { |c| c.call('EXISTS', "lmtr:#{@name}") })
  end

  # A bucket reads Redis's clock before it charges, on a path of its own.
  def test_a_bucket_registers_on_first_use_too
    @bad = Wurk::RedisPool.new(size: 1, url: 'redis://127.0.0.1:1/0', timeout: 1, name: 'defer-bad')
    Wurk::Limiter.config.redis = @bad
    limiter = Wurk::Limiter.bucket(@name, 1, :day, wait_timeout: 0)
    Wurk::Limiter.config.redis = @good
    limiter.within_limit { nil }

    assert_predicate self, :listed?
  end

  LONG_LIVED = {
    concurrent: ->(name, **options) { Wurk::Limiter.concurrent(name, 5, wait_timeout: 0, **options) },
    bucket: ->(name, **options) { Wurk::Limiter.bucket(name, 10, :day, wait_timeout: 0, **options) }
  }.freeze

  LONG_LIVED.each do |type, build|
    # The clock runs, the metadata ages with it, and only use can renew it.
    define_method("test_a_#{type}_in_use_stays_on_the_dashboard_past_its_ttl") do
      Wurk::Limiter.config.redis = @good
      limiter = build.call(@name, ttl: DAY)
      days = 0
      limiter.define_singleton_method(:monotime) { Process.clock_gettime(Process::CLOCK_MONOTONIC) + (days * DAY) }
      6.times do
        days += 0.4
        age_metadata(0.4 * DAY)
        limiter.within_limit { nil }

        assert_predicate self, :listed?, "after #{days.round(1)} days with a ttl of one"
      end
    end

    define_method("test_a_#{type}_pays_nothing_for_it_on_an_ordinary_acquire") do
      Wurk::Limiter.config.redis = @good
      limiter = build.call(@name)
      limiter.within_limit { nil }
      written = @good.with { |c| c.call('TTL', "lmtr:#{@name}") }
      @good.with { |c| c.call('EXPIRE', "lmtr:#{@name}", written - 100) }
      3.times { limiter.within_limit { nil } }

      assert_operator @good.with { |c| c.call('TTL', "lmtr:#{@name}") }, :<=, written - 100, 'not written again'
    end
  end

  # Limiters are often constants, and constants are often frozen.
  FROZEN = LONG_LIVED.merge(
    window: ->(name, **options) { Wurk::Limiter.window(name, 5, :day, wait_timeout: 0, **options) },
    leaky: ->(name, **options) { Wurk::Limiter.leaky(name, 5, :day, wait_timeout: 0, **options) },
    points: ->(name, **options) { Wurk::Limiter.points(name, 5, 1, **options) }
  ).freeze

  FROZEN.each do |type, build|
    define_method("test_a_frozen_#{type}_works_for_as_long_as_any_other") do
      Wurk::Limiter.config.redis = @good
      limiter = build.call(@name, ttl: DAY)
      days = [0]
      limiter.define_singleton_method(:monotime) { Process.clock_gettime(Process::CLOCK_MONOTONIC) + (days[0] * DAY) }
      limiter.freeze
      use_everything(limiter)
      days[0] = 0.6
      age_metadata(0.6 * DAY)
      use_everything(limiter)
      days[0] = 1.2
      age_metadata(0.6 * DAY)

      assert_predicate self, :listed?, 'and renews its metadata'
      limiter.delete

      refute_predicate self, :listed?
    end

    define_method("test_a_#{type}_built_without_redis_and_frozen_registers_on_first_use") do
      @bad = Wurk::RedisPool.new(size: 1, url: 'redis://127.0.0.1:1/0', timeout: 1, name: 'defer-bad')
      Wurk::Limiter.config.redis = @bad
      limiter = build.call(@name).freeze
      Wurk::Limiter.config.redis = @good
      use_everything(limiter)

      assert_predicate self, :listed?
    end
  end

  # The dashboard builds limiters only to read them.
  def test_a_limiter_built_to_be_read_never_registers
    Wurk::Limiter.config.redis = @good
    limiter = Wurk::Limiter::Concurrent.new(@name, register: false, limit: 5, wait_timeout: 0, lock_timeout: 30)
    limiter.define_singleton_method(:monotime) { Process.clock_gettime(Process::CLOCK_MONOTONIC) + (365 * DAY) }
    limiter.status

    refute_predicate self, :listed?
  end

  def test_healthy_redis_registers_at_construction
    Wurk::Limiter.config.redis = @good
    Wurk::Limiter.concurrent(@name, 1, wait_timeout: 0)

    assert_equal(1, @good.with { |c| c.call('EXISTS', "lmtr:#{@name}") })
  end

  private

  def use_everything(limiter)
    options = limiter.type == :points ? { estimate: 1 } : {}

    assert_equal(:ran, limiter.within_limit(**options) { :ran })
    assert limiter.status[:available?]
    assert_operator limiter.size, :>=, 0
    assert_equal 64, limiter.fingerprint.size
    limiter.reset
  end

  def listed?
    @good.with { |c| c.call('EXISTS', "lmtr:#{@name}") == 1 && c.call('SISMEMBER', 'lmtr-list', @name) == 1 }
  end

  # What the passing of `seconds` does to the metadata key.
  def age_metadata(seconds)
    @good.with do |c|
      left = c.call('TTL', "lmtr:#{@name}")
      left > seconds ? c.call('EXPIRE', "lmtr:#{@name}", (left - seconds).to_i) : c.call('DEL', "lmtr:#{@name}")
    end
  end
end
