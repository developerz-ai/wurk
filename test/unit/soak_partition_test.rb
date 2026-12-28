# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require_relative '../../bench/soak/redis_server'
require_relative '../../bench/soak/chaos'
require_relative '../../bench/soak/run'

class SoakPartitionTest < Wurk::Test::UnitCase
  # Healthy round trips need a bounded but generous deadline: the 50 ms window
  # belongs to injected-fault assertions, which pass their own explicit timeouts.
  HEALTHY_TIMEOUT = 2

  def setup
    super
    require_redis_server!
    @dir = Dir.mktmpdir('soak-partition')
    @server = WurkSoak::RedisServer.new(dir: @dir, proxy: true)
    @server.start
    @clients = []
    @readers = []
  end

  def teardown
    @server&.stop
    @fault&.join(2)
    @readers&.each { |thread| raise 'Redis reader leaked after teardown' unless thread.join(2) }
    @clients&.each(&:close)
    FileUtils.rm_rf(@dir) if @dir
    super
  end

  def test_store_is_reaped_if_proxy_shutdown_raises
    proxy = @server.instance_variable_get(:@proxy)
    stop = proxy.method(:stop)
    proxy.define_singleton_method(:stop) do
      stop.call
      raise IOError, 'proxy failed during shutdown'
    end
    pid = @server.pid

    assert_raises(IOError) { @server.stop }
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
    refute_predicate @server, :alive?
  ensure
    proxy.singleton_class.remove_method(:stop)
  end

  def test_proxy_and_control_reach_the_same_owned_store_without_changing_database
    refute_equal @server.control_url, @server.url
    assert_match(%r{\Aredis://127\.0\.0\.1:\d+/1\z}, @server.url)
    assert_equal 'PONG', proxied.call('PING')
    proxied.call('SET', 'through-proxy', 'yes')

    assert_equal 'yes', direct.call('GET', 'through-proxy')
    assert_predicate @server.proxy_stats[:active_connections], :positive?
  end

  def test_partition_blackholes_existing_and_new_connections_but_not_the_control_plane
    client = proxied

    assert_equal 'PONG', client.call('PING')
    client.timeout = 0.5
    # Far longer than the test needs, which heals it itself: a loaded box slept through
    # a short fault and then waited for a partition that had already healed.
    @fault = Thread.new { @server.partition_for(60) }
    wait_for { @server.proxy_stats[:partitioned] }

    assert_equal 'PONG', direct.call('PING')
    direct.call('SET', 'control-plane-works', 'yes')
    assert_raises(RedisClient::ConnectionError) { client.call('SET', 'must-not-arrive', 'x') }
    dropped = @server.proxy_stats.fetch(:dropped_bytes)
    partition_socket = TCPSocket.new('127.0.0.1', URI.parse(@server.url).port)
    partition_socket.write("SELECT 1\r\nSET new-connection-must-not-arrive x\r\n")
    wait_for { @server.proxy_stats.fetch(:dropped_bytes) > dropped }

    assert_nil direct.call('GET', 'must-not-arrive')
    assert_nil direct.call('GET', 'new-connection-must-not-arrive')
    assert_predicate @server.proxy_stats[:dropped_bytes], :positive?
    @server.heal_partition

    assert @fault.join(2), 'partition waiter did not finish after healing'
    assert partition_socket.wait_readable(2), 'partition-era socket stayed open after healing'
    assert_nil partition_socket.read(1)
    client.timeout = HEALTHY_TIMEOUT

    assert_equal 'PONG', client.call('PING')
    assert_equal 'PONG', proxied(timeout: 1).call('PING')
    assert_equal 'yes', proxied(timeout: 1).call('GET', 'control-plane-works')
    assert_nil direct.call('GET', 'must-not-arrive'), 'discarded commands must not replay after recovery'
    assert_nil direct.call('GET', 'new-connection-must-not-arrive'), 'partition-era writes must not replay'
  ensure
    partition_socket&.close
  end

  def test_partition_discards_replies_to_commands_accepted_before_the_fault
    # blocking_call's effective deadline is its timeout plus read_timeout; keep
    # it inside the reader's 2s join bound.
    client = proxied(timeout: 0.05)
    client.timeout = HEALTHY_TIMEOUT
    client.call('PING')
    client.timeout = 0.05
    outcome = Queue.new
    @readers << Thread.new do
      outcome << client.blocking_call(1, 'BLPOP', 'accepted-before-fault', 0)
    rescue RedisClient::ConnectionError => e
      outcome << e
    end
    wait_for { direct.call('INFO', 'clients').match?(/^blocked_clients:1\r?$/) }
    @fault = Thread.new { @server.partition_for(5) }
    wait_for { @server.proxy_stats[:partitioned] }
    direct.call('RPUSH', 'accepted-before-fault', 'reply-must-be-dropped')

    assert @readers.last.join(2), 'client did not time out while replies were blackholed'
    assert_kind_of RedisClient::ConnectionError, outcome.pop
    assert_equal 0, direct.call('LLEN', 'accepted-before-fault'), 'the owned store must have applied BLPOP'
    assert_predicate @server.proxy_stats[:dropped_bytes], :positive?
    @server.heal_partition

    assert @fault.join(2)
    assert_equal 'PONG', proxied.call('PING')
  end

  def test_healthy_proxy_preserves_large_binary_payloads_with_bounded_buffers
    payload = ("a\0b" * 50_000).b
    client = proxied(timeout: 1)

    assert_equal 'OK', client.call('SET', 'binary', payload)
    assert_equal payload, client.call('GET', 'binary')
    assert_equal payload, direct.call('GET', 'binary')
  end

  def test_invalid_fault_durations_cannot_leave_a_live_proxy_partitioned
    [0, -1, 91, Float::INFINITY, Float::NAN].each do |seconds|
      assert_raises(ArgumentError) { @server.partition_for(seconds) }
    end
    refute @server.proxy_stats[:partitioned]
    assert_equal 'PONG', proxied.call('PING')
  end

  def test_deadline_heals_and_discards_partitioned_streams
    client = proxied
    client.call('PING')
    elapsed = @server.partition_for(0.1)

    assert_operator elapsed, :>=, 0.1
    refute @server.proxy_stats[:partitioned]
    assert_equal 0, @server.proxy_stats[:active_connections]
    assert_equal 'PONG', proxied.call('PING')
    assert_equal 1, @server.proxy_stats[:partitions]
  end

  def test_stop_cancels_a_ninety_second_fault_and_closes_every_owned_socket_and_thread
    client = proxied
    client.call('PING')
    port = URI.parse(@server.url).port
    pid = @server.pid
    @fault = Thread.new { @server.partition_for(90) }
    wait_for { @server.proxy_stats[:partitioned] }
    @server.stop

    assert @fault.join(2), 'shutdown left a fault waiter alive'
    refute_predicate @server, :alive?
    assert_raises(Errno::ECHILD) { Process.waitpid(pid, Process::WNOHANG) }
    assert_equal 0, @server.proxy_stats[:active_connections]
    refute @server.proxy_stats[:reactor_alive]
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new('127.0.0.1', port) }
    @server.stop
  end

  def test_healthy_proxy_default_timeout_is_bounded_above_the_fault_window
    client = proxied

    assert_operator client.read_timeout, :>=, 1
    assert_operator client.write_timeout, :>=, 1
    assert_operator client.connect_timeout, :>=, 1
    assert_operator client.read_timeout, :<=, 2
    assert_operator client.write_timeout, :<=, 2
    assert_operator client.connect_timeout, :<=, 2
  end

  def test_nonpartition_runs_keep_the_original_direct_connection_path
    @server.stop
    @server = WurkSoak::RedisServer.new(dir: @dir)
    @server.start

    refute_includes WurkSoak::Run.new({}).instance_variable_get(:@opts).fetch(:chaos), 'partition'
    assert_equal @server.control_url, @server.url
    assert_equal 'PONG', direct.call('PING')
    assert_raises(ArgumentError) { @server.partition_for(5) }
  end

  def test_owned_store_restart_retains_the_proxy_endpoint_and_control_path
    url = @server.url
    previous_pid = @server.pid

    assert_equal 'PONG', proxied.call('PING')
    @server.kill9_and_restart

    assert_equal url, @server.url
    refute_equal previous_pid, @server.pid
    assert_raises(Errno::ECHILD) { Process.waitpid(previous_pid, Process::WNOHANG) }
    assert_equal 'PONG', direct.call('PING')
    assert_equal 'PONG', proxied.call('PING')
    assert @server.proxy_stats[:reactor_alive]
  end

  def test_harness_worker_environment_uses_the_faulted_route_not_the_control_connection
    runner = WurkSoak::Run.new('SOAK_CHAOS' => 'partition', 'SOAK_PARTITION_SECONDS' => '5')
    runner.instance_variable_set(:@redis, @server)
    runner.instance_variable_set(:@ledger, File.join(@dir, 'ledger.tsv'))
    worker_url = runner.send(:swarm_env).fetch('REDIS_URL')

    assert_equal @server.url, worker_url
    refute_equal @server.control_url, worker_url
  end

  def test_chaos_selects_each_supported_duration_and_pairs_outage_evidence
    path = File.join(@dir, 'ledger.tsv')
    previous = ENV.fetch('SOAK_LEDGER', nil)
    ENV['SOAK_LEDGER'] = path
    fake = Struct.new(:port, :durations) do
      def partition_for(seconds)
        durations << seconds
        seconds
      end
    end.new(12_345, [])
    [5, 35, 90].each do |seconds|
      WurkSoak::Chaos.new(swarm: nil, redis: fake, ops: ['partition'], interval: 1,
                          partition_seconds: [seconds]).partition
    end

    assert_equal [5, 35, 90], fake.durations
    events = File.readlines(path).map { |line| line.split("\t").first }

    assert_equal %w[chaos outage_start outage_end] * 3, events
    assert_raises(ArgumentError) do
      WurkSoak::Chaos.new(swarm: nil, redis: fake, ops: ['partition'], interval: 1, partition_seconds: [91])
    end
  ensure
    previous ? ENV['SOAK_LEDGER'] = previous : ENV.delete('SOAK_LEDGER')
  end

  private

  def proxied(timeout: HEALTHY_TIMEOUT)
    client = RedisClient.config(url: @server.url, timeout:, reconnect_attempts: 0).new_client
    @clients << client
    client
  end

  def direct
    @direct ||= begin
      client = @server.client
      @clients << client
      client
    end
  end

  def wait_for
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
    until yield
      flunk 'proxy did not reach the requested state' if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      Thread.pass
    end
  end
end
