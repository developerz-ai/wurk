# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require_relative '../../bench/soak/dragonfly_server'

class SoakDragonflyServerTest < Wurk::Test::UnitCase
  class DockerFixture < WurkSoak::DragonflyServer
    attr_accessor :inspect_failure, :remove_failure, :remove_reply_lost, :logs_failure
    attr_reader :operations, :container_id, :docker_host

    def initialize(**options)
      super
      @operations = []
      @present = false
    end

    private

    def wait_ready; end

    def docker(*args)
      @operations << args
      case args.first
      when 'context' then JSON.generate([{ 'Endpoints' => { 'docker' => { 'Host' => 'unix:///owned-fixture' } } }])
      when 'image' then '[]'
      when 'create'
        @present = true
        'a' * 64
      when 'start', 'kill' then ''
      when 'ps' then @present ? "#{'a' * 64}\n" : ''
      when 'inspect' then inspect_response
      when 'logs' then log_response
      when 'rm' then remove_response
      else raise "unexpected fixture Docker command #{args.first}"
      end
    end

    def log_response
      raise 'logging driver does not support reading' if logs_failure

      'synthetic owned log'
    end

    def inspect_response
      raise 'synthetic inspect timeout' if inspect_failure

      JSON.generate([{ 'Id' => 'a' * 64, 'Config' => { 'Labels' => { 'wurk.soak.owner' => @container_owner } },
                       'State' => { 'Running' => true, 'Pid' => 12_345 } }])
    end

    def remove_response
      raise 'synthetic remove timeout' if remove_failure

      @present = false
      raise 'synthetic lost removal reply' if remove_reply_lost

      ''
    end
  end

  def setup
    super
    @root = Dir.mktmpdir('soak-dragonfly-server')
    @servers = []
  end

  def teardown
    @servers.each do |server|
      server.logs_failure = false
      server.inspect_failure = false
      server.remove_failure = false
      server.remove_reply_lost = false
      server.stop
    end
    FileUtils.rm_rf(@root)
    super
  end

  def test_both_modes_refuse_preexisting_data_without_touching_its_log_target
    [false, true].each do |rewind|
      directory = File.join(@root, "existing-#{rewind}")
      FileUtils.mkdir_p(directory)
      target = File.join(@root, "sentinel-#{rewind}")
      File.write(target, 'owned synthetic sentinel')
      File.symlink(target, File.join(directory, 'dragonfly.log'))
      server = fixture(directory, rewind:)

      assert_raises(ArgumentError) { server.start }
      assert_equal 'owned synthetic sentinel', File.read(target)
      refute(server.operations.any? { |args| args.first == 'create' })
    end
  end

  def test_non_rewind_restart_checks_the_original_directory_marker
    server = fixture(File.join(@root, 'fresh'), rewind: false).start
    server.stop
    File.write(File.join(server.dir, WurkSoak::SnapshotStorage::OWNER_MARKER), 'foreign')

    assert_raises(ArgumentError) { server.start }
    assert_nil server.container_id
  end

  def test_log_capture_failure_does_not_prevent_restart
    server = fixture(File.join(@root, 'fresh'), rewind: false).start
    server.logs_failure = true

    server.kill9_and_restart

    assert_predicate server, :alive?
    assert_equal(2, server.operations.count { |args| args.first == 'start' })
    assert_equal(1, server.operations.count { |args| args.first == 'rm' })
  end

  def test_inspect_timeout_retains_identity_so_teardown_can_retry
    server = fixture(File.join(@root, 'fresh'), rewind: false).start
    id = server.container_id
    server.inspect_failure = true

    assert_raises(RuntimeError) { server.stop }
    assert_equal id, server.container_id
    assert_predicate server, :alive?
    server.inspect_failure = false
    server.stop

    assert_nil server.container_id
    refute_predicate server, :alive?
    assert_equal(1, server.operations.count { |args| args.first == 'rm' })
  end

  def test_failed_remove_retains_identity_until_successful_retry
    server = fixture(File.join(@root, 'fresh'), rewind: false).start
    id = server.container_id
    server.remove_failure = true

    assert_raises(RuntimeError) { server.stop }
    assert_equal id, server.container_id
    server.remove_failure = false
    server.stop

    assert_nil server.container_id
    refute_predicate server, :alive?
  end

  def test_lost_remove_reply_clears_identity_only_after_confirming_absence
    server = fixture(File.join(@root, 'fresh'), rewind: false).start
    id = server.container_id
    server.remove_reply_lost = true

    assert_raises(RuntimeError) { server.stop }
    assert_equal id, server.container_id
    server.remove_reply_lost = false
    server.stop

    assert_nil server.container_id
    refute_predicate server, :alive?
    assert_equal(1, server.operations.count { |args| args.first == 'rm' })
    assert_includes server.operations, ['ps', '--all', '--no-trunc', '--filter', "id=#{id}", '--format', '{{.ID}}']
  end

  def test_empty_host_uses_the_active_context_endpoint
    original_host = ENV.fetch('DOCKER_HOST', nil)
    original_context = ENV.fetch('DOCKER_CONTEXT', nil)
    ENV.delete('DOCKER_CONTEXT')
    ENV['DOCKER_HOST'] = ''

    server = fixture(File.join(@root, 'fresh'), rewind: false).start

    assert_equal 'unix:///owned-fixture', server.docker_host
    assert_equal %w[context inspect], server.operations.first
  ensure
    ENV['DOCKER_HOST'] = original_host
    ENV['DOCKER_CONTEXT'] = original_context
  end

  def test_restart_keeps_the_daemon_selected_before_the_first_create
    original = ENV.to_h.slice('PATH', 'DOCKER_HOST', 'DOCKER_CONTEXT')
    install_docker_executable
    ENV['PATH'] = "#{@root}:#{ENV.fetch('PATH')}"
    ENV.delete('DOCKER_CONTEXT')
    ENV['DOCKER_HOST'] = 'unix:///original-daemon.sock'

    server_class = Class.new(WurkSoak::DragonflyServer) do
      private

      def wait_ready; end
    end
    server = server_class.new(dir: File.join(@root, 'fresh'), proxy: false, rewind: false)
    server.start
    ENV['DOCKER_HOST'] = 'unix:///other-daemon.sock'
    ENV['DOCKER_CONTEXT'] = 'unrelated-context'
    server.kill9_and_restart
    server.stop

    operations = File.readlines(File.join(@root, 'docker-operations')).map { |line| JSON.parse(line) }

    assert_equal(2, operations.count { |entry| entry[4] == 'create' })
    assert(operations.all? { |entry| entry.first(4) == [nil, nil, '--host', 'unix:///original-daemon.sock'] })
  ensure
    begin
      server&.stop
    ensure
      %w[PATH DOCKER_HOST DOCKER_CONTEXT].each { |key| ENV[key] = original[key] }
    end
  end

  def test_native_file_set_uses_a_literal_directory_with_glob_metacharacters
    directory = File.join(@root, 'soak[native]')
    FileUtils.mkdir_p(directory)
    names = %w[wurk-soak-summary.dfs wurk-soak-0000.dfs]
    names.each { |name| File.write(File.join(directory, name), 'synthetic snapshot bytes') }
    server = Struct.new(:dir, :snapshot_files, :snapshot_format).new(directory, names, 'dragonfly-dfs')
    storage = WurkSoak::SnapshotStorage.new(server, directory: "#{directory}.checkpoints")

    assert_equal names.sort, storage.send(:capture_sources).keys.sort
    File.write(File.join(directory, 'unexpected.dfs'), 'extra')

    assert_raises(ArgumentError) { storage.send(:capture_sources) }
  end

  private

  def install_docker_executable
    path = File.join(@root, 'docker')
    File.write(path, <<~'RUBY')
      #!/usr/bin/env ruby
      require 'json'
      id = 'a' * 64
      ownership = File.join(__dir__, 'docker-ownership')
      File.open(File.join(__dir__, 'docker-operations'), 'a') do |ledger|
        ledger.puts JSON.generate([ENV['DOCKER_HOST'], ENV['DOCKER_CONTEXT'], *ARGV])
      end
      ARGV.shift(2) if ARGV.first == '--host'
      case ARGV.first
      when 'image', 'start', 'logs', 'kill' then nil
      when 'create'
        File.write(ownership, ARGV.fetch(ARGV.index('--label') + 1).split('=', 2).last)
        puts id
      when 'ps'
        puts id if File.exist?(ownership)
      when 'inspect'
        puts JSON.generate([{ 'Id' => id, 'Config' => { 'Labels' => { 'wurk.soak.owner' => File.read(ownership) } },
                              'State' => { 'Running' => true, 'Pid' => 12_345 } }])
      when 'rm'
        File.delete(ownership)
      else
        abort "unexpected synthetic Docker command: #{ARGV.first}"
      end
    RUBY
    File.chmod(0o700, path)
  end

  def fixture(directory, rewind:)
    DockerFixture.new(dir: directory, proxy: rewind, rewind:).tap { |server| @servers << server }
  end
end
