# frozen_string_literal: true

require_relative '../test_helper'

# `config.redis = { protocol: 2 }` is a redis-client option an app may set (a proxy that
# does not speak HELLO needs it), and under RESP2 the server answers HGETALL and ZPOPMIN
# as flat arrays. These run each reader on a real RESP2 connection.
class Resp2ReplyShapesTest < Wurk::Test::UnitCase
  def setup
    super
    @previous = Wurk.configuration.instance_variable_get(:@redis_config)
    use_redis(url: Wurk::Test.redis_url, protocol: 2)
  end

  def teardown
    super
  ensure
    Wurk.configuration.instance_variable_set(:@redis_config, @previous)
    Wurk.configuration.reset_redis_pools!
  end

  # Without this the tests below could pass on RESP3 and prove nothing.
  def test_the_connection_really_answers_flat_arrays
    Wurk.redis do |conn|
      conn.call('HSET', 'resp2-hash', 'field', 'value')

      assert_equal %w[field value], conn.call('HGETALL', 'resp2-hash')
    end
  end

  def test_an_existing_batch_loads_its_meta
    batch = Wurk::Batch.new
    batch.description = 'nightly import'
    batch.jobs { Wurk::Client.push('class' => 'Resp2Job', 'args' => []) }

    assert_equal 'nightly import', Wurk::Batch.new(batch.bid).description
  end

  def test_a_batch_status_reads_its_counters
    batch = Wurk::Batch.new
    batch.jobs { 2.times { Wurk::Client.push('class' => 'Resp2Job', 'args' => []) } }
    status = Wurk::Batch::Status.new(batch.bid)

    assert_equal 2, status.total
    assert_equal 2, status.pending
  end

  def test_a_job_set_pops_payload_and_score_oldest_first
    set = Wurk::RetrySet.new
    Wurk.redis { |conn| conn.call('ZADD', set.name, '200.0', 'newer', '100.0', 'older') }
    popped = []
    set.pop_each { |payload, score| popped << [payload, score] }

    assert_equal [['older', 100.0], ['newer', 200.0]], popped
  end

  private

  def use_redis(**options)
    Wurk.configuration.instance_variable_set(:@redis_config, options)
    Wurk.configuration.reset_redis_pools!
  end
end
