# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../bench/support'

# `bench_redis_url` is the only thing standing between a benchmark's FLUSHDB
# and a developer's real DB 0, so its two failure modes are pinned here: a
# bogus `WURK_BENCH_DB` must raise rather than fall back, and a query-bearing
# `REDIS_URL` must keep its query when the DB is swapped.
class BenchSupportTest < Wurk::Test::UnitCase
  parallelize_me!

  # A slash belongs percent-encoded in a password, and this prints the URLs that failed.
  def test_a_printed_url_carries_no_credentials
    { 'redis://:s3cret@h:6379/12' => 'redis://h:6379/12', 'rediss://user:s3/c@ret@h/1' => 'rediss://h/1',
      'redis://h:6379/12' => 'redis://h:6379/12' }.each do |url, printed|
      assert_equal printed, printable_redis_url(url)
    end
  end

  def test_uses_the_per_bench_default_database
    with_env('REDIS_URL' => 'redis://localhost:6379/0', 'WURK_BENCH_DB' => nil) do
      assert_equal 'redis://localhost:6379/10', bench_redis_url('10')
    end
  end

  def test_override_replaces_the_default_database
    with_env('REDIS_URL' => 'redis://localhost:6379/0', 'WURK_BENCH_DB' => '11') do
      assert_equal 'redis://localhost:6379/11', bench_redis_url('10')
    end
  end

  def test_preserves_query_and_credentials_when_swapping_the_database
    with_env('REDIS_URL' => 'rediss://:pw@host:6380/0?ssl=true', 'WURK_BENCH_DB' => '12') do
      assert_equal 'rediss://:pw@host:6380/12?ssl=true', bench_redis_url('10')
    end
  end

  def test_appends_the_database_to_a_url_without_one
    with_env('REDIS_URL' => 'redis://host?timeout=1', 'WURK_BENCH_DB' => '13') do
      assert_equal 'redis://host/13?timeout=1', bench_redis_url('10')
    end
  end

  def test_rejects_database_zero
    assert_invalid_override '0'
  end

  def test_rejects_negative_database
    assert_invalid_override '-1'
  end

  def test_rejects_non_numeric_database
    assert_invalid_override 'abc'
  end

  def test_ips_window_is_the_scripts_own_without_a_cap
    with_env('WURK_BENCH_MAX_TIME' => nil, 'WURK_BENCH_MAX_WARMUP' => nil) do
      assert_equal({ time: 5, warmup: 2 }, bench_ips_window(time: 5, warmup: 2))
    end
  end

  def test_ips_window_cap_shortens_but_never_lengthens
    with_env('WURK_BENCH_MAX_TIME' => '4', 'WURK_BENCH_MAX_WARMUP' => '1') do
      assert_equal({ time: 4.0, warmup: 1.0 }, bench_ips_window(time: 5, warmup: 2))
      assert_equal({ time: 3, warmup: 1 }, bench_ips_window(time: 3, warmup: 1))
    end
  end

  private

  def assert_invalid_override(value)
    with_env('REDIS_URL' => 'redis://localhost:6379/0', 'WURK_BENCH_DB' => value) do
      error = assert_raises(ArgumentError) { bench_redis_url('10') }

      assert_match(/positive integer/, error.message)
    end
  end

  # ENV is process-global and the whole suite reads REDIS_URL for its per-worker
  # DB isolation, so every key touched here is restored even on failure.
  def with_env(vars)
    saved = vars.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
