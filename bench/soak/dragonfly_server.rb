# frozen_string_literal: true

require_relative 'docker_command'
require_relative 'redis_server'
require_relative 'dragonfly_pressure'

module WurkSoak
  # Native DFS images are snapshot durability, never Redis AOF durability.
  class DragonflyServer < RedisServer
    include DragonflyPressure

    IMAGE = 'docker.dragonflydb.io/dragonflydb/dragonfly:v1.38.0'
    BASENAME = 'wurk-soak'
    def initialize(dir:, proxy: true, rewind: true, image: IMAGE)
      super(dir:, aof: false, proxy:, rewind:)
      @image = image
      @container_owner = SecureRandom.hex(16)
      @container_name = "wurk-soak-dragonfly-#{SecureRandom.hex(8)}"
    end

    def start
      @create_attempted = false
      verify_docker_environment
      prepare_owned_rewind_directory
      FileUtils.mkdir_p(@dir)
      create_owned_container
      docker('start', @container_id)
      state = owned_container.fetch('State')
      raise 'owned Dragonfly container did not start' unless state.fetch('Running')

      @pid = state.fetch('Pid')
      wait_ready
      @proxy ||= PartitionProxy.new(upstream_port: @port).start if @use_proxy
      self
    rescue StandardError
      recover_created_container if @create_attempted && !@container_id
      kill(:KILL) if @container_id
      raise
    end

    def snapshot_format = 'dragonfly-dfs'
    def snapshot_files = ["#{BASENAME}-summary.dfs", "#{BASENAME}-0000.dfs"]
    def persistence_guarantee = 'native_snapshot_no_aof'

    # Dragonfly has no INFO run_id. Resolve its reported namespace PID to
    # the verified container's actual host process at both epoch boundaries.
    def leadership_process_identity
      container_id = @container_id
      return unless container_id

      before = running_generation
      return unless before

      control = client
      server_info = control.call('INFO', 'server')
      namespace_pid = server_info[/^process_id:([1-9][0-9]*)\r?$/, 1]
      return unless namespace_pid && server_info.include?('dragonfly_version:')

      host_pid, birth = host_process_identity(container_id, namespace_pid)
      return unless host_pid && container_id == @container_id && before == running_generation

      "dragonfly:#{container_id}:#{before.last}:#{host_pid}:#{birth}"
    rescue RedisClient::Error, Errno::ENOENT, Errno::EACCES
      nil
    ensure
      control&.close
    end

    private

    def rewind_persistence?(_aof) = true

    def verify_running_owner
      raise 'owned Dragonfly is not running' unless @pid

      state = owned_container.fetch('State')
      raise 'owned Dragonfly is not running' unless state.fetch('Running') && state.fetch('Pid') == @pid
    end

    def running_generation
      state = owned_container.fetch('State')
      return unless state.fetch('Running') && state.fetch('Pid') == @pid

      state.values_at('Pid', 'StartedAt')
    end

    def host_process_identity(container_id, namespace_pid)
      pids = docker('top', container_id, '-eo', 'pid').lines.drop(1).map(&:strip)
      candidates = pids.filter_map { |pid| matching_process_birth(pid, namespace_pid) }
      candidates.first if candidates.size == 1
    end

    def matching_process_birth(pid, namespace_pid)
      return unless pid.match?(/\A[1-9][0-9]*\z/)

      status = File.readlines("/proc/#{pid}/status")
      namespaces = status.find { |line| line.start_with?('NSpid:') }
      return unless namespaces&.split&.last == namespace_pid

      before = process_birth(pid)
      return unless before && File.basename(File.readlink("/proc/#{pid}/exe")) == 'dragonfly'
      return unless before == process_birth(pid)

      [pid, before]
    end

    def process_birth(pid)
      value = File.read("/proc/#{pid}/stat").rpartition(') ').last.split[19]
      value if value&.match?(/\A[0-9]+\z/)
    end

    def verify_docker_environment
      unless @docker_host
        host = ENV.fetch('DOCKER_HOST', nil) if ENV['DOCKER_CONTEXT'].to_s.empty?
        host = nil if host == ''
        host ||= JSON.parse(docker('context', 'inspect')).fetch(0).fetch('Endpoints').fetch('docker').fetch('Host')
        unless host.start_with?('unix://')
          raise ArgumentError,
                'Dragonfly soak requires a local Unix-socket Docker daemon'
        end

        @docker_host = host
      end

      docker('image', 'inspect', @image)
    end

    def create_owned_container
      @create_attempted = true
      @container_id = docker('create', '--pull', 'never', '--name', @container_name,
                             '--label', "wurk.soak.owner=#{@container_owner}",
                             '--user', "#{Process.uid}:#{Process.gid}", '--memory', '384m', '--cpus', '1',
                             '--pids-limit', '64',
                             '--publish', "127.0.0.1:#{@port}:6379",
                             '--mount', "type=bind,source=#{File.expand_path(@dir)},target=/data",
                             @image, '--maxmemory=256mb', '--cache_mode=false', '--proactor_threads=1', '--dir=/data',
                             "--dbfilename=#{BASENAME}",
                             '--df_snapshot_format=true').strip
      raise 'Docker did not return an owned container ID' unless @container_id.match?(/\A[0-9a-f]{64}\z/)
    end

    def recover_created_container
      identifiers = docker('ps', '--all', '--no-trunc', '--filter', "name=^/#{@container_name}$",
                           '--filter', "label=wurk.soak.owner=#{@container_owner}", '--format', '{{.ID}}').split
      raise 'owned Dragonfly name has multiple containers' if identifiers.size > 1

      @container_id = identifiers.first
    end

    def bootstrap_restored_store
      connection = client
      server = connection.call('INFO', 'server')
      persistence = connection.call('INFO', 'persistence')
      unless server.include?('dragonfly_version:') && persistence.include?('loading:0')
        raise 'restored native Dragonfly image is not loaded'
      end
    ensure
      connection&.close
    end

    def kill(signal)
      return unless @container_id

      if owned_container_absent?
        clear_container_identity
        return
      end

      # An uncertain Docker result must retain the handle for a later stop.
      state = owned_container.fetch('State')
      capture_container_state(state)
      capture_container_log
      begin
        docker('kill', '--signal', signal.to_s, @container_id) if state.fetch('Running')
      ensure
        docker('rm', '--force', @container_id)
        clear_container_identity
      end
    end

    def capture_container_state(state)
      # Keep the observed state before teardown can change it.
      File.write(File.join(@dir, 'dragonfly-state.json'), JSON.pretty_generate(state))
    rescue SystemCallError, IOError => e
      warn "Could not collect owned Dragonfly state: #{e.message}"
    end

    def capture_container_log
      File.write(File.join(@dir, 'dragonfly.log'), docker('logs', @container_id))
    rescue RuntimeError, SystemCallError, IOError => e
      warn "Could not collect owned Dragonfly logs: #{e.message}"
    end

    def clear_container_identity
      @container_id = nil
      @pid = nil
    end

    def owned_container_absent?
      identifiers = docker('ps', '--all', '--no-trunc', '--filter', "id=#{@container_id}", '--format', '{{.ID}}').split
      return true if identifiers.empty?
      return false if identifiers == [@container_id]

      raise ArgumentError, 'Docker returned unexpected container identities'
    end

    def owned_container
      record = JSON.parse(docker('inspect', @container_id)).fetch(0)
      owner = record.fetch('Config').fetch('Labels').fetch('wurk.soak.owner')
      unless record.fetch('Id') == @container_id && owner == @container_owner
        raise ArgumentError, 'Dragonfly container ownership changed'
      end

      record
    end

    def docker(*) = DockerCommand.new(host: @docker_host).call(*)
  end
end
