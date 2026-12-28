# frozen_string_literal: true

# The real sentry-ruby on a transport that keeps every event in memory: no
# network, no background worker, no flush on exit.
module RealSentry
  # Required here, not at file scope: the runner loads every test file in the
  # parent and only then forks, so a top-level require would define `::Sentry`
  # for every other worker, including the suites that install a double under that
  # name and the ones asserting its absence. sentry-ruby is a development-only
  # dependency; skip if it isn't installed. CI always bundles the Gemfile, so a
  # LoadError there is a broken install, not a missing optional gem: fail instead
  # of skipping the whole surface.
  def setup
    super
    require 'sentry-ruby'
  rescue LoadError => e
    raise if ENV['CI']

    skip "sentry-ruby not installed (#{e.message})"
  end

  def teardown
    ::Sentry.close if defined?(::Sentry) && ::Sentry.initialized?
  ensure
    super
  end

  def init_sentry!
    ::Sentry.init do |config|
      config.dsn = 'http://public@localhost/1'
      config.background_worker_threads = 0
      config.auto_session_tracking = false
      # No auto-instrumentation: the redis patch would wrap the same
      # redis-client this worker's Redis isolation runs through.
      config.enabled_patches = []
      config.transport.transport_class = ::Sentry::DummyTransport
      config.sdk_logger = ::Logger.new(IO::NULL) if config.respond_to?(:sdk_logger=)
    end
  end

  def events = ::Sentry.get_current_client.transport.events
end
