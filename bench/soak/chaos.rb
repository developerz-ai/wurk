# frozen_string_literal: true

require 'json'
require 'English'
require_relative 'ledger'
require_relative 'sampler'

module WurkSoak
  # One fault every `interval` seconds, picked at random from `ops`, each
  # written to the ledger before it lands so the verdict can attribute what it
  # causes. Ops:
  #
  #   kill9         SIGKILL the oldest child (mid-perform + deferred-ACK windows)
  #   term          SIGTERM one child: its graceful drain, then a respawn
  #   usr1          rolling restart of the whole swarm
  #   parent_kill9  SIGKILL the parent; children drain on pdeathsig, a new
  #                 parent is started at once (an orchestrator restart)
  #   redis_restart SIGKILL redis-server, boot it again from its AOF
  #   pause         CLIENT PAUSE ALL for `pause_ms`
  #   partition     blackhole harness producer/workers through the owned proxy (5/35/90 s)
  #   store_full    lower capacity for 20 s; native refusal is sampled with bounded refill
  #
  # The oldest child is the kill target because a child that dies young starts
  # its slot's crash streak, and a streak on every slot exits the swarm
  # (lib/wurk/swarm/crash_watch.rb) — that would test the chaos rate, not Wurk.
  class Chaos
    OPS = %w[kill9 term usr1 parent_kill9 redis_restart pause partition store_full store_rewind].freeze

    PARTITION_SECONDS = [5, 35, 90].freeze

    def initialize(swarm:, redis:, ops:, interval:, pause_ms: 3000, rng: Random.new,
                   partition_seconds: PARTITION_SECONDS, snapshot_age: 5)
      unknown = ops - OPS
      raise ArgumentError, "unknown chaos op(s) #{unknown.join(', ')}; known: #{OPS.join(', ')}" if unknown.any?

      unless !partition_seconds.empty? && (partition_seconds - PARTITION_SECONDS).empty?
        raise ArgumentError, "partition seconds must be chosen from #{PARTITION_SECONDS.join(', ')}"
      end

      @snapshot_age = Float(snapshot_age)
      unless @snapshot_age.finite? && @snapshot_age.positive? && @snapshot_age <= 120
        raise ArgumentError, 'snapshot age must be positive and <= 120 seconds'
      end

      @partition_seconds = partition_seconds
      @swarm = swarm
      @redis = redis
      @ops = ops
      @interval = interval
      @pause_ms = pause_ms
      @rng = rng
      @stop = false
    end

    def run
      return if @ops.empty?

      until @stop
        sleep_until_next
        break if @stop

        public_send(@ops.sample(random: @rng))
      end
    end

    def stop! = (@stop = true)

    def kill9
      pid = oldest_child or return
      Ledger.record('chaos', pid, 'kill9', format('age=%.0f', Sampler.age(pid).to_f))
      ::Process.kill(:KILL, pid)
    rescue Errno::ESRCH
      nil
    end

    def term
      pid = oldest_child or return
      Ledger.record('chaos', pid, 'term')
      ::Process.kill(:TERM, pid)
    rescue Errno::ESRCH
      nil
    end

    def usr1
      Ledger.record('chaos', @swarm.pid, 'usr1')
      @swarm.signal(:USR1)
    end

    def parent_kill9
      Ledger.record('chaos', @swarm.pid, 'parent_kill9')
      @swarm.kill9_parent
      @swarm.start
    end

    def redis_restart
      Ledger.record('chaos', @redis.port, 'redis_restart')
      Ledger.record('outage_start')
      down = @redis.kill9_and_restart
      Ledger.record('outage_end', '-', '-', format('%.2f', down))
    end

    def pause
      Ledger.record('chaos', @redis.port, 'pause', @pause_ms)
      Ledger.record('outage_start')
      c = @redis.client
      c.call('CLIENT', 'PAUSE', @pause_ms, 'ALL')
      sleep(@pause_ms / 1000.0)
      Ledger.record('outage_end')
    ensure
      c&.close
    end

    # Only the harness URL is blackholed; direct store control stays reachable.
    def partition
      seconds = @partition_seconds.sample(random: @rng)
      Ledger.record('chaos', @redis.port, 'partition', seconds)
      Ledger.record('outage_start')
      elapsed = @redis.partition_for(seconds)
      Ledger.record('outage_end', '-', '-', format('%.2f', elapsed))
    end

    def store_full
      started = nil
      pressure = nil
      window_id = nil
      on_attempt = lambda do |id|
        window_id = id
        Ledger.record('store_pressure_start', id, 'store_full')
      end
      Ledger.record('chaos', @redis.port, 'store_full', 20)
      @redis.with_store_full(on_attempt:) do |sampler|
        started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        if sampler
          pressure = sampler
          sampler.call
        else
          sleep 20
        end
      end
      elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started
      cap_seconds = pressure ? pressure.receipt.fetch('cap_observed_seconds') : elapsed
      Ledger.record('store_full_end', @redis.port, 'store_full', format('%.6f', cap_seconds))
      Ledger.record('store_pressure_end', pressure.id, 'store_full', JSON.generate(pressure.receipt)) if pressure
    ensure
      record_pressure_failure(window_id, pressure, $ERROR_INFO) if window_id && $ERROR_INFO
    end

    # A rollback is not a generic outage waiver: exact storage differences get
    # their own receipt while the original strict loss/batch verdict stays intact.
    def store_rewind
      checkpoint = @redis.snapshot
      Ledger.record('snapshot', checkpoint.id, 'store_rewind', checkpoint.sha256)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @snapshot_age
      sleep 0.05 until @stop || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      return if @stop

      Ledger.record('chaos', @redis.port, 'store_rewind', checkpoint.id)
      Ledger.record('rewind_start', checkpoint.id, 'store_rewind', checkpoint.sha256)
      receipt = @redis.restore_snapshot(checkpoint)
      Ledger.record('rewind_complete', checkpoint.id, 'store_rewind', JSON.generate(receipt.fetch('artifact')))
    end

    private

    def record_pressure_failure(window_id, pressure, error)
      causes = []
      while error && causes.size < 8
        causes << { 'class' => error.class.name, 'message' => error.message,
                    'site' => error.backtrace.to_a.find { |line| line.include?('bench/soak/') } }
        error = error.cause
      end
      failure = (pressure&.receipt || { 'id' => window_id, 'samples' => [] }).merge(
        'errors' => causes, 'error_chain_truncated' => !error.nil?
      )
      Ledger.record('store_pressure_failed', window_id, 'store_full', JSON.generate(failure))
    end

    def oldest_child
      @swarm.children.filter_map { |pid| (age = Sampler.age(pid)) && [age, pid] }.max&.last
    end

    def sleep_until_next
      deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + @interval
      sleep 0.2 until @stop || ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) >= deadline
    end
  end
end
