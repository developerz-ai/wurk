# frozen_string_literal: true

require_relative '../test_helper'

class BatchAckRecoveryTest < Wurk::Test::UnitCase
  def setup
    super
    @bid = SecureRandom.urlsafe_base64(10)
    @jid = SecureRandom.hex(12)
    @base = "b-#{@bid}"
  end

  def teardown
    Wurk.redis { |conn| conn.call('UNLINK', *Wurk::Batch.keys_for(@bid)) }
    super
  end

  def test_existing_batch_entry_point_reconciles_committed_success_without_second_decrement
    Wurk.redis do |conn|
      conn.call('HSET', @base, 'total', 1, 'pending', 0, 'failures', 0,
                '_wurk_ack_protocol', 'success-v1', '_wurk_success_ack', @jid)
      conn.call('SADD', "#{@base}-jids", @jid)

      assert_equal [0, 0, 0, 0], Wurk::Batch.ack_success(conn, @bid, @jid)
      assert_nil conn.call('HGET', @base, '_wurk_success_ack')
    end
  end

  def test_failure_mutator_refuses_interrupted_success_before_changing_failed_membership
    Wurk.redis do |conn|
      conn.call('HSET', @base, 'total', 1, 'pending', 0, 'failures', 0,
                '_wurk_ack_protocol', 'success-v1', '_wurk_success_ack', @jid)
      conn.call('SADD', "#{@base}-jids", @jid)
      error = assert_raises(RedisClient::CommandError) do
        Wurk::Lua::Loader.eval_cached(conn, :batch_ack_failed,
                                      keys: [@base, "#{@base}-failed"], argv: [@jid, 60])
      end
      assert_match(/unreconciled success acknowledgement/, error.message)
      assert_empty conn.call('SMEMBERS', "#{@base}-failed")
      assert_equal '0', conn.call('HGET', @base, 'failures')
    end
  end

  def test_failure_ack_error_does_not_replace_original_job_error
    Wurk.redis do |conn|
      seed(conn, pending: 0, failures: 0)
      conn.call('HSET', @base, '_wurk_success_ack', @jid)
      conn.call('SADD', "#{@base}-jids", @jid)
    end
    reports = []
    reporter = Object.new
    reporter.define_singleton_method(:handle_exception) { |error, context| reports << [error, context] }
    middleware = Wurk::Batch::ServerMiddleware.new
    middleware.config = Wurk.configuration
    middleware.define_singleton_method(:error_config) { reporter }
    original = ArgumentError.new('original job failure')

    raised = assert_raises(ArgumentError) do
      middleware.call(nil, { 'bid' => @bid, 'jid' => @jid, 'class' => 'SyntheticFailure' }, 'default') do
        raise original
      end
    end

    assert_same original, raised
    assert_equal 1, reports.size
    error, context = reports.fetch(0)

    assert_kind_of RedisClient::CommandError, error
    assert_match(/unreconciled success acknowledgement/, error.message)
    assert_equal @bid, context.fetch(:bid)
    assert_equal @jid, context.fetch(:jid)
  end

  def test_failure_ack_rejects_invalid_expiry_before_committing_a_witness
    Wurk.redis do |conn|
      seed(conn, pending: 1, failures: 0)
      conn.call('SADD', "#{@base}-jids", @jid)

      ['bad', '0', '-1', '9223372036854775807'].each do |expiry|
        error = assert_raises(RedisClient::CommandError) do
          Wurk::Lua::Loader.eval_cached(conn, :batch_ack_failed,
                                        keys: [@base, "#{@base}-failed"], argv: [@jid, expiry])
        end
        assert_match(/invalid failure acknowledgement expiry/, error.message)
        assert_equal ['0', nil], conn.call('HMGET', @base, 'failures', '_wurk_failure_ack')
        assert_empty conn.call('SMEMBERS', "#{@base}-failed")
      end
    end
  end

  def test_failed_job_replay_finishes_a_committed_failure_without_incrementing_twice
    Wurk.redis do |conn|
      seed(conn, pending: 1, failures: 1)
      conn.call('SADD', "#{@base}-jids", @jid)
      conn.call('HSET', @base, '_wurk_failure_ack', @jid, '_wurk_failure_ack_expiry', 60)
    end
    middleware = Wurk::Batch::ServerMiddleware.new
    middleware.config = Wurk.configuration

    assert_raises(RuntimeError) do
      middleware.call(nil, { 'bid' => @bid, 'jid' => @jid, 'class' => 'SyntheticFailure' }, 'default') do
        raise 'synthetic failure'
      end
    end

    Wurk.redis do |conn|
      assert_equal ['1', nil], conn.call('HMGET', @base, 'failures', '_wurk_failure_ack')
      assert_equal [@jid], conn.call('SMEMBERS', "#{@base}-failed")
      assert_operator conn.call('TTL', "#{@base}-failed"), :>, 0
    end
  end

  def test_terminal_ack_replays_through_the_death_handler_after_partial_commit
    keys = [@base, "#{@base}-jids", "#{@base}-died", "#{@base}-failed", "#{@base}-pkids"]
    Wurk.redis do |conn|
      seed(conn, pending: 0, failures: 1)
      conn.call('SADD', keys[1], @jid)
      conn.call('SADD', keys[3], @jid)
      source = Wurk::Lua::SCRIPTS.fetch(:batch_ack_complete)
      seam = '-- wurk-death-ack-committed:'

      assert_includes source, seam
      interrupted = source.sub(seam, "if true then error('injected after death commit') end\n    #{seam}")
      error = assert_raises(RedisClient::CommandError) { conn.call('EVAL', interrupted, 5, *keys, @jid, 60) }
      assert_match(/injected after death commit/, error.message)
      assert_equal ['1', '0', @jid], conn.call('HMGET', @base, 'death', 'failures', '_wurk_death_ack')
      assert_equal([1, 0, 1], keys[1, 3].map { |key| conn.call('SCARD', key) })
      error = assert_raises(RedisClient::CommandError) { Wurk::Batch.ack_success(conn, @bid, @jid) }
      assert_match(/unreconciled death acknowledgement/, error.message)
    end

    Wurk::Batch::DeathHandler.call({ 'bid' => @bid, 'jid' => @jid }, RuntimeError.new('test death'))

    Wurk.redis do |conn|
      assert_equal ['1', '0', nil], conn.call('HMGET', @base, 'death', 'failures', '_wurk_death_ack')
      assert_equal([0, 1, 0], keys[1, 3].map { |key| conn.call('SCARD', key) })
      assert_equal [0, 1, 0, 0, 0, 1],
                   Wurk::Lua::Loader.eval_cached(conn, :batch_ack_complete, keys: keys, argv: [@jid, 60])
    end
    assert Wurk::Batch::Callbacks.dedup_marked?(@bid, 'death')
    assert Wurk::Batch::Callbacks.dedup_marked?(@bid, 'complete')
    refute Wurk::Batch::Callbacks.dedup_marked?(@bid, 'success')
  ensure
    Wurk.redis do |conn|
      conn.call('ZREM', 'dead-batches', @bid)
      conn.call('UNLINK', "#{@base}-death", "#{@base}-complete", "#{@base}-success")
    end
  end

  def test_second_terminal_ack_materializes_first_death_then_accounts_for_both_jobs
    keys = [@base, "#{@base}-jids", "#{@base}-died", "#{@base}-failed", "#{@base}-pkids"]
    other = SecureRandom.hex(12)
    Wurk.redis do |conn|
      seed(conn, pending: 0, failures: 1)
      conn.call('SADD', keys[1], @jid, other)
      conn.call('SADD', keys[3], @jid, other)
      conn.call('HSET', @base, 'death', 1, '_wurk_death_ack', @jid,
                '_wurk_death_ack_expiry', 60, '_wurk_death_ack_first', 1)

      assert_equal [0, 2, 1, 0, 0, 1],
                   Wurk::Lua::Loader.eval_cached(conn, :batch_ack_complete, keys: keys, argv: [other, 60])
      assert_equal ['0', nil], conn.call('HMGET', @base, 'failures', '_wurk_death_ack')
      assert_equal [@jid, other].sort, conn.call('SMEMBERS', keys[2]).sort
      assert_empty conn.call('SMEMBERS', keys[3])
      assert_equal [0, 2, 0, 0, 0, 1],
                   Wurk::Lua::Loader.eval_cached(conn, :batch_ack_complete, keys: keys, argv: [@jid, 60])
    end
  end

  def test_reconciled_first_death_survives_failure_before_commit_of_the_next_death
    keys = [@base, "#{@base}-jids", "#{@base}-died", "#{@base}-failed", "#{@base}-pkids"]
    other = SecureRandom.hex(12)
    Wurk.redis do |conn|
      seed(conn, pending: 0)
      conn.call('SADD', keys[1], @jid, other)
      conn.call('HSET', @base, 'death', 1, '_wurk_death_ack', @jid,
                '_wurk_death_ack_expiry', 60, '_wurk_death_ack_first', 1)
      source = Wurk::Lua::SCRIPTS.fetch(:batch_ack_complete)
      marker = "    redis.call('HSET', batch, unpack(fields))"

      assert_includes source, marker
      source = source.sub(marker, "    error('second commit unavailable')\n#{marker}")

      error = assert_raises(RedisClient::CommandError) { conn.call('EVAL', source, 5, *keys, other, 60) }
      assert_match(/second commit unavailable/, error.message)
      assert_equal [@jid], conn.call('SMEMBERS', keys[2])
    end

    Wurk::Batch::DeathHandler.call({ 'bid' => @bid, 'jid' => other }, RuntimeError.new('test death'))

    assert Wurk::Batch::Callbacks.dedup_marked?(@bid, 'death')
  ensure
    Wurk.redis do |conn|
      conn.call('ZREM', 'dead-batches', @bid)
      conn.call('UNLINK', "#{@base}-death", "#{@base}-complete", "#{@base}-success")
    end
  end

  def test_child_recovery_cannot_clear_a_committed_unmaterialized_parent_death
    Wurk.redis do |conn|
      seed(conn, pending: 0)
      conn.call('SADD', "#{@base}-jids", @jid)
      conn.call('HSET', @base, 'death', 1, '_wurk_death_ack', @jid,
                '_wurk_death_ack_expiry', 60, '_wurk_death_ack_first', 1)
    end

    Wurk::Batch::Callbacks.clear_death_on_recovery(@bid)

    assert Wurk::Batch::Callbacks.death_fired?(@bid)
  end

  def test_success_finalizes_prior_failure_before_decrementing_its_count
    Wurk.redis do |conn|
      seed(conn, pending: 1, failures: 1)
      conn.call('SADD', "#{@base}-jids", @jid)
      conn.call('HSET', @base, '_wurk_failure_ack', @jid, '_wurk_failure_ack_expiry', 60)

      assert_equal [1, 0, 0, 0], Wurk::Batch.ack_success(conn, @bid, @jid)
      assert_equal ['0', nil], conn.call('HMGET', @base, 'failures', '_wurk_failure_ack')
      assert_empty conn.call('SMEMBERS', "#{@base}-failed")
    end
  end

  def test_native_partial_script_replay_clears_failed_membership_with_the_same_commit
    Wurk.redis do |conn|
      seed(conn, pending: 2, failures: 1)
      other = SecureRandom.hex(12)
      conn.call('SADD', "#{@base}-jids", @jid, other)
      conn.call('SADD', "#{@base}-failed", @jid)
      source = Wurk::Lua::SCRIPTS.fetch(:batch_ack_success)
      seam = '-- wurk-success-ack-committed:'

      assert_includes source, seam
      interrupted = source.sub(seam, "if true then error('injected after success commit') end\n    #{seam}")
      error = assert_raises(RedisClient::CommandError) do
        conn.call('EVAL', interrupted, 4, @base, "#{@base}-jids", "#{@base}-failed", "#{@base}-pkids", @jid)
      end
      assert_match(/injected after success commit/, error.message)
      assert_equal ['1', '0', @jid], conn.call('HMGET', @base, 'pending', 'failures', '_wurk_success_ack')
      assert_equal [@jid, other].sort, conn.call('SMEMBERS', "#{@base}-jids").sort
      assert_equal [@jid], conn.call('SMEMBERS', "#{@base}-failed")
      assert_equal [1, 0, 0, 0], Wurk::Batch.ack_success(conn, @bid, other)
      assert_equal [0, 0, 0, 0], Wurk::Batch.ack_success(conn, @bid, @jid)
      assert_equal ['0', '0', nil], conn.call('HMGET', @base, 'pending', 'failures', '_wurk_success_ack')
      assert_empty conn.call('SMEMBERS', "#{@base}-failed")
    end
  end

  def test_real_server_middleware_finalizes_prior_ack_and_executes_only_current_body
    other = SecureRandom.hex(12)
    Wurk.redis do |conn|
      seed(conn, pending: 1)
      conn.call('HSET', @base, '_wurk_success_ack', @jid)
      conn.call('SADD', "#{@base}-jids", @jid, other)
    end
    middleware = Wurk::Batch::ServerMiddleware.new
    middleware.config = Wurk.configuration
    bodies = []
    middleware.call(nil, { 'bid' => @bid, 'jid' => other, 'class' => 'SyntheticRecoveryJob' }, 'default') do
      bodies << other
    end

    assert_equal [other], bodies
    Wurk.redis do |conn|
      assert_equal '0', conn.call('HGET', @base, 'pending')
      assert_empty conn.call('SMEMBERS', "#{@base}-jids")
      assert_nil conn.call('HGET', @base, '_wurk_success_ack')
    end
  end

  def test_all_other_mutation_families_refuse_witness_before_any_own_write
    Wurk.redis do |conn|
      seed(conn, pending: 0)
      conn.call('HSET', @base, '_wurk_success_ack', @jid)
      conn.call('SADD', "#{@base}-jids", @jid)
      auxiliary = "recovery:#{@bid}"
      flow = "#{auxiliary}:flow"
      node = "#{auxiliary}:node"
      child = "#{auxiliary}:child"
      conn.call('HSET', flow, 'expiry', '60', 'state', 'running')
      conn.call('HSET', node, 'state', 'enqueued')
      conn.call('HSET', child, 'sentinel', 'retained')
      cases = guarded_cases(auxiliary, flow, node, child)
      keys = (cases.flat_map { |_, own_keys, _| own_keys } + Wurk::Batch.keys_for(@bid)).uniq
      before = keys.to_h { |key| [key, conn.call('DUMP', key)] }
      cases.each do |name, own_keys, argv|
        error = assert_raises(RedisClient::CommandError, name.to_s) do
          Wurk::Lua::Loader.eval_cached(conn, name, keys: own_keys, argv: argv)
        end
        assert_match(/unreconciled success acknowledgement/, error.message, name.to_s)
        assert_equal before, keys.to_h { |key| [key, conn.call('DUMP', key)] }, name.to_s
      end
    ensure
      conn.call('UNLINK', *keys) if keys
    end
  end

  def test_legacy_default_ack_keeps_original_hash_shape
    Wurk.redis do |conn|
      conn.call('HSET', @base, 'total', 1, 'pending', 1, 'failures', 0)
      conn.call('SADD', "#{@base}-jids", @jid)

      assert_equal [1, 0, 0, 0], Wurk::Batch.ack_success(conn, @bid, @jid)
      assert_equal %w[failures pending total], conn.call('HKEYS', @base).sort
      assert_equal [0, 0, 0, 0], Wurk::Batch.ack_success(conn, @bid, @jid)
    end
  end

  def test_success_counter_commit_preserves_integer_precision
    Wurk.redis do |conn|
      seed(conn, pending: '9007199254740993', failures: '9007199254740993')
      conn.call('SADD', "#{@base}-jids", @jid)
      conn.call('SADD', "#{@base}-failed", @jid)
      Wurk::Batch.ack_success(conn, @bid, @jid)

      assert_equal %w[9007199254740992 9007199254740992], conn.call('HMGET', @base, 'pending', 'failures')
    end
  end

  def test_malformed_or_unknown_protocol_refuses_before_membership_removal
    Wurk.redis do |conn|
      seed(conn, pending: 0)
      conn.call('SADD', "#{@base}-jids", @jid)
      assert_raises(RedisClient::CommandError) { Wurk::Batch.ack_success(conn, @bid, @jid) }
      assert_equal [@jid], conn.call('SMEMBERS', "#{@base}-jids")
      conn.call('HSET', @base, '_wurk_ack_protocol', 'future-protocol')
      assert_raises(RedisClient::CommandError) { Wurk::Batch.ack_success(conn, @bid, @jid) }
      assert_equal [@jid], conn.call('SMEMBERS', "#{@base}-jids")
    end
  end

  private

  def guarded_cases(auxiliary, flow, node, child)
    [
      [:batch_ack_failed, [@base, "#{@base}-failed"], [@jid, 60]],
      [:batch_ack_complete, [@base, "#{@base}-jids", "#{@base}-died", "#{@base}-failed", "#{@base}-pkids"],
       [@jid, 60]],
      [:batch_remove_jobs, [@base, "#{@base}-jids", "#{@base}-failed", "#{@base}-pkids"], [@jid]],
      [:batch_hold, [@base, "#{@base}-jids"], [@jid, 60]],
      [:batch_push,
       [@base, "#{@base}-jids", "#{auxiliary}:queue", "#{auxiliary}:queues",
        "#{@base}-died", "#{auxiliary}:dead"], ['q', @jid, '{}', @bid, 60]],
      [:batch_schedule, ["#{auxiliary}:schedule", @base, "#{@base}-jids"], ['1', '{}', @jid, 60]],
      [:batch_kid_done, [@base, "#{@base}-jids", "#{@base}-pkids"], ['child']],
      [:batch_link_child, [@base, "#{@base}-kids", "#{@base}-pkids"], ['child', 60]],
      [:batch_delete, [@base, "#{auxiliary}:batches", "#{auxiliary}:dead"], [@bid, 1, 0]],
      [:batch_delete,
       [child, "#{auxiliary}:batches", "#{auxiliary}:dead", @base, "#{@base}-jids", "#{@base}-pkids",
        "#{@base}-kids"], ['child', 1, 1]],
      [:flow_create,
       ["#{auxiliary}:new-flow", "#{auxiliary}:flows", "#{auxiliary}:batches", "#{auxiliary}:queues",
        "#{auxiliary}:schedule", node, @base, "#{@base}-jids", "#{auxiliary}:queue"],
       ['f', 1, 60, 1, 1, 'default', 0, -100, '{}']],
      [:flow_advance,
       [flow, "#{auxiliary}:queues", "#{auxiliary}:schedule", "#{auxiliary}:dead", node, "#{auxiliary}:status",
        "#{auxiliary}:dep", @base, "#{@base}-jids", "#{auxiliary}:queue"], [0, 1, 1000, 1]]
    ]
  end

  def seed(conn, pending:, failures: 0)
    conn.call('HSET', @base, 'total', 2, 'pending', pending, 'failures', failures, '_wurk_ack_protocol', 'success-v1')
  end
end
