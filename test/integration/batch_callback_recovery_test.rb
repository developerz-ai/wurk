# frozen_string_literal: true

require_relative '../test_helper'
require 'wurk/batch/callback_recovery'
require 'wurk/batch/callback_recovery/discovery'
require 'json'
require 'securerandom'
require 'open3'
require 'rbconfig'
require 'logger'
require_relative '../support/callback_recovery/workers'
require_relative '../support/callback_recovery/scripts'

class BatchCallbackRecoveryTest < Wurk::Test::UnitCase
  def setup
    super
    @url = Wurk::Test.redis_url
    @client = RedisClient.config(url: @url).new_client
    Wurk.configuration.redis = { url: @url }
    Wurk.configuration.logger = Logger.new(IO::NULL)
    @pool = Wurk.configuration.redis_pool
    @writer = Wurk::Batch::CallbackRecovery.new(pool: @pool)
    @parent = "enroll-#{SecureRandom.hex(8)}"
    @key = "b-#{@parent}"
    @queue = "callbacks-#{SecureRandom.hex(8)}"
    @sink = "sink-#{SecureRandom.hex(8)}"
    @job = {
      'class' => 'Wurk::Batch::CallbackJob', 'jid' => SecureRandom.hex(12), 'bid' => @parent,
      'queue' => @queue, 'args' => ['synthetic-source', 'EnrollmentProofCallback', 'success', { 'sink' => @sink }],
      'retry' => true
    }
    @client.call('HSET', @key, 'pending', '0', 'total', '0', 'failures', '0', 'callbacks', '[]',
                 '_wurk_ack_protocol', 'success-v1', '_wurk_callback_protocol', 'v1')
  end

  def teardown
    @client.close
    super
  end

  def publish(point = '')
    return @writer.publish(parent_bid: @parent, job: @job) if point.empty?

    ProofCallbackScripts.publish(@client, @parent, @job, point)
  end

  def assert_counts(pending, total = pending)
    assert_equal [pending.to_s, total.to_s], @client.call('HMGET', @key, 'pending', 'total')
  end

  def run_worker(count)
    script = File.expand_path('../support/callback_recovery/worker.rb', __dir__)
    library = File.expand_path('../../lib', __dir__)
    output, error, status = Open3.capture3({ 'REDIS_URL' => @url }, RbConfig.ruby, '-I', library,
                                           script, @url, @queue, count.to_s)

    assert_predicate status, :success?, "actual Processor failed: #{error}\n#{output}"
    assert_operator JSON.parse(output).fetch('pid'), :>, 0
  end

  def test_interrupted_membership_retains_exact_parent_accounting
    assert_raises(RedisClient::CommandError) { publish('after_member') }
    assert_counts(1)
    publish

    assert_counts(1)
    assert_equal 1, @client.call('LLEN', "queue:#{@queue}")
    run_worker(1)

    assert_counts(0, 1)
    assert_equal '1', @client.call('GET', @sink)
  end

  def test_each_publication_boundary_replays_without_recounting
    %w[after_commit after_member after_push after_published].each do |point|
      @job['jid'] = SecureRandom.hex(12)
      assert_raises(RedisClient::CommandError) { publish(point) }
      publish

      assert_equal '1', @client.call('HGET', @key, 'pending')
      copies = @client.call('LLEN', "queue:#{@queue}")
      run_worker(copies)

      assert_equal '0', @client.call('HGET', @key, 'pending')
      assert_nil @client.call('HGET', @key, '_wurk_callback_admission')
    end
    assert_equal '4', @client.call('HGET', @key, 'total')
    assert_equal '4', @client.call('GET', @sink)
  end

  def test_worker_can_settle_an_interrupted_enqueue_then_skip_its_duplicate_in_a_new_process
    assert_raises(RedisClient::CommandError) { publish('after_push') }
    run_worker(1)

    assert_counts(0, 1)
    assert_equal '1', @client.call('HGET', @key, "_wurk_cb_done:#{@job.fetch('jid')}")
    assert_equal '1', @client.call('GET', @sink)
    assert_equal 2, publish
    duplicate = @client.call('LLEN', "queue:#{@queue}")

    assert_equal 1, duplicate
    run_worker(duplicate)

    assert_counts(0, 1)
    assert_equal '1', @client.call('GET', @sink)
    assert_equal 0, @client.call('SCARD', "#{@key}-jids")
  end

  def test_other_parent_mutator_refuses_until_explicit_declared_key_recovery
    assert_raises(RedisClient::CommandError) { publish('after_commit') }
    error = assert_raises(RedisClient::CommandError) { Wurk::Lua::Loader.eval_cached(@client, :batch_hold, keys: [@key, "#{@key}-jids"], argv: ['hold:ordinary', 100]) }
    assert_includes error.message, 'WURK callback admission pending'
    assert_counts(1, 1)
    @writer.recover(@key)
    Wurk::Lua::Loader.eval_cached(@client, :batch_hold, keys: [@key, "#{@key}-jids"], argv: ['hold:ordinary', 100])

    assert_counts(2, 1)
    assert_equal 1, @client.call('LLEN', "queue:#{@queue}")
    Wurk::Batch.ack_success(@client, @parent, 'hold:ordinary')
    run_worker(1)

    assert_counts(0, 1)
  end

  def test_ordinary_legacy_parent_keeps_its_existing_api
    @client.call('HDEL', @key, '_wurk_ack_protocol', '_wurk_callback_protocol')
    script = Wurk::Lua::SCRIPTS.fetch(:batch_push)
    @client.call('EVAL', script, 6, @key, "#{@key}-jids", "queue:#{@queue}", 'queues', "#{@key}-died", 'dead-batches',
                 @queue, @job.fetch('jid'), JSON.generate(@job), @parent, '2592000')

    assert_counts(1)
    assert_nil @client.call('HGET', @key, '_wurk_callback_admission')
    run_worker(1)

    assert_counts(0, 1)
    assert_nil @client.call('HGET', @key, "_wurk_cb_done:#{@job.fetch('jid')}")
  end

  def test_new_publisher_refuses_missing_explicit_cohort
    @client.call('HDEL', @key, '_wurk_callback_protocol')
    assert_raises(RedisClient::CommandError) { @writer.publish(parent_bid: @parent, job: @job) }
    assert_counts(0)
    assert_equal 0, @client.call('LLEN', "queue:#{@queue}")
  end

  def test_exact_integer_counters_survive_publication_and_ack
    @client.call('HSET', @key, 'pending', '9007199254740993', 'total', '9007199254740993')
    publish

    assert_counts('9007199254740994')
    Wurk::Batch.ack_success(@client, @parent, @job.fetch('jid'))

    assert_counts('9007199254740993', '9007199254740994')
  end

  def test_same_callback_identity_with_different_parent_payload_refuses
    wrong = @job.merge('bid' => 'another-parent')
    assert_raises(ArgumentError) { @writer.publish(parent_bid: @parent, job: wrong) }
    assert_counts(0)
  end

  def discovery_page(keys, cursor: '0')
    { 'protocol' => Wurk::Batch::CallbackRecovery::Discovery::PROTOCOL, 'id' => SecureRandom.hex(16),
      'cursor' => cursor, 'keys' => JSON.generate(keys), 'offset' => '0', 'size' => keys.size.to_s }
  end

  def store_discovery_page(checkpoint, keys)
    @client.call('HSET', checkpoint, *discovery_page(keys).to_a.flatten)
  end

  def discovery(checkpoint, crash: false)
    env = { 'REDIS_URL' => @url, 'CRASH_AFTER_RECOVER' => crash ? '1' : '0' }
    script = File.expand_path('../support/callback_recovery/discovery_worker.rb', __dir__)
    library = File.expand_path('../../lib', __dir__)
    output, error, status = Open3.capture3(env, RbConfig.ruby, '-I', library, script, @url, checkpoint, '1')
    return [output, error, status] if crash

    assert_predicate status, :success?, "discovery failed: #{error}\n#{output}"
    JSON.parse(output)
  end

  def test_restart_replays_effect_before_checkpoint_without_recount_or_duplicate_publication
    assert_raises(RedisClient::CommandError) { publish('after_commit') }
    checkpoint = "checkpoint:#{@parent}"
    store_discovery_page(checkpoint, [@key])
    _output, error, status = discovery(checkpoint, crash: true)

    assert_equal 73, status.exitstatus, error
    assert_equal 0, @client.call('HGET', checkpoint, 'offset').to_i
    assert_counts(1)
    assert_equal 1, @client.call('LLEN', "queue:#{@queue}")
    resumed = discovery(checkpoint)

    assert_equal 1, resumed.fetch('visited')
    assert_equal 0, resumed.fetch('recovered')
    assert_equal 1, @client.call('HGET', checkpoint, 'offset').to_i
    assert_equal 1, @client.call('LLEN', "queue:#{@queue}")
    run_worker(1)

    assert_counts(0, 1)
  end

  def test_bounded_inventory_visits_non_candidates_before_filtering_and_resumes_page_offsets
    assert_raises(RedisClient::CommandError) { publish('after_commit') }
    decoys = ["b-decoy-#{SecureRandom.hex(6)}", "b-decoy-#{SecureRandom.hex(6)}"]
    decoys.each { |key| @client.call('HSET', key, 'description', 'synthetic') }
    checkpoint = "checkpoint:#{@parent}"
    store_discovery_page(checkpoint, [*decoys, @key])
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: checkpoint)
    results = Array.new(3) { scanner.call(limit: 1) }

    assert_equal [1, 1, 1], results.map(&:visited)
    assert_equal [0, 0, 1], results.map(&:recovered)
    assert_equal 3, @client.call('HGET', checkpoint, 'offset').to_i
    assert_counts(1)
    assert_equal 1, @client.call('LLEN', "queue:#{@queue}")
  end

  def test_discovery_creates_a_checkpoint_and_recovers_an_interrupted_publication
    assert_raises(RedisClient::CommandError) { publish('after_commit') }
    checkpoint = "checkpoint:#{@parent}"
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: checkpoint)

    assert_equal({ visited: 1, recovered: 1, malformed: 0 }, scanner.call(limit: 10).to_h)
    assert_equal({ visited: 1, recovered: 0, malformed: 0 }, scanner.call(limit: 10).to_h)
    assert_equal 1, @client.call('HGET', checkpoint, 'offset').to_i
    assert_counts(1)
    assert_equal 1, @client.call('LLEN', "queue:#{@queue}")
  end

  def test_discovery_rejects_implicit_checkpoint_and_nonpositive_or_noninteger_limits
    discovery_class = Wurk::Batch::CallbackRecovery::Discovery

    [nil, ''].each do |checkpoint|
      assert_raises(ArgumentError) { discovery_class.new(pool: @pool, checkpoint: checkpoint) }
    end
    scanner = discovery_class.new(pool: @pool, checkpoint: "checkpoint:#{@parent}")

    [0, -1, '1'].each { |limit| assert_raises(ArgumentError) { scanner.call(limit: limit) } }
  end

  def test_discovery_does_not_overwrite_a_replacement_checkpoint
    checkpoint = "checkpoint:#{@parent}"
    initial_page = discovery_page([@key])
    replacement = discovery_page([], cursor: '42')
    client = @client
    wrapper = Object.new
    wrapper.define_singleton_method(:call) do |*args|
      result = client.call(*args)
      if args[0] == 'EVALSHA' && args[3] == checkpoint && args[4] == 'read'
        client.call('DEL', checkpoint)
        client.call('HSET', checkpoint, *replacement.to_a.flatten)
      end
      result
    end
    pool = Object.new
    pool.define_singleton_method(:with) { |&block| block.call(wrapper) }
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: pool, checkpoint: checkpoint)

    assert_equal({ visited: 0, recovered: 0, malformed: 0 }, scanner.call(limit: 1).to_h)
    assert_equal replacement, client.call('HGETALL', checkpoint)
    client.call('HSET', checkpoint, *initial_page.to_a.flatten)

    assert_equal({ visited: 0, recovered: 0, malformed: 0 }, scanner.call(limit: 1).to_h)
    assert_equal replacement, client.call('HGETALL', checkpoint)
  end

  def test_corrupt_admission_witness_is_retained_and_rejected
    @client.call('HSET', @key, '_wurk_callback_admission', JSON.generate([2, 'unknown-version']))
    assert_raises(ArgumentError) { @writer.recover(@key) }
    assert_equal '[2,"unknown-version"]', @client.call('HGET', @key, '_wurk_callback_admission')
    assert_equal 0, @client.call('LLEN', "queue:#{@queue}")
  end

  def test_actual_reaper_reclaims_callback_after_ack_commit_without_repeating_its_body
    publish
    env = { 'REDIS_URL' => @url, 'CRASH_CALLBACK_ACK' => '1' }
    script = File.expand_path('../support/callback_recovery/worker.rb', __dir__)
    library = File.expand_path('../../lib', __dir__)
    output, error, status = Open3.capture3(env, RbConfig.ruby, '-I', library, script, @url, @queue, '1')

    assert_equal 74, status.exitstatus, "#{error}\n#{output}"
    assert_counts(0, 1)
    assert_equal '1', @client.call('GET', @sink)
    assert_equal '1', @client.call('HGET', @key, "_wurk_cb_done:#{@job.fetch('jid')}")
    assert_equal @job.fetch('jid'), @client.call('HGET', @key, '_wurk_success_ack')
    assert_equal 1, @client.call('SCARD', "#{@key}-jids")
    reaper = Wurk::Fetcher::Reaper.new(Wurk.configuration, grace: 0)

    assert_equal 1, reaper.reclaim!
    assert_equal 1, @client.call('LLEN', "queue:#{@queue}")
    run_worker(1)

    assert_counts(0, 1)
    assert_equal '1', @client.call('GET', @sink)
    assert_nil @client.call('HGET', @key, '_wurk_success_ack')
    assert_equal 0, @client.call('SCARD', "#{@key}-jids")
  end

  def test_stale_queue_read_declares_and_recovers_the_replacement_operation
    assert_raises(RedisClient::CommandError) { publish('after_commit') }
    second_queue = "callbacks-#{SecureRandom.hex(8)}"
    second = @job.merge('jid' => SecureRandom.hex(12), 'queue' => second_queue)
    underlying = @client
    writer = @writer
    key = @key
    parent = @parent
    switched = false
    wrapper = Object.new
    wrapper.define_singleton_method(:call) do |*args|
      result = underlying.call(*args)
      if !switched && args == ['HGET', key, '_wurk_callback_admission']
        switched = true
        writer.recover(key)
        begin
          ProofCallbackScripts.publish(underlying, parent, second, 'after_commit')
        rescue RedisClient::CommandError => e
          raise unless e.message.include?('injected after callback accounting commit')
        end
      end
      result
    end
    Wurk::Batch::CallbackRecovery.recover_from(wrapper, @key)

    assert_counts(2)
    assert_equal @job.fetch('jid'), JSON.parse(@client.call('LINDEX', "queue:#{@queue}", 0)).fetch('jid')
    assert_equal second.fetch('jid'), JSON.parse(@client.call('LINDEX', "queue:#{second_queue}", 0)).fetch('jid')
    run_worker(1)
    @queue = second_queue
    run_worker(1)

    assert_counts(0, 2)
    assert_equal '2', @client.call('GET', @sink)
  end

  def test_operation_identity_refuses_changed_payload_without_recounting
    publish
    args = ['synthetic-source', 'EnrollmentProofCallback', 'success', { 'sink' => 'another-synthetic-key' }]
    changed = @job.merge('args' => args)
    error = assert_raises(RedisClient::CommandError) { @writer.publish(parent_bid: @parent, job: changed) }
    assert_includes error.message, 'callback operation payload changed'
    assert_counts(1)
    assert_equal 1, @client.call('LLEN', "queue:#{@queue}")
  end

  def test_original_payload_bytes_survive_witness_and_publication
    @job['args'][3].merge!('amount_cents' => 12_345_678_901_234_567, 'label' => 'λ😀', 'quoted' => 'a\\b')
    raw = JSON.generate(@job)
    assert_raises(RedisClient::CommandError) { publish('after_commit') }
    receipt = JSON.parse(@client.call('HGET', @key, '_wurk_callback_admission'))

    assert_equal raw.b, receipt.fetch(3).b
    @writer.recover(@key)

    assert_equal raw.b, @client.call('LINDEX', "queue:#{@queue}", 0).b
    run_worker(1)

    assert_counts(0, 1)
  end
end
