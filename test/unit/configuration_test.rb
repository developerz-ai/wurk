# frozen_string_literal: true

require_relative '../test_helper'
require 'etc'
require 'wurk/middleware/i18n'

class ConfigurationTest < Wurk::Test::UnitCase
  parallelize_me!

  ENV_KNOBS = %w[WURK_COUNT SIDEKIQ_COUNT WURK_MAXMEM_MB SIDEKIQ_MAXMEM_MB WURK_MAXMEM_METRIC].freeze

  def setup
    @config = Wurk::Configuration.new
    # default_topology / memory_limit_mb read these; neutralize the ambient env
    # so the tests are deterministic and teardown always restores the originals.
    @saved_env = ENV_KNOBS.to_h { |k| [k, ENV.fetch(k, nil)] }
    ENV_KNOBS.each { |k| ENV.delete(k) }
  end

  def teardown
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : (ENV[k] = v) }
    super
  end

  # --- DEFAULTS ----------------------------------------------------------

  def test_defaults_concurrency_is_five
    assert_equal 5, @config[:concurrency]
  end

  def test_defaults_timeout_is_25
    assert_equal 25, @config[:timeout]
  end

  def test_defaults_on_complex_arguments
    assert_equal :raise, @config[:on_complex_arguments]
  end

  def test_defaults_dead_max_jobs
    assert_equal 10_000, @config[:dead_max_jobs]
  end

  def test_defaults_dead_timeout
    assert_equal 180 * 24 * 60 * 60, @config[:dead_timeout_in_seconds]
  end

  def test_defaults_logged_job_attributes
    assert_equal %w[bid tags], @config[:logged_job_attributes]
  end

  def test_defaults_average_scheduled_poll_interval
    assert_equal 5, @config[:average_scheduled_poll_interval]
  end

  def test_defaults_lifecycle_event_buckets_present
    %i[startup fork quiet shutdown exit heartbeat beat].each do |evt|
      assert_kind_of Array, @config[:lifecycle_events][evt], "missing bucket for #{evt}"
    end
  end

  def test_init_preserves_supplied_error_handlers
    custom = ->(_ex, _ctx, _cfg) {}
    config = Wurk::Configuration.new(error_handlers: [custom])

    assert_equal [custom], config.error_handlers
    refute_includes config.error_handlers, Wurk::Configuration::ERROR_HANDLER
  end

  def test_defaults_are_not_shared_between_instances
    other = Wurk::Configuration.new
    @config[:labels] << 'foo'

    refute_includes other[:labels], 'foo'
  end

  def test_defaults_lifecycle_buckets_not_shared_between_instances
    other = Wurk::Configuration.new
    @config[:lifecycle_events][:startup] << proc {}

    assert_empty other[:lifecycle_events][:startup]
  end

  # --- Hash-like access --------------------------------------------------

  def test_brackets_set_and_get
    @config[:tag] = 'myapp'

    assert_equal 'myapp', @config[:tag]
  end

  def test_fetch_with_default
    assert_equal 'fallback', @config.fetch(:missing, 'fallback')
  end

  def test_key_predicate
    assert @config.key?(:concurrency)
    refute @config.key?(:bogus)
  end

  def test_merge_bang_writes_through
    @config.merge!(tag: 'x', concurrency: 12)

    assert_equal 'x', @config[:tag]
    assert_equal 12, @config[:concurrency]
  end

  def test_dig_into_nested
    assert_kind_of Array, @config.dig(:lifecycle_events, :startup)
  end

  # --- web ---------------------------------------------------------------

  # Non-mutating: just asserts the delegation target, so it stays safe to run
  # in parallel with classes that mutate the Wurk::Web.config singleton.
  def test_web_delegates_to_web_config_singleton
    assert_same Wurk::Web.config, @config.web
  end

  # --- memory limit (SIDEKIQ_MAXMEM_MB, Ent §7.5) -----------------------

  def test_memory_limit_defaults_to_nil_when_unset
    assert_nil @config.memory_limit_mb
    assert_nil @config.memory_limit_kb
  end

  def test_memory_limit_reads_sidekiq_maxmem_mb_env
    ENV['SIDEKIQ_MAXMEM_MB'] = '1500'

    assert_equal 1500, @config.memory_limit_mb
    assert_equal 1500 * 1024, @config.memory_limit_kb
  end

  def test_memory_limit_prefers_wurk_native_env_over_sidekiq
    ENV['SIDEKIQ_MAXMEM_MB'] = '1500'
    ENV['WURK_MAXMEM_MB'] = '2000'

    assert_equal 2000, @config.memory_limit_mb
  end

  def test_memory_limit_setter_overrides_env
    ENV['SIDEKIQ_MAXMEM_MB'] = '1500'
    @config.memory_limit_mb = 800

    assert_equal 800, @config.memory_limit_mb
    assert_equal 800 * 1024, @config.memory_limit_kb
  end

  def test_memory_limit_kb_disabled_when_zero
    @config.memory_limit_mb = 0

    assert_nil @config.memory_limit_kb, 'zero disables recycling'
  end

  def test_memory_limit_unparseable_env_disables_rather_than_raises
    ENV['SIDEKIQ_MAXMEM_MB'] = 'not-a-number'

    assert_nil @config.memory_limit_mb
  end

  def test_memory_limit_metric_defaults_to_rss
    assert_equal :rss, @config.memory_limit_metric
  end

  def test_memory_limit_metric_reads_the_env_and_the_setter_wins
    ENV['WURK_MAXMEM_METRIC'] = ' PSS '

    assert_equal :pss, @config.memory_limit_metric

    @config.memory_limit_metric = 'uss'

    assert_equal :uss, @config.memory_limit_metric
  end

  # A typo would otherwise compare against RSS without a word.
  def test_memory_limit_metric_rejects_unknown_values
    assert_raises(ArgumentError) { @config.memory_limit_metric = :vsz }
    ENV['WURK_MAXMEM_METRIC'] = 'vsz'
    assert_raises(ArgumentError) { @config.memory_limit_metric }
  end

  # --- default capsule shortcuts ----------------------------------------

  def test_concurrency_reads_default_capsule
    @config.default_capsule.concurrency = 9

    assert_equal 9, @config.concurrency
  end

  def test_concurrency_setter_writes_default_capsule
    @config.concurrency = 13

    assert_equal 13, @config.default_capsule.concurrency
  end

  # Upstream coerces with Integer(), so `config.concurrency = ENV['X']` works;
  # a String kept as-is broke total_concurrency and every pool size after it.
  def test_concurrency_setter_coerces_a_numeric_string
    @config.concurrency = '7'

    assert_equal 7, @config.concurrency
    assert_equal 7, @config.total_concurrency
    assert_raises(ArgumentError) { @config.concurrency = 'seven' }
  end

  def test_queues_shortcut_round_trips
    @config.queues = %w[high default low]

    assert_equal %w[high default low], @config.queues
    assert_equal :strict, @config.default_capsule.mode
  end

  def test_default_capsule_creates_and_memoizes
    cap1 = @config.default_capsule
    cap2 = @config.default_capsule

    assert_same cap1, cap2
    assert_equal 'default', cap1.name
  end

  def test_default_capsule_yields_block
    yielded = nil
    @config.default_capsule { |c| yielded = c }

    assert_same @config.default_capsule, yielded
  end

  def test_capsule_creates_named_units
    cap = @config.capsule('critical')

    assert_equal 'critical', cap.name
    assert_includes @config.capsules.keys, 'critical'
  end

  def test_capsule_yields_for_configuration
    @config.capsule('high') { |c| c.concurrency = 20 }

    assert_equal 20, @config.capsule('high').concurrency
  end

  def test_total_concurrency_sums_capsules
    @config.default_capsule.concurrency = 5
    @config.capsule('high') { |c| c.concurrency = 7 }
    @config.capsule('low') { |c| c.concurrency = 3 }

    assert_equal 15, @config.total_concurrency
  end

  # --- middleware --------------------------------------------------------

  def test_client_middleware_returns_chain
    assert_kind_of Wurk::Middleware::Chain, @config.client_middleware
  end

  def test_client_middleware_yields_chain
    yielded = nil
    @config.client_middleware { |chain| yielded = chain }

    assert_same @config.client_middleware, yielded
  end

  def test_server_middleware_returns_chain
    assert_kind_of Wurk::Middleware::Chain, @config.server_middleware
  end

  def test_server_middleware_yields_chain
    yielded = nil
    @config.server_middleware { |chain| yielded = chain }

    assert_same @config.server_middleware, yielded
  end

  def test_freeze_warns_about_missing_built_in_server_middleware
    log = StringIO.new
    @config.logger = ::Logger.new(log)

    assert_same @config, @config.freeze!

    assert_includes log.string, 'WARN'
    assert_includes log.string, 'no built-in server middleware'
    assert_includes log.string, 'Configuration.new'
    assert_includes log.string, 'load-time registrations'
    assert_includes log.string, 'Wurk.default_configuration'
    assert_includes log.string, 'explicitly install'
    assert_includes log.string, 'batch'
    assert_includes log.string, 'limiter'
    assert_includes log.string, 'metrics'
    assert_empty @config.server_middleware.entries
    assert_empty @config.client_middleware.entries
  end

  def test_freeze_warns_for_custom_only_chain_without_changing_entries_or_arguments
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    custom = Class.new do
      attr_reader :arguments

      def initialize(*arguments)
        @arguments = arguments
      end
    end
    other = Class.new(custom)
    argument = Object.new
    chain = @config.server_middleware
    chain.add(custom, argument, :first)
    chain.add(other, :second)
    entries = chain.entries.dup

    @config.freeze!

    assert_includes log.string, 'no built-in server middleware'
    assert_same chain, @config.server_middleware
    entries.zip(chain.entries).each { |before, after| assert_same before, after }
    assert_equal [custom, other], chain.entries.map(&:klass)
    instances = chain.retrieve

    assert_equal [argument, :first], instances.first.arguments
    assert_same argument, instances.first.arguments.first
    assert_equal [:second], instances.last.arguments
    assert_equal [custom, other], @config.default_capsule.server_middleware.entries.map(&:klass)
  end

  def test_freeze_does_not_warn_for_normally_populated_server_chain
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    Wurk.default_configuration.server_middleware.entries.each do |entry|
      @config.server_middleware.add(entry.klass)
    end

    @config.freeze!

    refute_includes log.string, 'no built-in server middleware'
  end

  def test_freeze_does_not_warn_when_any_built_in_is_retained
    built_ins = [Wurk::Middleware::InterruptHandler, Wurk::Middleware::Expiry,
                 Wurk::Middleware::Timeout, Wurk::Middleware::Status, Wurk::Middleware::I18n::Server,
                 Wurk::Batch::ServerMiddleware, Wurk::Limiter::ServerMiddleware,
                 Wurk::Metrics::Statsd, Wurk::Metrics::History]
    built_ins.each do |retained|
      config = Wurk::Configuration.new
      log = StringIO.new
      config.logger = ::Logger.new(log)
      built_ins.each { |klass| config.server_middleware.add(klass) }
      (built_ins - [retained]).each { |klass| config.server_middleware.remove(klass) }

      config.freeze!

      refute_includes log.string, 'no built-in server middleware', retained.name
      assert_equal [retained], config.server_middleware.entries.map(&:klass)
    end
  end

  def test_missing_built_ins_warning_is_emitted_only_once
    log = StringIO.new
    @config.logger = ::Logger.new(log)

    2.times { assert_same @config, @config.freeze! }

    assert_equal 1, log.string.scan('no built-in server middleware').size
  end

  def test_missing_built_ins_warning_still_runs_after_prepare_for_fork
    log = StringIO.new
    @config.logger = ::Logger.new(log)

    @config.prepare_for_fork!

    refute_includes log.string, 'no built-in server middleware'

    @config.freeze!
    @config.freeze!

    assert_equal 1, log.string.scan('no built-in server middleware').size
  end

  # --- redis -------------------------------------------------------------

  def test_redis_setter_merges_url
    @config.redis = { url: 'redis://example.com:6380/2' }

    assert_equal 'redis://example.com:6380/2', @config.redis_config[:url]
  end

  def test_redis_setter_accepts_string_keys
    @config.redis = { 'url' => 'redis://example.com:6380/2' }

    assert_equal 'redis://example.com:6380/2', @config.redis_config[:url]
  end

  def test_redis_setter_accepts_sidekiq_only_keys
    @config.redis = { url: 'redis://example.com:6380/2', network_timeout: 5, pool_timeout: 5 }

    assert_equal 5, @config.redis_config[:network_timeout]
  end

  # #283: the swarm parent never builds a pool, so an unusable key used to
  # surface only inside the forked children. Validate where the initializer runs.
  def test_redis_setter_rejects_an_unusable_key_in_the_calling_process
    error = assert_raises(ArgumentError) { @config.redis = { url: 'redis://x', namespace: 'app' } }

    assert_includes error.message, 'config.redis[:namespace]'
  end

  def test_redis_pool_delegates_to_default_capsule
    assert_same @config.default_capsule.redis_pool, @config.redis_pool
  end

  def test_redis_config_passes_socket_timeouts_through_to_pool
    @config.redis = { url: Wurk::Test.redis_url, read_timeout: 5.0, reconnect_attempts: 2 }
    pool = @config.new_redis_pool(3, 'passthrough')

    assert_equal({ read_timeout: 5.0, reconnect_attempts: 2 },
                 pool.client_config.slice(:read_timeout, :reconnect_attempts))
  ensure
    pool&.disconnect!
  end

  def test_reset_redis_pools_calls_through_to_every_capsule
    extra = @config.capsule('extra') { |c| c.concurrency = 1 }
    main_pool = @config.default_capsule.redis_pool
    extra_pool = extra.redis_pool

    @config.reset_redis_pools!

    refute_same main_pool, @config.default_capsule.redis_pool
    refute_same extra_pool, extra.redis_pool
  ensure
    @config.reset_redis_pools!
  end

  # --- Web dashboard pool (#101) -----------------------------------------

  def test_web_redis_pool_defaults_to_size_five
    assert_equal 5, Wurk::Configuration::WEB_POOL_DEFAULT_SIZE
    assert_equal Wurk::Configuration::WEB_POOL_DEFAULT_SIZE, @config.web_redis_pool.size
  ensure
    @config.reset_redis_pools!
  end

  def test_web_redis_pool_pins_short_pool_timeout
    assert_in_delta 1.0, Wurk::Configuration::WEB_POOL_TIMEOUT
    assert_equal Wurk::Configuration::WEB_POOL_TIMEOUT, @config.web_redis_pool.pool_timeout
  ensure
    @config.reset_redis_pools!
  end

  # A host tuning the worker pools' checkout wait must not lengthen the web
  # pool's — it stays 1.0 so a saturated dashboard fails fast.
  def test_web_redis_pool_timeout_overrides_host_config
    @config.redis = { url: Wurk::Test.redis_url, pool_timeout: 9.0 }

    assert_in_delta 1.0, @config.web_redis_pool.pool_timeout
    assert_in_delta 9.0, @config.default_capsule.redis_pool.pool_timeout
  ensure
    @config.reset_redis_pools!
  end

  def test_web_pool_size_is_configurable
    @config.web_pool_size = 12

    assert_equal 12, @config.web_pool_size
    assert_equal 12, @config.web_redis_pool.size
  ensure
    @config.reset_redis_pools!
  end

  def test_web_pool_size_is_disjoint_from_redis_size_override
    @config.redis = { size: 42 }

    assert_equal 42, @config.default_capsule.redis_pool.size
    assert_equal Wurk::Configuration::WEB_POOL_DEFAULT_SIZE, @config.web_redis_pool.size
  ensure
    @config.reset_redis_pools!
  end

  def test_web_redis_pool_is_memoized
    assert_same @config.web_redis_pool, @config.web_redis_pool
  ensure
    @config.reset_redis_pools!
  end

  def test_web_redis_pool_is_distinct_from_worker_pool
    refute_same @config.web_redis_pool, @config.default_capsule.redis_pool
  ensure
    @config.reset_redis_pools!
  end

  def test_reset_redis_pools_rebuilds_web_pool
    before = @config.web_redis_pool
    @config.reset_redis_pools!

    refute_same before, @config.web_redis_pool
  ensure
    @config.reset_redis_pools!
  end

  def test_reset_redis_pools_is_safe_when_web_pool_never_built
    @config.reset_redis_pools! # must not raise on the nil web pool
  end

  def test_web_pool_size_setter_raises_when_frozen
    @config.freeze!

    assert_raises(FrozenError) { @config.web_pool_size = 3 }
  end

  # --- service locator ---------------------------------------------------

  def test_register_and_lookup
    obj = Object.new
    @config.register(:thing, obj)

    assert_same obj, @config.lookup(:thing)
  end

  def test_lookup_returns_nil_when_missing
    assert_nil @config.lookup(:nope)
  end

  def test_lookup_creates_with_default_class
    instance = @config.lookup(:auto, Hash)

    assert_kind_of Hash, instance
    assert_same instance, @config.lookup(:auto)
  end

  # The directory is a lazily-filled memo, so the first miss can land long
  # after boot. Frozen along with the rest of the config it raised FrozenError
  # there instead of building the default.
  def test_lookup_still_builds_the_default_after_freeze
    @config.freeze!

    instance = @config.lookup(:auto, Hash)

    assert_kind_of Hash, instance
    assert_same instance, @config.lookup(:auto)
  end

  # `h[k] ||= v` desugars to `h[k] || h[k] = v`, so *every* miss writes — a
  # nil default class doesn't spare a frozen directory the FrozenError.
  def test_lookup_miss_without_a_default_class_survives_freeze
    @config.freeze!

    assert_nil @config.lookup(:never_registered)
  end

  # Only `lookup`'s own memo write survives the freeze; the host-facing half
  # of the registry stays closed.
  def test_register_still_refuses_writes_after_freeze
    @config.freeze!

    assert_raises(FrozenError) { @config.register(:thing, Object.new) }
  end

  # --- handlers ----------------------------------------------------------

  def test_error_handlers_default_includes_default_handler
    assert_includes @config.error_handlers, Wurk::Configuration::ERROR_HANDLER
    assert_equal 1, @config.error_handlers.size
  end

  def test_error_handlers_default_not_shared_between_instances
    @config.error_handlers << ->(_ex, _ctx, _cfg) {}
    other = Wurk::Configuration.new

    assert_equal 1, other.error_handlers.size
  end

  # --- Sidekiq Pro drop-in no-ops ---------------------------------------
  # Reliable fetch + atomic scheduler are already the default, so these toggles
  # do nothing — but a Pro initializer must drop in without NoMethodError.

  def test_super_fetch_bang_is_a_noop
    assert_nil @config.super_fetch!
    assert_nil @config.super_fetch!(timeout: 3)
  end

  def test_super_fetch_callback_nil_by_default
    assert_nil @config.super_fetch_callback
  end

  # Pro's recovery callback: `super_fetch! { |jobstr, pill| }` stores the block
  # (still returning nil) so the reaper can invoke it. Spec: sidekiq-pro.md §3.1.
  def test_super_fetch_bang_stores_the_recovery_block
    block = ->(_jobstr, _pill) {}

    assert_nil @config.super_fetch!(&block)
    assert_same block, @config.super_fetch_callback
  end

  def test_reliable_scheduler_bang_swaps_in_atomic_promoter
    assert_nil @config[:scheduled_enq]

    assert_nil @config.reliable_scheduler!
    assert_equal Wurk::Scheduled::ReliableEnq, @config[:scheduled_enq]
  end

  # Pro super_fetch §3.3: the fetch-poll backoff knob. Unset → nil (the fetcher
  # falls back to its TIMEOUT default); settable via the accessor and readable
  # via the [] options hash.
  def test_fetch_poll_interval_accessor
    assert_nil @config.fetch_poll_interval

    @config.fetch_poll_interval = 0.5

    assert_in_delta 0.5, @config.fetch_poll_interval, 1e-9
    assert_in_delta 0.5, @config[:fetch_poll_interval], 1e-9
  end

  def test_error_handlers_appends
    handler = ->(_ex, _ctx, _cfg) {}
    @config.error_handlers << handler

    assert_includes @config.error_handlers, handler
  end

  def test_default_error_handler_logs_full_message_in_debug
    io = StringIO.new
    @config.logger = ::Logger.new(io)
    @config.logger.level = ::Logger::DEBUG
    ex = build_exception('kaboom')

    Wurk::Configuration::ERROR_HANDLER.call(ex, {}, @config)

    assert_match(/kaboom/, io.string)
    assert_match(/backtrace_marker/, io.string)
  end

  def test_default_error_handler_names_an_error_whose_message_raises
    log = StringIO.new
    @config.logger = Wurk::Logger.new(log)
    unreadable = Class.new(StandardError) { def message = raise(NoMethodError, 'broken') }
    self.class.const_set(:Unreadable, unreadable)

    @config.handle_exception(unreadable.new, { jid: 'abc123' })

    assert_match(/Unreadable \(its message raised NoMethodError\)/, log.string)
    assert_match(/jid=abc123/, log.string)
  ensure
    self.class.send(:remove_const, :Unreadable)
  end

  def test_default_error_handler_uses_detailed_message_in_prod
    io = StringIO.new
    @config.logger = ::Logger.new(io)
    @config.logger.level = ::Logger::INFO
    ex = build_exception('kaboom')

    Wurk::Configuration::ERROR_HANDLER.call(ex, {}, @config)

    assert_match(/kaboom/, io.string)
    refute_match(/backtrace_marker/, io.string)
  end

  def test_default_error_handler_logs_redis_errors_at_warn
    io = StringIO.new
    @config.logger = ::Logger.new(io)
    @config.logger.level = ::Logger::INFO

    Wurk::Configuration::ERROR_HANDLER.call(RedisClient::ConnectionError.new('down'), {}, @config)

    assert_match(/WARN/, io.string)
    assert_match(/down/, io.string)
  end

  def test_default_error_handler_logs_pool_timeouts_at_warn
    io = StringIO.new
    @config.logger = ::Logger.new(io)

    Wurk::Configuration::ERROR_HANDLER.call(ConnectionPool::TimeoutError.new('waited'), {}, @config)

    assert_match(/WARN/, io.string)
  end

  def test_default_error_handler_logs_non_redis_errors_at_info
    io = StringIO.new
    @config.logger = ::Logger.new(io)
    @config.logger.level = ::Logger::INFO

    Wurk::Configuration::ERROR_HANDLER.call(StandardError.new('plain'), {}, @config)

    assert_match(/INFO/, io.string)
    assert_match(/plain/, io.string)
  end

  def test_default_error_handler_wraps_ctx_in_wurk_context
    seen = nil
    capturing = Class.new(::Logger) do
      def initialize(callback)
        @callback = callback
        super(IO::NULL)
      end

      def info(*, &blk) = @callback.call(blk&.call)
    end.new(->(*) { seen = Wurk::Context.current.dup })
    @config.logger = capturing

    Wurk::Configuration::ERROR_HANDLER.call(StandardError.new('x'), { jid: 'abc' }, @config)

    assert_equal({ jid: 'abc' }, seen)
  end

  def test_death_handlers_appends
    handler = ->(_job, _ex) {}
    @config.death_handlers << handler

    assert_includes @config.death_handlers, handler
  end

  # --- redis-error telemetry (#101) --------------------------------------

  def test_redis_error_handlers_default_empty
    assert_empty @config.redis_error_handlers
  end

  def test_on_redis_error_registers_a_handler
    block = ->(_info) {}
    @config.on_redis_error(&block)

    assert_includes @config.redis_error_handlers, block
  end

  def test_on_redis_error_requires_a_block
    assert_raises(ArgumentError) { @config.on_redis_error }
  end

  def test_redis_error_handlers_not_shared_between_instances
    @config.on_redis_error { :noop }

    assert_empty Wurk::Configuration.new.redis_error_handlers
  end

  def test_dispatch_redis_error_invokes_handlers_with_payload
    seen = []
    @config.on_redis_error { |info| seen << info }
    payload = { error: RuntimeError.new('x'), attempt: 2, retried: false, pool: 'p' }

    @config.send(:dispatch_redis_error, payload)

    assert_equal [payload], seen
  end

  def test_dispatch_redis_error_swallows_and_logs_handler_errors
    io = StringIO.new
    @config.logger = ::Logger.new(io)
    @config.on_redis_error { raise 'handler boom' }

    @config.send(:dispatch_redis_error, { error: 'e', attempt: 1, retried: true, pool: 'p' })

    assert_match(/redis_error_handler raised/, io.string)
    assert_match(/handler boom/, io.string)
  end

  def test_built_pools_are_wired_to_the_redis_error_dispatcher
    @config.redis = { url: Wurk::Test.redis_url }
    pool = @config.new_redis_pool(1, 'wired')

    assert pool.instance_variable_get(:@on_error), 'pool must receive an on_error dispatcher'
  ensure
    pool&.disconnect!
  end

  # --- health_check ------------------------------------------------------

  def test_health_check_stores_options
    @config.health_check(port: 9001, bind: '127.0.0.1', ready_window: 15)

    assert_equal({ port: 9001, bind: '127.0.0.1', ready_window: 15, metrics: true, min_ready: nil },
                 @config[:health_check_options])
  end

  def test_health_check_stores_metrics_and_min_ready
    @config.health_check(port: 9001, metrics: false, min_ready: 2)

    assert_equal [false, 2], @config[:health_check_options].values_at(:metrics, :min_ready)
  end

  def test_health_check_rejects_a_non_boolean_metrics
    assert_raises(ArgumentError) { @config.health_check(port: 9001, metrics: 'yes') }
  end

  def test_health_check_rejects_a_bad_min_ready
    [0, -1, 1.5, '2'].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { @config.health_check(port: 9001, min_ready: bad) }
    end
  end

  # --- R10: ActiveRecord pool vs concurrency ------------------------------

  FakeRecord = Data.define(:size) do
    def connection_pool = self
  end

  def test_warns_when_the_db_pool_is_smaller_than_concurrency
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    @config.concurrency = 10

    @config.send(:warn_on_small_db_pool, FakeRecord.new(5))

    assert_includes log.string, 'ERROR'
    assert_includes log.string, 'pool size (5) is smaller than'
    assert_includes log.string, 'concurrency (10)'
  end

  def test_counts_every_capsule_against_the_pool
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    @config.concurrency = 5
    @config.capsule('bulk') { |c| c.concurrency = 5 }

    @config.send(:warn_on_small_db_pool, FakeRecord.new(5))

    assert_includes log.string, 'concurrency (10)'
  end

  def test_silent_when_the_db_pool_is_large_enough
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    @config.concurrency = 5

    @config.send(:warn_on_small_db_pool, FakeRecord.new(5))

    assert_empty log.string
  end

  def test_silent_without_active_record_or_when_the_pool_cannot_be_read
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    broken = Object.new
    broken.define_singleton_method(:connection_pool) { raise 'no database' }

    @config.send(:warn_on_small_db_pool, nil)
    @config.send(:warn_on_small_db_pool, broken)

    assert_empty log.string
  end

  def test_freeze_runs_the_pool_check
    called = false
    @config.define_singleton_method(:warn_on_small_db_pool) { |*| called = true }

    @config.freeze!

    assert called
  end

  # --- redact_args / swarm_heartbeat_timeout -------------------------------

  def test_redact_args_accepts_a_callable_or_nil
    hook = ->(_job) { [] }
    @config.redact_args = hook

    assert_same hook, @config[:redact_args]
    assert_same hook, @config.redact_args
    @config.redact_args = nil

    assert_nil @config[:redact_args]
  end

  def test_redact_args_rejects_a_non_callable
    assert_raises(ArgumentError) { @config.redact_args = 'filter' }
  end

  def test_swarm_heartbeat_timeout_accepts_off_and_numbers_at_the_floor
    [false, 0, 20, 20.0, 90].each do |ok|
      @config.swarm_heartbeat_timeout = ok

      assert_equal ok, @config[:swarm_heartbeat_timeout]
    end
  end

  def test_swarm_heartbeat_timeout_rejects_values_below_the_floor_or_not_numbers
    [19, 19.9, -5, true, nil, '30'].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { @config.swarm_heartbeat_timeout = bad }
    end
  end

  def test_fallback_error_log_redacts_job_args_when_a_hook_is_set
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    @config.error_handlers.clear
    @config.redact_args = ->(job) { [job['args'].first, '[FILTERED]'] }
    job = { 'class' => 'X', 'args' => %w[id-1 secret-token] }

    @config.handle_exception(RuntimeError.new('boom'), { job: job })

    refute_includes log.string, 'secret-token'
    assert_includes log.string, '[FILTERED]'
    assert_equal %w[id-1 secret-token], job['args'], 'the real job must not be touched'
  end

  def test_fallback_error_log_is_unchanged_without_a_hook
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    @config.error_handlers.clear

    @config.handle_exception(RuntimeError.new('boom'), { job: { 'args' => ['visible'] } })

    assert_includes log.string, 'visible'
  end

  def test_default_error_handler_tags_the_context_with_redacted_args
    seen = nil
    @config.redact_args = ->(_job) { ['[FILTERED]'] }
    @config.logger = ::Logger.new(IO::NULL)
    @config.logger.define_singleton_method(:info) { |*| seen = Wurk::Context.current[:job]['args'] }

    @config.handle_exception(RuntimeError.new('boom'), { job: { 'args' => ['real'] } })

    assert_equal ['[FILTERED]'], seen
  end

  def test_error_handlers_still_receive_the_real_args
    seen = nil
    @config.redact_args = ->(_job) { ['[FILTERED]'] }
    @config.error_handlers << ->(_ex, ctx, _cfg) { seen = ctx[:job]['args'] }

    @config.handle_exception(RuntimeError.new('boom'), { job: { 'args' => ['real'] } })

    assert_equal ['real'], seen
  end

  def test_health_check_rejects_port_above_range
    assert_raises(ArgumentError) { @config.health_check(port: 70_000) }
  end

  def test_health_check_rejects_negative_port
    assert_raises(ArgumentError) { @config.health_check(port: -1) }
  end

  def test_health_check_rejects_non_positive_ready_window
    assert_raises(ArgumentError) { @config.health_check(port: 9001, ready_window: 0) }
  end

  def test_health_check_rejects_empty_bind
    assert_raises(ArgumentError) { @config.health_check(port: 9001, bind: '') }
  end

  # --- lifecycle hooks ---------------------------------------------------

  def test_on_appends_to_lifecycle_bucket
    block = proc {}
    @config.on(:startup, &block)

    assert_includes @config[:lifecycle_events][:startup], block
  end

  def test_on_rejects_unknown_event
    assert_raises(ArgumentError) { @config.on(:bogus) { :noop } }
  end

  # :fork is the Ent §7.4 post-fork hook — must be accepted, not raise.
  def test_on_accepts_fork_event
    block = proc {}
    @config.on(:fork, &block)

    assert_includes @config[:lifecycle_events][:fork], block
  end

  def test_on_requires_block
    assert_raises(ArgumentError) { @config.on(:startup) }
  end

  # --- logger ------------------------------------------------------------

  def test_logger_defaults_to_logger_instance
    assert_kind_of ::Logger, @config.logger
  end

  def test_logger_setter_overrides
    custom = ::Logger.new(IO::NULL)
    @config.logger = custom

    assert_same custom, @config.logger
  end

  # Upstream: `Sidekiq.logger = nil` silences the existing logger (FATAL)
  # rather than dropping it; suites use it to keep test output quiet.
  def test_logger_setter_nil_silences_the_logger
    logger = @config.logger
    @config.logger = nil

    assert_same logger, @config.logger
    assert_equal ::Logger::FATAL, @config.logger.level
  end

  # --- handle_exception --------------------------------------------------

  def test_handle_exception_falls_back_to_logger_when_no_handlers
    io = StringIO.new
    @config.logger = ::Logger.new(io)
    @config.error_handlers.clear
    @config.handle_exception(StandardError.new('boom'), { jid: '1' })

    assert_match(/boom/, io.string)
  end

  def test_handle_exception_default_handler_logs_via_logger
    io = StringIO.new
    @config.logger = ::Logger.new(io)
    @config.handle_exception(StandardError.new('boom'), {})

    assert_match(/boom/, io.string)
  end

  def test_handle_exception_dispatches_to_handlers
    @config.logger = ::Logger.new(IO::NULL)
    seen = []
    @config.error_handlers << ->(ex, ctx, cfg) { seen << [ex.message, ctx, cfg] }
    ex = StandardError.new('hi')

    @config.handle_exception(ex, { jid: 'abc' })

    assert_equal [['hi', { jid: 'abc' }, @config]], seen
  end

  def test_handle_exception_swallows_handler_errors
    io = StringIO.new
    @config.logger = ::Logger.new(io)
    @config.error_handlers << ->(_ex, _ctx, _cfg) { raise 'handler boom' }
    @config.handle_exception(StandardError.new('boom'))

    assert_match(/handler boom/, io.string)
  end

  # --- configure_server / configure_client ------------------------------

  def test_configure_server_yields_when_server_flag_true
    @config[:server] = true
    yielded = nil
    @config.configure_server { |c| yielded = c }

    assert_same @config, yielded
  end

  def test_configure_server_skips_when_not_server
    yielded = false
    @config.configure_server { yielded = true }

    refute yielded
  end

  def test_configure_client_yields_when_not_server
    yielded = nil
    @config.configure_client { |c| yielded = c }

    assert_same @config, yielded
  end

  def test_configure_client_skips_when_server
    @config[:server] = true
    yielded = false
    @config.configure_client { yielded = true }

    refute yielded
  end

  # K27: a serving web process that boots the swarm is server-flagged, but its
  # request-path enqueues are client work.
  def test_configure_client_yields_in_a_server_process_flagged_client_in_server
    @config[:server] = true
    @config[:client_in_server] = true
    yielded = nil
    @config.configure_client { |c| yielded = c }

    assert_same @config, yielded
  end

  def test_skipped_configure_blocks_log_once_per_gate_and_instance
    2.times do
      config = Wurk::Configuration.new
      log = StringIO.new
      config.logger = ::Logger.new(log)

      2.times { assert_nil(config.configure_server { flunk 'skipped server block ran' }) }

      assert_equal 1, log.string.lines.size
      assert_includes log.string, 'DEBUG'
      assert_includes log.string, 'configure_server'
      assert_includes log.string, 'server? is false'
      config[:server] = true
      [nil, false].each do |client_in_server|
        config[:client_in_server] = client_in_server

        assert_nil(config.configure_client { flunk 'skipped client block ran' })
      end

      assert_equal 2, log.string.lines.size
      assert_equal 1, log.string.scan('configure_server').size
      assert_equal 1, log.string.scan('configure_client').size
      assert_includes log.string.lines.last, 'DEBUG'
      assert_includes log.string.lines.last, 'server? is true'
      assert_includes log.string.lines.last, 'client_in_server is false or nil'
    end
  end

  # hiscore, legald on 1.13.0: test runs and `rails runner` are not servers and
  # are meant to skip configure_server, as stock Sidekiq does silently.
  def test_a_non_server_process_with_a_configure_server_block_logs_nothing_at_warn
    config = Wurk::Configuration.new
    log = StringIO.new
    config.logger = ::Logger.new(log, level: ::Logger::WARN)

    config.configure_server { flunk 'skipped server block ran' }

    assert_empty log.string
  end

  def test_blockless_configure_calls_are_silent_and_do_not_consume_warnings
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    [false, true].each do |server|
      @config[:server] = server

      assert_nil @config.configure_server
      assert_nil @config.configure_client
    end

    assert_empty log.string
    @config.configure_client { flunk 'skipped client block ran' }
    @config[:server] = false

    @config.configure_server { flunk 'skipped server block ran' }

    assert_equal 2, log.string.lines.size
    assert_includes log.string, 'configure_server'
    assert_includes log.string, 'configure_client'
  end

  def test_allowed_configure_blocks_are_silent_and_preserve_return_values
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    result = Object.new

    returned = @config.configure_client do |config|
      assert_same @config, config
      result
    end

    assert_same result, returned
    @config[:server] = true
    returned = @config.configure_server do |config|
      assert_same @config, config
      result
    end

    assert_same result, returned
    @config[:client_in_server] = true
    returned = @config.configure_client do |config|
      assert_same @config, config
      result
    end

    assert_same result, returned
    assert_nil(@config.configure_server { nil })
    returned = @config.configure_client { false }

    refute returned
    refute_nil returned
    assert_empty log.string
  end

  def test_allowed_configure_exceptions_propagate_without_consuming_skip_warnings
    [[:configure_server, true, nil],
     [:configure_client, false, nil],
     [:configure_client, true, :enabled]].each do |gate, server, client_in_server|
      config = Wurk::Configuration.new(server: server, client_in_server: client_in_server)
      log = StringIO.new
      config.logger = ::Logger.new(log)
      error = StandardError.new('configure block failed')

      raised = assert_raises(StandardError) do
        config.public_send(gate) do |yielded|
          assert_same config, yielded
          raise error
        end
      end

      assert_same error, raised
      assert_empty log.string
      config[:server] = gate == :configure_client
      config[:client_in_server] = false

      2.times { assert_nil(config.public_send(gate) { flunk 'skipped block ran' }) }

      assert_equal 1, log.string.lines.size
      assert_includes log.string, 'DEBUG'
      assert_includes log.string, "#{gate} block skipped"
    end
  end

  def test_successful_configure_calls_do_not_consume_later_skip_warnings
    %i[configure_server configure_client].each do |gate|
      config = Wurk::Configuration.new(server: gate == :configure_server)
      log = StringIO.new
      config.logger = ::Logger.new(log)

      assert_same config, config.public_send(gate) { |yielded| yielded }
      assert_empty log.string
      config[:server] = !config[:server]

      assert_nil(config.public_send(gate) { flunk 'skipped block ran' })
      assert_equal 1, log.string.lines.size
      assert_includes log.string, 'DEBUG'
      assert_includes log.string, "#{gate} block skipped"
    end
  end

  def test_successful_configure_calls_after_a_skip_are_silent_and_execute_normally
    %i[configure_server configure_client].each do |gate|
      config = Wurk::Configuration.new(server: gate == :configure_client)
      log = StringIO.new
      config.logger = ::Logger.new(log)

      assert_nil(config.public_send(gate) { flunk 'skipped block ran' })
      assert_equal 1, log.string.lines.size
      warning = log.string.dup
      config[:server] = !config[:server]

      assert_same config, config.public_send(gate) { |yielded| yielded }
      assert_nil(config.public_send(gate) { nil })
      returned = config.public_send(gate) { false }

      refute returned
      refute_nil returned
      assert_equal warning, log.string
    end
  end

  def test_configure_client_accepts_truthy_non_boolean_client_in_server_without_warning
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    @config[:server] = true
    @config[:client_in_server] = :enabled
    result = Object.new

    returned = @config.configure_client do |config|
      assert_same @config, config
      result
    end

    assert_same result, returned
    assert_empty log.string
  end

  def test_truthy_non_boolean_server_skips_server_blocks_but_allows_client_blocks
    config = Wurk::Configuration.new(server: :enabled)
    log = StringIO.new
    config.logger = ::Logger.new(log)

    refute_predicate config, :server?
    assert_nil(config.configure_server { flunk 'non-server block ran' })
    assert_equal 1, log.string.lines.size
    assert_includes log.string, 'DEBUG'
    assert_includes log.string, 'configure_server block skipped: server? is false'
    log.truncate(0)
    log.rewind
    result = Object.new
    returned = config.configure_client do |yielded|
      assert_same config, yielded
      result
    end

    assert_same result, returned
    assert_empty log.string
  end

  def test_skipped_configure_blocks_are_not_replayed_after_role_changes
    log = StringIO.new
    @config.logger = ::Logger.new(log)

    @config.configure_server { flunk 'skipped server block replayed' }
    @config[:server] = true

    assert_nil @config.configure_server
    assert_equal(:server, @config.configure_server { :server })
    @config.configure_client { flunk 'skipped client block replayed' }
    @config[:server] = false

    assert_nil @config.configure_client
    assert_equal(:client, @config.configure_client { :client })
    @config.configure_server { flunk 'skipped server block ran after role change' }
    @config[:server] = true

    @config.configure_client { flunk 'skipped client block ran after role change' }

    assert_equal 2, log.string.lines.size
  end

  def test_skipped_configure_blocks_warn_after_options_are_frozen
    [false, true].each do |server|
      config = Wurk::Configuration.new(server: server)
      log = StringIO.new
      config.logger = ::Logger.new(log)
      config.prepare_for_fork!
      gate = server ? :configure_client : :configure_server

      assert_predicate config.instance_variable_get(:@options), :frozen?
      assert_nil config.public_send(gate)
      2.times { assert_nil(config.public_send(gate) { flunk 'skipped frozen block ran' }) }

      assert_equal 1, log.string.lines.size
      assert_includes log.string, 'DEBUG'
      assert_includes log.string, gate.to_s
    end
  end

  # #816 was about a server that never got the app's settings. The standard
  # Sidekiq shape writes both blocks, so a client skip alone is no evidence.
  def test_client_config_only_is_a_server_that_ran_no_server_block
    @config.logger = ::Logger.new(IO::NULL)
    @config.configure_server { nil }
    @config.enter_server_mode

    @config.configure_client { flunk 'client block ran in a server' }

    refute_predicate @config, :client_config_only?

    only_client = Wurk::Configuration.new(server: true)
    only_client.logger = ::Logger.new(IO::NULL)

    only_client.configure_client { flunk 'client block ran in a server' }

    assert_predicate only_client, :client_config_only?
  end

  def test_topology_assigned_tells_a_declared_topology_from_the_default
    @config.logger = ::Logger.new(IO::NULL)
    @config.topology

    refute_predicate @config, :topology_assigned?

    @config.topology = Wurk::Topology.flat(count: 1, queues: %w[default], concurrency: 1)

    assert_predicate @config, :topology_assigned?
  end

  # An adopter's initializer says a `config.periodic` inside `on(:startup)`
  # "registers nothing". Every runner fires :startup before Launcher#boot applies
  # the periodic set, and a registration after that is written as it comes.
  def test_periodic_registered_from_a_startup_hook_reaches_redis
    @config.logger = ::Logger.new(IO::NULL)
    @config.on(:startup) { @config.periodic { |mgr| mgr.register('*/5 * * * *', 'StartupPeriodicJob') } }

    @config[:lifecycle_events][:startup].each(&:call)
    @config.apply_periodic!
    @config.periodic { |mgr| mgr.register('0 * * * *', 'AfterApplyPeriodicJob') }

    assert_equal %w[AfterApplyPeriodicJob StartupPeriodicJob], Wurk::Cron::LoopSet.new.map(&:klass).sort
  end

  # --- freeze! -----------------------------------------------------------

  def test_freeze_locks_options
    @config.freeze!

    assert_raises(FrozenError) { @config[:concurrency] = 99 }
  end

  def test_freeze_is_idempotent
    @config.freeze!
    @config.freeze!

    assert_predicate @config, :frozen?
  end

  def test_freeze_returns_self
    assert_same @config, @config.freeze!
  end

  def test_freeze_closes_the_capsules
    @config.freeze!

    assert_predicate @config.default_capsule, :frozen?
  end

  # --- prepare_for_fork! (pre-fork half of the freeze) -------------------

  def test_prepare_for_fork_freezes_the_options
    @config.prepare_for_fork!

    assert_predicate @config, :frozen?
    assert_raises(FrozenError) { @config[:concurrency] = 99 }
  end

  # A swarm child still has to apply its own slot and open its own pools, so
  # the capsules must survive the parent's half of the freeze untouched.
  def test_prepare_for_fork_leaves_the_capsules_writable
    @config.prepare_for_fork!
    cap = @config.default_capsule

    cap.queues = %w[critical default]
    cap.concurrency = 3
    @config.reset_redis_pools!

    refute_predicate cap, :frozen?
    assert_equal 3, cap.concurrency
    assert_equal %w[critical default], cap.queues
  end

  # The point of doing it in the parent: the chains are allocated once and
  # inherited, and the capsule can then be frozen without the first middleware
  # access hitting a FrozenError building them.
  def test_prepare_for_fork_materializes_the_middleware_chains
    @config.prepare_for_fork!
    cap = @config.default_capsule
    cap.freeze

    assert_kind_of Wurk::Middleware::Chain, cap.client_middleware
    assert_kind_of Wurk::Middleware::Chain, cap.server_middleware
  end

  # Both pools are sized off the slot's concurrency, and one opened here would
  # hand every child an inherited socket.
  def test_prepare_for_fork_builds_no_redis_pools
    @config.prepare_for_fork!
    cap = @config.default_capsule

    assert_nil cap.instance_variable_get(:@pools)[:main]
    assert_nil cap.instance_variable_get(:@pools)[:fetch]
    assert_nil cap.fetcher
  end

  def test_freeze_after_prepare_for_fork_still_closes_the_capsules
    @config.prepare_for_fork!
    @config.freeze!

    assert_predicate @config.default_capsule, :frozen?
    assert_predicate @config.capsules, :frozen?
  end

  def test_prepare_for_fork_is_idempotent
    @config.prepare_for_fork!

    assert_same @config, @config.prepare_for_fork!
  end

  # --- topology (regression #36) -----------------------------------------

  def test_topology_returns_a_topology
    assert_instance_of Wurk::Topology, @config.topology
  end

  def test_topology_defaults_to_one_flat_fork_per_cpu
    @config.queues = %w[critical default]
    @config.concurrency = 7

    slot = @config.topology.slots.first

    assert_equal Wurk::CpuCount.detect.count, @config.topology.total_processes
    assert_equal %w[critical default], slot.queues
    assert_equal 7, slot.concurrency
  end

  def test_topology_count_honors_sidekiq_count
    ENV['SIDEKIQ_COUNT'] = '4'

    assert_equal 4, @config.topology.total_processes
  end

  def test_topology_count_fractional_sidekiq_count_multiplies_cpu
    ENV['SIDEKIQ_COUNT'] = '0.5'

    assert_equal [(0.5 * Wurk::CpuCount.detect.count).round, 1].max, @config.topology.total_processes
  end

  def test_topology_count_wurk_count_takes_precedence_over_sidekiq_count
    ENV['WURK_COUNT'] = '3'
    ENV['SIDEKIQ_COUNT'] = '7'

    assert_equal 3, @config.topology.total_processes
  end

  def test_topology_count_invalid_value_falls_back_to_cpu
    ENV['SIDEKIQ_COUNT'] = 'not-a-number'

    assert_equal Wurk::CpuCount.detect.count, @config.topology.total_processes
  end

  # R9: an operator reading the boot log can tell why the swarm is the size it is.
  def test_default_child_count_logs_the_count_and_its_source
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    ENV['WURK_COUNT'] = '3'

    @config.topology

    assert_includes log.string, 'Wurk swarm size: 3 children (WURK_COUNT=3)'
  end

  def test_default_child_count_logs_the_cpu_source_without_an_env
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    cpus = Wurk::CpuCount.detect

    @config.topology

    assert_match(/Wurk swarm size: #{cpus.count} child(ren)? \(#{Regexp.escape(cpus.source)}\)/, log.string)
  end

  def test_fractional_count_logs_the_multiplier_and_cpu_source
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    ENV['SIDEKIQ_COUNT'] = '0.5'

    @config.topology

    assert_includes log.string, "(SIDEKIQ_COUNT=0.5 x #{Wurk::CpuCount.detect.count} CPUs from "
  end

  def test_default_logger_on_stdout_is_only_the_untouched_default
    config = Wurk::Configuration.new

    assert_predicate config, :default_logger_on_stdout?
    capture_io { refute_predicate config, :default_logger_on_stdout?, '$stdout is another object now' }

    config.logger = Wurk::Logger.new($stdout)

    refute_predicate config, :default_logger_on_stdout?
  end

  # Still boots, on the CPU count: a warning, since a typo here is the
  # difference between 2 processes and one per core.
  def test_unparseable_count_warns_why_it_was_ignored
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    ENV['SIDEKIQ_COUNT'] = 'lots'

    assert_equal Wurk::CpuCount.detect.count, @config.topology.total_processes
    assert_match(/ WARN -- : Wurk swarm size: .*SIDEKIQ_COUNT="lots" is not a number/, log.string)
  end

  def test_topology_count_is_floored_at_one
    ENV['SIDEKIQ_COUNT'] = '0'

    assert_equal 1, @config.topology.total_processes
  end

  def test_explicit_topology_overrides_sidekiq_count
    ENV['SIDEKIQ_COUNT'] = '8'
    @config.topology = Wurk::Topology.flat(count: 2, queues: ['default'], concurrency: 1)

    assert_equal 2, @config.topology.total_processes
  end

  def test_topology_default_preserves_weighted_queue_specs
    @config.queues = %w[high,3 default,2]

    assert_equal %w[high,3 default,2], @config.topology.slots.first.queues
  end

  def test_topology_respects_a_custom_assignment
    custom = Wurk::Topology.flat(count: 3, queues: ['bulk'], concurrency: 2)
    @config.topology = custom

    assert_same custom, @config.topology
  end

  def test_topology_setter_raises_once_frozen
    @config.freeze!

    assert_raises(FrozenError) { @config.topology = Wurk::Topology.new }
  end

  # --- telemetry (Wurk::Telemetry opt-in) --------------------------------

  def test_defaults_telemetry_is_off
    assert_same false, @config[:telemetry]
    refute_predicate @config, :telemetry?
  end

  # Seeded in DEFAULTS rather than written on first use, so the read side keeps
  # answering on a config `freeze!` has already closed.
  def test_telemetry_reads_on_a_frozen_config
    @config.freeze!

    refute_predicate @config, :telemetry?
    assert_same false, @config[:telemetry]
  end

  def test_telemetry_opt_in
    opt_into_telemetry(true)

    assert_predicate @config, :telemetry?
    assert_same true, @config[:telemetry]
  end

  def test_telemetry_opt_out
    opt_into_telemetry(true)
    @config.telemetry = false

    refute_predicate @config, :telemetry?
    assert_same false, @config[:telemetry]
  end

  # Stored as a real Boolean, not the argument: `config[:telemetry]` is on the
  # options Hash third-party gems read.
  def test_telemetry_coerces_to_a_boolean
    opt_into_telemetry('yes')

    assert_same true, @config[:telemetry]
  end

  # Message asserted, not just the class: the frozen options Hash would raise
  # FrozenError on its own, so only the text proves the writer went through
  # guard_frozen! and reports like every other closed setter here.
  def test_telemetry_setter_raises_once_frozen
    @config.freeze!

    err = assert_raises(FrozenError) { @config.telemetry = true }

    assert_equal 'Wurk::Configuration is frozen', err.message
  end

  def test_telemetry_opt_in_loads_the_telemetry_module
    opt_into_telemetry(true)

    assert Wurk.const_defined?(:Telemetry, false), 'config.telemetry = true must require wurk/telemetry'
  end

  # --- global_concurrency (Wurk::QueueSlot) ------------------------------

  # Seeded in DEFAULTS rather than written on first use, so the fetch path can
  # resolve "nothing is capped" at boot off a config `freeze!` has closed.
  def test_defaults_global_concurrency_is_empty
    assert_empty @config[:global_concurrency]
    refute_predicate @config, :global_concurrency?
  end

  def test_global_concurrency_reads_on_a_frozen_config
    @config.freeze!

    refute_predicate @config, :global_concurrency?
    assert_empty @config.global_concurrency
  end

  def test_global_concurrency_normalizes_queue_names_to_strings
    @config.global_concurrency = { critical: 20, 'low' => 2 }

    assert_equal({ 'critical' => 20, 'low' => 2 }, @config.global_concurrency)
    assert_predicate @config, :global_concurrency?
  end

  # The fetch path reads this once at boot, so a cap added by mutating the Hash
  # afterwards would be enforced by nobody. Better to raise than to be ignored.
  def test_global_concurrency_is_frozen_once_assigned
    @config.global_concurrency = { 'critical' => 20 }

    assert_raises(FrozenError) { @config.global_concurrency['other'] = 5 }
  end

  def test_global_concurrency_rejects_a_non_hash
    assert_raises(ArgumentError) { @config.global_concurrency = %w[critical] }
    assert_raises(ArgumentError) { @config.global_concurrency = nil }
  end

  def test_global_concurrency_rejects_a_non_positive_cap
    assert_raises(ArgumentError) { @config.global_concurrency = { 'critical' => 0 } }
    assert_raises(ArgumentError) { @config.global_concurrency = { 'critical' => -1 } }
  end

  def test_global_concurrency_rejects_an_uncountable_cap
    assert_raises(ArgumentError) { @config.global_concurrency = { 'critical' => 'twenty' } }
    assert_raises(ArgumentError) { @config.global_concurrency = { 'critical' => nil } }
  end

  def test_global_concurrency_rejects_an_empty_queue_name
    assert_raises(ArgumentError) { @config.global_concurrency = { '' => 5 } }
  end

  # A rejected assignment must leave the previous caps in force rather than
  # half-applying the new Hash.
  def test_a_rejected_assignment_keeps_the_previous_caps
    @config.global_concurrency = { 'critical' => 20 }

    assert_raises(ArgumentError) { @config.global_concurrency = { 'critical' => 5, 'low' => 0 } }
    assert_equal({ 'critical' => 20 }, @config.global_concurrency)
  end

  # The default Hash is normalized like any other, so it arrives frozen: the
  # fetch path resolves caps at boot, and a Hash a caller could add a queue to
  # here is one nothing would read.
  def test_default_global_concurrency_is_frozen_too
    assert_raises(FrozenError) { @config.global_concurrency['critical'] = 5 }
  end

  # Same door as the setter, so a cap handed to the constructor is validated
  # rather than trusted — including on the Configuration each Capsule builds.
  def test_global_concurrency_passed_to_the_constructor_is_normalized
    config = Wurk::Configuration.new(global_concurrency: { critical: 20 })

    assert_equal({ 'critical' => 20 }, config.global_concurrency)
    assert_raises(FrozenError) { config.global_concurrency['low'] = 1 }
  end

  def test_global_concurrency_passed_to_the_constructor_is_validated
    assert_raises(ArgumentError) { Wurk::Configuration.new(global_concurrency: { 'critical' => 0 }) }
    assert_raises(ArgumentError) { Wurk::Configuration.new(global_concurrency: %w[critical]) }
  end

  def test_global_concurrency_setter_raises_once_frozen
    @config.freeze!

    err = assert_raises(FrozenError) { @config.global_concurrency = { 'critical' => 1 } }

    assert_equal 'Wurk::Configuration is frozen', err.message
  end

  def test_bad_redis_idle_timeout_fails_in_the_parent
    config = Wurk::Configuration.new

    assert_raises(ArgumentError) { config[:redis_idle_timeout] = 'soon' }
    assert_raises(ArgumentError) { config.reap_idle_redis_connections(0) }
    config[:redis_idle_timeout] = 30

    assert_equal 30, config[:redis_idle_timeout]
    assert_raises(ArgumentError) { Wurk::Configuration.new(redis_idle_timeout: 0) }
    assert_raises(ArgumentError) { config.merge!(redis_idle_timeout: -1) }
  end

  def test_swarm_crash_exit_after_defaults_on_and_can_be_disabled
    config = Wurk::Configuration.new

    assert_equal 600, config.swarm_crash_exit_after
    config.swarm_crash_exit_after = nil

    assert_nil config.swarm_crash_exit_after
    config.swarm_crash_exit_after = false

    assert_nil config.swarm_crash_exit_after
    assert_raises(ArgumentError) { config.swarm_crash_exit_after = 0 }
  end

  # "Set config.redis before anything uses Redis" is only actionable when the
  # log says what used it.
  def test_the_late_redis_warning_names_the_line_that_built_the_pool
    out = StringIO.new
    config = Wurk::Configuration.new
    config.logger = ::Logger.new(out)
    config.redis = { url: Wurk::Test.redis_url }
    config.redis { |conn| conn.call('PING') }
    built_at = __LINE__ - 1
    config.redis = { read_timeout: 9 }

    assert_includes out.string, "already built, by #{__FILE__}:#{built_at};"
  ensure
    config&.reset_redis_pools!
  end

  def test_a_rebuilt_pool_is_the_one_the_late_redis_warning_names
    out = StringIO.new
    config = Wurk::Configuration.new
    config.logger = ::Logger.new(out)
    config.redis_pool
    config.reset_redis_pools!
    config.redis = { url: Wurk::Test.redis_url }

    assert_empty out.string, 'no pool is left to keep the old settings'
    config.default_capsule.fetch_redis_pool
    built_at = __LINE__ - 1
    config.redis = { read_timeout: 9 }

    assert_includes out.string, "by #{__FILE__}:#{built_at};"
  ensure
    config&.reset_redis_pools!
  end

  def test_warns_on_a_late_redis_assignment_and_not_on_an_early_one
    out = StringIO.new
    config = Wurk::Configuration.new
    config.logger = ::Logger.new(out)
    config.redis = { url: Wurk::Test.redis_url }

    assert_empty out.string
    config.redis_pool
    config.redis = { read_timeout: 9 }

    assert_match(/after a Redis pool was already built/, out.string)
  ensure
    config&.reset_redis_pools!
  end

  private

  # Opting in warns whenever opentelemetry-api is absent, which it is in this
  # suite. Keep that off the runner's stdout — TelemetryTest asserts the warning
  # itself, in a subprocess where the gem's presence is pinned by a fixture.
  def opt_into_telemetry(value)
    @config.logger = ::Logger.new(IO::NULL)
    @config.telemetry = value
  end

  def build_exception(message)
    raise StandardError, message
  rescue StandardError => e
    # Force a backtrace_marker entry so we can tell full_message (with bt)
    # apart from detailed_message (no bt) without depending on tempfile names.
    e.set_backtrace(['backtrace_marker:1:in `boom\''])
    e
  end
end
