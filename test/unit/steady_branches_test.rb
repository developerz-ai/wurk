# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/fake_sentry'
require 'wurk/sentry'
require 'wurk/testing'
require 'open3'
require 'rbconfig'

# Branches the suite used to reach only when threads or test classes happened to line up.
# Branch coverage sat a few branches above its 90% floor and moved by five between runs
# of the same commit, so the required check failed at 89.98% with nothing wrong. Each
# test here takes both sides on purpose.

class DrainerLoopTest < Wurk::Test::UnitCase
  def setup
    super
    @drainer = Wurk::Client::Buffered::Drainer.new
    @ticks = ticks = []
    @drainer.define_singleton_method(:tick) { ticks << :tick }
  end

  def test_a_stop_during_the_wait_ends_the_loop_without_a_last_drain
    drainer = @drainer
    drainer.define_singleton_method(:wait_interval) { @done = true }
    drainer.send(:run)

    assert_empty @ticks
  end

  def test_the_loop_drains_once_per_interval_until_it_is_stopped
    ticks = @ticks
    @drainer.define_singleton_method(:wait_interval) { nil }
    @drainer.define_singleton_method(:tick) do
      ticks << :tick
      @done = true if ticks.size == 3
    end
    @drainer.send(:run)

    assert_equal 3, ticks.size
  end
end

class HealthPortTakeoverLoopTest < Wurk::Test::UnitCase
  Launcher = Struct.new(:config) do
    def initialize(config)
      super
      @config = config
    end
  end

  def test_a_held_port_is_retried_until_it_binds
    server, attempts = server_that_binds_on_attempt(4)
    server.start
    server.instance_variable_get(:@retry_thread).join(30)

    assert_equal 4, attempts.size
    refute_predicate server, :retrying?
  ensure
    server&.stop
  end

  def test_a_stop_ends_the_retries
    server, = server_that_binds_on_attempt(Float::INFINITY)
    server.start

    assert_predicate server, :retrying?
    server.stop

    refute_predicate server, :retrying?
  end

  private

  def server_that_binds_on_attempt(number)
    config = Wurk::Configuration.new
    config.logger = Logger.new(IO::NULL)
    attempts = []
    server = Wurk::Health::Server.new(Launcher.new(config), port: 0, bind: '127.0.0.1', retry_interval: 0.001)
    server.define_singleton_method(:bind_and_serve) { (attempts << :bind).size >= number }
    [server, attempts]
  end
end

class SentryOptionalSdkTest < Wurk::Test::UnitCase
  Rails = Struct.new(:skippable_job_adapters)
  PlainConfig = Struct.new(:excluded_exceptions)
  RailsConfig = Struct.new(:excluded_exceptions, :rails)

  def teardown
    Wurk::Sentry.singleton_class.send(:remove_method, :require) if @stubbed
  ensure
    super
  end

  def test_an_sdk_that_is_already_loaded_is_not_required_again
    required = stub_require { true }
    with_sentry(FakeSentry) { Wurk::Sentry.send(:load_optional_sdk) }

    assert_empty required
  end

  def test_a_missing_sdk_is_fine_and_a_broken_one_is_not
    required = stub_require { raise load_error('sentry-ruby') }

    assert_nil(with_sentry(nil) { Wurk::Sentry.send(:load_optional_sdk) })
    assert_equal ['sentry-ruby'], required

    stub_require { raise load_error('sentry/inner') }

    assert_raises(LoadError) { with_sentry(nil) { Wurk::Sentry.send(:load_optional_sdk) } }
  end

  def test_exclusions_reach_the_rails_part_only_when_there_is_one
    plain = PlainConfig.new(['Host::Error'])
    without_rails = RailsConfig.new([], nil)
    with_rails = RailsConfig.new([], Rails.new(['Host::Adapter']))
    [plain, without_rails, with_rails].each { |config| Wurk::Sentry.send(:apply_sdk_exclusions, config) }

    assert_equal ['Host::Error', *Wurk::Sentry::CONTROL_FLOW_ERRORS], plain.excluded_exceptions
    assert_equal Wurk::Sentry::CONTROL_FLOW_ERRORS, without_rails.excluded_exceptions
    assert_equal ['Host::Adapter', *Wurk::Sentry::ACTIVE_JOB_ADAPTERS], with_rails.rails.skippable_job_adapters
  end

  private

  def load_error(path) = LoadError.new("cannot load #{path}").tap { |e| e.define_singleton_method(:path) { path } }

  def stub_require(&answer)
    names = []
    @stubbed = true
    Wurk::Sentry.define_singleton_method(:require) do |name|
      names << name
      answer.call
    end
    names
  end

  def with_sentry(sdk)
    previous = Object.send(:remove_const, :Sentry) if Object.const_defined?(:Sentry)
    Object.const_set(:Sentry, sdk) if sdk
    yield
  ensure
    Object.send(:remove_const, :Sentry) if Object.const_defined?(:Sentry)
    Object.const_set(:Sentry, previous) if previous
  end
end

class TestingQueueNameTest < Wurk::Test::UnitCase
  PerInstance = Struct.new(:queue) do
    def self.name = 'PerInstance'
    def self.queue_name = -> { 'ignored' }
    def queue_name = 'from_the_instance'
  end
  NeedsArguments = Struct.new(:queue) do
    def self.name = 'NeedsArguments'
    def self.queue_name = -> { 'ignored' }
    def queue_name = raise(ArgumentError, 'no arguments here')
  end
  Fixed = Struct.new(:queue_name, :name)

  def queue_of(job) = Wurk::Testing.send(:active_job_queue, job)

  def test_a_queue_as_block_is_resolved_on_an_instance_and_a_name_is_taken_as_is
    assert_equal 'mailers', queue_of(Fixed.new('mailers', 'Fixed'))
    assert_equal 'from_the_instance', queue_of(PerInstance)
  end

  def test_a_block_that_needs_arguments_is_reported_and_left_out
    _out, err = capture_io { assert_nil queue_of(NeedsArguments) }

    assert_includes err, 'NeedsArguments'
  end
end

# In a process of its own: Ruby forgets a file's coverage when the file is loaded again,
# and other tests load this one, so the last of them decided what counted.
class RakeImportTaskTest < Wurk::Test::UnitCase
  SCRIPT = <<~RUBY
    require 'wurk/rake_tasks'
    require 'wurk/import/sidekiq_cron'
    runs = []
    Wurk::Import::SidekiqCron.define_method(:run) { |**| runs << :import }
    task = Rake::Task['wurk:import:cron']
    task.invoke
    Rake::Task.define_task(:environment) { runs << :environment }
    task.reenable
    task.invoke
    print runs.join(',')
  RUBY

  def test_the_environment_task_runs_first_where_there_is_one
    out, err, status = Open3.capture3(RbConfig.ruby, '-rbundler/setup', *Wurk::Test::SUBPROCESS_COVERAGE, '-Ilib',
                                      '-e', SCRIPT, chdir: File.expand_path('../..', __dir__))

    assert_predicate status, :success?, err
    assert_equal 'import,environment,import', out
  end
end
