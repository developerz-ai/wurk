# frozen_string_literal: true

require_relative '../test_helper'

class CapsuleTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    @config = Wurk::Configuration.new
    @capsule = Wurk::Capsule.new('default', @config)
  end

  def teardown
    @capsule.instance_variable_get(:@pools)[:main]&.disconnect!
    @capsule.instance_variable_get(:@pools)[:fetch]&.disconnect!
  rescue ConnectionPool::PoolShuttingDownError
    # already torn down
  ensure
    super
  end

  # --- middleware binding (#69) ------------------------------------------

  # The capsule must bind its chains via copy_for(self), not a bare dup, so
  # middleware resolve config.redis_pool/redis/logger instead of hitting nil.
  ProbeMiddleware = Class.new do
    include Wurk::Middleware::ServerMiddleware

    def call(*) = yield
  end

  def test_server_middleware_instances_are_bound_to_the_capsule
    @config.server_middleware.add(ProbeMiddleware)

    instance = @capsule.server_middleware.retrieve.find { |m| m.is_a?(ProbeMiddleware) }

    refute_nil instance.config, 'server middleware config must not be nil'
    assert_same @capsule, instance.config
  end

  def test_client_middleware_instances_are_bound_to_the_capsule
    @config.client_middleware.add(ProbeMiddleware)

    instance = @capsule.client_middleware.retrieve.find { |m| m.is_a?(ProbeMiddleware) }

    assert_same @capsule, instance.config
  end

  # --- server_middleware_missing? ----------------------------------------

  # The snapshot a capsule runs is the copy `server_middleware` memoized. A
  # middleware registered on the Configuration after that copy was taken can
  # never reach the capsule — which is what Wurk::Encryption.enable refuses
  # on.
  def test_server_middleware_missing_is_false_before_the_chain_is_snapshotted
    refute @capsule.server_middleware_missing?(ProbeMiddleware)
    assert_nil @capsule.instance_variable_get(:@server_chain),
               'the predicate must not materialize the chain'
  end

  def test_server_middleware_missing_is_true_for_a_snapshot_without_the_class
    @capsule.server_middleware

    assert @capsule.server_middleware_missing?(ProbeMiddleware)
  end

  def test_server_middleware_missing_is_false_for_a_snapshot_carrying_the_class
    @config.server_middleware.add(ProbeMiddleware)
    @capsule.server_middleware

    refute @capsule.server_middleware_missing?(ProbeMiddleware)
  end

  # --- preparation: the chain a worker runs ------------------------------

  def test_a_capsule_is_not_prepared_until_it_is_prepared_to_run_jobs
    refute_predicate @capsule, :prepared?

    @capsule.prepare_shared!

    assert_predicate @capsule, :prepared?
  end

  # A copy taken before the Configuration's chain grew a middleware would
  # silently drop it, so a capsule that is about to run jobs takes what the
  # Configuration gained since.
  def test_prepare_shared_adds_what_the_configuration_gained
    @capsule.server_middleware
    @config.server_middleware.add(ProbeMiddleware)

    @capsule.prepare_shared!

    assert @capsule.server_middleware.exists?(ProbeMiddleware)
  end

  def test_prepare_shared_preserves_capsule_local_removals
    @config.server_middleware.add(ProbeMiddleware)
    @capsule.server_middleware { |chain| chain.remove(ProbeMiddleware) }
    late_middleware = Class.new(ProbeMiddleware)
    @config.server_middleware.add(late_middleware)

    2.times { @capsule.prepare_shared! }

    refute @capsule.server_middleware.exists?(ProbeMiddleware)
    assert @config.server_middleware.exists?(ProbeMiddleware)
    instance = @capsule.server_middleware.retrieve.find { |m| m.is_a?(late_middleware) }

    assert_same @capsule, instance.config

    @capsule.server_middleware { |chain| chain.remove(late_middleware) }
    @capsule.prepare_shared!

    refute @capsule.server_middleware.exists?(late_middleware)
  end

  def test_prepare_shared_preserves_a_locally_cleared_chain
    @config.server_middleware.add(ProbeMiddleware)
    @capsule.server_middleware(&:clear)

    2.times { @capsule.prepare_shared! }

    assert_empty @capsule.server_middleware.entries
  end

  # What the host added to the capsule's own chain stays: the copy is the
  # Configuration's chain plus the host's additions, never the other way
  # round.
  def test_prepare_shared_keeps_what_the_host_added_to_the_chain
    @capsule.server_middleware { |chain| chain.add(ProbeMiddleware) }

    @capsule.prepare_shared!

    assert @capsule.server_middleware.exists?(ProbeMiddleware)
  end

  # ...and keeps the copy it already holds when they agree: the entries are
  # allocated once in the swarm parent and inherited copy-on-write by every
  # child.
  def test_prepare_shared_keeps_the_chain_it_already_holds
    @capsule.server_middleware
    before = @capsule.server_middleware

    @capsule.prepare_shared!

    assert_same before, @capsule.server_middleware
  end

  # A frozen capsule keeps the chain it holds — its chain is final by then,
  # and a second boot must not write to a frozen object.
  def test_prepare_shared_keeps_the_chain_of_a_frozen_capsule
    @capsule.prepare_shared!
    @capsule.freeze
    @config.server_middleware.add(ProbeMiddleware)

    @capsule.prepare_shared!

    refute @capsule.server_middleware.exists?(ProbeMiddleware),
           'a frozen capsule keeps the chain it holds'
  end

  # --- defaults ----------------------------------------------------------

  def test_default_name_is_string
    assert_equal 'default', @capsule.name
  end

  def test_default_concurrency_inherits_from_config
    assert_equal @config[:concurrency], @capsule.concurrency
  end

  def test_default_queues
    assert_equal ['default'], @capsule.queues
  end

  # Manager/Processor/Fetcher pass their capsule to Component as `config`, and
  # safe_thread reads the priority off it.
  def test_thread_priority_delegates_to_config
    assert_equal @config.thread_priority, @capsule.thread_priority

    @config.thread_priority = 0

    assert_equal 0, @capsule.thread_priority
  end

  # Sidekiq::Capsule delegates the hash-style option readers and writers to
  # its config (capsule.rb:30); a fetcher or gem handed a capsule uses them.
  def test_hash_style_readers_delegate_to_config
    @config[:probe] = { nested: 7 }

    assert_equal({ nested: 7 }, @capsule[:probe])
    assert_equal 7, @capsule.dig(:probe, :nested)
    assert_equal({ nested: 7 }, @capsule.fetch(:probe))
    assert_equal :fallback, @capsule.fetch(:absent, :fallback)
    assert_equal(:block, @capsule.fetch(:absent) { |key| key == :absent && :block })
    assert @capsule.key?(:probe)
    assert @capsule.has_key?(:probe) # rubocop:disable Style/PreferredHashMethods
    refute @capsule.key?(:absent)
  end

  def test_hash_style_writers_delegate_to_config
    @capsule[:probe] = 1
    @capsule.merge!(other: 2)

    assert_equal 1, @config[:probe]
    assert_equal 2, @config[:other]
  end

  # --- prepare! / fetcher defaulting (regression #35) -------------------

  def test_prepare_defaults_fetcher_to_reliable
    assert_nil @capsule.fetcher

    @capsule.prepare!

    assert_instance_of Wurk::Fetcher::Reliable, @capsule.fetcher
  end

  def test_prepare_preserves_an_explicit_fetcher
    custom = Wurk::Fetcher::Reliable.new(@capsule)
    @capsule.fetcher = custom

    @capsule.prepare!

    assert_same custom, @capsule.fetcher
  end

  # --- fetch_class / fetch_setup pluggability (#107) --------------------

  # A capsule whose config sets config[:fetch_class] uses it instead of the
  # default reliable fetcher. Spec: sidekiq-free.md §5 (config[:fetch_class]
  # || Sidekiq::BasicFetch).
  StubFetcher = Class.new do
    attr_reader :capsule

    def initialize(capsule)
      @capsule = capsule
    end
  end

  def test_prepare_honors_config_fetch_class
    @config[:fetch_class] = StubFetcher

    @capsule.prepare!

    assert_instance_of StubFetcher, @capsule.fetcher
    assert_same @capsule, @capsule.fetcher.capsule
  end

  def test_prepare_falls_back_to_reliable_without_fetch_class
    assert_nil @config[:fetch_class]

    @capsule.prepare!

    assert_instance_of Wurk::Fetcher::Reliable, @capsule.fetcher
  end

  # config[:fetch_setup] is handed the freshly built fetcher so it can
  # configure it (spec §4.1 fetch_setup callable).
  def test_prepare_invokes_fetch_setup_with_the_built_fetcher
    seen = nil
    @config[:fetch_class] = StubFetcher
    @config[:fetch_setup] = ->(fetcher) { seen = fetcher }

    @capsule.prepare!

    assert_same @capsule.fetcher, seen
  end

  def test_prepare_ignores_non_callable_fetch_setup
    @config[:fetch_setup] = 'not callable'

    @capsule.prepare! # must not raise

    assert_instance_of Wurk::Fetcher::Reliable, @capsule.fetcher
  end

  def test_prepare_materializes_lazy_pools
    @capsule.prepare!

    refute_nil @capsule.instance_variable_get(:@pools)[:main]
    refute_nil @capsule.instance_variable_get(:@pools)[:fetch]
  end

  # --- watchdog (per-job bounds) -----------------------------------------

  # One per capsule, so one per Manager. Materialized here rather than in the
  # constructor so a client-only process allocates none — and holding no thread
  # until a job is actually bounded is the zero-cost claim.
  def test_prepare_materializes_a_thread_free_watchdog
    assert_nil @capsule.watchdog

    @capsule.prepare!

    assert_instance_of Wurk::Watchdog, @capsule.watchdog
    refute_predicate @capsule.watchdog, :running?
  end

  def test_prepare_keeps_the_same_watchdog_across_calls
    @capsule.prepare!
    first = @capsule.watchdog

    @capsule.prepare!

    assert_same first, @capsule.watchdog
  end

  # --- prepare_shared! (the half a swarm parent runs pre-fork) ----------

  def test_prepare_shared_materializes_the_middleware_chains
    @capsule.prepare_shared!
    @capsule.freeze

    assert_kind_of Wurk::Middleware::Chain, @capsule.client_middleware
    assert_kind_of Wurk::Middleware::Chain, @capsule.server_middleware
  end

  # Slot-dependent and socket-owning state stays behind: pools are sized off
  # the slot's concurrency, and build_fetcher fires the host's per-child
  # config[:fetch_setup] hook.
  def test_prepare_shared_leaves_the_pools_and_fetcher_alone
    @config[:fetch_setup] = ->(_fetcher) { raise 'fetch_setup must not fire before the fork' }

    @capsule.prepare_shared!

    assert_nil @capsule.fetcher
    assert_nil @capsule.instance_variable_get(:@pools)[:main]
    assert_nil @capsule.instance_variable_get(:@pools)[:fetch]
  end

  def test_prepare_completes_what_prepare_shared_left
    @capsule.prepare_shared!

    @capsule.prepare!

    assert_instance_of Wurk::Fetcher::Reliable, @capsule.fetcher
    refute_nil @capsule.instance_variable_get(:@pools)[:main]
    refute_nil @capsule.instance_variable_get(:@pools)[:fetch]
  end

  def test_prepare_shared_returns_self
    assert_same @capsule, @capsule.prepare_shared!
  end

  def test_queue_specs_round_trips_weighted_queues
    @capsule.queues = %w[high,3 default,2]

    assert_equal %w[high,3 default,2], @capsule.queue_specs
  end

  def test_queue_specs_omits_weight_for_strict_queues
    @capsule.queues = %w[high default]

    assert_equal %w[high default], @capsule.queue_specs
  end

  def test_default_mode_is_strict
    assert_equal :strict, @capsule.mode
  end

  def test_default_weights
    assert_equal({ 'default' => 0 }, @capsule.weights)
  end

  def test_to_h_emits_concurrency_mode_weights
    h = @capsule.to_h

    assert_equal @capsule.concurrency, h[:concurrency]
    assert_equal @capsule.mode, h[:mode]
    assert_equal @capsule.weights, h[:weights]
  end

  # --- queues= parsing ---------------------------------------------------

  def test_queues_setter_strict_mode_for_plain_names
    @capsule.queues = %w[high default low]

    assert_equal :strict, @capsule.mode
    assert_equal %w[high default low], @capsule.queues
    assert_equal({ 'high' => 0, 'default' => 0, 'low' => 0 }, @capsule.weights)
  end

  def test_queues_setter_weighted_mode
    @capsule.queues = %w[high,3 default,2 low,1]

    assert_equal :weighted, @capsule.mode
    assert_equal({ 'high' => 3, 'default' => 2, 'low' => 1 }, @capsule.weights)
    assert_equal %w[high high high default default low], @capsule.queues
  end

  def test_queues_setter_random_mode_when_all_weights_equal_one
    @capsule.queues = %w[a,1 b,1 c,1]

    assert_equal :random, @capsule.mode
    assert_equal({ 'a' => 1, 'b' => 1, 'c' => 1 }, @capsule.weights)
    assert_equal %w[a b c], @capsule.queues
  end

  def test_queues_setter_rejects_empty_array
    assert_raises(ArgumentError) { @capsule.queues = [] }
  end

  def test_queues_setter_accepts_single_string
    @capsule.queues = ['high']

    assert_equal :strict, @capsule.mode
    assert_equal ['high'], @capsule.queues
  end

  def test_queues_setter_raises_on_non_integer_weight
    assert_raises(ArgumentError) { @capsule.queues = ['high,foo'] }
  end

  # #241: Sidekiq's weighted-queue YAML (`:queues: - [high, 3]`) parses to nested
  # arrays, which used to crash `parse_queue_entry` with `Integer(): " 3]"`.
  def test_queues_setter_accepts_nested_array_weight_pairs
    @capsule.queues = [['high', 3], ['default', 2], ['low', 1]]

    assert_equal :weighted, @capsule.mode
    assert_equal({ 'high' => 3, 'default' => 2, 'low' => 1 }, @capsule.weights)
    assert_equal %w[high high high default default low], @capsule.queues
  end

  # A bare array entry (no weight) is a plain/strict queue, same as a plain string.
  def test_queues_setter_accepts_nested_array_without_weight
    @capsule.queues = [['high'], ['low']]

    assert_equal :strict, @capsule.mode
    assert_equal({ 'high' => 0, 'low' => 0 }, @capsule.weights)
  end

  # An unweighted queue in a weighted list is still fetched, as if weighted 1.
  def test_queues_setter_keeps_an_unweighted_queue_in_a_weighted_list
    @capsule.queues = [['high', 2], 'plain', ['low', 1], 'also-plain']

    assert_equal :weighted, @capsule.mode
    assert_equal %w[high high plain low also-plain], @capsule.queues
    assert_equal({ 'high' => 2, 'plain' => 0, 'low' => 1, 'also-plain' => 0 }, @capsule.weights)
    assert_equal %w[high,2 plain low,1 also-plain], @capsule.queue_specs
  end

  # Mixed string + array entries (as a hand-written YAML might combine them).
  def test_queues_setter_accepts_mixed_string_and_array_entries
    @capsule.queues = ['high,3', ['default', 2], 'low,1']

    assert_equal({ 'high' => 3, 'default' => 2, 'low' => 1 }, @capsule.weights)
  end

  def test_queues_setter_raises_on_non_integer_array_weight
    assert_raises(ArgumentError) { @capsule.queues = [%w[high foo]] }
  end

  # A nested array with a stray third element is a config mistake, not a
  # [name, weight] pair — reject it instead of silently truncating to entry[0..1].
  def test_queues_setter_raises_on_oversized_array_entry
    assert_raises(ArgumentError) { @capsule.queues = [['high', 2, 'x']] }
  end

  def test_queues_setter_raises_on_blank_queue_name
    assert_raises(ArgumentError) { @capsule.queues = [''] }
    assert_raises(ArgumentError) { @capsule.queues = ['  '] }
    assert_raises(ArgumentError) { @capsule.queues = [',2'] }
  end

  def test_queues_setter_raises_on_negative_explicit_weight
    assert_raises(ArgumentError) { @capsule.queues = ['high,-1'] }
    assert_raises(ArgumentError) { @capsule.queues = [['high', -1]] }
  end

  # 0 is what an unweighted queue is recorded as, so writing it means the same.
  def test_queues_setter_treats_an_explicit_zero_weight_as_no_weight
    @capsule.queues = [['a', 0], ['b', 0]]

    assert_equal :strict, @capsule.mode
    assert_equal %w[a b], @capsule.queues

    @capsule.queues = ['a,0', 'b,2']

    assert_equal :weighted, @capsule.mode
    assert_equal %w[a b b], @capsule.queues
  end

  # A `persist` after the capsule's chain was copied has to stay outermost.
  def test_a_late_prepend_keeps_its_position_when_the_capsule_chain_refreshes
    earlier = Class.new { def call(*) = yield }
    late = Class.new { def call(*) = yield }
    appended = Class.new { def call(*) = yield }
    config = Wurk::Configuration.new
    config.server_middleware.add(earlier)
    capsule = config.default_capsule
    copy = capsule.server_middleware
    config.logger = ::Logger.new(IO::NULL)

    config.server_middleware.prepend(late)
    config.server_middleware.add(appended)
    capsule.prepare_shared!

    positions = copy.entries.map(&:klass).select { |klass| [earlier, late, appended].include?(klass) }

    assert_equal [late, earlier, appended], positions
  end

  # --- concurrency setter ------------------------------------------------

  def test_concurrency_is_writable
    @capsule.concurrency = 25

    assert_equal 25, @capsule.concurrency
  end

  # --- middleware --------------------------------------------------------

  def test_client_middleware_returns_chain
    assert_kind_of Wurk::Middleware::Chain, @capsule.client_middleware
  end

  def test_client_middleware_yields_chain
    yielded = nil
    @capsule.client_middleware { |chain| yielded = chain }

    assert_same @capsule.client_middleware, yielded
  end

  def test_server_middleware_yields_chain
    yielded = nil
    @capsule.server_middleware { |chain| yielded = chain }

    assert_same @capsule.server_middleware, yielded
  end

  # --- redis pools -------------------------------------------------------

  # Main pool = concurrency + POOL_HEADROOM once past the MIN_POOL_SIZE floor.
  # Blocking fetch draws from the separate fetch pool, so this pool only serves
  # the background loops + job-code checkouts.
  def test_redis_pool_size_is_concurrency_plus_headroom
    @capsule.concurrency = 7

    assert_equal 7 + Wurk::Capsule::POOL_HEADROOM, @capsule.redis_pool.size
  end

  def test_redis_pool_size_is_floored_at_minimum
    @capsule.concurrency = 1

    assert_equal Wurk::Capsule::MIN_POOL_SIZE, @capsule.redis_pool.size
  end

  # config.redis = { size: N } pins the main pool at N, overriding the formula.
  def test_redis_pool_size_honors_config_size_override
    @config.redis = { size: 42 }
    cap = Wurk::Capsule.new('override', @config)

    assert_equal 42, cap.redis_pool.size
  ensure
    cap&.redis_pool&.disconnect!
  end

  def test_redis_pool_is_memoized
    assert_same @capsule.redis_pool, @capsule.redis_pool
  end

  def test_fetch_redis_pool_size_matches_concurrency
    @capsule.concurrency = 4

    assert_equal 4, @capsule.fetch_redis_pool.size
  end

  def test_redis_pool_and_fetch_pool_are_distinct
    refute_same @capsule.redis_pool, @capsule.fetch_redis_pool
  end

  def test_redis_pool_url_from_config
    @config.redis = { url: 'redis://127.0.0.1:6379/0' }
    cap = Wurk::Capsule.new('x', @config)

    assert_equal 'redis://127.0.0.1:6379/0', cap.redis_pool.url
  ensure
    cap&.redis_pool&.disconnect!
  end

  def test_reset_redis_pools_drops_cached_pools
    pool = @capsule.redis_pool
    fetch = @capsule.fetch_redis_pool

    @capsule.reset_redis_pools!

    refute_same pool, @capsule.redis_pool, 'main pool should be rebuilt after reset'
    refute_same fetch, @capsule.fetch_redis_pool, 'fetch pool should be rebuilt after reset'
  end

  def test_reset_redis_pools_is_safe_when_pools_were_never_built
    cap = Wurk::Capsule.new('untouched', @config)

    cap.reset_redis_pools! # must not raise
  end

  # Every capsule is frozen from Launcher#run onward, and #stop releases pools
  # after that. With the pools in ivars the reset disconnected the pool and then
  # raised FrozenError on the memo, so `redis_pool` answered with a shut-down
  # pool for the rest of the process's life — freezing a capsule means "no more
  # configuration", not "these sockets are yours forever".
  def test_reset_redis_pools_works_on_a_frozen_capsule
    @capsule.prepare!
    before = @capsule.redis_pool
    @capsule.freeze

    @capsule.reset_redis_pools!

    refute_same before, @capsule.redis_pool, 'a frozen capsule must still rebuild its pool'
    assert_equal('PONG', @capsule.redis { |c| c.call('PING') })
  end

  # --- fetcher slot ------------------------------------------------------

  def test_fetcher_is_settable
    fake = Object.new
    @capsule.fetcher = fake

    assert_same fake, @capsule.fetcher
  end

  def test_fetcher_defaults_to_nil
    assert_nil @capsule.fetcher
  end

  # --- lookup / logger delegation ---------------------------------------

  def test_lookup_delegates_to_config
    obj = Object.new
    @config.register(:thing, obj)

    assert_same obj, @capsule.lookup(:thing)
  end

  # The only `lib/` caller of Configuration#lookup, and it passes no default
  # class — `@directory[name] ||= nil` still *writes* on a miss, so a frozen
  # directory turned the first post-boot resolution into a FrozenError.
  def test_lookup_miss_survives_a_frozen_config
    @config.freeze!

    assert_nil @capsule.lookup(:never_registered)
  end

  def test_handle_exception_reaches_the_configs_error_handlers
    seen = []
    @config.error_handlers.replace([->(error, context, _config) { seen << [error.message, context] }])

    @capsule.handle_exception(RuntimeError.new('boom'), { context: 'here' })
    @capsule.handle_exception(RuntimeError.new('bare'))

    assert_equal [['boom', { context: 'here' }], ['bare', {}]], seen
  end

  def test_logger_delegates_to_config
    custom = ::Logger.new(IO::NULL)
    @config.logger = custom

    assert_same custom, @capsule.logger
  end
end
