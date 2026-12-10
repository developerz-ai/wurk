# frozen_string_literal: true

require 'fileutils'
require 'socket'
require 'redis-client'
require_relative 'partition_proxy'
require_relative 'store_snapshot'
require_relative 'rewind_report'
require 'uri'

module WurkSoak
  # A redis-server this harness starts, owns and kills: a free 127.0.0.1 port,
  # its own --dir, never the shared :6379. Chaos kills and restarts it, so it
  # cannot be anyone else's server (CLAUDE.md "Never": DB 0, FLUSHALL).
  #
  # `aof: true` (the soak) runs AOF with `appendfsync always`: a SIGKILL then
  # loses no acknowledged write, so a job missing after a restart is Wurk's
  # loss, not the documented "Redis itself lost it" one (docs/reliability.md,
  # "The guarantee"). `aof: false` (bench/rss_soak.rb) persists nothing.
  class RedisServer
    BOOT_TIMEOUT = 30.0

    attr_reader :port, :dir, :pid, :rewind_receipts

    def initialize(dir:, aof: true, binary: ENV.fetch('SOAK_REDIS_SERVER', 'redis-server'), proxy: false, rewind: false)
      @rewind_enabled = rewind
      @rewind_receipts = []
      @use_proxy = proxy
      raise ArgumentError, 'rewind requires a fenced owned proxy and AOF' if rewind && (!proxy || !aof)

      @dir = dir
      @aof = aof
      @binary = binary
      @port = free_port
      @pid = nil
    end

    def url(database = 1) = @proxy ? @proxy.url(database) : control_url(database)
    def control_url(database = 1) = "redis://127.0.0.1:#{@port}/#{database}"

    def partition_for(seconds)
      raise ArgumentError, 'partition proxy is not enabled' unless @proxy

      @proxy.partition_for(seconds)
    end

    def heal_partition = @proxy.heal_partition
    def proxy_stats = @proxy.stats

    def start
      prepare_owned_rewind_directory if @rewind_enabled
      FileUtils.mkdir_p(@dir)
      @pid = ::Process.spawn(@binary, '--port', @port.to_s, '--bind', '127.0.0.1', '--dir', @dir,
                             '--save', '', *persistence,
                             '--logfile', File.join(@dir, 'redis.log'), %i[out err] => File::NULL)
      wait_ready
      @proxy ||= PartitionProxy.new(upstream_port: @port).start if @use_proxy
      self
    end

    # SIGKILL, then boot again on the same port and dir so it reloads the AOF.
    # Returns the seconds Redis was unreachable.
    def kill9_and_restart
      t0 = monotonic
      kill(:KILL)
      start
      monotonic - t0
    end

    def stop
      @proxy&.stop
    ensure
      kill(:TERM)
    end

    def alive? = !@pid.nil?

    def client = RedisClient.config(url: control_url, timeout: 5).new_client

    # Set a limit that rejects new writes without evicting resident jobs.
    # The direct control connection is the process this harness started.
    def with_store_full
      raise 'owned Redis is not running' unless @pid

      control = client
      server = control.call('INFO', 'server')
      owned_pid = server.lines.any? { |line| line.strip == "process_id:#{@pid}" }
      raise 'Redis process differs from owned PID' unless owned_pid

      settings = control.call('CONFIG', 'GET', 'maxmemory', 'maxmemory-policy')
      control.call('CONFIG', 'SET', 'maxmemory-policy', 'noeviction')
      control.call('CONFIG', 'SET', 'maxmemory', '1')
      yield
    ensure
      restore_memory_config(control, settings)
    end

    def snapshot
      raise ArgumentError, 'snapshot rewind is not enabled' unless @rewind_enabled

      verify_owned_rewind_directory
      snapshot_storage.capture
    end

    def restore_snapshot(snapshot)
      raise ArgumentError, 'snapshot rewind is not enabled' unless @rewind_enabled

      verify_owned_rewind_directory
      snapshot_storage.verify(snapshot)
      endpoint = URI.parse(@proxy.url).port
      cutover = false
      restored = false
      plane_stopped = false
      @proxy.stop
      plane_stopped = true
      before = inventory
      cutover = true
      retained = install_snapshot(snapshot)
      receipt = build_rewind_receipt(snapshot, before, inventory, retained)
      artifact = snapshot_storage.persist_receipt(receipt)
      receipt['artifact'] = artifact
      @rewind_receipts << receipt
      restored = true
      receipt
    ensure
      finish_restore(endpoint, plane_stopped, cutover, restored)
    end

    private

    def restore_memory_config(control, settings)
      if settings
        control.call('CONFIG', 'SET', 'maxmemory', settings.fetch('maxmemory'))
        control.call('CONFIG', 'SET', 'maxmemory-policy', settings.fetch('maxmemory-policy'))
      end
    ensure
      control&.close
    end

    def persistence
      return %w[--appendonly no --appendfsync always] if @restoring_rdb

      @aof ? %w[--appendonly yes --appendfsync always] : %w[--appendonly no]
    end

    def install_snapshot(snapshot)
      kill(:KILL)
      retained = snapshot_storage.replace_generation(snapshot)
      @restoring_rdb = true
      start
      bootstrap_restored_aof
      @restoring_rdb = false
      retained
    end

    def build_rewind_receipt(snapshot, before, after, retained)
      { 'snapshot_id' => snapshot.id, 'snapshot_sha256' => snapshot.sha256,
        'age_seconds_lower_bound' => monotonic - snapshot.taken_at,
        'age_seconds_upper_bound' => monotonic - snapshot.capture_started_at,
        'retained_generation' => retained, 'before' => before, 'restored' => after,
        'absent_observed_jids' => (before.fetch('entries').keys - after.fetch('entries').keys).sort,
        'restored_only_jids' => (after.fetch('entries').keys - before.fetch('entries').keys).sort }
    end

    def finish_restore(endpoint, plane_stopped, cutover, restored)
      return unless endpoint

      if plane_stopped && (restored || !cutover)
        @proxy = PartitionProxy.new(upstream_port: @port, listen_port: endpoint).start
      else
        kill(:TERM)
      end
    rescue IOError, SystemCallError, ThreadError
      kill(:TERM)
      raise
    end

    def snapshot_storage
      @snapshot_storage ||= SnapshotStorage.new(self, directory: "#{@dir}.checkpoints")
    end

    def prepare_owned_rewind_directory
      marker = File.join(@dir, SnapshotStorage::OWNER_MARKER)
      if @directory_owner
        verify_owned_rewind_directory
      else
        if File.symlink?(@dir) || (File.exist?(@dir) && !Dir.empty?(@dir))
          raise ArgumentError, 'rewind requires a fresh owned data directory'
        end

        FileUtils.mkdir_p(@dir)
        @directory_owner = SecureRandom.hex(16)
        File.open(marker, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(@directory_owner) }
      end
    end

    def verify_owned_rewind_directory
      marker = File.join(@dir, SnapshotStorage::OWNER_MARKER)
      return if @directory_owner && !File.symlink?(@dir) && File.read(marker) == @directory_owner

      raise ArgumentError, 'rewind data directory ownership changed'
    end

    def inventory
      connection = client
      StoreInventory.new(connection).call
    ensure
      connection&.close
    end

    def bootstrap_restored_aof
      connection = client
      connection.call('CONFIG', 'SET', 'appendfsync', 'always')
      connection.call('CONFIG', 'SET', 'appendonly', 'yes')
      deadline = monotonic + BOOT_TIMEOUT
      loop do
        info = connection.call('INFO', 'persistence')
        return if info.include?("aof_enabled:1\r\n") && info.include?("aof_rewrite_in_progress:0\r\n") &&
                  info.include?("aof_rewrite_scheduled:0\r\n")
        raise 'restored AOF bootstrap exceeded its deadline' if monotonic > deadline

        sleep 0.01
      end
    ensure
      connection&.close
    end

    def kill(sig)
      return unless @pid

      ::Process.kill(sig, @pid)
      ::Process.wait(@pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    ensure
      @pid = nil
    end

    def wait_ready
      deadline = monotonic + BOOT_TIMEOUT
      until monotonic > deadline
        return if loaded?

        sleep 0.05
      end
      raise "redis-server on :#{@port} not ready within #{BOOT_TIMEOUT}s (see #{@dir}/redis.log)"
    end

    # PING answers while the AOF is still loading; INFO's `loading:0` is ready.
    def loaded?
      c = RedisClient.config(url: control_url, timeout: 1).new_client
      c.call('INFO', 'persistence').include?('loading:0')
    rescue RedisClient::Error
      false
    ensure
      c&.close
    end

    def free_port
      server = TCPServer.new('127.0.0.1', 0)
      server.addr[1]
    ensure
      server&.close
    end

    def monotonic = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
  end
end
