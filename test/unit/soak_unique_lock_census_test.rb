# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../bench/soak/redis_server'
require_relative '../../bench/soak/run'

class SoakUniqueLockCensusTest < Wurk::Test::UnitCase
  def setup
    super
    require_redis_server!
    @dir = Dir.mktmpdir('soak-unique-census')
    @redis = WurkSoak::RedisServer.new(dir: @dir).start
    @control = @redis.client
  end

  def teardown
    @control&.close
    @redis&.stop
    FileUtils.remove_entry(@dir) if @dir
    super
  end

  def test_distinguishes_live_lock_and_index_from_telemetry
    @control.call('SET', 'uniquejobs:aaaaaaaa:LOCKED', 'owner')
    @control.call('ZADD', 'uniquejobs:digests', 1, 'uniquejobs:aaaaaaaa')
    @control.call('ZADD', 'uniquejobs:changelog', 1, 'telemetry')
    @control.call('SET', 'uniquejobs:reaper', 'process')

    result = WurkSoak::UniqueLockCensus.new(@control).call

    assert result.fetch(:complete)
    assert_equal 2, result.fetch(:count)
    assert_equal %w[uniquejobs:aaaaaaaa:LOCKED uniquejobs:digests], result.fetch(:sample).sort
  end

  def test_telemetry_alone_does_not_report_a_remaining_lock
    @control.call('ZADD', 'uniquejobs:changelog', 1, 'telemetry')
    @control.call('SET', 'uniquejobs:reaper', 'process')

    result = WurkSoak::UniqueLockCensus.new(@control).call

    assert result.fetch(:complete)
    assert_equal 0, result.fetch(:count)
  end

  def test_partial_scan_does_not_report_clean_completion
    @control.pipelined do |pipe|
      2048.times { |index| pipe.call('SET', "other:#{index}", 'x') }
    end
    result = WurkSoak::UniqueLockCensus.new(@control, max_scans: 1).call

    refute result.fetch(:complete)
    assert_equal 0, result.fetch(:count)
  end

  # A full drain of a large keyspace needs many SCAN pages. The old 5s
  # deadline reported complete:false with count:0 and failed the soak.
  def test_large_clean_keyspace_scans_to_completion
    pages = 40
    @control.pipelined do |pipe|
      (WurkSoak::UniqueLockCensus::SCAN_COUNT * pages).times do |index|
        pipe.call('SET', "other:#{index}", 'x')
      end
    end

    original_call = @control.method(:call)
    original_clock = Process.method(:clock_gettime)
    elapsed = 0
    cursors = []
    @control.define_singleton_method(:call) do |command, *args|
      response = original_call.call(command, *args)
      if command == 'SCAN'
        cursors << response.first.to_s
        elapsed = 6 if response.first.to_s != '0'
      end
      response
    end
    result = begin
      Process.define_singleton_method(:clock_gettime) do |clock_id, *args|
        original_clock.call(clock_id, *args) + (clock_id == Process::CLOCK_MONOTONIC ? elapsed : 0)
      end
      WurkSoak::UniqueLockCensus.new(@control, max_scans: pages + 20).call
    ensure
      Process.define_singleton_method(:clock_gettime, original_clock)
    end

    assert_operator cursors.size, :>, 1
    refute_equal '0', cursors.first
    assert_equal '0', cursors.last
    assert result.fetch(:complete)
    assert_equal 0, result.fetch(:count)
    assert_empty result.fetch(:sample)
  end

  def test_wake_token_expiring_during_census_is_not_reported_as_retained
    assert_wake_token_expiry('LRANGE')
  end

  def test_wake_token_disappeared_before_ttl_lookup_is_not_reported
    assert_wake_token_expiry('PTTL')
  end

  def assert_wake_token_expiry(expire_on)
    wake = 'uniquejobs:aaaaaaaa:QUEUED'
    @control.call('LPUSH', wake, '1')
    @control.call('PEXPIRE', wake, 5000)
    control = @control
    original = control.method(:call)
    control.define_singleton_method(:call) do |command, *args|
      original.call('DEL', wake) if command == expire_on
      original.call(command, *args)
    end

    result = WurkSoak::UniqueLockCensus.new(control).call

    assert result.fetch(:complete)
    assert_equal 0, result.fetch(:count)
    assert_empty result.fetch(:sample)
  end

  def test_only_short_lived_wake_tokens_are_eligible_for_a_rescan
    wake = 'uniquejobs:aaaaaaaa:QUEUED'
    @control.call('LPUSH', wake, '1', '1')
    @control.call('PEXPIRE', wake, 5000)
    census = WurkSoak::UniqueLockCensus.new(@control)

    assert_operator census.call.fetch(:wake_token_wait_ms), :>, 0

    @control.call('LPUSH', wake, 'actual-job')

    assert_equal 0, census.call.fetch(:wake_token_wait_ms)
  end
end
