# frozen_string_literal: true

require_relative '../test_helper'
require 'open3'
require 'rbconfig'

# bench/require_profile.rb profiles for the better part of a minute before the
# entry that needs Redis. It says so first, with the exit code the test suite
# and bin/check use for a missing environment (75), and never falls back to the
# shared localhost:6379.
class BenchRequireProfileTest < Wurk::Test::UnitCase
  ROOT = File.expand_path('../..', __dir__)

  def test_without_a_redis_url_it_stops_before_profiling_anything
    out, status = profile({ 'REDIS_URL' => nil })

    assert_equal 75, status.exitstatus, out
    assert_match(%r{\Arequire_profile: REDIS_URL is not set.*bin/redis env}m, out)
    refute_match(/^\s+from |\| entry \|/, out)
  end

  def test_an_unreachable_redis_stops_it_too
    out, status = profile({ 'REDIS_URL' => 'redis://127.0.0.1:1' }, '--entries', 'wurk:server')

    assert_equal 75, status.exitstatus, out
    assert_match(%r{\Arequire_profile: no Redis at redis://127\.0\.0\.1:1/\d+}, out)
    refute_match(/^\s+from |\| entry \|/, out)
  end

  def test_an_entry_that_needs_no_redis_runs_without_one
    out, status = profile({ 'REDIS_URL' => nil }, '--entries', 'wurk:client', '--runs', '1', '--top', '1')

    assert_predicate status, :success?, out
    assert_match(/^\| wurk:client \|/, out)
  end

  private

  def profile(env, *flags)
    env = { 'BUNDLE_GEMFILE' => File.join(ROOT, 'Gemfile'), 'COVERAGE' => nil, 'WURK_BENCH_DB' => nil }.merge(env)
    Open3.capture2e(env, RbConfig.ruby, '-rbundler/setup', '-I', File.join(ROOT, 'lib'),
                    File.join(ROOT, 'bench/require_profile.rb'), *flags)
  end
end
