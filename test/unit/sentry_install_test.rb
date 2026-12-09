# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/fake_sentry'
require 'wurk/sentry'
require 'open3'

# Wurk::Sentry.install! — the one call a consumer makes, plus the guard that
# keeps the whole integration inert when sentry-ruby is absent.
class SentryInstallTest < Wurk::Test::UnitCase
  parallelize_me!

  def config
    @config ||= begin
      cfg = Wurk::Configuration.new
      cfg.logger = Logger.new(IO::NULL)
      cfg
    end
  end

  def sentry_handlers(cfg = config)
    cfg.error_handlers.grep(Wurk::Sentry::ErrorHandler)
  end

  # =====================================================================
  # install!
  # =====================================================================

  def test_registers_the_server_middleware
    Wurk::Sentry.install!(config)

    assert config.server_middleware.exists?(Wurk::Sentry::Middleware)
  end

  def test_registers_one_death_handler_however_often_it_is_called
    2.times { Wurk::Sentry.install!(config) }

    assert_equal 1, config.death_handlers.grep(Wurk::Sentry::DeathHandler).size
  end

  def test_rejects_a_bad_report_after_attempts
    assert_raises(ArgumentError) { Wurk::Sentry.install!(config, report_after_attempts: 0) }
  end

  # The real SDK, in its own process: `Sentry.init` builds a new Configuration,
  # so the exclusion has to survive an install! that ran first.
  def test_excludes_control_flow_errors_from_a_later_sentry_init
    script = <<~RUBY
      require 'sentry-ruby'
      require 'wurk/sentry'
      Wurk::Sentry.install!(Wurk::Configuration.new)
      Sentry.init { |c| c.dsn = 'http://k@localhost/1' }
      print Wurk::Sentry::CONTROL_FLOW_ERRORS.all? { |n| Sentry.configuration.excluded_exceptions.include?(n) }
    RUBY
    out, status = Open3.capture2e({ 'COVERAGE' => nil }, 'bundle', 'exec', 'ruby', '-Ilib', '-e', script)

    assert_predicate status, :success?, out
    assert_equal 'true', out
  end

  def test_install_before_sdk_load_preserves_exclusions_after_init
    script = <<~RUBY
      require 'wurk/sentry'
      raise 'require must remain opt-in' if defined?(::Sentry)
      Wurk::Sentry.install!(Wurk::Configuration.new)
      require 'sentry-ruby'
      Sentry.init do |config|
        config.dsn = 'http://k@localhost/1'
        config.background_worker_threads = 0
        config.auto_session_tracking = false
        config.excluded_exceptions = ['Host::IgnoredError']
      end
      signals = [Wurk::JobRetry::Handled.new, Wurk::JobRetry::Skip.new, Wurk::Shutdown.new]
      print signals.map { |error| Sentry.configuration.exception_class_allowed?(error) }.inspect,
            Sentry.configuration.exception_class_allowed?(RuntimeError.new),
            Sentry.configuration.excluded_exceptions.include?('Host::IgnoredError')
    RUBY
    out, status = Open3.capture2e({ 'COVERAGE' => nil }, 'bundle', 'exec', 'ruby', '-Ilib', '-e', script)

    assert_predicate status, :success?, out
    assert_equal '[false, false, false]truetrue', out
  end

  def test_install_survives_a_later_rails_configuration_and_reinitialization
    script = <<~RUBY
      require 'sentry-ruby'
      require 'wurk/sentry'
      Sentry.init { |config| config.background_worker_threads = 0 }
      2.times { Wurk::Sentry.install!(Wurk::Configuration.new) }
      Sentry.close
      # sentry-rails adds its configuration after SDK load through this hook.
      class Sentry::Configuration
        attr_reader :rails
        after(:initialize) { @rails = Struct.new(:skippable_job_adapters).new([]) }
      end
      Sentry.init do |config|
        config.background_worker_threads = 0
        config.excluded_exceptions = ['Host::IgnoredError']
        config.rails.skippable_job_adapters = ['Host::QueueAdapter']
      end
      print Sentry.configuration.rails.skippable_job_adapters.join(','),
            Wurk::Sentry::CONTROL_FLOW_ERRORS.all? { |name| Sentry.configuration.excluded_exceptions.include?(name) }
    RUBY
    out, status = Open3.capture2e({ 'COVERAGE' => nil }, 'bundle', 'exec', 'ruby', '-Ilib', '-e', script)

    assert_predicate status, :success?, out
    assert_equal 'Host::QueueAdapter,ActiveJob::QueueAdapters::WurkAdapter,ActiveJob::QueueAdapters::SidekiqAdaptertrue',
                 out
  end

  def test_adds_wurk_adapters_without_replacing_host_exclusions
    script = <<~RUBY
      require 'sentry-ruby'
      require 'wurk/sentry'

      class Sentry::Configuration
        attr_reader :rails

        after(:initialize) do
          @rails = Struct.new(:skippable_job_adapters).new([])
        end
      end

      config = Wurk::Configuration.new
      2.times { Wurk::Sentry.install!(config) } if ARGV.fetch(0) == 'before'
      Sentry.init do |sdk_config|
        sdk_config.dsn = 'http://k@localhost/1'
        sdk_config.rails.skippable_job_adapters = ['Host::QueueAdapter']
      end
      2.times { Wurk::Sentry.install!(config) } if ARGV.fetch(0) == 'after'
      print Sentry.configuration.rails.skippable_job_adapters.join(',')
    RUBY

    expected = %w[
      Host::QueueAdapter
      ActiveJob::QueueAdapters::WurkAdapter
      ActiveJob::QueueAdapters::SidekiqAdapter
    ].join(',')
    %w[before after].each do |order|
      out, status = Open3.capture2e({ 'COVERAGE' => nil }, 'bundle', 'exec', 'ruby', '-Ilib', '-e', script, order)

      assert_predicate status, :success?, out
      assert_equal expected, out
    end
  end

  # The documented snippet for a `Sentry.init` that never meets install!.
  def test_excluded_exceptions_drops_the_retry_signals_in_the_real_sdk
    script = <<~RUBY
      require 'sentry-ruby'
      require 'wurk/sentry'
      Sentry.init do |c|
        c.dsn = 'http://k@localhost/1'
        c.excluded_exceptions += Wurk::Sentry.excluded_exceptions
      end
      signals = [Wurk::JobRetry::Handled.new, Wurk::JobRetry::Skip.new, Wurk::Shutdown.new]
      print signals.map { |e| Sentry.configuration.exception_class_allowed?(e) }.inspect,
            Sentry.configuration.exception_class_allowed?(RuntimeError.new)
    RUBY
    out, status = Open3.capture2e({ 'COVERAGE' => nil }, 'bundle', 'exec', 'ruby', '-Ilib', '-e', script)

    assert_predicate status, :success?, out
    assert_equal '[false, false, false]true', out
  end

  def test_optional_sdk_absence_is_inert_but_an_internal_load_error_escapes
    script = <<~RUBY
      require 'wurk/sentry'
      original_require = Kernel.instance_method(:require)
      Kernel.define_method(:require) do |path|
        if path == 'sentry-ruby'
          error = LoadError.new('synthetic SDK load failure')
          missing_path = ARGV.fetch(0)
          error.define_singleton_method(:path) { missing_path }
          raise error
        end
        original_require.bind_call(self, path)
      end
      begin
        Wurk::Sentry.install!(Wurk::Configuration.new)
        print 'installed:', Wurk::Sentry.enabled? ? 'enabled' : 'inert'
      rescue LoadError => error
        print 'failed:', error.path
      end
    RUBY
    { 'sentry-ruby' => 'installed:inert',
      'sentry/sdk_dependency' => 'failed:sentry/sdk_dependency' }.each do |path, expected|
      out, status = Open3.capture2e({ 'COVERAGE' => nil }, 'bundle', 'exec', 'ruby', '-Ilib', '-e', script, path)

      assert_predicate status, :success?, out
      assert_equal expected, out
    end
  end

  def test_repeated_install_keeps_one_sdk_configuration_hook
    script = <<~RUBY
      require 'sentry-ruby'
      require 'wurk/sentry'
      hooks = Sentry::Configuration.callbacks[:configured][:after]
      before = hooks.length
      config = Wurk::Configuration.new
      3.times { Wurk::Sentry.install!(config) }
      Sentry.init { |sdk_config| sdk_config.background_worker_threads = 0 }
      2.times { Wurk::Sentry.install!(config) }
      print hooks.length - before
    RUBY
    out, status = Open3.capture2e({ 'COVERAGE' => nil }, 'bundle', 'exec', 'ruby', '-Ilib', '-e', script)

    assert_predicate status, :success?, out
    assert_equal '1', out
  end

  def test_fake_sdk_fixture_restores_an_already_loaded_sdk_constant
    base = Class.new do
      def setup; end
      def teardown; end
    end
    fixture = Class.new(base) { include SentryConstantSwap }.new
    sdk = Module.new
    with_sentry_constant(sdk) do
      fixture.setup

      assert_same FakeSentry, ::Sentry
      fixture.teardown

      assert Object.const_defined?(:Sentry), 'the fixture must preserve a preexisting SDK'
      assert_same sdk, ::Sentry
    end
  end

  def test_excluded_exceptions_is_frozen
    assert_predicate Wurk::Sentry.excluded_exceptions, :frozen?
  end

  def test_registers_one_error_handler
    Wurk::Sentry.install!(config)

    assert_equal 1, sentry_handlers.size
  end

  def test_keeps_the_default_logging_handler
    Wurk::Sentry.install!(config)

    assert_includes config.error_handlers, Wurk::Configuration::ERROR_HANDLER
  end

  def test_returns_the_config
    assert_same config, Wurk::Sentry.install!(config)
  end

  def test_defaults_to_the_global_configuration
    Wurk::Sentry.install!

    assert Wurk.configuration.server_middleware.exists?(Wurk::Sentry::Middleware)
  ensure
    Wurk.configuration.server_middleware.remove(Wurk::Sentry::Middleware)
    Wurk.configuration.error_handlers.reject! { |h| h.is_a?(Wurk::Sentry::ErrorHandler) }
  end

  # =====================================================================
  # Idempotency
  # =====================================================================

  def test_repeated_install_registers_the_middleware_once
    3.times { Wurk::Sentry.install!(config) }
    entries = config.server_middleware.entries.map(&:klass)

    assert_equal 1, entries.count(Wurk::Sentry::Middleware)
  end

  def test_repeated_install_registers_the_error_handler_once
    3.times { Wurk::Sentry.install!(config) }

    assert_equal 1, sentry_handlers.size
  end

  def test_repeated_install_applies_the_latest_options
    Wurk::Sentry.install!(config)
    Wurk::Sentry.install!(config, filter_transport_errors: false)

    refute sentry_handlers.first.filtered?(RedisClient::ConnectionError.new('reset'))
  end

  def test_install_passes_the_filter_list_through
    Wurk::Sentry.install!(config, filtered_error_classes: [ArgumentError])

    assert_equal [ArgumentError], sentry_handlers.first.filtered_error_classes
  end

  # =====================================================================
  # enabled?
  # =====================================================================

  def test_disabled_when_sentry_ruby_is_absent
    with_sentry_constant(nil) { refute_predicate Wurk::Sentry, :enabled? }
  end

  def test_disabled_when_a_foreign_sentry_constant_exists
    with_sentry_constant(Module.new) { refute_predicate Wurk::Sentry, :enabled? }
  end

  def test_disabled_before_sentry_init_runs
    FakeSentry.reset!(initialized: false)

    with_sentry_constant(FakeSentry) { refute_predicate Wurk::Sentry, :enabled? }
  end

  def test_enabled_once_sentry_is_initialized
    FakeSentry.reset!

    with_sentry_constant(FakeSentry) { assert_predicate Wurk::Sentry, :enabled? }
  end

  # =====================================================================
  # Opt-in
  # =====================================================================

  def test_requiring_the_file_installs_nothing
    refute Wurk.configuration.server_middleware.exists?(Wurk::Sentry::Middleware),
           'require "wurk/sentry" must not register anything on its own'
  end

  # wurk.gemspec allows redis-client 0.22+, and HasCode only arrived later.
  def test_reporting_a_command_error_does_not_need_redis_client_has_code
    script = <<~RUBY
      require 'wurk/sentry'
      RedisClient.send(:remove_const, :HasCode) if RedisClient.const_defined?(:HasCode, false)
      module Sentry
        def self.initialized? = true
        def self.capture_exception(ex, **) = print(ex.class)
      end
      handler = Wurk::Sentry::ErrorHandler.new
      handler.call(RedisClient::CommandError.parse('MISCONF no'), {})
      handler.call(RedisClient::ReadOnlyError.new('READONLY no'), {})
      handler.call(RedisClient::CannotConnectError.new('down'), {})
    RUBY
    out, status = Open3.capture2e({ 'COVERAGE' => nil }, 'bundle', 'exec', 'ruby', '-Ilib', '-e', script)

    assert_predicate status, :success?, out
    assert_equal 'RedisClient::CommandErrorRedisClient::ReadOnlyError', out
  end

  private

  def with_sentry_constant(replacement)
    previous = Object.const_get(:Sentry) if Object.const_defined?(:Sentry)
    Object.send(:remove_const, :Sentry) if Object.const_defined?(:Sentry)
    Object.const_set(:Sentry, replacement) unless replacement.nil?
    yield
  ensure
    Object.send(:remove_const, :Sentry) if Object.const_defined?(:Sentry)
    Object.const_set(:Sentry, previous) if previous
  end
end
