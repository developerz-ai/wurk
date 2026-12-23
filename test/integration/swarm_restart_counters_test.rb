# frozen_string_literal: true

require_relative '../test_helper'
require 'net/http'
require 'securerandom'
require 'socket'

# Real forks, real Redis, a real health listener: a SIGKILLed child shows up
# as `reason="crash"` on the /metrics its replacement serves, so the counter
# lives in the parent and survives the child that counted it. NEVER mock Redis.
class SwarmRestartCountersIntegrationTest < Wurk::Test::UnitCase
  parallelize_me!

  SHUTDOWN_TIMEOUT = 1
  POLL_INTERVAL = 0.1

  def setup
    super
    Wurk::Metrics::ProcessCounters.reset! # this process is the swarm parent
    @queue_name = "restartctr-#{::Process.pid}-#{object_id}-q"
    @port = free_port
    @config = Wurk::Configuration.new
    @config.logger = ::Logger.new(IO::NULL)
    @config.redis = { url: Wurk::Test.redis_url }
    @config[:timeout] = SHUTDOWN_TIMEOUT
    @config.health_check(port: @port, bind: '127.0.0.1')
    @observer = RedisClient.config(url: Wurk::Test.redis_url).new_client
  end

  def teardown
    @observer&.call('DEL', "queue:#{@queue_name}")
    @observer&.call('SREM', 'queues', @queue_name)
    @observer&.close
    @config&.reset_redis_pools!
  ensure
    super
  end

  def test_a_killed_child_counts_as_a_crash_on_the_replacements_metrics
    with_swarm do |swarm, original|
      assert_equal 0, wait_for(30) { restarts('crash') }, 'the first child never served /metrics'

      ::Process.kill('KILL', original)
      replacement = wait_for(30) { (swarm.children.keys - [original]).first }

      assert replacement, "killed child #{original} was never respawned"
      assert_equal 1, wait_for(30) { (value = restarts('crash'))&.positive? && value },
                   'the replacement must report the crash its parent counted'
      assert_equal 0, restarts('rolling')
    end
  end

  # The parent returns a killed child's jobs. Killing every child after that
  # leaves /metrics to one that took the port over and was forked with the
  # parent's count in its memory: it must report the job, and once.
  def test_a_job_the_parent_returned_is_counted_once_by_whoever_takes_the_port
    with_swarm(count: 2) do |swarm, original|
      kill_with_a_stranded_job(original)
      seen = swarm.children.keys.map do |pid|
        ::Process.kill('KILL', pid)

        assert wait_for(40) { swarm.children.size == 2 && !swarm.children.key?(pid) }, "#{pid} was not replaced"
        wait_for(40) { reclaimed }
      end

      assert_equal [1], seen.uniq
    end
  end

  def test_a_rolling_restart_does_not_count_a_returned_job_again
    with_swarm do |swarm, original|
      kill_with_a_stranded_job(original)
      before = wait_for(30) { swarm.children.keys.first }
      swarm.rolling_restart

      assert wait_for(60) { swarm.children.size == 1 && !swarm.children.key?(before) }, 'the child was not replaced'
      assert_equal([1, 1], wait_for(40) { (value = reclaimed) && [value, restarts('rolling')] })
    end
  end

  class StrandedJob
    include Wurk::Job

    def perform; end
  end

  private

  def kill_with_a_stranded_job(pid)
    assert_equal 0, wait_for(30) { reclaimed }, 'no child ever served /metrics'
    strand_job_on(pid)
    ::Process.kill('KILL', pid)

    assert_equal 1, wait_for(30) { (value = reclaimed)&.positive? && value }, 'the reclaim was not counted'
  end

  # What a child SIGKILLed mid-job leaves behind: the payload on its private list.
  def strand_job_on(pid)
    list = Wurk::Fetcher::Reliable.private_queue_name("queue:#{@queue_name}", pid: pid)
    payload = { 'class' => StrandedJob.name, 'args' => [], 'jid' => SecureRandom.hex(12), 'queue' => @queue_name,
                'retry' => false }
    @observer.call('LPUSH', list, Wurk.dump_json(payload))
  end

  def with_swarm(count: 1)
    swarm = Wurk::Swarm.new(topology: Wurk::Topology.flat(count: count, queues: [@queue_name], concurrency: 1),
                            config: @config, shutdown_timeout: SHUTDOWN_TIMEOUT)
    original = swarm.boot(install_signals: false).first
    supervisor = Thread.new { swarm.supervise }
    yield swarm, original
  ensure
    begin
      swarm&.shutdown(timeout: SHUTDOWN_TIMEOUT)
    rescue StandardError
      nil
    end
    stop_supervisor_thread(supervisor, 15) if supervisor
  end

  def restarts(reason) = metric(/^wurk_swarm_child_restarts_total\{reason="#{reason}"\} (\d+)$/)

  def reclaimed = metric(/^wurk_jobs_reclaimed_total\{source="swarm"\} (\d+)$/)

  # nil until a child answers /metrics.
  def metric(line)
    Net::HTTP.get(URI("http://127.0.0.1:#{@port}/metrics"))[line, 1]&.to_i
  rescue SystemCallError, IOError, Net::ReadTimeout
    nil
  end

  def free_port
    server = TCPServer.new('127.0.0.1', 0)
    server.addr[1]
  ensure
    server&.close
  end

  def wait_for(timeout)
    deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + timeout
    loop do
      value = yield
      return value if value
      return nil if ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) > deadline

      sleep POLL_INTERVAL
    end
  end
end
