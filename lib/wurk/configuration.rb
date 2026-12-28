# frozen_string_literal: true

require 'logger'
require_relative 'middleware/chain'
require_relative 'capsule'
require_relative 'pool_checkout'
require_relative 'context'
require_relative 'cpu_count'
require_relative 'redis_options'
require_relative 'keys'
require_relative 'error_coalescer'
require_relative 'metrics/process_counters'

module Wurk
  # Owns runtime knobs (concurrency, queues, timeouts, lifecycle events,
  # error/death handlers) and the registry of Capsules. Single source of truth
  # for everything the swarm / managers / processors need to boot.
  #
  # Spec: docs/target/sidekiq-free.md §4 (Sidekiq::Config).
  class Configuration # rubocop:disable Metrics/ClassLength
    # Mirrors Sidekiq::Config::DEFAULTS. Order and keys are part of the
    # drop-in contract — third-party gems read @options via [] / fetch / dig.
    DEFAULTS = {
      labels: Set.new,
      require: '.',
      environment: nil,
      concurrency: 5,
      timeout: 25,
      poll_interval_average: nil,
      average_scheduled_poll_interval: 5,
      on_complex_arguments: :raise,
      max_iteration_runtime: nil,
      error_handlers: [],
      death_handlers: [],
      lifecycle_events: {
        startup: [],
        fork: [],
        quiet: [],
        shutdown: [],
        exit: [],
        heartbeat: [],
        beat: [],
        leader: []
      },
      dead_max_jobs: 10_000,
      dead_timeout_in_seconds: 180 * 24 * 60 * 60,
      reloader: proc { |&b| b.call },
      backtrace_cleaner: ->(bt) { bt },
      logged_job_attributes: %w[bid tags],
      redis_idle_timeout: nil, # seconds; RedisPool closes connections idle this long
      redis_error_handlers: [],
      # Wurk extras, appended after the mirrored keys so the Sidekiq prefix
      # above stays byte-for-byte what a gem reading @options expects.
      #
      # Lifetime of a `status:<jid>` row (Wurk::Status), re-stamped on every
      # write, and the separate lifetime a `complete` row gets once the job
      # succeeded. Retention is off by default — nil means a finished job's
      # row expires on the same clock as a running one. Set it to seconds to
      # keep succeeded jobs around longer than they ran, or to 0 for Sidekiq's
      # own behavior, where a job that succeeds leaves nothing behind.
      status_ttl: Keys::STATUS_TTL,
      status_retention: nil,
      # TTL in seconds of the 10-minute `j|` metrics buckets (Metrics::History);
      # nil keeps MID_TERM, 30 days. See #metrics_retention=.
      metrics_retention: nil,
      # Distributed tracing (Wurk::Telemetry). Seeded here, not written on
      # demand, so the read side answers on a config that `freeze!` has already
      # closed — and so a gem inspecting @options sees the same key set whether
      # or not the host traces. Flipping it is only half the gate; the
      # opentelemetry-api gem has to be present too (Wurk::Telemetry.enabled?).
      telemetry: false,
      # Bearer tokens for the machine-facing HTTP API (Wurk::API), as
      # `token => [scopes]`. Empty means the API does not exist: the engine
      # skips the mount and a directly mounted app answers 404, so a host that
      # never registers a token carries no new HTTP surface at all. Seeded here
      # rather than written on demand so the read side answers on a config that
      # `freeze!` has already closed.
      api_tokens: {},
      # Boundary caps for the HTTP API's produce plane. A body larger than
      # `api_max_body_bytes` is refused before it is parsed; a job whose args
      # serialize larger than `api_max_args_bytes` before it is pushed — the
      # second is the one that bounds what a bulk request lands in Redis, since
      # one request becomes many payloads. `api_idempotency_ttl` is how long an
      # `Idempotency-Key` is remembered: a replay window for a producer
      # retrying a lost response, not an audit log.
      api_max_body_bytes: 1_048_576,
      api_max_args_bytes: 65_536,
      api_idempotency_ttl: 3_600,
      # Allow-list of classes the HTTP API may enqueue. nil (the default) means
      # only an `admin` token may enqueue at all — see #api_enqueue_classes=.
      api_enqueue_classes: nil,
      # Three-state on purpose — see #api_read_only=. nil is "inherit", which
      # only mount mode 1 has anything to inherit from.
      api_read_only: nil,
      # Per-token request ceiling. nil is off: the API adds no Redis work to a
      # request until a host asks for a limit, and no number picked here would
      # be right for both a cron relay and a fan-out producer.
      api_rate_limit: nil,
      api_rate_limit_interval: :minute,
      # Cluster-wide ceiling per queue (Wurk::QueueSlot), as
      # `{ 'critical' => 20 }`. Empty is the whole point of seeding it here:
      # the fetch path reads this once at boot, so an app that caps nothing
      # resolves to "no capped queues" before the first fetch and never asks
      # again.
      global_concurrency: {},
      # See #swarm_crash_exit_after=. Long enough to outlast a slow rollout or a
      # dependency coming back, short enough that a bad release does not sit
      # looking Running for an afternoon.
      swarm_crash_exit_after: 600
    }.freeze

    # :fork fires only inside swarm children, after fork + internal AR/Redis
    # reconnect — apps reopen sockets / non-fork-safe libs there (Ent §7.4).
    LIFECYCLE_EVENTS = %i[startup fork quiet shutdown exit heartbeat beat leader].freeze
    DEFAULT_THREAD_PRIORITY = -1

    # Redis client / pool errors that the pool wrapper already retried before
    # re-raising. Logged one level up (WARN, not INFO) so a transient blip
    # surfaces in ops dashboards without drowning steady-state noise (#101).
    # RedisClient + ConnectionPool are always loaded before this file (capsule
    # → redis_pool requires both), so referencing them here is safe.
    REDIS_ERROR_CLASSES = [RedisClient::Error, ConnectionPool::TimeoutError].freeze

    # Default error handler. Wraps the report in the thread-local
    # Wurk::Context so logger formatters/JSON layouts can pick up jid/bid/tags.
    # `full_message` (with backtrace) in dev/debug, `detailed_message` in prod —
    # mirrors the Sidekiq behavior so log scrapers built for one work for both.
    #
    # Spec: docs/target/sidekiq-free.md §4.3.
    ERROR_HANDLER = lambda do |ex, ctx, cfg = Wurk.configuration|
      safe_ctx = ctx || {}
      safe_ctx = cfg.redacted_context(safe_ctx) if cfg.respond_to?(:redacted_context)
      Wurk::Context.with(safe_ctx) do
        dev = $DEBUG || ENV['WURK_DEBUG'] || cfg.logger.debug?
        msg = begin
          dev ? ex.full_message : ex.detailed_message
        rescue StandardError => e
          "#{ex.class} (its message raised #{e.class})"
        end
        level = REDIS_ERROR_CLASSES.any? { |k| ex.is_a?(k) } ? :warn : :info
        cfg.logger.public_send(level) { msg }
      end
    end

    attr_reader :capsules, :directory, :redis_config, :super_fetch_callback
    attr_accessor :thread_priority

    # Pro parity: callable that builds the statsd / dogstatsd client.
    # Invoked once per process AFTER fork; see Wurk::Metrics::Statsd.client.
    # Assignable as a Proc, lambda, or any object responding to #call:
    #
    #   config.dogstatsd = -> { Datadog::Statsd.new('host', 8125) }
    #
    # Spec: docs/target/sidekiq-pro.md §9.1.
    attr_reader :dogstatsd

    # Assignment drops Statsd's resolved-client memo. That memo caches the
    # "nothing configured" answer too (so the no-client emit path allocates
    # nothing), which means a builder wired up after the first emit would
    # otherwise never be picked up.
    def dogstatsd=(builder)
      @dogstatsd = builder
      Wurk::Metrics::Statsd.reset!
    end

    def initialize(options = {}) # rubocop:disable Metrics/AbcSize
      @options = deep_dup_defaults.merge(options)
      # Through the same door `global_concurrency=` uses, so a cap passed to
      # `Configuration.new` is validated rather than trusted, and the default
      # Hash arrives frozen: the fetch path resolves caps once at boot, so a
      # Hash still mutable here is one a caller can add a queue to and have
      # nothing read it. FrozenError is the honest answer to that.
      validate_constructor_options!
      @options[:error_handlers] << ERROR_HANDLER if @options[:error_handlers].empty?
      @capsules = {}
      @directory = {}
      @client_chain = Middleware::Chain.new(self)
      @server_chain = Middleware::Chain.new(self, on_registration: method(:warn_on_late_server_registration))
      @redis_config = { url: ENV.fetch('REDIS_URL', 'redis://localhost:6379/0') }
      @web_redis_pool = nil
      @logger = nil
      @thread_priority = DEFAULT_THREAD_PRIORITY
      @telemetry_installed = false
      @frozen = false
      @deferred_server_blocks = []
      @fetch_error_coalescer = ErrorCoalescer.new
    end

    # --- Hash-like options access -----------------------------------------

    def [](key) = @options.[](key)

    def []=(key, val)
      guard_frozen!
      RedisPool.validate_idle_timeout(val) if key == :redis_idle_timeout
      val = parse_metrics_retention(val) if key == :metrics_retention && !val.nil?
      @options[key] = val
    end

    def fetch(*, &) = @options.fetch(*, &)
    def key?(key) = @options.key?(key)
    alias has_key? key?
    def merge!(other)
      guard_frozen!
      RedisPool.validate_idle_timeout(other[:redis_idle_timeout]) if other.key?(:redis_idle_timeout)
      parse_metrics_retention(other[:metrics_retention]) unless other[:metrics_retention].nil?
      @options.merge!(other)
    end

    def dig(*keys) = @options.dig(*keys)
    def to_json(*) = Wurk.dump_json(@options)

    # --- Default capsule shortcuts ---------------------------------------

    # @return [Integer] threads per worker process for the default capsule
    #   (default 5). The *process* count is separate — set via `WURK_COUNT`
    #   (defaults to the CPU count). With a single capsule, total in-flight
    #   jobs = `WURK_COUNT × concurrency`; with multiple capsules see
    #   {#total_concurrency} for the cluster aggregate.
    def concurrency = default_capsule.concurrency

    # @param val [Integer] threads per worker process
    def concurrency=(val)
      default_capsule.concurrency = Integer(val)
    end

    def queues = default_capsule.queues

    def queues=(val)
      default_capsule.queues = val
    end

    def total_concurrency
      @capsules.each_value.sum(&:concurrency)
    end

    def default_capsule(&)
      capsule('default', &)
    end

    def capsule(name)
      name = name.to_s
      cap = @capsules[name] ||= Capsule.new(name, self)
      yield cap if block_given?
      cap
    end

    # --- Middleware -------------------------------------------------------

    def client_middleware
      yield @client_chain if block_given?
      @client_chain
    end

    def server_middleware
      yield @server_chain if block_given?
      @server_chain
    end

    # --- Redis ------------------------------------------------------------

    # Validated here, in the process running the initializer, rather than later
    # in whichever process first builds a pool. The swarm's children are the ones
    # that construct pools, so a bad key used to kill every child on boot while
    # the parent stayed up and healthy — Running pod, passing probe, zero jobs
    # processed (#283).
    def redis=(hash)
      guard_frozen!
      RedisOptions.validate!(hash)
      warn_on_late_redis_assignment
      @redis_config = @redis_config.merge(hash.transform_keys(&:to_sym))
    end

    # Sidekiq's setter for `:redis_idle_timeout`; read when a pool is built, so
    # call it in the initializer.
    def reap_idle_redis_connections(timeout = 60)
      self[:redis_idle_timeout] = timeout
    end

    def redis_pool
      default_capsule.redis_pool
    end

    # Parsed INFO, without the pool's own counters RedisPool#info merges in.
    def redis_info
      redis_pool.info.except('size', 'available')
    end

    # Disconnect and drop every capsule's cached pools (main + fetch) plus the
    # web pool. Used by Wurk::Swarm so the parent never leaks sockets into forks
    # and each child can build fresh ones.
    def reset_redis_pools!
      @capsules.each_value(&:reset_redis_pools!)
      @web_redis_pool&.disconnect!
      @web_redis_pool = nil
    end

    # Non-terminal counterpart, for a fork in a parent whose threads are live.
    def reload_redis_pools!
      @capsules.each_value(&:reload_redis_pools!)
      @web_redis_pool&.reload!
    end

    def new_redis_pool(size, name = 'custom', **)
      build_redis_pool(size: size, name: name, **)
    end

    def redis(idempotent: false, &)
      PoolCheckout.trusted(redis_pool, idempotent, &)
    end

    # --- Web dashboard Redis pool ----------------------------------------

    # Default connection count for the dedicated web pool (#web_redis_pool).
    WEB_POOL_DEFAULT_SIZE = 5

    # Deliberately short checkout wait for the web pool: a saturated dashboard
    # should fail fast rather than tie up a web-server thread queuing for a slot.
    WEB_POOL_TIMEOUT = 1.0

    # Connections in the dedicated web pool. `config.web_pool_size = N` overrides
    # the default; independent of `config.redis[:size]`, which sizes the worker
    # capsules — the two pools are deliberately disjoint (#101).
    def web_pool_size
      @options[:web_pool_size] || WEB_POOL_DEFAULT_SIZE
    end

    def web_pool_size=(size)
      guard_frozen!
      @options[:web_pool_size] = Integer(size)
    end

    # Dedicated Redis pool for the dashboard / JSON API / SSE, disjoint from
    # every worker capsule's pool. Dashboard load — an API burst, a long-lived
    # SSE stream — can no longer drain the connections a co-located (embedded)
    # worker needs to fetch and heartbeat, and vice versa: the #101 `0/N`
    # pool-exhaustion incident. Lazy, so a headless worker that never serves the
    # dashboard builds nothing; web entry points route `Wurk.redis` here through
    # Wurk::Web::PoolScope. The Configuration instance is never frozen (only its
    # @options/@capsules are), so this `||=` is safe to fire post-boot.
    def web_redis_pool
      @web_redis_pool ||= build_redis_pool(size: web_pool_size, name: 'web', pool_timeout: WEB_POOL_TIMEOUT)
    end

    # --- Service locator (extension registry) ----------------------------

    def register(name, instance)
      guard_frozen!
      @directory[name] = instance
    end

    # Memoizes on a miss, and the first miss can land long after boot (an
    # extension resolved on its first tick), which is why `freeze!` leaves
    # `@directory` writable: frozen, that lookup raised FrozenError instead of
    # building the default. `register` — the host-facing half — still refuses
    # writes past the freeze, so the closed surface is unchanged.
    def lookup(name, default_class = nil)
      @directory[name] ||= default_class&.new
    end

    # --- Handlers ---------------------------------------------------------

    def error_handlers
      @options[:error_handlers]
    end

    def death_handlers
      @options[:death_handlers]
    end

    # Telemetry hook fired by RedisPool on every transient-error retry and
    # final give-up. The block receives one Hash: { error:, attempt:, retried:,
    # pool: }. Opt-in — pools stay silent until a handler is registered.
    def on_redis_error(&block)
      raise ArgumentError, 'block required for on_redis_error' unless block

      @options[:redis_error_handlers] << block
    end

    def redis_error_handlers
      @options[:redis_error_handlers]
    end

    def average_scheduled_poll_interval=(interval)
      @options[:average_scheduled_poll_interval] = interval
    end

    # Reliable-fetch empty-poll backoff: the BLMOVE block timeout (seconds)
    # used when every served queue is empty. Pro super_fetch §3.3's
    # `fetch_poll_interval` knob. Unset (nil) → the fetcher's default
    # (Wurk::Fetcher::Reliable::TIMEOUT, 2s). Also readable as
    # `config[:fetch_poll_interval]`.
    def fetch_poll_interval=(seconds)
      @options[:fetch_poll_interval] = seconds
    end

    def fetch_poll_interval
      @options[:fetch_poll_interval]
    end

    # Display-side argument redaction (Wurk::Redact): a callable taking a deep
    # copy of the job Hash and returning the args to show in logs, the
    # dashboard and the fallback error log. nil (default) shows args as-is.
    def redact_args=(hook)
      raise ArgumentError, 'redact_args must be nil or respond to #call' unless hook.nil? || hook.respond_to?(:call)

      @options[:redact_args] = hook
    end

    def redact_args
      @options[:redact_args]
    end

    # Seconds a swarm child may go without a heartbeat before the parent
    # replaces it (Swarm::Liveness). false or 0 turns the check off. The floor
    # sits above the heartbeat's own cadence so a child that is merely busy is
    # never read as hung.
    SWARM_HEARTBEAT_TIMEOUT_FLOOR = 20

    def swarm_heartbeat_timeout=(seconds)
      unless seconds == false || seconds == 0 || # rubocop:disable Style/NumericPredicate
             ((seconds.is_a?(Integer) || seconds.is_a?(Float)) && seconds >= SWARM_HEARTBEAT_TIMEOUT_FLOOR)
        raise ArgumentError,
              "swarm_heartbeat_timeout must be false, 0, or a number >= #{SWARM_HEARTBEAT_TIMEOUT_FLOOR} " \
              "(got #{seconds.inspect})"
      end

      @options[:swarm_heartbeat_timeout] = seconds
    end

    def swarm_heartbeat_timeout
      @options[:swarm_heartbeat_timeout]
    end

    # Seconds every swarm slot may spend crash-looping before the standalone
    # runner reports it and exits non-zero. nil or false keeps respawning forever.
    def swarm_crash_exit_after=(seconds)
      unless seconds.nil? || seconds == false || (seconds.is_a?(Numeric) && seconds.positive?)
        raise ArgumentError, "swarm_crash_exit_after must be nil, false, or a positive number (got #{seconds.inspect})"
      end

      @options[:swarm_crash_exit_after] = seconds || nil
    end

    def swarm_crash_exit_after
      @options[:swarm_crash_exit_after]
    end

    # --- Reliability (Sidekiq Pro drop-in toggles) -----------------------

    # Sidekiq Pro's opt-in toggle for reliable fetch. Already the default in
    # Wurk — the fetcher is always the reliable BLMOVE fetcher with orphan
    # reclamation — so the toggle is a no-op beyond capturing the recovery
    # callback. It exists so a Pro initializer drops in unchanged instead of
    # raising NoMethodError.
    #
    # NOTE: `reliable_scheduler!` below is NOT a no-op: it swaps in the atomic
    # promoter, much faster but skipping client middleware on promotion.
    #
    # The optional block is Pro's recovery callback: `|jobstr, pill|`, fired
    # once per orphan recovery (`pill` nil) and once on a poison kill (`pill`
    # responds to .jid/.klass/.count/.queue). The reaper drives it via
    # Wurk::Middleware::PoisonPill.recovered!. Spec: docs/target/sidekiq-pro.md §3.1.
    def super_fetch!(*, &block)
      @super_fetch_callback = block if block
      nil
    end

    # Pro reliable scheduler (§4): promote due jobs from retry/schedule onto
    # their target queue in a single atomic Lua (ZRANGEBYSCORE+ZREM+LPUSH),
    # much faster than the default poller but skipping client middleware on
    # promotion. Swaps the pluggable `scheduled_enq` for the atomic promoter;
    # idempotent.
    def reliable_scheduler!(*)
      self[:scheduled_enq] = Wurk::Scheduled::ReliableEnq
      nil
    end

    # --- Periodic (Cron) registration ------------------------------------

    # Yields a Wurk::Cron::Manager so the host app can register periodic
    # jobs at boot. Manager state is shared per-process so multiple
    # `config.periodic` blocks accumulate (matches Sidekiq Ent §2.1). This is
    # the native replacement for the `sidekiq-cron` gem. Nothing reaches
    # Redis until the server boots (#apply_periodic!).
    #
    # @example Register cron jobs at boot
    #   Wurk.configure_server do |config|
    #     config.periodic do |mgr|
    #       mgr.register("*/5 * * * *", ReportJob)
    #       mgr.register("0 0 * * *", NightlyJob, tz: "UTC")
    #     end
    #   end
    # @yieldparam mgr [Wurk::Cron::Manager] call `mgr.register(cron, JobClass, **opts)`
    # @return [Wurk::Cron::Manager]
    #
    # Spec: docs/target/sidekiq-ent.md §2.
    def periodic
      @periodic_manager ||= Wurk::Cron::Manager.new(self, deferred: true)
      yield @periodic_manager if block_given?
      @periodic_manager
    end

    # The periodic manager if `config.periodic` was ever called, else nil:
    # unlike #periodic, never creates one (Swarm::Prefork reads it).
    attr_reader :periodic_manager

    # Writes the `config.periodic` registrations to Redis. Launcher#boot calls
    # it, so the loops are registered by a booting server, against the Redis
    # settings the app ended up with.
    def apply_periodic!
      @periodic_manager&.apply!
      nil
    end

    # --- Historical metrics snapshotter (Ent §5) -------------------------

    HISTORY_DEFAULT_INTERVAL = 30

    # Enables the Ent Historical Metrics snapshotter: every `seconds` the
    # cluster leader emits a statsd-shaped snapshot to the configured
    # `dogstatsd` client. With no block the default §5.2 gauge set is
    # published; a block receives the dogstatsd client `s` and collects
    # custom metrics instead. The Launcher starts the snapshotter only when
    # this has been called.
    #
    # Spec: docs/target/sidekiq-ent.md §5.1.
    def retain_history(seconds = HISTORY_DEFAULT_INTERVAL, &block)
      guard_frozen!
      interval = Float(seconds)
      raise ArgumentError, 'retain_history interval must be > 0' unless interval.positive?

      @options[:history_interval] = interval
      @options[:history_collector] = block
      nil
    end

    def history_enabled? = @options.key?(:history_interval)
    def history_interval = @options.fetch(:history_interval, HISTORY_DEFAULT_INTERVAL)
    def history_collector = @options[:history_collector]

    # --- Distributed tracing (OpenTelemetry) ------------------------------

    # @return [Boolean] whether the host asked for tracing. Half the gate;
    #   {Wurk::Telemetry.enabled?} is the whole one.
    def telemetry? = @options[:telemetry] == true

    # Opt into Wurk::Telemetry — a producer span carrying W3C trace context on
    # the job hash at enqueue, a linked consumer span on execute:
    #
    #   Wurk.configure_server { |config| config.telemetry = true }
    #
    # Loading `wurk/telemetry` is deferred to this call, which is the only
    # reason `require "wurk"` can leave `opentelemetry-api` untouched in an app
    # that doesn't trace.
    #
    # Warns when the host opted in but the gem is missing: tracing then stays
    # off, and a silent no-op is indistinguishable from a broken exporter.
    def telemetry=(enabled)
      guard_frozen!
      @options[:telemetry] = enabled ? true : false
      # Turning tracing back off still has to unregister, but must not *load*
      # the module to do it — that require is the whole cost this flag gates,
      # and a config that never opted in has nothing registered to undo. Tracked
      # per instance rather than off `defined?(Wurk::Telemetry)`: whether some
      # *other* config loaded the module says nothing about this one's chain.
      return if !@options[:telemetry] && !@telemetry_installed

      require_relative 'telemetry'
      @telemetry_installed = true
      Wurk::Telemetry.install!(self)
      return if !@options[:telemetry] || Wurk::Telemetry.available?

      logger.warn { 'config.telemetry = true but opentelemetry-api is not installed; tracing stays off' }
    end

    # --- Machine-facing HTTP API (Wurk::API) ------------------------------

    # Registers a bearer token for the HTTP API and the scopes it grants —
    # any of `:enqueue`, `:read`, `:admin` (which grants the other two):
    #
    #   # config/initializers/wurk.rb
    #   Wurk.configuration.api_token ENV.fetch('WURK_API_TOKEN'), scopes: %i[enqueue read]
    #
    # Registered unconditionally, not inside `configure_server`/`configure_client`
    # — the process that serves the API has to be the one holding the credential,
    # and neither block runs in every such process. A Puma-cluster web process
    # never enters server mode (Wurk::RailsBoot refuses to fork a swarm from
    # one), so a token registered in `configure_server` would be absent from the
    # exact process serving the engine-nested mount.
    #
    # Registering the first token is what brings the API into existence; with
    # none the app is never mounted. Re-registering a token replaces its
    # scopes. Loading `wurk/api/auth` is deferred to this call so a host that
    # serves no HTTP API never pays for openssl/digest in every swarm child.
    def api_token(token, scopes:)
      guard_frozen!
      require_relative 'api/auth'
      value, granted = Wurk::API::Auth.credential!(token, scopes)
      @options[:api_tokens][value] = granted
      nil
    end

    # @return [Hash{String => Array<Symbol>}] registered tokens and their scopes
    def api_tokens = @options[:api_tokens]

    # @return [Boolean] whether the HTTP API exists at all. The engine's mount
    #   is conditional on this.
    def api_enabled? = !@options[:api_tokens].empty?

    # @return [Integer] largest request body the produce plane will read.
    def api_max_body_bytes = @options[:api_max_body_bytes]

    def api_max_body_bytes=(bytes)
      @options[:api_max_body_bytes] = api_limit!(:api_max_body_bytes, bytes)
    end

    # @return [Integer] largest `args` any single job may serialize to.
    def api_max_args_bytes = @options[:api_max_args_bytes]

    def api_max_args_bytes=(bytes)
      @options[:api_max_args_bytes] = api_limit!(:api_max_args_bytes, bytes)
    end

    # @return [Integer] seconds an `Idempotency-Key` stays replayable.
    def api_idempotency_ttl = @options[:api_idempotency_ttl]

    def api_idempotency_ttl=(seconds)
      @options[:api_idempotency_ttl] = api_limit!(:api_idempotency_ttl, seconds)
    end

    # @return [Array<String>, :any, nil] classes the HTTP API may enqueue.
    def api_enqueue_classes = @options[:api_enqueue_classes]

    # The allow-list `JobUtil::TRANSIENT_ATTRIBUTES` deliberately is not — that
    # is a strip-list, right for a producer already running your code:
    #
    #   config.api_enqueue_classes = %w[Billing::Charge ReportJob]
    #
    # Unset, only an `admin` token may enqueue at all. `class` is a code
    # selector — a producer token that can name any constant in the host is
    # choosing which of its jobs to run — so an `enqueue`-scoped credential has
    # to be told exactly what it is for. Once a list exists it binds every
    # token, `admin` included: a host that writes one means it.
    #
    # `:any` turns the check off, which is what an enqueue-scoped relay that
    # legitimately pushes arbitrary classes needs — the alternative is handing
    # it `admin` and the destructive routes that come with it.
    def api_enqueue_classes=(classes)
      guard_frozen!
      require_relative 'api/validation'
      @options[:api_enqueue_classes] = Wurk::API::Validation.enqueueable_classes!(classes)
    end

    # @return [Boolean, nil] true/false when the host said so, nil to inherit.
    def api_read_only = @options[:api_read_only]

    # Freezes the API's writes — enqueue included, not only the destructive
    # `admin` routes. Same rule as the dashboard's `Wurk::Web.config.read_only`
    # and deliberately the same sentence: a read-only deployment answers reads.
    # Carving enqueue out would mean a viewer-only deploy could still be made
    # to run arbitrary work, and would leave an operator holding two different
    # definitions of the same word.
    #
    # Three states, because the two planes are not always one deployment:
    #
    #   nil (default)  inherit. Mounted inside the engine, the API is part of
    #                  the dashboard's deployment and `WURK_WEB_READ_ONLY=1`
    #                  freezes both. Mounted on its own path or run standalone
    #                  there is nothing to inherit from and this means off.
    #   true           frozen wherever it is mounted. `WURK_API_READ_ONLY=1`
    #                  sets it, which is the only door mode 3 has.
    #   false          live even inside a read-only dashboard — the host that
    #                  wants a viewer-only UI and a working producer on the
    #                  same mount, said out loud.
    def api_read_only=(value)
      guard_frozen!
      @options[:api_read_only] = value.nil? ? nil : truthy_setting?(value)
    end

    # @return [Boolean] the resolved verdict for a mount with nothing to
    #   inherit; App layers mode 1's inherited flag over it.
    def api_read_only?
      value = @options[:api_read_only]
      value.nil? ? truthy_setting?(ENV['WURK_API_READ_ONLY'].to_s) : value
    end

    # @return [Integer, nil] requests one token may make per interval.
    def api_rate_limit = @options[:api_rate_limit]

    # Requests per `api_rate_limit_interval`, per token, across the fleet —
    # enforced by a `Wurk::Limiter` sliding window rather than a second
    # limiter, so an API ceiling shows up on the Limiters page beside every
    # other one and resets on the same Redis clock. nil turns it off.
    def api_rate_limit=(count)
      guard_frozen!
      @options[:api_rate_limit] = count.nil? ? nil : api_limit!(:api_rate_limit, count)
    end

    # @return [Symbol, Integer] the window the limit is counted over.
    def api_rate_limit_interval = @options[:api_rate_limit_interval]

    # `:second :minute :hour :day` or a raw Integer of seconds — whatever
    # `Limiter.window` accepts, validated here so a typo raises in the
    # initializer that wrote it rather than on the first throttled request.
    def api_rate_limit_interval=(interval)
      guard_frozen!
      Wurk::Limiter.interval_seconds(interval, allow_integer: true)
      @options[:api_rate_limit_interval] = interval
    end

    # --- Global per-queue concurrency (Wurk::QueueSlot) -------------------

    # @return [Hash{String => Integer}] queue name → cluster-wide ceiling.
    #   Always frozen — the default included, normalized in #initialize; see
    #   #global_concurrency=.
    def global_concurrency = @options[:global_concurrency]

    # Caps how many jobs from a queue may run at once across the whole
    # cluster, whatever the worker count:
    #
    #   Wurk.configure_server { |config| config.global_concurrency = { critical: 20 } }
    #
    # Not the same thing as `concurrency`, which is threads in one process, nor
    # as a {Wurk::Limiter}, which is keyed per lock and gates inside the job
    # (by which point the job is already claimed off the queue). This is a
    # ceiling on the queue itself, enforced where the work is picked up.
    #
    # Names are normalized to Strings and the result is frozen, because the
    # fetch path resolves it once at boot: a cap added by mutating this Hash
    # afterwards would be read by nothing, so it raises rather than doing
    # nothing. Assign a new Hash to change one.
    def global_concurrency=(caps)
      guard_frozen!
      @options[:global_concurrency] = normalize_global_concurrency(caps)
    end

    # @return [Boolean] whether any queue is capped. The one question the
    #   fetcher asks at boot to decide whether it has a gate to run at all.
    def global_concurrency? = !@options[:global_concurrency].empty?

    # --- Web dashboard ----------------------------------------------------

    # Web UI configuration: the authorization hook and read-only mode. Returns
    # the process-wide `Wurk::Web.config` singleton so `config.web.read_only =
    # true` and the engine middleware share one source of truth. The web layer
    # is an autoload (Wurk::LazyLoader), so standalone boot stays lean until this
    # is called.
    #
    # Spec: docs/target/sidekiq-ent.md §9.2.
    def web
      Wurk::Web.config
    end

    # --- K8s liveness/readiness probes -----------------------------------

    # Opt-in thin HTTP listener inside the worker process for k8s probes.
    # When called, the Launcher will start a TCP server on `port` bound to
    # `bind` exposing `GET /live` (200 while not stopping) and `GET /ready`
    # (200 only when Redis is reachable AND heartbeat fired within
    # `ready_window` seconds).
    #
    # Off by default. Put this in Rails `config/initializers/wurk.rb` loaded
    # by the worker boot, or in the Ruby boot file loaded via `-r` by `wurk`,
    # `wurkswarm`, or `sidekiqswarm`:
    #
    #   Wurk.configure_server do |config|
    #     config.health_check(port: 7433)
    #   end
    #
    # `configure_server` executes its block only when the current process is
    # already in server mode. Configuration is process-local: configuring a
    # separate web/client process cannot enable the worker's probes.
    #
    # For explicit embedding, configure the embedded worker directly before
    # calling `run`; `configure_embed` does not enter server mode:
    #
    #   embedded = Wurk.configure_embed do |config|
    #     config.health_check(port: 7433)
    #   end
    #   embedded.run
    #
    # Spec: docs/target/sidekiq-ent.md §7.1.2.
    #
    # `metrics:` serves the Prometheus scrape on the same listener (on by
    # default). `min_ready:` — children with a fresh heartbeat required for
    # /ready inside a swarm; nil means half the swarm, rounded up.
    def health_check(port:, bind: '0.0.0.0', ready_window: 30, metrics: true, min_ready: nil)
      guard_frozen!
      p = Integer(port)
      rw = Integer(ready_window)
      raise ArgumentError, 'port must be between 0 and 65535' unless (0..65_535).cover?(p)
      raise ArgumentError, 'ready_window must be > 0' unless rw.positive?

      b = bind.to_s
      raise ArgumentError, 'bind must be a non-empty string' if b.empty?

      @options[:health_check_options] = { port: p, bind: b, ready_window: rw,
                                          metrics: health_check_metrics(metrics),
                                          min_ready: health_check_min_ready(min_ready) }
    end

    # --- Lifecycle hooks --------------------------------------------------

    def on(event, &block)
      raise ArgumentError, "block required for on(#{event.inspect})" unless block
      unless LIFECYCLE_EVENTS.include?(event)
        raise ArgumentError, "invalid event #{event.inspect}, must be one of #{LIFECYCLE_EVENTS.inspect}"
      end

      @options[:lifecycle_events][event] << block
    end

    # --- Logger -----------------------------------------------------------

    def logger
      @logger ||= default_logger
    end

    # nil silences the current logger instead of replacing it, as upstream does.
    def logger=(logger)
      if logger.nil?
        self.logger.level = ::Logger::FATAL
      else
        @logger = logger
      end
    end

    # Whether log lines go through the logger made here, onto today's $stdout:
    # false once a host assigned its own, or redirected $stdout to another object.
    def default_logger_on_stdout?
      logger.equal?(@default_logger) && @default_log_io.equal?($stdout)
    end

    def handle_exception(ex, ctx = {})
      ctx = redact_jobstr(ctx)
      if error_handlers.empty?
        logger.error("#{redacted_context(ctx)} #{ex.class}: #{ex.message}")
      else
        error_handlers.each do |handler|
          handler.call(ex, ctx, self)
        rescue StandardError => e
          logger.error("error_handler raised: #{e.class}: #{e.message}")
        end
      end
    end

    # What the fetch loop reports through. It sleeps 1s and retries on every
    # thread of every worker, so an outage would otherwise call each handler once
    # per thread per second. The count lands in the metric, the handlers see the
    # first of each exception class and one per window after that.
    def report_fetch_error(exception)
      Metrics::ProcessCounters.increment(:fetch_errors)
      suppressed = @fetch_error_coalescer.admit(exception.class)
      return unless suppressed

      context = { context: 'Error fetching job' }
      context[:suppressed] = suppressed if suppressed.positive?
      handle_exception(exception, context)
    end

    # The error context with the job's args passed through the `redact_args`
    # hook, for the two reporters that print or tag the whole context: the
    # fallback log line and the default ERROR_HANDLER (whose Wurk::Context a
    # JSON log formatter emits). Host-registered error handlers still receive
    # the real `job` — they are the host's own code (`jobstr` is another matter:
    # see #redact_jobstr).
    def redacted_context(ctx)
      hook = @options[:redact_args]
      job = ctx.is_a?(Hash) ? ctx[:job] : nil
      return ctx unless hook && job.is_a?(Hash) && job.key?('args')

      require_relative 'redact'
      ctx.merge(job: job.merge('args' => Wurk::Redact.args(job, hook)))
    end

    # The raw payload a job that failed to parse or dispatch is reported with. Unlike
    # `job`, this reaches host handlers scrubbed too: it is a string nobody expects
    # to carry the args, so handlers forward it to log aggregators and trackers as
    # is. What it cannot be parsed from cannot be scrubbed, so that is withheld.
    def redact_jobstr(ctx)
      hook = @options[:redact_args]
      raw = ctx.is_a?(Hash) ? ctx[:jobstr] : nil
      return ctx unless hook && raw

      require_relative 'redact'
      ctx.merge(jobstr: Wurk::Redact.jobstr(raw, hook))
    end
    private :redact_jobstr

    # --- Configure blocks (Sidekiq.configure_server / _client) -----------

    # The gate is evaluated per call: an allowed block yields the configuration
    # and returns the block's value. A skip reports itself once per gate per instance —
    # the flags below decide only whether the skip is reported again, and
    # they live outside @options so a frozen configuration can still warn.
    #
    # A skipped block is kept for #enter_server_mode. Gems call this at load
    # time, and under the railtie that is Bundler.require, before the
    # `wurk.server_mode` initializer: dropping it left sidekiq-cron, sentry-sidekiq
    # and the like silently absent from a process that does run workers.
    #
    # So the skip is DEBUG, as in stock Sidekiq, which skips it silently: every
    # worker entry point enters server mode and runs the kept blocks, and a
    # process that never does (a test run, `rails runner`, a web process) is
    # meant to skip them. A WARN here was noise in each of those.
    def configure_server(&block)
      return unless block
      return run_server_block(block) if server?

      @deferred_server_blocks << block
      return if @configure_server_skip_warned

      @configure_server_skip_warned = true
      logger.debug { 'configure_server block skipped: server? is false' }
      nil
    end

    def enter_server_mode
      self[:server] = true
      run_server_block(@deferred_server_blocks.shift) until @deferred_server_blocks.empty?
    end

    # A web process that also boots the swarm (Wurk::RailsBoot) is flagged
    # server, yet every enqueue it makes from a request is client work, so
    # `client_in_server` lets its configure_client blocks run too.
    #
    # In a server, skipping the client block is the Sidekiq contract and the
    # usual case: an app configures both roles. So the skip itself is DEBUG,
    # and BootChecks warns at boot only for the case worth one, a server
    # process in which no configure_server block ran at all (#816).
    def configure_client
      return unless block_given?
      return yield self if !server? || @options[:client_in_server]

      return if @configure_client_skip_warned

      @configure_client_skip_warned = true
      logger.debug { 'configure_client block skipped: server? is true and client_in_server is false or nil' }
      nil
    end

    # True once a configure_client block was skipped and no configure_server
    # block ran: the server got none of the settings the app made for a role.
    def client_config_only?
      @configure_client_skip_warned == true && !@configure_server_ran
    end

    def server?
      @options[:server] == true
    end

    # Worker topology for the swarm. When the host hasn't declared one (the
    # railtie path), default to a single flat fork running the default
    # capsule's queues + concurrency. Assign a custom Wurk::Topology (via
    # `topology=`) for specialized slots.
    def topology
      @topology ||= default_topology
    end

    def topology=(value)
      guard_frozen!
      @topology_assigned = true
      @topology = value
    end

    # Whether the app declared a topology, as opposed to the default one
    # #topology builds. Only a swarm reads it.
    def topology_assigned? = @topology_assigned == true

    # Memory-based child recycling (Sidekiq Ent §7.5): the swarm parent TERMs
    # (and respawns) any child whose RSS exceeds this many MB. Set in code or
    # via SIDEKIQ_MAXMEM_MB (WURK_MAXMEM_MB is the native alias); an explicit
    # value wins over the env. nil/0 disables recycling (the default).
    def memory_limit_mb
      @memory_limit_mb || env_memory_limit_mb
    end

    def memory_limit_mb=(value)
      guard_frozen!
      @memory_limit_mb = value.nil? ? nil : Integer(value)
    end

    # Threshold in KB, the unit the swarm reads child memory in. nil when
    # recycling is disabled.
    def memory_limit_kb
      mb = memory_limit_mb
      mb&.positive? ? mb * 1024 : nil
    end

    # What `memory_limit_mb` is compared against. `:rss` (the default, and
    # Enterprise's) counts pages still shared copy-on-write with the parent, so
    # every child carries the whole preloaded app; `:pss` splits shared pages
    # across their sharers and `:uss` counts only the child's own. Wurk-only;
    # WURK_MAXMEM_METRIC sets it, an explicit value wins.
    MEMORY_LIMIT_METRICS = %i[rss pss uss].freeze

    # Upstream's own TTL for the 10-minute buckets; `hours:` windows read up to
    # 72 hours of them, so nothing shorter is accepted.
    METRICS_RETENTION_FLOOR = 3 * 24 * 60 * 60

    # How long the 10-minute `j|` metrics buckets live. A TTL only: the keys,
    # fields and scores stay Sidekiq's. Each live job class costs 3 fields per
    # bucket, one bucket per 10 minutes, so retention scales those keys
    # linearly (docs/metrics.md, "Redis footprint and retention"). nil restores
    # the 30-day default.
    def metrics_retention=(seconds)
      guard_frozen!
      @options[:metrics_retention] = seconds.nil? ? nil : parse_metrics_retention(seconds)
    end

    def parse_metrics_retention(seconds)
      value = seconds.respond_to?(:to_i) ? seconds.to_i : 0
      return value if value >= METRICS_RETENTION_FLOOR

      raise ArgumentError, "metrics_retention must be >= #{METRICS_RETENTION_FLOOR}s (3 days), got #{seconds.inspect}"
    end
    private :parse_metrics_retention

    def memory_limit_metric
      @memory_limit_metric || env_memory_limit_metric || :rss
    end

    def memory_limit_metric=(value)
      guard_frozen!
      @memory_limit_metric = value.nil? ? nil : parse_memory_limit_metric(value)
    end

    # The pre-fork half of `freeze!`, and the only half a forking parent can
    # run: capsules stay writable until each child has applied its slot
    # (ChildBoot#apply_slot_to_config) and opened its own Redis pools. What is
    # left is slot-independent — the options Hash and every capsule's middleware
    # chains — so the swarm parent settles it once and every child inherits the
    # result copy-on-write instead of allocating and dirtying its own copy.
    # Freezing the options here also makes a post-fork option write raise in the
    # child that wrote it, rather than silently diverging from its siblings.
    #
    # `@directory` is deliberately left out — see #lookup.
    def prepare_for_fork!
      # The capsule every swarm child configures (ChildBoot reaches for it by
      # name), and the one a client-only config builds on its first enqueue.
      # Materialized here so its chains are shared rather than rebuilt N times
      # — and so `freeze!` can't close `@capsules` around a name that is only
      # ever resolved later, which turned that first resolution into a
      # FrozenError on the frozen Hash.
      default_capsule
      @capsules.each_value(&:prepare_shared!)
      @options.freeze
      @frozen = true
      self
    end

    # Guarded on the capsule table, not `@frozen`: a swarm child reaches this
    # with `prepare_for_fork!` already run in its parent, so `@frozen` is true
    # while the capsules it has just configured are still open.
    def freeze!
      return self if @capsules.frozen?

      prepare_for_fork!
      @capsules.each_value(&:freeze)
      @capsules.freeze
      warn_on_missing_server_middleware
      warn_on_small_db_pool
      self
    end

    # A swarm child inherits the parent's prepare_for_fork! freeze, but its copy
    # is its own, and Launcher#run freezes it again. In between it is what a
    # non-swarm process is: open to `:fork` / `:startup` hooks and to gems that
    # prepend Launcher#initialize and write an option, as sidekiq-cron does.
    def reopen_in_forked_child
      @options = @options.dup
      @frozen = false
      self
    end

    def frozen?
      @frozen
    end

    def inspect
      "#<#{self.class} capsules=#{@capsules.keys} concurrency=#{total_concurrency}>"
    end

    private

    def run_server_block(block)
      @configure_server_ran = true
      block.call(self)
    end

    # Pools read the hash once, when built, so the later assignment silently does
    # nothing to this process's connections until something rebuilds them.
    def warn_on_late_redis_assignment
      built = @capsules.each_value.find(&:redis_pools_built?)
      return unless built

      builder = built.redis_pool_builder
      logger.warn do
        "config.redis= called after a Redis pool was already built#{", by #{builder}" if builder}; existing " \
          'connections keep the old settings until the pools are rebuilt (a swarm child rebuilds them, a single ' \
          'process does not). Set config.redis before anything uses Redis.'
      end
    end

    def warn_on_late_server_registration(klass)
      affected = @capsules.each_value.filter_map do |capsule|
        capsule.name if capsule.prepared? && capsule.server_middleware_missing?(klass)
      end
      return if affected.empty?

      logger.warn do
        "Global server middleware #{klass} registered after preparation for capsules: #{affected.join(', ')}; " \
          'existing worker snapshots remain unchanged. Register middleware before worker boot, then restart workers. ' \
          'This diagnostic only inspects capsules in this process.'
      end
    end

    # Registrations run against the singleton when wurk is loaded, not when a
    # host constructs a Configuration. Resolve classes here to avoid making
    # configuration.rb depend on middleware load order or mutable global chains.
    def warn_on_missing_server_middleware
      built_ins = %w[
        Middleware::InterruptHandler Middleware::Expiry Middleware::Timeout
        Middleware::Status Middleware::I18n::Server Batch::ServerMiddleware
        Limiter::ServerMiddleware Metrics::Statsd Metrics::History
      ].filter_map { |name| loaded_middleware_class(name) }
      return if @server_chain.entries.any? { |entry| built_ins.include?(entry.klass) }

      logger.warn do
        'Wurk configuration has no built-in server middleware; batch callbacks, limiter handling, ' \
          'job expiry, timeouts, status tracking, locale propagation, interrupt handling and metrics ' \
          'may be unavailable. Fresh Configuration.new instances do not inherit load-time registrations. ' \
          'Use Wurk.default_configuration or explicitly install the middleware your jobs need. ' \
          'Custom-only chains are allowed; this warning does not change the chain.'
      end
    end

    def loaded_middleware_class(name)
      name.split('::').reduce(Wurk) do |namespace, part|
        break unless namespace.const_defined?(part, false)

        namespace.const_get(part, false)
      end
    end

    def validate_constructor_options!
      @options[:global_concurrency] = normalize_global_concurrency(@options[:global_concurrency])
      RedisPool.validate_idle_timeout(@options[:redis_idle_timeout])
      parse_metrics_retention(@options[:metrics_retention]) unless @options[:metrics_retention].nil?
    end

    # One flat fork running the default capsule's queues + concurrency. The
    # railtie boots this when a Rails host mounts the engine without declaring
    # a topology. queue_specs (not queues) so weights survive the round-trip.
    def default_topology
      cap = default_capsule
      Wurk::Topology.flat(count: default_child_count, queues: cap.queue_specs, concurrency: cap.concurrency)
    end

    # Number of swarm children when the host hasn't declared a topology
    # (Sidekiq Ent §7.2). Defaults to the usable CPU count — the cgroup quota
    # when one is tighter than the host's cores (Wurk::CpuCount). A whole number
    # is an absolute count; a fractional value is a CPU multiplier (e.g. `0.5`
    # → half the usable CPUs, rounded), supported since Sidekiq 8.0.2.
    # WURK_COUNT is the native name, SIDEKIQ_COUNT the drop-in alias.
    # Unparseable input falls back to the CPU count; the result is floored at 1
    # so the swarm always forks. Logged once, with where the number came from:
    # a pod that forks the wrong number of children is otherwise only visible
    # as throttling or memory pressure.
    def default_child_count
      count, source, invalid = child_count_and_source
      logger.public_send(invalid ? :warn : :info) do
        "Wurk swarm size: #{count} #{count == 1 ? 'child' : 'children'} (#{source})"
      end
      count
    end

    # The count, where it came from, and whether the variable that should have
    # set it was unusable.
    def child_count_and_source
      name = ENV['WURK_COUNT'] ? 'WURK_COUNT' : 'SIDEKIQ_COUNT'
      raw = ENV.fetch(name, nil)
      cpus = Wurk::CpuCount.detect
      return [cpus.count, cpus.source, false] if raw.nil? || raw.strip.empty?

      env_child_count(name, raw, cpus)
    end

    def env_child_count(name, raw, cpus)
      value = Float(raw)
      return [[value.to_i, 1].max, "#{name}=#{raw}", false] if (value % 1).zero?

      [[(value * cpus.count).round, 1].max, "#{name}=#{raw} x #{cpus.count} CPUs from #{cpus.source}", false]
    rescue ArgumentError, TypeError
      [cpus.count, "#{cpus.source}; #{name}=#{raw.inspect} is not a number", true]
    end

    def health_check_metrics(value)
      raise ArgumentError, "metrics must be true or false (got #{value.inspect})" unless [true, false].include?(value)

      value
    end

    def health_check_min_ready(value)
      return nil if value.nil?
      unless value.is_a?(Integer) && value.positive?
        raise ArgumentError, "min_ready must be nil or an Integer >= 1 (got #{value.inspect})"
      end

      value
    end

    # Runs where every worker process settles its capsules — a swarm child
    # after its slot is applied, `wurk`, embedded — so the concurrency compared
    # is the one that process will actually run. Every job thread that touches
    # the database checks out its own connection; a pool smaller than the
    # thread count turns into ActiveRecord::ConnectionTimeoutError under load,
    # long after boot. A warning rather than a raise: a job set that never
    # touches the database is a legitimate reason to run a small pool.
    def warn_on_small_db_pool(record_class = (::ActiveRecord::Base if defined?(::ActiveRecord::Base)))
      return unless record_class

      size = record_class.connection_pool.size
      threads = total_concurrency
      return if size >= threads

      logger.error do
        "ActiveRecord connection pool size (#{size}) is smaller than this process's job concurrency " \
          "(#{threads}); jobs that use the database will wait for connections and may raise " \
          'ActiveRecord::ConnectionTimeoutError. Raise `pool:` in config/database.yml to at least ' \
          "#{threads} (plus any other threads that use the database)."
      end
    rescue StandardError
      # No database configured, or an adapter that cannot report its pool:
      # nothing to compare.
      nil
    end

    # SIDEKIQ_MAXMEM_MB is the drop-in name; WURK_MAXMEM_MB the native alias.
    # Unparseable / empty input disables recycling rather than raising at boot.
    def env_memory_limit_mb
      raw = ENV['WURK_MAXMEM_MB'] || ENV.fetch('SIDEKIQ_MAXMEM_MB', nil)
      return nil if raw.nil? || raw.strip.empty?

      Integer(raw)
    rescue ArgumentError, TypeError
      nil
    end

    def env_memory_limit_metric
      raw = ENV.fetch('WURK_MAXMEM_METRIC', nil)
      return nil if raw.nil? || raw.strip.empty?

      parse_memory_limit_metric(raw.strip.downcase)
    end

    def parse_memory_limit_metric(value)
      metric = value.to_s.to_sym
      return metric if MEMORY_LIMIT_METRICS.include?(metric)

      raise ArgumentError,
            "memory_limit_metric must be one of #{MEMORY_LIMIT_METRICS.join(', ')} (got #{value.inspect})"
    end

    def guard_frozen!
      raise FrozenError, 'Wurk::Configuration is frozen' if @frozen
    end

    # `config.api_read_only = ENV['SOMETHING']` is the shape a host reaches for,
    # and `!!'false'` is true. Borrow the dashboard's list of strings that mean
    # off rather than growing a second one that could disagree with it about the
    # same env var.
    def truthy_setting?(value)
      return !!value unless value.is_a?(String)

      !Wurk::Web::Config::FALSEY_STRINGS.include?(value.strip.downcase)
    end

    # Boundary caps are refused where they are written, not where they are
    # read: a cap that silently coerced to 0 is a cap that isn't one, and the
    # request path is the wrong place to discover that.
    def api_limit!(name, value)
      guard_frozen!
      size = Integer(value, exception: false)
      raise ArgumentError, "#{name} must be a positive Integer" unless size&.positive?

      size
    end

    # A cap is a promise about how much of a queue may run; a typo in one is a
    # queue that silently runs unbounded (name) or never runs (count), and
    # neither shows up until production is either overloaded or stalled. Both
    # are refused in the initializer that wrote them.
    def normalize_global_concurrency(caps)
      raise ArgumentError, "global_concurrency must be a Hash, got #{caps.class}" unless caps.is_a?(Hash)

      caps.each_with_object({}) do |(queue, cap), resolved|
        name = queue.to_s
        raise ArgumentError, 'global_concurrency queue names cannot be empty' if name.empty?

        limit = Integer(cap, exception: false)
        raise ArgumentError, "global_concurrency[#{name.inspect}] must be a positive Integer" unless limit&.positive?

        resolved[name] = limit
      end.freeze
    end

    def deep_dup_defaults
      DEFAULTS.each_with_object({}) do |(k, v), h|
        h[k] = case v
               when Hash then v.transform_values { |inner| inner.respond_to?(:dup) ? inner.dup : inner }
               when Array, Set then v.dup
               else v
               end
      end
    end

    def default_logger
      logger = Wurk::Logger.new(@default_log_io = $stdout)
      logger.level = ::Logger::INFO
      @default_logger = logger
    end

    # `size` and the pool label are structural (the caller owns them); every
    # other key the host set via `config.redis = {...}` — url, the split
    # timeouts, reconnect_attempts, driver, a Sentinel `name:` … — flows through
    # to RedisPool (see RedisOptions.pool_kwargs). `overrides` win over the
    # host config (the web pool pins its own pool_timeout this way). Every pool
    # built here is wired to the redis-error telemetry dispatcher.
    def build_redis_pool(size:, name:, **overrides)
      RedisPool.new(size: size, name: name, on_error: method(:dispatch_redis_error),
                    redis_idle_timeout: @options[:redis_idle_timeout],
                    **RedisOptions.pool_kwargs(@redis_config), **overrides)
    end

    # Fan a RedisPool retry/give-up event out to the registered handlers. A
    # raising handler is logged and skipped so one bad hook can't break the
    # pool's retry path (mirrors #handle_exception).
    def dispatch_redis_error(info)
      redis_error_handlers.each do |handler|
        handler.call(info)
      rescue StandardError => e
        logger.error("redis_error_handler raised: #{e.class}: #{e.message}")
      end
    end
  end
end
