# frozen_string_literal: true

require_relative '../wurk'
require_relative 'sentry/error_handler'
require_relative 'sentry/death_handler'
require_relative 'sentry/middleware'

module Wurk
  # Opt-in Sentry integration. Not loaded by `require "wurk"` — pull it in
  # explicitly and install it on the server config:
  #
  #   # config/initializers/wurk.rb
  #   require "wurk/sentry"
  #
  #   Wurk.configure_server do |config|
  #     Wurk::Sentry.install!(config)
  #   end
  #
  # This exists because `sentry-sidekiq` **cannot be used with Wurk**: its
  # gemspec declares `add_dependency "sidekiq"`, so Bundler installs real
  # Sidekiq alongside Wurk and `require "sidekiq"` loads a broken hybrid.
  # (The `ecosystem/sidekiq-shim/` git source is the escape hatch for gems
  # you must keep; see docs/sentry.md.)
  #
  # `sentry-ruby` is **not** a runtime dependency. Loading this file does not
  # load the SDK; explicit {install!} loads it when available so configuration
  # hooks survive initializer order. Reporting stays inert until `Sentry.init`.
  #
  # See docs/sentry.md.
  module Sentry
    # Sentry matches an excluded name by ancestry, so Handled also covers
    # `JobRetry::Skip`, its subclass.
    CONTROL_FLOW_ERRORS = %w[Wurk::JobRetry::Handled Wurk::Shutdown].freeze
    ACTIVE_JOB_ADAPTERS = %w[
      ActiveJob::QueueAdapters::WurkAdapter
      ActiveJob::QueueAdapters::SidekiqAdapter
    ].freeze

    class << self
      # The retry machinery's own signals, for a Sentry setup that does not run
      # {install!} (the web process, a `Sentry.init` that runs first):
      #
      #   config.excluded_exceptions += Wurk::Sentry.excluded_exceptions
      #
      # A `Rails.error` subscriber sees these cross the reloader on every failed
      # attempt, as it does under Sidekiq.
      def excluded_exceptions = CONTROL_FLOW_ERRORS

      # Registers the server middleware and the error handler. Idempotent:
      # `Chain#add` dedupes by class, and a previously-installed
      # {ErrorHandler} is replaced rather than stacked, so calling this twice
      # (or calling it after an auto-install) never doubles a report.
      #
      # @param config [Wurk::Configuration] usually the block argument of
      #   `Wurk.configure_server`.
      # @param filter_transport_errors [Boolean] drop self-healing Redis /
      #   connection-pool errors instead of reporting them. See
      #   {ErrorHandler::DEFAULT_FILTERED_ERROR_CLASSES}.
      # @param filtered_error_classes [Array<Class>, nil] replaces the default
      #   filter list. Extend it with
      #   `Wurk::Sentry::ErrorHandler::DEFAULT_FILTERED_ERROR_CLASSES + [MyError]`.
      # @param report_after_attempts [Integer, nil] also report the failure of
      #   this attempt (1 is the first run), on top of the terminal one. By
      #   default a job on the 25-retry schedule first alerts ~21 days in.
      # @return [Wurk::Configuration] the config, for chaining.
      def install!(config = Wurk.configuration, filter_transport_errors: true, filtered_error_classes: nil,
                   report_after_attempts: nil)
        validate_attempts!(report_after_attempts)
        load_optional_sdk
        config.server_middleware.add(Middleware)
        install_error_handler(config, filter_transport_errors, filtered_error_classes, report_after_attempts)
        install_death_handler(config)
        install_sdk_exclusions
        config
      end

      # True only when sentry-ruby is loaded *and* `Sentry.init` has run.
      # Guards every call into the SDK so the integration is inert by default.
      def enabled?
        defined?(::Sentry) && ::Sentry.respond_to?(:initialized?) && ::Sentry.initialized?
      end

      # Yields to capture `exception`. The SDK marks an exception it has sent with an
      # instance variable, which a frozen one answers with FrozenError: the report is out
      # by then. It gets the exception itself and not a copy, so that a host's own check
      # for a second report of the same one still knows it.
      #
      # @api private
      def capturing(exception)
        yield
      rescue FrozenError => e
        raise unless names?(e, exception)
      end

      private

      # One raised by hand names no receiver.
      def names?(error, exception)
        error.receiver.equal?(exception)
      rescue ArgumentError
        false
      end

      def validate_attempts!(attempts)
        return if attempts.nil? || (attempts.is_a?(::Integer) && attempts.positive?)

        raise ::ArgumentError, "report_after_attempts must be nil or a positive Integer (got #{attempts.inspect})"
      end

      def install_error_handler(config, filter, classes, attempts)
        handlers = config.error_handlers
        handlers.reject! { |handler| handler.is_a?(ErrorHandler) }
        handlers << ErrorHandler.new(
          filter_transport_errors: filter,
          filtered_error_classes: classes,
          report_after_attempts: attempts
        )
      end

      def install_death_handler(config)
        handlers = config.death_handlers
        handlers.reject! { |handler| handler.is_a?(DeathHandler) }
        handlers << DeathHandler.new
      end

      # Explicit installation can precede the host's SDK require. Load the
      # optional dependency without initializing it or hiding a broken SDK.
      def load_optional_sdk
        return if defined?(::Sentry)

        require 'sentry-ruby'
      rescue ::LoadError => e
        raise unless e.path == 'sentry-ruby'
      end

      def install_sdk_exclusions
        register_configuration_hook if defined?(::Sentry::Configuration) && ::Sentry::Configuration.respond_to?(:after)
        apply_sdk_exclusions(::Sentry.configuration) if enabled? && ::Sentry.respond_to?(:configuration)
      end

      # Keep one hook on the SDK class, including when install! first meets an
      # already initialized SDK. A later init builds a fresh Configuration.
      def register_configuration_hook
        sdk_class = ::Sentry::Configuration
        return if @configured_sdk_class.equal?(sdk_class)

        apply = method(:apply_sdk_exclusions)
        sdk_class.after(:configured) { apply.call(self) }
        @configured_sdk_class = sdk_class
      end

      # Run after the host's init block and after Rails adds its configuration;
      # host exclusions remain the starting point, never a replacement target.
      def apply_sdk_exclusions(sdk_config)
        sdk_config.excluded_exceptions |= CONTROL_FLOW_ERRORS
        return unless sdk_config.respond_to?(:rails) && sdk_config.rails

        sdk_config.rails.skippable_job_adapters |= ACTIVE_JOB_ADAPTERS
      end
    end
  end
end
