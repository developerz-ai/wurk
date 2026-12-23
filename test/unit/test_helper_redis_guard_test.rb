# frozen_string_literal: true

require_relative '../test_helper'
require 'open3'
require 'rbconfig'

# The suite's teardown is a FLUSHDB. No REDIS_URL or WURK_TEST_DB_OFFSET may aim it at DB 0.
class TestHelperRedisGuardTest < Wurk::Test::UnitCase
  def with_redis_url(url)
    saved = ENV.fetch('REDIS_URL', nil)
    ENV['REDIS_URL'] = url
    yield
  ensure
    ENV['REDIS_URL'] = saved
  end

  {
    'redis://h:1/0' => 'redis://h:1/5',
    'redis://h:1' => 'redis://h:1/5',
    'redis://h:1/0?x=1' => 'redis://h:1/5?x=1',
    'redis://h:1/0?db=0' => 'redis://h:1/5',
    'rediss://u:p@h:1/9?db=0&x=1' => 'rediss://u:p@h:1/5?x=1'
  }.each do |given, expected|
    define_method("test_#{given.gsub(/\W/, '_')}_lands_on_the_workers_db") do
      with_redis_url(given) { assert_equal expected, Wurk::Test.redis_url_for_db(5) }
    end
  end

  def test_a_url_with_no_db_path_is_refused
    with_redis_url('unix:///tmp/r.sock?db=0') do
      assert_raises(RuntimeError) { Wurk::Test.redis_url_for_db(5) }
    end
  end

  def test_db_zero_is_refused_outright
    assert_raises(RuntimeError) { Wurk::Test.redis_url_for_db(0) }
  end

  def test_a_negative_offset_cannot_reach_db_zero
    helper = File.expand_path('../test_helper', __dir__)
    out, status = Open3.capture2e({ 'WURK_TEST_DB_OFFSET' => '-1', 'RUBYOPT' => '-rbundler/setup', 'COVERAGE' => nil },
                                  RbConfig.ruby, '-e', "require #{helper.inspect}; exit!(0)")

    refute_predicate status, :success?, out
    assert_includes out, 'DB 0'
  end

  def test_a_run_without_a_redis_url_is_refused_before_anything_connects
    helper = File.expand_path('../test_helper', __dir__)
    env = { 'REDIS_URL' => nil, Wurk::Test::RedisDbLock::OWNER_ENV => nil, 'RUBYOPT' => '-rbundler/setup', 'COVERAGE' => nil }
    out, status = Open3.capture2e(env, RbConfig.ruby, '-e', "require #{helper.inspect}; exit!(0)")

    assert_equal 75, status.exitstatus, out
    assert_includes out, 'REDIS_URL is not set'
  end

  def test_flush_refuses_a_connection_on_db_zero
    error = assert_raises(RuntimeError) { Wurk::Test.flush!(client_listing("id=7 db=0 sub=0\nid=8 db=5 sub=0\n")) }
    assert_includes error.message, 'refusing FLUSHDB'
  end

  def test_flush_refuses_when_it_cannot_read_the_db
    error = assert_raises(RuntimeError) { Wurk::Test.flush!(client_listing("id=8 db=5 sub=0\n")) }
    assert_includes error.message, 'cannot tell'
  end

  def test_flush_wipes_the_workers_own_db
    Wurk.redis do |conn|
      conn.call('SET', 'flush-me', '1')
      Wurk::Test.flush!(conn)

      assert_nil conn.call('GET', 'flush-me')
    end
  end

  private

  # A stub on purpose: this suite must never hold a real connection on DB 0.
  def client_listing(listing)
    conn = Object.new
    conn.define_singleton_method(:call) do |*args|
      case args
      when %w[CLIENT ID] then 7
      when %w[CLIENT LIST] then listing
      else raise "flushed: #{args.inspect}"
      end
    end
    conn
  end
end
