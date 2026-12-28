# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../bench/soak/redis_server'
require_relative '../../bench/soak/run'

class SoakStoreFullTest < Wurk::Test::UnitCase
  def setup
    super
    require_redis_server!
    @dir = Dir.mktmpdir('wurk-soak-store-full')
    @store = WurkSoak::RedisServer.new(dir: @dir).start
    @client = @store.client
  end

  def teardown
    @client&.close
    @store&.stop
    FileUtils.remove_entry(@dir) if @dir
    super
  end

  def test_write_rejection_preserves_existing_keys_and_restores_config
    @client.call('CONFIG', 'SET', 'maxmemory-policy', 'allkeys-lru')
    original = @client.call('CONFIG', 'GET', 'maxmemory', 'maxmemory-policy')
    @client.call('SET', 'before-fault', 'must-survive')

    @store.with_store_full do
      assert_equal 'must-survive', @client.call('GET', 'before-fault')
      error = assert_raises(RedisClient::CommandError) { @client.call('SET', 'must-fail', 'new') }
      assert_match(/\AOOM\b/, error.message)
    end

    assert_equal original, @client.call('CONFIG', 'GET', 'maxmemory', 'maxmemory-policy')
    assert_equal 'OK', @client.call('SET', 'must-fail', 'after')
  end

  def test_rejects_a_process_id_mismatch_before_changing_configuration
    pid = @store.pid
    original = @client.call('CONFIG', 'GET', 'maxmemory', 'maxmemory-policy')
    @store.instance_variable_set(:@pid, Process.pid)
    commands = []
    control = @store.client
    call = control.method(:call)
    control.define_singleton_method(:call) do |*args|
      commands << args
      call.call(*args)
    end
    @store.define_singleton_method(:client) { control }

    error = assert_raises(RuntimeError) { @store.with_store_full { flunk 'wrong server admitted' } }
    assert_match(/differs from owned PID/, error.message)
    assert_equal [%w[INFO server]], commands
    assert_equal original, @client.call('CONFIG', 'GET', 'maxmemory', 'maxmemory-policy')
  ensure
    @store.instance_variable_set(:@pid, pid)
  end

  def test_store_full_is_explicitly_opt_in
    assert_includes WurkSoak::Chaos::OPS, 'store_full'
    refute_includes WurkSoak::Run::DEFAULT_OPS.split(','), 'store_full'
  end

  def test_retains_memory_refusal_for_twenty_seconds_before_restoring
    previous = ENV.fetch('SOAK_LEDGER', nil)
    ENV['SOAK_LEDGER'] = File.join(@dir, 'fault-ledger.tsv')
    original = @client.call('CONFIG', 'GET', 'maxmemory', 'maxmemory-policy')
    chaos = WurkSoak::Chaos.new(swarm: nil, redis: @store, ops: ['store_full'], interval: 1)
    client = @client
    windows = []
    chaos.define_singleton_method(:sleep) do |seconds|
      windows << [seconds, client.call('CONFIG', 'GET', 'maxmemory', 'maxmemory-policy')]
    end

    chaos.store_full

    assert_equal [[20, { 'maxmemory' => '1', 'maxmemory-policy' => 'noeviction' }]], windows
    assert_equal original, @client.call('CONFIG', 'GET', 'maxmemory', 'maxmemory-policy')
  ensure
    previous ? ENV['SOAK_LEDGER'] = previous : ENV.delete('SOAK_LEDGER')
  end

  def test_restores_settings_when_fault_observer_raises
    original = @client.call('CONFIG', 'GET', 'maxmemory', 'maxmemory-policy')

    assert_raises(IOError) { @store.with_store_full { raise IOError, 'fault observer failed' } }
    assert_equal original, @client.call('CONFIG', 'GET', 'maxmemory', 'maxmemory-policy')
    assert_equal 'OK', @client.call('SET', 'post-error', 'recovered')
  end
end
