# frozen_string_literal: true

require_relative '../test_helper'

# Every periodic job, rollup and queue warning in the cluster hangs off one lock,
# and nothing said who held it or when it moved.
class LeaderLogTest < Wurk::Test::UnitCase
  KEY = 'leader-log-test'

  def setup
    super
    @log = StringIO.new
    @config = Wurk::Configuration.new
    @config.logger = ::Logger.new(@log)
    @config.redis = { url: Wurk::Test.redis_url }
    @leader = Wurk::Leader.new(config: @config, key: KEY, owner: 'me:1:abc', initial_wait: 0)
  end

  def teardown
    @config.reset_redis_pools!
  ensure
    super
  end

  def test_gaining_the_lock_is_logged_once_and_renewing_it_is_not
    3.times { @leader.acquire }

    assert_equal 1, @log.string.lines.size, @log.string
    assert_match(/INFO.*leader.*me:1:abc/i, @log.string)
  end

  def test_losing_the_lock_to_another_process_is_a_warning_that_names_it
    @leader.acquire
    @log.truncate(0)
    take_the_lock('other:2:def')

    2.times { @leader.acquire }

    assert_equal 1, @log.string.lines.size, @log.string
    assert_match(/WARN.*lost.*other:2:def/i, @log.string)
  end

  def test_giving_the_lock_up_on_shutdown_is_logged_and_is_not_a_warning
    @leader.acquire
    @log.truncate(0)

    @leader.release

    assert_equal 1, @log.string.lines.size, @log.string
    assert_match(/INFO.*releas/i, @log.string)
  end

  # Naming the new holder takes a round trip, and nothing may fire on the old lease
  # while it is under way.
  def test_leadership_is_given_up_before_the_new_holder_is_looked_up
    @leader.acquire
    take_the_lock('other:2:def')
    leading = []
    @leader.define_singleton_method(:redis_call) do |**options, &block|
      leading << leader?
      super(**options, &block)
    end

    @leader.acquire

    assert_equal [true, false, false], leading, 'campaign, holder, lease'
  end

  # The lease may still be ours; the process just cannot tell.
  def test_a_leader_that_cannot_confirm_its_lease_says_it_stepped_down
    @leader.acquire
    @log.truncate(0)
    @leader.define_singleton_method(:campaign) { |_| raise RedisClient::CannotConnectError, 'gone' }

    2.times { @leader.send(:tick_once) }

    assert_equal 1, @log.string.lines.grep(/WARN.*me:1:abc stepped down.*CannotConnectError/).size, @log.string
    refute_predicate @leader, :leader?
  end

  # A hundred followers recheck every half minute for as long as they live.
  def test_a_follower_that_never_led_says_nothing
    take_the_lock('other:2:def')

    3.times { @leader.acquire }
    @leader.release

    assert_empty @log.string
  end

  private

  def take_the_lock(owner) = Wurk.redis { |c| c.call('SET', KEY, owner, 'EX', 30) }
end
