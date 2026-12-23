# frozen_string_literal: true

require_relative '../test_helper'

# Top-level so a forked child resolves it by name.
#
# The §2.6 shape of a job that grows its own batch, written to be re-run safely:
# the second run sees the work was started and returns. Its first run is killed
# inside the block.
class BatchHoldKill9Worker
  include Wurk::Job

  def perform(runs_key)
    return if Wurk.redis { |conn| conn.call('INCR', runs_key) } > 1

    batch.jobs { ::Process.kill('KILL', ::Process.pid) && sleep }
  end
end

# Real fork, real `kill -9`, the real parent handing the job back. Once the re-run
# is acked nothing of the batch is queued, retried or running, so nothing is left
# that could still finish it: it has to be finished by then.
class BatchHoldKill9Test < Wurk::Test::UnitCase
  def setup
    super
    @queue = "holdkill-#{Process.pid}-#{object_id}"
    @runs = "#{@queue}-runs"
    @config = Wurk::Configuration.new
    @config.logger = ::Logger.new(IO::NULL)
    @config[:timeout] = 5
    @config.server_middleware.add(Wurk::Batch::ServerMiddleware)
  end

  def teardown
    @config&.reset_redis_pools!
  ensure
    super
  end

  def test_a_batch_whose_job_was_killed_in_the_block_finishes_after_the_re_run
    batch = Wurk::Batch.new
    batch.jobs { BatchHoldKill9Worker.set(queue: @queue).perform_async(@runs) }

    with_swarm do
      assert wait_for(30) { redis('GET', @runs).to_i >= 2 }, 'the killed job was never run again'
      assert wait_for(10) { redis('HGET', "b-#{batch.bid}", 'success') == '1' },
             "the batch never finished: #{redis('HGETALL', "b-#{batch.bid}").to_h.slice('total', 'pending')}, " \
             "live #{redis('SMEMBERS', "b-#{batch.bid}-jids")}"
    end
  end

  private

  def with_swarm
    swarm = Wurk::Swarm.new(topology: Wurk::Topology.flat(count: 1, queues: [@queue], concurrency: 1),
                            config: @config, shutdown_timeout: 5)
    swarm.boot(install_signals: false)
    supervisor = Thread.new { swarm.supervise }
    yield
  ensure
    begin
      swarm.shutdown(timeout: 5)
    rescue StandardError
      nil
    end
    stop_supervisor_thread(supervisor, 15)
  end

  def redis(*command) = Wurk.redis { |conn| conn.call(*command) }

  def wait_for(seconds)
    deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + seconds
    until (result = yield)
      return false if ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) > deadline

      sleep 0.1
    end
    result
  end
end
