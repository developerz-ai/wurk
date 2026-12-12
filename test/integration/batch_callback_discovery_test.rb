# frozen_string_literal: true

require_relative '../test_helper'
require 'wurk/batch/callback_recovery/discovery'
require_relative '../support/callback_recovery/scripts'
require 'securerandom'
require 'logger'

class BatchCallbackDiscoveryTest < Wurk::Test::UnitCase
  def setup
    super
    Wurk.configuration.redis = { url: Wurk::Test.redis_url }
    Wurk.configuration.logger = Logger.new(IO::NULL)
    @client = RedisClient.config(url: Wurk::Test.redis_url).new_client
    @pool = Wurk.configuration.redis_pool
    @checkpoint = "callback-discovery:#{SecureRandom.hex(12)}"
  end

  def teardown
    @client.close
    super
  end

  def page(keys)
    @client.call('HSET', @checkpoint, 'protocol', Wurk::Batch::CallbackRecovery::Discovery::PROTOCOL,
                 'id', SecureRandom.hex(16), 'cursor', '0', 'keys', JSON.generate(keys),
                 'offset', '0', 'size', keys.size)
  end

  def pending_callback
    bid = SecureRandom.hex(12)
    key = "b-#{bid}"
    queue = "callbacks-#{bid}"
    job = { 'class' => 'Wurk::Batch::CallbackJob', 'jid' => SecureRandom.hex(12), 'bid' => bid, 'queue' => queue,
            'args' => ['source', 'DiscoverySyntheticCallback', 'success', {}], 'retry' => true }
    @client.call('HSET', key, 'pending', '0', 'total', '0', 'failures', '0', 'callbacks', '[]',
                 '_wurk_ack_protocol', 'success-v1', '_wurk_callback_protocol', 'v1')
    assert_raises(RedisClient::CommandError) { ProofCallbackScripts.publish(@client, bid, job, 'after_commit') }
    [key, queue]
  end

  def test_malformed_witness_does_not_strand_the_next_valid_candidate
    bad = "b-bad-#{SecureRandom.hex(8)}"
    raw = '[2,"unknown-version"]'
    @client.call('HSET', bad, '_wurk_callback_admission', raw)
    good, queue = pending_callback
    page([bad, good])
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint)
    failure = nil
    begin
      result = scanner.call(limit: 2)
    rescue JSON::ParserError, ArgumentError => e
      failure = e
    end

    assert_nil failure, 'malformed storage witness must not strand unrelated candidates'
    assert_equal({ visited: 2, recovered: 1, malformed: 1 }, result.to_h)
    assert_equal raw, @client.call('HGET', bad, '_wurk_callback_admission')
    assert_equal 1, @client.call('LLEN', "queue:#{queue}")
  end

  def test_checkpoint_progress_has_constant_size_arguments_even_for_a_large_retained_page
    keys = Array.new(120) { |i| "b-#{i}-#{'x' * 200}" }
    page(keys)
    calls = []
    client = @client
    checkpoint = @checkpoint
    wrapper = Object.new
    wrapper.define_singleton_method(:call) do |*args|
      calls << args.drop(4).sum { |arg| arg.to_s.bytesize } if args[0] == 'EVALSHA' && args[3] == checkpoint
      client.call(*args)
    end
    pool = Object.new
    pool.define_singleton_method(:with) { |&block| block.call(wrapper) }
    result = Wurk::Batch::CallbackRecovery::Discovery.new(pool: pool, checkpoint: @checkpoint).call(limit: keys.size)

    assert_equal keys.size, result.visited
    assert_operator calls.size, :>=, keys.size
    assert_operator calls.max, :<=, 512, 'advancing one key must not retransmit the retained page'
  end

  def test_resumed_checkpoint_reads_only_the_budgeted_slice
    keys = Array.new(120) { |i| "b-#{i}-#{'x' * 200}" }
    page(keys)
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint)

    assert_equal 1, scanner.call(limit: 1).visited
    replies = []
    pool = wrapped_pool do |args, result|
      replies << result if args[0] == 'EVALSHA' && args[3] == @checkpoint && args[4] == 'read'
    end
    resumed = Wurk::Batch::CallbackRecovery::Discovery.new(pool: pool, checkpoint: @checkpoint)

    assert_equal 1, resumed.call(limit: 1).visited
    assert_equal 5, replies.fetch(0).size
    assert_equal keys[1], replies.fetch(0).last
  end

  def offset
    @client.call('HGET', @checkpoint, 'offset')
  end

  def test_replacement_with_malformed_json_between_inspection_and_recovery_is_observed_and_skipped
    first, = pending_callback
    second, queue = pending_callback
    page([first, second])
    raw = '{synthetic-malformed'
    client = @client
    switched = false
    wrapper = Object.new
    wrapper.define_singleton_method(:call) do |*args|
      result = client.call(*args)
      if !switched && args[0] == 'HMGET' && args[1] == first
        switched = true
        client.call('HSET', first, '_wurk_callback_admission', raw)
      end
      result
    end
    pool = Object.new
    pool.define_singleton_method(:with) { |&block| block.call(wrapper) }
    result = Wurk::Batch::CallbackRecovery::Discovery.new(pool: pool, checkpoint: @checkpoint).call(limit: 2)

    assert_equal({ visited: 2, recovered: 1, malformed: 1 }, result.to_h)
    assert_equal raw, @client.call('HGET', first, '_wurk_callback_admission')
    assert_equal '2', offset
    assert_equal 1, @client.call('LLEN', "queue:#{queue}")
  end

  def test_unrelated_argument_error_is_not_misclassified_as_a_malformed_witness
    key, = pending_callback
    page([key])
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint)
    scanner.instance_variable_get(:@writer).define_singleton_method(:recover) do |_key|
      raise ArgumentError, 'synthetic programming fault'
    end

    error = assert_raises(ArgumentError) { scanner.call(limit: 1) }
    assert_equal 'synthetic programming fault', error.message
    assert_equal '0', offset
  end

  def test_real_store_oom_refusal_preserves_the_pending_position
    key, = pending_callback
    page([key])
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint)
    refusal = RedisClient::CommandError.new(
      'ERR Error running script (call to 10d4dedc2ed7fbbe1f54ad6dda662c6b90def492): ' \
      "@user_script:15: -ERR OOM command not allowed when used memory > 'maxmemory'"
    )
    loader = Wurk::Lua::Loader
    real_eval_cached = loader.method(:eval_cached)
    loader.define_singleton_method(:eval_cached) do |conn, name, **args|
      raise refusal if name == :callback_scan_checkpoint

      real_eval_cached.call(conn, name, **args)
    end
    begin
      error = assert_raises(RedisClient::CommandError) { scanner.call(limit: 1) }
      assert_includes error.message, 'OOM'
    ensure
      loader.define_singleton_method(:eval_cached, real_eval_cached)
    end

    assert_equal '0', offset
    refute_nil @client.call('HGET', key, '_wurk_callback_admission')
    assert_equal 1, scanner.call(limit: 1).recovered
    assert_equal '1', offset
  end

  def test_old_string_checkpoint_is_explicitly_incompatible_and_is_never_reset
    raw = JSON.generate('cursor' => '0', 'keys' => [], 'offset' => 0)
    @client.call('SET', @checkpoint, raw)
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint)
    error = assert_raises(Wurk::Batch::CallbackRecovery::Discovery::InvalidCheckpoint) { scanner.call(limit: 1) }

    assert_equal 'invalid callback discovery checkpoint', error.message
    assert_nil error.cause
    assert_equal raw, @client.call('GET', @checkpoint)
  end

  def test_corrupt_hash_checkpoint_fails_closed_without_touching_candidates
    key, queue = pending_callback
    page([key])
    @client.call('HSET', @checkpoint, 'offset', '99')
    before = @client.call('HGETALL', @checkpoint)
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint)
    assert_raises(Wurk::Batch::CallbackRecovery::Discovery::InvalidCheckpoint) { scanner.call(limit: 1) }

    assert_equal before, @client.call('HGETALL', @checkpoint)
    assert_equal 0, @client.call('LLEN', "queue:#{queue}")
  end

  def wrapped_pool(&hook)
    client = @client
    wrapper = Object.new
    wrapper.define_singleton_method(:call) do |*args|
      result = client.call(*args)
      hook.call(args, result)
      result
    end
    pool = Object.new
    pool.define_singleton_method(:with) { |&block| block.call(wrapper) }
    pool
  end

  def test_concurrent_visit_cannot_advance_a_new_offset_with_the_old_compare_value
    keys = %w[b-first b-second]
    page(keys)
    other = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint)
    raced = false
    pool = wrapped_pool do |args, _result|
      if !raced && args[0] == 'HMGET' && args[1] == keys.first
        raced = true

        assert_equal 1, other.call(limit: 1).visited
      end
    end
    result = Wurk::Batch::CallbackRecovery::Discovery.new(pool: pool, checkpoint: @checkpoint).call(limit: 1)

    assert_equal 0, result.visited
    assert_equal '1', offset
    assert_equal 1, other.call(limit: 1).visited
    assert_equal '2', offset
  end

  def test_progress_refusal_after_recovery_retries_without_republishing
    key, queue = pending_callback
    page([key])
    client = @client
    checkpoint = @checkpoint
    wrapper = Object.new
    wrapper.define_singleton_method(:call) do |*args|
      if args[0] == 'EVALSHA' && args[3] == checkpoint && args[4] == 'advance'
        raise RedisClient::CommandError, 'synthetic checkpoint write refusal'
      end

      client.call(*args)
    end
    pool = Object.new
    pool.define_singleton_method(:with) { |&block| block.call(wrapper) }
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: pool, checkpoint: @checkpoint)

    error = assert_raises(RedisClient::CommandError) { scanner.call(limit: 1) }

    assert_equal 'synthetic checkpoint write refusal', error.message
    assert_equal '0', offset
    assert_equal 1, @client.call('LLEN', "queue:#{queue}")
    resumed = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint).call(limit: 1)

    assert_equal({ visited: 1, recovered: 0, malformed: 0 }, resumed.to_h)
    assert_equal '1', offset
    assert_equal 1, @client.call('LLEN', "queue:#{queue}")
  end

  def test_lost_progress_reply_resumes_the_committed_offset
    page(%w[b-first b-second])
    dropped = false
    pool = wrapped_pool do |args, result|
      if !dropped && args[0] == 'EVALSHA' && args[3] == @checkpoint && args[4] == 'advance' && result == 1
        dropped = true
        raise RedisClient::ConnectionError, 'synthetic lost progress acknowledgement'
      end
    end
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: pool, checkpoint: @checkpoint)
    assert_raises(RedisClient::ConnectionError) { scanner.call(limit: 1) }
    assert_equal '1', offset
    resumed = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint).call(limit: 1)

    assert_equal 1, resumed.visited
    assert_equal '2', offset
  end

  def test_lost_install_reply_reuses_the_persisted_page_instead_of_scanning_past_it
    _, queue = pending_callback
    scans = 0
    dropped = false
    pool = wrapped_pool do |args, result|
      scans += 1 if args[0] == 'SCAN'
      if !dropped && args[0] == 'EVALSHA' && args[3] == @checkpoint && args[4] == 'install' && result == 1
        dropped = true
        raise RedisClient::ConnectionError, 'synthetic lost page acknowledgement'
      end
    end
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: pool, checkpoint: @checkpoint)
    assert_raises(RedisClient::ConnectionError) { scanner.call(limit: 1) }
    retained = @client.call('HGET', @checkpoint, 'id')
    resumed = scanner.call(limit: 1)

    assert_equal 1, scans
    assert_equal retained, @client.call('HGET', @checkpoint, 'id')
    assert_nil @client.call('HGET', @checkpoint, 'key:0')
    assert_equal 1, resumed.visited
    assert_equal 1, resumed.recovered
    assert_equal 1, @client.call('LLEN', "queue:#{queue}")
  end

  def test_concurrent_first_install_does_not_replace_the_winning_checkpoint
    _, queue = pending_callback
    other = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint)
    raced = false
    pool = wrapped_pool do |args, _result|
      if !raced && args[0] == 'SCAN'
        raced = true

        assert_equal 1, other.call(limit: 1000).recovered
      end
    end
    result = Wurk::Batch::CallbackRecovery::Discovery.new(pool: pool, checkpoint: @checkpoint).call(limit: 1000)

    assert raced
    assert_equal({ visited: 0, recovered: 0, malformed: 0 }, result.to_h)
    assert_equal 1, @client.call('LLEN', "queue:#{queue}")
    assert_operator offset.to_i, :>=, 1
  end

  def test_first_install_write_refusal_leaves_a_readable_checkpoint
    key, queue = pending_callback
    second, second_queue = pending_callback
    script = File.read(File.expand_path('../../lib/wurk/lua/callback_scan_checkpoint.lua', __dir__))
    stage = "for i, value in ipairs(keys) do redis.call('HSET', key, 'key:' .. (i - 1), value) end"
    script = script.sub(stage, "for i, value in ipairs(keys) do if i == 2 then error('synthetic write refusal') end " \
                               "redis.call('HSET', key, 'key:' .. (i - 1), value) end")
    error = assert_raises(RedisClient::CommandError) do
      @client.call('EVAL', script, 1, @checkpoint, 'install', '', '0', SecureRandom.hex(16), '0',
                   JSON.generate([key, second]), '2')
    end
    assert_includes error.message, 'synthetic write refusal'
    assert_equal key, @client.call('HGET', @checkpoint, 'key:0')
    assert_nil @client.call('HGET', @checkpoint, 'key:1')

    result = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: @checkpoint).call(limit: 1000)

    assert_equal 2, result.recovered
    assert_equal 1, @client.call('LLEN', "queue:#{queue}")
    assert_equal 1, @client.call('LLEN', "queue:#{second_queue}")
  end
end
