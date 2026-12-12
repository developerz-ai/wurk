# frozen_string_literal: true

require_relative '../test_helper'
require 'wurk/batch/callback_recovery/discovery'
require 'wurk/batch/callback_recovery/planner'
require 'open3'
require 'io/wait'
require 'rbconfig'
require 'securerandom'
require 'logger'

class BatchCallbackPlannerTest < Wurk::Test::UnitCase
  def setup
    super
    @url = Wurk::Test.redis_url
    Wurk.configuration.redis = { url: @url }
    Wurk.configuration.logger = Logger.new(IO::NULL)
    @pool = Wurk.configuration.redis_pool
    @redis = RedisClient.config(url: @url).new_client
    @namespace = "planner-#{SecureRandom.hex(8)}"
    @env = { 'REDIS_URL' => @url, 'PROOF_NAMESPACE' => @namespace }
  end

  def teardown
    @redis.close
    super
  end

  def actor(mode, env = {})
    path = File.expand_path('../support/callback_planner/actor.rb', __dir__)
    library = File.expand_path('../../lib', __dir__)
    output, error, status = Open3.capture3(@env.merge(env), RbConfig.ruby, '-I', library, path, mode,
                                           stdin_data: "CONTINUE\n")

    assert_predicate status, :success?, "#{mode} failed: #{error}\n#{output}"
    JSON.parse(output.lines.last)
  end

  def seed(nested: false)
    @env['NESTED'] = nested ? '1' : '0'
    seeded = actor('seed')
    @bid = seeded.fetch('bid')
    @parent = seeded.fetch('parent')
    @env['SOURCE_BID'] = @bid
    @key = "b-#{@bid}"
  end

  def queued
    @redis.call('LRANGE', "queue:#{@namespace}:callbacks", 0, -1).map { |raw| JSON.parse(raw) }
  end

  def test_new_process_recovers_retained_normal_middleware_payload_after_original_private_ack
    seed
    actor('perform', 'FAIL_CALLBACK_PUBLISH' => '1', 'UNKNOWN_PREPARED_RESULT' => '1')

    assert_equal %w[0 1], @redis.call('HMGET', @key, 'pending', '_wurk_callback_dirty')
    assert_empty queued
    retained = @redis.call('HGET', @key, '_wurk_cb_prepared:complete:0')

    assert_equal '1', @redis.call('GET', "#{@namespace}:prepared")
    actor('discover', 'PROBE_VERSION' => 'changed')

    assert_equal retained.b, @redis.call('HGET', @key, '_wurk_cb_prepared:complete:0').b
    complete = queued.find { |job| job.fetch('args')[2] == 'complete' }
    success = queued.find { |job| job.fetch('args')[2] == 'success' }

    assert_equal 'initial', complete.fetch('prepared_by')
    assert_equal 'changed', success.fetch('prepared_by')
    assert_equal 12_345_678_901_234_567, complete.fetch('args')[3].fetch('amount_cents')
    assert_equal 'λ😀', complete.fetch('args')[3].fetch('label')
    result = actor('callbacks')

    assert_equal({ 'complete' => '1', 'success' => '1', 'body' => '1', 'prepared' => '2' }, result)
  end

  def test_nested_recovery_enrolls_callbacks_without_replaying_original_body
    seed(nested: true)
    actor('perform', 'FAIL_CALLBACK_PUBLISH' => '1')
    actor('discover')
    result = actor('callbacks')

    assert_equal %w[1 1 1 1 1 4],
                 result.values_at('complete', 'success', 'parent_complete', 'parent_success', 'body', 'prepared')
  end

  def test_unknown_root_enqueue_result_remains_at_least_once_without_invented_parent_membership
    seed
    actor('perform', 'UNKNOWN_ROOT_RESULT' => '1')

    assert_operator queued.size, :>, 0
    actor('discover')
    complete = queued.select { |job| job.fetch('args')[2] == 'complete' }

    assert_equal 1, complete.map { |job| job.fetch('jid') }.uniq.size
    assert(complete.all? { |job| !job.key?('bid') })
    result = actor('callbacks')

    assert_operator result.fetch('complete').to_i, :>=, 1
    assert_equal %w[1 1 2], result.values_at('success', 'body', 'prepared')
  end

  def test_callback_budget_resumes_reserved_event_without_repreparation
    seed
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool)

    assert_equal :pending, planner.call(@bid, limit: 1)
    assert_equal 1, queued.size
    assert_equal '1', @redis.call('HGET', @key, '_wurk_callback_dirty')
    assert_equal :settled, planner.call(@bid, limit: 1)
    assert_equal %w[complete success], queued.map { |job| job.fetch('args')[2] }.sort
  end

  def test_callback_free_parent_chain_advances_only_one_level_per_plan
    bids = Array.new(24) { |index| "#{@namespace}-#{index}" }
    bids.each_with_index do |bid, index|
      key = "b-#{bid}"
      @redis.call('HSET', key, '_wurk_callback_planner', 'v1', '_wurk_callback_protocol', 'v1',
                  '_wurk_ack_protocol', 'success-v1', '_wurk_callback_dirty', index.zero? ? '1' : '0',
                  '_wurk_callback_revision', '1', 'callbacks', '[]', 'pending', '0',
                  'parent_bid', bids[index + 1].to_s)
      @redis.call('SADD', "b-#{bids[index + 1]}-pkids", bid) if index + 1 < bids.size
    end
    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool)

    bids.each_with_index do |bid, index|
      assert_equal :settled, planner.call(bid, limit: 1)
      assert_equal '0', @redis.call('HGET', "b-#{bid}", '_wurk_callback_dirty')
      next if index + 1 == bids.size

      assert_equal '1', @redis.call('HGET', "b-#{bids[index + 1]}", '_wurk_callback_dirty')
      next if index + 2 == bids.size

      assert_equal '0', @redis.call('HGET', "b-#{bids[index + 2]}", '_wurk_callback_dirty')
      assert_equal 1, @redis.call('SISMEMBER', "b-#{bids[index + 2]}-pkids", bids[index + 1])
    end
  end

  def self.refuse_shape(job, mode)
    job['args'].pop if mode == 'shape'
  end

  def refused_middleware(mode)
    Class.new do
      define_method(:call) do |_worker, job, _queue, _pool, &block|
        next nil if mode == 'halt'

        job['at'] = Time.now.to_f + 100 if mode == 'schedule'
        job['track'] = true if mode == 'track'
        job['bid'] = 'unowned-parent' if mode == 'parent'
        job['class'] = 'PlannerProofBody' if mode == 'class'
        BatchCallbackPlannerTest.refuse_shape(job, mode)
        job['jid'] = 'a' * 24 if mode == 'jid'
        job['args'][0] = 'foreign-source' if mode == 'source'
        job['args'][1] = 'UnownedCallback' if mode == 'target'
        job['args'][2] = 'death' if mode == 'event'
        block.call
      end
    end
  end

  def test_unsupported_preparation_retains_intent_and_never_publishes
    %w[halt schedule track parent class shape jid source target event].each do |mode|
      seed
      actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
      chain = Wurk.configuration.client_middleware.dup
      chain.add(refused_middleware(mode))
      client = Wurk::Client.new(pool: @pool, chain: chain)
      planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool, client: client)
      assert_raises(Wurk::Batch::CallbackRecovery::Planner::UnsupportedPreparation) { planner.call(@bid) }
      assert_empty queued
      assert_equal '1', @redis.call('HGET', @key, '_wurk_callback_dirty')
      assert_nil @redis.call('HGET', @key, '_wurk_cb_prepared:complete:0')
    end
  end

  def parent_mutating_client(change, parent_key)
    chain = Wurk.configuration.client_middleware.dup
    middleware = Class.new do
      define_method(:call) do |_worker, _job, _queue, pool, &block|
        pool.with do |conn|
          field = change == 'death' ? 'death' : '_wurk_callback_planner'
          value = change == 'death' ? '1' : 'unsupported'
          conn.call('HSET', parent_key, field, value)
        end
        block.call
      end
    end
    chain.add(middleware)
    Wurk::Client.new(pool: @pool, chain: chain)
  end

  def test_parent_authority_change_after_preparation_refuses_new_native_enrollment
    seed(nested: true)
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    parent_key = "b-#{@parent}"
    before = @redis.call('HMGET', parent_key, 'pending', 'total')
    client = parent_mutating_client('version', parent_key)
    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool, client: client)
    error = begin
      planner.call(@bid)
    rescue RedisClient::CommandError, Wurk::Batch::CallbackRecovery::Planner::UnsupportedPreparation => e
      e
    end

    assert_equal before, @redis.call('HMGET', parent_key, 'pending', 'total')
    assert_instance_of RedisClient::CommandError, error
    assert_includes error.message, 'callback parent planner authority unavailable'
    assert_equal 0, @redis.call('SCARD', "#{parent_key}-jids")
    assert_empty queued
    assert_equal '1', @redis.call('HGET', @key, '_wurk_callback_dirty')
  end

  def test_held_parent_refuses_the_child_without_leaving_indexes_and_allows_retry
    parent = Wurk::Batch.new
    child = Wurk::Batch.new
    child.tags = [@namespace]
    parent_key = "b-#{parent.bid}"
    child_key = "b-#{child.bid}"

    parent.jobs do
      @redis.call('HSET', parent_key, '_wurk_success_ack', 'held')
      assert_raises(RedisClient::CommandError) { child.jobs {} }
      assert_equal 0, @redis.call('EXISTS', child_key)
      assert_nil @redis.call('ZSCORE', 'batches', child.bid)
      assert_equal 0, @redis.call('SISMEMBER', "tags:#{@namespace}", child.bid)
      assert_equal 0, @redis.call('SISMEMBER', "#{parent_key}-kids", child.bid)
      assert_equal 0, @redis.call('SISMEMBER', "#{parent_key}-pkids", child.bid)

      @redis.call('HDEL', parent_key, '_wurk_success_ack')
      child.jobs {}

      assert_equal parent.bid, @redis.call('HGET', child_key, 'parent_bid')
      refute_nil @redis.call('ZSCORE', 'batches', child.bid)
      assert_equal 1, @redis.call('SISMEMBER', "tags:#{@namespace}", child.bid)
      assert_equal 1, @redis.call('SISMEMBER', "#{parent_key}-kids", child.bid)
      assert_equal 1, @redis.call('SISMEMBER', "#{parent_key}-pkids", child.bid)
    ensure
      @redis.call('HDEL', parent_key, '_wurk_success_ack')
    end
  end

  def test_healthy_child_callbacks_enter_the_dead_parent_without_firing_parent_success
    seed(nested: true)
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    parent_key = "b-#{@parent}"
    @redis.call('SADD', "#{parent_key}-died", 'previously-dead-sibling-job')
    client = parent_mutating_client('death', parent_key)
    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool, client: client)

    assert_equal :settled, planner.call(@bid)
    assert_equal %w[complete success], queued.map { |job| job.fetch('args')[2] }.sort
    assert_equal 0, @redis.call('SISMEMBER', "#{parent_key}-pkids", @bid)
    result = actor('callbacks')

    assert_equal %w[1 1 1], result.values_at('complete', 'success', 'parent_complete')
    assert_nil result.fetch('parent_success')
    assert_equal '1', @redis.call('HGET', parent_key, 'death')
  end

  def test_accepted_parent_admission_replays_after_parent_authority_changes
    seed(nested: true)
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    parent_key = "b-#{@parent}"
    job = { 'class' => 'Wurk::Batch::CallbackJob', 'jid' => SecureRandom.hex(12), 'bid' => @parent,
            'queue' => "#{@namespace}:callbacks", 'args' => [@bid, 'PlannerProofCallback', 'complete', {}] }
    marker = '-- callback-admission-committed:'
    script = Wurk::Lua::SCRIPTS.fetch(:callback_publish).sub(marker, "error('injected accepted admission')\n#{marker}")
    keys = [parent_key, "#{parent_key}-jids", "queue:#{job.fetch('queue')}", 'queues']
    argv = [job.fetch('jid'), job.fetch('queue'), JSON.generate(job), Wurk::Batch::DEFAULT_EXPIRY_SECONDS, 'planner-v1']
    error = assert_raises(RedisClient::CommandError) { @redis.call('EVAL', script, keys.size, *keys, *argv) }
    assert_includes error.message, 'injected accepted admission'
    assert_equal %w[1 1], @redis.call('HMGET', parent_key, 'pending', 'total')
    @redis.call('HSET', parent_key, 'death', '1', '_wurk_callback_planner', 'unsupported')
    writer = Wurk::Batch::CallbackRecovery.new(pool: @pool)

    assert_equal 1, writer.publish(parent_bid: @parent, job: job, require_planner: true)
    assert_equal 1, writer.publish(parent_bid: @parent, job: job, require_planner: true)
    assert_equal %w[1 1], @redis.call('HMGET', parent_key, 'pending', 'total')
    assert_nil @redis.call('HGET', parent_key, '_wurk_callback_admission')
    assert_equal 1, queued.size
  end

  def test_supported_option_enrichment_and_routing_keep_immutable_delivery_identity
    seed
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    queue = "#{@namespace}:enriched"
    chain = Wurk.configuration.client_middleware.dup
    middleware = Class.new do
      define_method(:call) do |_worker, job, _queue, _pool, &block|
        job.fetch('args').fetch(3)['enriched'] = true
        job['queue'] = queue
        block.call
      end
    end
    chain.add(middleware)
    client = Wurk::Client.new(pool: @pool, chain: chain)
    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool, client: client)

    assert_equal :settled, planner.call(@bid)
    jobs = @redis.call('LRANGE', "queue:#{queue}", 0, -1).map { |raw| JSON.parse(raw) }

    assert_equal 2, jobs.size
    jobs.each do |job|
      assert_equal @bid, job.fetch('args')[0]
      assert_equal 'PlannerProofCallback', job.fetch('args')[1]
      assert job.fetch('args')[3].fetch('enriched')
      assert_equal queue, job.fetch('queue')
      refute job.key?('bid')
    end
  end

  def test_buffered_client_does_not_treat_volatile_memory_as_durable_callback_publication
    seed
    actor('perform', 'RELIABLE_PUSH' => '1', 'FAIL_CALLBACK_PUBLISH' => '1')

    assert_empty queued
    assert_equal '1', @redis.call('HGET', @key, '_wurk_callback_dirty')
    actor('discover', 'RELIABLE_PUSH' => '1')

    assert_equal %w[complete success], queued.map { |job| job.fetch('args')[2] }.sort
    assert_equal '1', actor('callbacks').fetch('body')
  end

  def test_stale_planner_cannot_clear_newer_intent_after_real_reopen_and_ack
    seed
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    initial = @redis.call('HGET', @key, '_wurk_callback_revision')
    path = File.expand_path('../support/callback_planner/actor.rb', __dir__)
    library = File.expand_path('../../lib', __dir__)
    Open3.popen3(@env.merge('PAUSE_PLAN_FINISH' => '1'), RbConfig.ruby, '-I', library, path,
                 'plan_once') do |input, output, errors, waiter|
      begin
        assert output.wait_readable(30), 'planner did not reach finish barrier'
        assert_equal "FINISH_READY\n", output.gets
        actor('reopen')
        actor('perform', 'SKIP_CALLBACK_FIRE' => '1')

        assert_operator @redis.call('HGET', @key, '_wurk_callback_revision').to_i, :>, initial.to_i
      ensure
        input.puts('CONTINUE')
        input.flush
      end

      assert output.wait_readable(30), 'planner did not return'
      assert_equal 'pending', JSON.parse(output.gets).fetch('state')
      assert waiter.join(10), 'planner did not exit'
      assert_predicate waiter.value, :success?, errors.read
    end
    assert_equal '1', @redis.call('HGET', @key, '_wurk_callback_dirty')
    assert_equal 'settled', actor('plan_once').fetch('state')
    assert_equal '0', @redis.call('HGET', @key, '_wurk_callback_dirty')
    assert_equal 2, queued.size
    assert_equal '2', @redis.call('GET', "#{@namespace}:body")
  end

  def test_reopened_child_retains_parent_barrier_when_stale_planner_propagates
    seed(nested: true)
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    parent_barrier = "b-#{@parent}-pkids"
    path = File.expand_path('../support/callback_planner/actor.rb', __dir__)
    library = File.expand_path('../../lib', __dir__)
    Open3.popen3(@env.merge('PAUSE_PLAN_PROPAGATE' => '1'), RbConfig.ruby, '-I', library, path,
                 'plan_once') do |input, output, errors, waiter|
      begin
        assert output.wait_readable(30), 'planner did not reach propagation barrier'
        assert_equal "PROPAGATE_READY\n", output.gets
        actor('reopen')

        assert_operator @redis.call('SCARD', "#{@key}-jids"), :>, 0
      ensure
        input.puts('CONTINUE')
        input.flush
      end

      assert output.wait_readable(30), 'planner did not return'
      assert_equal 'pending', JSON.parse(output.gets).fetch('state')
      assert waiter.join(10), 'planner did not exit'
      assert_predicate waiter.value, :success?, errors.read
    end

    assert_equal 1, @redis.call('SISMEMBER', parent_barrier, @bid)
    assert_equal '1', @redis.call('HGET', @key, '_wurk_callback_dirty')
  end

  def test_child_without_callbacks_completes_its_legacy_parent
    seed(nested: true)
    parent_key = "b-#{@parent}"
    @redis.call('HDEL', parent_key, '_wurk_callback_planner', '_wurk_callback_protocol')
    @redis.call('HSET', @key, 'callbacks', '[]')
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')

    separate_pool = Wurk::RedisPool.new(size: 1, url: @url)
    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: separate_pool)

    assert_equal :pending, planner.call(@bid)
    assert_equal 1, @redis.call('SISMEMBER', "#{parent_key}-pkids", @bid)
    assert_equal '1', @redis.call('HGET', @key, '_wurk_callback_dirty')
    assert_empty queued

    assert_equal 'settled', actor('plan_once').fetch('state')
    assert_equal 0, @redis.call('SCARD', "#{parent_key}-pkids")
    assert_equal %w[complete success], queued.map { |job| job.fetch('args')[2] }.sort
    result = actor('callbacks')

    assert_equal %w[1 1], result.values_at('parent_complete', 'parent_success')
  ensure
    separate_pool&.disconnect!
  end

  def test_child_drain_defers_parent_callbacks_until_the_parents_live_job_finishes
    seed(nested: true)
    @redis.call('HSET', @key, 'callbacks', '[]')
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    actor('reopen', 'SOURCE_BID' => @parent)

    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool)

    assert_equal :settled, planner.call(@bid)
    assert_equal 0, @redis.call('SCARD', "b-#{@parent}-pkids")
    assert_equal 1, @redis.call('SCARD', "b-#{@parent}-jids")
    assert_empty queued

    actor('perform', 'SOURCE_BID' => @parent)
    result = actor('callbacks')

    assert_equal %w[1 1], result.values_at('parent_complete', 'parent_success')
    assert_nil result.fetch('complete')
    assert_nil result.fetch('success')
  end

  def test_damaged_persisted_plans_remain_observable_and_publish_nothing
    seed
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool)
    valid = [1, '[["complete","PlannerProofCallback",{}]]', 'default', '', 1]
    cases = [
      [[2, *valid.drop(1)], '0', 'unsupported callback plan'],
      [valid.dup.tap { |plan| plan[2] = '' }, '0', 'unsupported callback plan routing'],
      [valid.dup.tap { |plan| plan[1] = '{}' }, '0', 'callback registry must be an array'],
      [valid.dup.tap { |plan| plan[1] = '[["complete","PlannerProofCallback",[]]]' }, '0',
       'unsupported callback registry entry'],
      [valid.dup.tap { |plan| plan[4] = 2 }, '0', 'callback plan count disagrees'],
      [valid, '2', 'callback plan cursor outside registry']
    ]
    cases.each do |plan, cursor, reason|
      raw = JSON.generate(plan)
      @redis.call('HSET', @key, '_wurk_cb_plan:complete', raw, '_wurk_cb_cursor:complete', cursor)
      error = assert_raises(ArgumentError) { planner.call(@bid) }

      assert_equal reason, error.message
      assert_equal [raw, cursor, '1'], @redis.call('HMGET', @key, '_wurk_cb_plan:complete',
                                                   '_wurk_cb_cursor:complete', '_wurk_callback_dirty')
      assert_empty queued
    end
  end

  def test_dirty_batch_with_another_live_job_waits_for_a_current_drain
    seed
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    @redis.call('SADD', "#{@key}-jids", 'another-job')
    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool)

    assert_equal :pending, planner.call(@bid)
    assert_nil @redis.call('HGET', @key, '_wurk_cb_plan:complete')
    assert_equal '1', @redis.call('HGET', @key, '_wurk_callback_dirty')
    assert_empty queued
  end

  def test_discovery_recovers_current_complete_and_skips_ineligible_success
    seed
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    @redis.call('HSET', @key, 'death', '1')
    checkpoint = "#{@namespace}:checkpoint"
    page = ['install', '', 0, SecureRandom.hex(16), '0', JSON.generate([@key]), 1]
    Wurk::Lua::Loader.eval_cached(@redis, :callback_scan_checkpoint, keys: [checkpoint], argv: page)
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: @pool, checkpoint: checkpoint)

    assert_equal({ visited: 1, recovered: 1, malformed: 0 }, scanner.call(limit: 1).to_h)
    assert_equal(['complete'], queued.map { |job| job.fetch('args')[2] })
    assert_equal '0', @redis.call('HGET', @key, '_wurk_callback_dirty')
    assert_nil @redis.call('HGET', @key, '_wurk_cb_plan:success')
  end

  def test_invalid_planning_budget_refuses_before_touching_dirty_intent
    seed
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool)

    assert_raises(ArgumentError) { planner.call(@bid, limit: 0) }
    assert_equal '1', @redis.call('HGET', @key, '_wurk_callback_dirty')
    assert_empty queued
  end

  def test_unmarked_legacy_batch_is_not_implicitly_enrolled
    seed
    actor('perform', 'SKIP_CALLBACK_FIRE' => '1')
    @redis.call('HDEL', @key, '_wurk_callback_planner')

    assert_equal :idle, Wurk::Batch::CallbackRecovery::Planner.new(pool: @pool).call(@bid)
    assert_empty queued
    assert_nil @redis.call('HGET', @key, '_wurk_cb_plan:complete')
  end
end
