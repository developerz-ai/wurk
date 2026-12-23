# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'socket'

# What an operator sees and can ask of a swarm at the moments that matter: a
# child still booting, one draining, one that died.
class SwarmOperatorTest < Wurk::Test::UnitCase
  # Blocks in #stop until released, as a launcher draining a long job does.
  class DrainingLauncher
    attr_reader :events

    def initialize(release)
      @release = release
      @events = Queue.new
    end

    def stop
      @events << :stop
      @release.pop
    end

    def quiet = @events << :quiet
    def dump_threads = @events << :dump_threads
  end

  # Fork-free: children are fake pids that never exit, and every signal the
  # parent would send them is recorded.
  class RecordingSwarm < Wurk::Swarm
    attr_reader :relayed, :shutdowns

    def initialize(**)
      super
      @relayed = []
      @shutdowns = 0
      @fake_pid = 50_000
    end

    def shutdown(**) = @shutdowns += 1

    private

    def fork_child(_slot, _idx) = @fake_pid += 1
    def relay_signal(sig) = @relayed << sig
    def reap_children = nil
  end

  Launcher = Struct.new(:config, :shutting_down) do
    def initialize(*)
      super
      @config = config
    end

    def shutting_down? = shutting_down
  end

  def setup
    super
    @log = StringIO.new
    @config = Wurk::Configuration.new
    @config.logger = ::Logger.new(@log)
    @config.redis = { url: Wurk::Test.redis_url }
    @fleet_size = Wurk::Health.fleet_size
  end

  def teardown
    @server&.stop
    Wurk::Health.fleet_size = @fleet_size
    @config.reset_redis_pools!
  ensure
    super
  end

  # ---- /live while one child drains ----------------------------------------

  # One child of the pod drains during a rolling restart or a memory recycle. The
  # pod is healthy, but this child holds the port, and 503 for as long as its last
  # job runs is what a livenessProbe restarts the whole pod for.
  def test_a_draining_swarm_child_does_not_fail_the_pods_liveness
    [1, 4].each do |children|
      Wurk::Health.fleet_size = children

      assert_equal [200, 'ok'], live(shutting_down: true), "#{children} children"
    end
  end

  def test_a_lone_process_still_reports_its_shutdown
    Wurk::Health.fleet_size = nil

    assert_equal [503, 'down'], live(shutting_down: true)
  end

  # ---- signals -------------------------------------------------------------

  # logrotate signals the parent, which relays USR2 to every child. One still
  # running its `:startup` hooks had USR2 on its default disposition and died.
  def test_usr2_in_the_boot_window_reopens_logs_instead_of_killing_the_child
    read, write = IO.pipe
    pid = Process.fork do
      read.close
      write.write(reopened_after_a_boot_window_usr2 ? 'reopened' : 'survived')
      exit!(0)
    end
    write.close
    _, status = Process.waitpid2(pid)

    refute_predicate status, :signaled?, "the child died of signal #{status.termsig}"
    assert_equal 'reopened', read.read
  ensure
    read&.close
  end

  # The moment a thread dump is wanted most: a drain that is not finishing.
  def test_a_draining_child_still_answers_ttin
    release = Queue.new
    launcher = DrainingLauncher.new(release)
    boot = Wurk::Swarm::ChildBoot.new(@config, nil, 0)
    signals = pipe_into(boot)
    dispatcher = Thread.new { boot.send(:dispatch_signals, launcher) }
    signals.puts('TERM')

    assert_equal :stop, launcher.events.pop(timeout: 5)

    %w[TERM TTIN].each { |sig| signals.puts(sig) }

    assert_equal :dump_threads, launcher.events.pop(timeout: 2), 'TTIN went unanswered during the drain'
    assert_predicate dispatcher, :alive?, 'the child may not exit before its launcher has stopped'

    release << true

    assert dispatcher.join(5), 'the dispatcher must return once the launcher has stopped'
    assert_empty launcher.events, 'a second TERM must not stop the launcher twice'
  ensure
    release << true
    dispatcher&.join(5) || dispatcher&.kill
  end

  def test_a_draining_parent_relays_ttin_and_does_not_restart_its_own_shutdown
    swarm = RecordingSwarm.new(topology: Wurk::Topology.flat(count: 1, queues: ['default'], concurrency: 1),
                               config: @config)
    swarm.boot(install_signals: false)
    swarm.instance_variable_set(:@stopping, true)
    signals = pipe_into(swarm)
    %w[TERM TTIN].each { |sig| signals.puts(sig) }

    swarm.send(:wait_for_children, 0.3)

    assert_includes swarm.relayed, 'TTIN'
    assert_equal 0, swarm.shutdowns
  end

  # ---- a child that died ---------------------------------------------------

  # `died (status=)` was all an OOM kill and a segfault left in the log.
  def test_a_child_killed_by_a_signal_is_logged_with_it
    { 'KILL' => 'SIGKILL', 'SEGV' => 'SIGSEGV' }.each do |sig, name|
      line = line_for_exit(killed_by(sig))

      assert_match(/child \d+ died .*#{name}/, line)
      refute_match(/status=[);]/, line)
    end
  end

  def test_a_child_that_exited_is_logged_with_its_status
    pid = Process.fork { exit!(3) }

    assert_match(/child \d+ died \(status=3\)/, line_for_exit(Process.wait2(pid).last))
  end

  # ---- a job the shutdown cut short ----------------------------------------

  # The jid says which job overran the deadline; the frames say on what.
  def test_an_interrupted_job_is_logged_with_where_it_was
    capsule = Wurk::Capsule.new('operator', @config)
    capsule.concurrency = 1
    capsule.fetcher = Wurk::Fetcher::Reliable.new(capsule)
    capsule.fetcher.define_singleton_method(:bulk_requeue) { |_| nil }
    manager = Wurk::Manager.new(capsule)
    never = Queue.new
    stuck = Thread.new { wait_on_the_vendor(never) }
    Thread.pass until stuck.status == 'sleep'
    unit = Wurk::Fetcher::Reliable::UnitOfWork.new(queue: 'queue:q', job: '{"class":"BillJob","jid":"j1"}',
                                                   config: capsule, fetcher: capsule.fetcher)
    manager.workers.first.tap do |worker|
      worker.define_singleton_method(:job) { unit }
      worker.define_singleton_method(:thread) { stuck }
      worker.define_singleton_method(:kill) { stuck.kill }
    end

    manager.hard_shutdown

    assert_match(/Interrupting BillJob jid=j1 /, @log.string)
    assert_match(/swarm_operator_test\.rb:\d+.*wait_on_the_vendor/, @log.string)
  ensure
    stuck&.kill
  end

  private

  def wait_on_the_vendor(never) = never.pop

  def live(shutting_down:)
    @server&.stop
    @server = Wurk::Health::Server.new(Launcher.new(@config, shutting_down), port: 0, bind: '127.0.0.1').start
    reply = TCPSocket.open('127.0.0.1', @server.port) do |socket|
      socket.write("GET /live HTTP/1.1\r\n\r\n")
      socket.read
    end
    head, body = reply.split("\r\n\r\n", 2)
    [head[/\d{3}/].to_i, JSON.parse(body)['status']]
  end

  def pipe_into(owner)
    read, write = IO.pipe
    owner.instance_variable_set(:@signal_read, read)
    owner.instance_variable_set(:@signal_write, write)
    write
  end

  # Runs in the forked child: USR2 lands before the handlers are installed.
  def reopened_after_a_boot_window_usr2
    reopened = Queue.new
    @config.logger.define_singleton_method(:reopen) { |*| reopened << true }
    boot = Wurk::Swarm::ChildBoot.new(@config, nil, 0)
    boot.send(:reset_inherited_signals)
    Process.kill('USR2', Process.pid)
    boot.send(:install_signal_handlers, DrainingLauncher.new(Queue.new))
    reopened.pop(timeout: 5)
  end

  def killed_by(signal)
    pid = Process.spawn('sleep', '30')
    Process.kill(signal, pid)
    Process.wait2(pid).last
  end

  def line_for_exit(status)
    swarm = RecordingSwarm.new(topology: Wurk::Topology.flat(count: 1, queues: ['default'], concurrency: 1),
                               config: @config)
    swarm.boot(install_signals: false)
    pid = swarm.children.keys.first
    swarm.send(:on_child_exit, pid, status)
    @log.string.lines.grep(/child #{pid} died/).last.to_s
  end
end
