# frozen_string_literal: true

require_relative '../test_helper'

# `wurk boot-check`: #run_swarm's boot without the fork, for CI. The real boot
# against a Rails app is test/integration/boot_check_cli_test.rb; this file
# covers the subcommand seam and what runs, and what never does, after the boot.
class CLIBootCheckCommandTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    super
    Wurk::CLI.reset_instance!
    @out = StringIO.new
    @cli = Wurk::CLI.new
    @cli.config = fresh_config
  end

  def fresh_config
    Wurk::Configuration.new.tap do |config|
      config.logger = ::Logger.new(@out)
      # Nothing listens here: a boot-check that touches Redis without --redis fails.
      config.redis = { url: 'redis://127.0.0.1:1/0', reconnect_attempts: 0 }
    end
  end

  def teardown
    Wurk::Preflight::RedisGuard.uninstall if defined?(Wurk::Preflight::RedisGuard)
    @cli.config.reset_redis_pools!
    Wurk::CLI.reset_instance!
    Wurk.server = false
    Wurk.worker_boot_claimed = false
  ensure
    super
  end

  def test_boot_check_is_a_command_with_its_own_redis_flag
    parse(%w[boot-check --redis])

    assert_equal 'boot-check', @cli.command
    assert @cli.config[:boot_check_redis]
  end

  def test_the_redis_flag_belongs_to_boot_check_only
    assert_raises(::OptionParser::InvalidOption) { parse(%w[--redis]) }
  end

  def test_boots_the_way_the_swarm_does_then_forks_nothing_and_needs_no_redis
    parse(%w[boot-check])
    order = []
    %i[load_rails_framework preload_bundler_groups boot_application eager_load_application eager_load_rails
       draw_routes].each { |m| @cli.define_singleton_method(m) { order << m } }

    with_nothing_started { recording_eager_load(order) { assert_equal 0, @cli.run_boot_check } }

    assert_equal %i[load_rails_framework preload_bundler_groups boot_application eager_load_application
                    eager_load! eager_load_rails draw_routes], order
    assert_match(/wurk: boot-check \(as wurkswarm parent\);/, @out.string)
    assert_match(/booted as wurkswarm would/, @out.string)
  end

  def test_the_runner_flag_boots_the_single_process_path
    parse(%w[boot-check --runner wurk])
    order = []
    %i[load_rails_framework preload_bundler_groups boot_application eager_load_application eager_load_rails
       draw_routes].each { |m| @cli.define_singleton_method(m) { order << m } }

    with_nothing_started { recording_eager_load(order) { assert_equal 0, @cli.run_boot_check } }

    assert_equal %i[boot_application eager_load! eager_load_rails draw_routes], order
    assert_match(/wurk: boot-check \(as wurk\); 1 process/, @out.string)
    assert_match(/booted as wurk would/, @out.string)
  end

  def test_an_unknown_runner_is_refused
    error = assert_raises(Wurk::CLI::StartupError) { parse(%w[boot-check --runner sidekiq]) }

    assert_match(/--runner: "sidekiq" is not one of wurkswarm, wurk/, error.message)
  end

  def test_a_topology_is_reported_ignored_under_the_single_process_runner
    parse(%w[boot-check --runner wurk])
    @cli.config.topology = Wurk::Topology.flat(count: 2, queues: %w[default], concurrency: 5)

    @cli.run_boot_check(boot_app: false)

    assert_match(/config.topology is set, but wurk runs a single process and ignores it/, @out.string)
  end

  # Without --redis no pool may open a connection while the app boots.
  def test_the_app_boot_runs_behind_a_closed_redis_guard
    parse(%w[boot-check])
    seen = []
    @cli.define_singleton_method(:boot_swarm_application) { seen << Wurk::RedisPool.guard }
    @cli.define_singleton_method(:boot_check_reach) { nil }

    @cli.run_boot_check

    assert_equal [Wurk::Preflight::RedisGuard::Closed], seen
    assert_nil Wurk::RedisPool.guard, 'the guard outlived the check'
  end

  def test_with_redis_the_app_boot_runs_behind_a_read_only_guard
    parse(%w[boot-check --redis])
    seen = []
    @cli.define_singleton_method(:boot_swarm_application) { seen << Wurk::RedisPool.guard }
    @cli.define_singleton_method(:boot_check_reach) { nil }
    @cli.define_singleton_method(:boot_check_redis_info) { nil }

    @cli.run_boot_check

    assert_equal [Wurk::Preflight::RedisGuard::ReadOnly], seen
  end

  def test_runs_the_app_checks_without_redis
    parse(%w[boot-check])
    ran = []
    with_stubbed_boot_checks(ran) { @cli.run_boot_check(boot_app: false) }

    assert_equal [nil], ran
  end

  def test_reads_redis_only_when_asked
    parse(%w[boot-check --redis])
    info = { 'redis_version' => '7.4.0', 'maxmemory_policy' => 'noeviction' }
    @cli.define_singleton_method(:redis_info) { info }
    ran = []
    with_stubbed_boot_checks(ran) { @cli.run_boot_check(boot_app: false) }

    assert_equal [info], ran
  end

  def test_an_undersized_pool_fails_the_check
    parse(%w[boot-check -c 20])
    @cli.config.redis = { url: 'redis://127.0.0.1:1/0', size: 3 }

    error = assert_raises(Wurk::CLI::StartupError) { @cli.run_boot_check(boot_app: false) }

    assert_match(/holds 3 connections, fewer than its concurrency of 20/, error.message)
  end

  # Settings the runner refuses only once it builds what it is about to start.
  # A check that passes one of these is a false pass: the deploy then exits or
  # crash-loops. `both` is refused by either runner, `swarm` by wurkswarm alone.
  REFUSED = {
    'a_concurrency_of_zero' =>
      [:both, ->(c) { c.concurrency = 0 }, /Concurrency of 0 is not supported|concurrency must be > 0/],
    'a_capsule_concurrency_of_zero' =>
      [:both, ->(c) { c.capsule('slow') { |cap| cap.concurrency = 0 } }, /Concurrency of 0 is not supported/],
    'a_fetch_class_that_is_not_one' =>
      [:both, ->(c) { c[:fetch_class] = 'Nope' }, /fetch_class must be a class, got "Nope"/],
    'a_job_logger_that_is_not_a_class' =>
      [:both, ->(c) { c[:job_logger] = 'Nope' }, /undefined method [`']new'/],
    'a_redis_driver_nothing_registered' =>
      [:both, ->(c) { c.redis = { url: 'redis://127.0.0.1:1/0', driver: :nope } }, /Unknown driver :nope/],
    'a_cron_tick_that_is_not_a_number' =>
      [:both, ->(c) { c[:cron_tick_interval] = 'soon' }, /cron_tick_interval must be a number of seconds above 0/],
    'a_cron_tick_of_zero' =>
      [:both, ->(c) { c[:cron_tick_interval] = 0 }, /cron_tick_interval must be/],
    'a_topology_with_no_slots' =>
      [:swarm, ->(c) { c.topology = Wurk::Topology.new }, /config\.topology has no slots/],
    'a_topology_that_is_not_one' =>
      [:swarm, ->(c) { c.topology = { count: 2 } }, /config\.topology must be a Wurk::Topology, got a Hash/],
    'a_swarm_heartbeat_timeout_below_the_floor' =>
      [:swarm, ->(c) { c[:swarm_heartbeat_timeout] = 1 }, /swarm_heartbeat_timeout must be >= 20/]
  }.freeze

  REFUSED.each do |name, (runners, setting, message)|
    define_method("test_wurkswarm_refuses_#{name}_so_the_check_does") { assert_refused('wurkswarm', setting, message) }
    if runners == :both
      define_method("test_wurk_refuses_#{name}_so_the_check_does") { assert_refused('wurk', setting, message) }
    else
      define_method("test_wurk_ignores_#{name}_so_the_check_does") do
        parse(%w[boot-check --runner wurk])
        setting.call(@cli.config)

        assert_equal 0, @cli.run_boot_check(boot_app: false)
      end
    end
  end

  def test_a_bad_health_port_fails_the_check_for_either_runner
    %w[wurkswarm wurk].each do |runner|
      error = with_env('WURK_HEALTH_PORT' => 'nope') { assert_refused(runner, ->(_) {}, /WURK_HEALTH_PORT/) }

      assert_instance_of Wurk::CLI::StartupError, error, runner
    end
  end

  def test_a_bad_memory_metric_fails_the_check_when_a_limit_uses_it
    with_env('WURK_MAXMEM_METRIC' => 'bogus', 'WURK_MAXMEM_MB' => '500') do
      assert_refused('wurkswarm', ->(_) {}, /memory_limit_metric must be one of rss, pss, uss/)
    end
  end

  # The slot's concurrency is what a child runs, whatever the capsule says.
  def test_a_declared_slot_stands_in_for_the_default_capsules_concurrency
    parse(%w[boot-check])
    @cli.config.concurrency = 0
    @cli.config.topology = Wurk::Topology.flat(count: 1, queues: %w[default], concurrency: 3)

    assert_equal 0, @cli.run_boot_check(boot_app: false)
  end

  def test_building_the_worker_starts_no_thread
    parse(%w[boot-check])
    before = Thread.list
    with_nothing_started { @cli.run_boot_check(boot_app: false) }

    assert_empty Thread.list - before
  end

  # The preload-first retry re-runs the binary that was run, with its command.
  def test_the_preload_first_restart_reruns_wurk_for_a_command
    parse(%w[boot-check])

    assert_equal Wurk::CLI::WURK_EXECUTABLE, @cli.send(:restart_executable)
    assert_equal Wurk::CLI::SWARM_EXECUTABLE, Wurk::CLI.new.send(:restart_executable)
  end

  def test_help_lists_the_command
    parse([])

    assert_match(/boot-check +Boot as wurkswarm \(or --runner wurk\) would/, @cli.send(:option_parser, {}).to_s)
  end

  private

  def assert_refused(runner, setting, message)
    @cli.config = fresh_config
    parse(['boot-check', '--runner', runner])
    setting.call(@cli.config)
    error = assert_raises(StandardError) { with_nothing_started { @cli.run_boot_check(boot_app: false) } }

    assert_match(message, error.message, runner)
    error
  end

  def with_env(vars)
    saved = vars.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    ENV.update(vars)
    yield
  ensure
    ENV.update(saved)
  end

  def parse(args)
    prev = ENV.delete('RAILS_MAX_THREADS')
    @cli.config[:require] = ::File.expand_path('../../lib/wurk.rb', __dir__)
    @cli.parse(args)
  ensure
    ENV['RAILS_MAX_THREADS'] = prev if prev
  end

  def with_stubbed_boot_checks(ran)
    original = Wurk::BootChecks.method(:run)
    Wurk::BootChecks.define_singleton_method(:run) { |_config, info| ran << info }
    yield
  ensure
    Wurk::BootChecks.define_singleton_method(:run, original)
  end

  # Wurk's own lazy constants are part of what a worker reaches only later.
  def recording_eager_load(order)
    original = Wurk.method(:eager_load!)
    Wurk.define_singleton_method(:eager_load!) { order << :eager_load! }
    yield
  ensure
    Wurk.define_singleton_method(:eager_load!, original)
  end

  # Both get built, to refuse what the runner would. Neither may start.
  def with_nothing_started
    starts = [[Wurk::Swarm, :boot], [Wurk::Launcher, :run]].map { |klass, name| [klass, name, klass.instance_method(name)] }
    starts.each do |klass, name, _|
      klass.send(:remove_method, name)
      klass.define_method(name) { |*, **| raise "boot-check started a #{klass}" }
    end
    yield
  ensure
    starts.each do |klass, name, original|
      klass.send(:remove_method, name)
      klass.define_method(name, original)
    end
  end
end
