# frozen_string_literal: true

require 'rbconfig'
require_relative 'redis_pool'
require_relative 'pool_checkout'
require_relative 'middleware/chain'
require_relative 'fetcher/reliable'
require_relative 'watchdog'

module Wurk
  # One processing unit: a set of threads + queues sharing a fetcher and a
  # Redis pool. Configurations can hold many capsules; each maps to its own
  # Manager and Processors.
  #
  # Spec: docs/target/sidekiq-free.md §5 (Sidekiq::Capsule).
  class Capsule
    NOT_APP_CODE = ['<internal:', "#{::File.expand_path('..', __dir__)}/", "#{::RbConfig::CONFIG['rubylibdir']}/"].freeze
    REDIS_GEM_FRAME = %r{/(?:redis-client|hiredis-client|connection_pool)-[^/]+/}
    private_constant :NOT_APP_CODE, :REDIS_GEM_FRAME

    attr_reader :name, :queues, :mode, :weights, :config, :watchdog
    attr_accessor :concurrency, :fetcher

    # Capsule-hosted components (Manager, Processor, Fetcher) hand their capsule
    # to Component as `config`, and `safe_thread` reads the priority off it.
    # Sidekiq delegates the same accessor (capsule.rb:30).
    def thread_priority = @config.thread_priority

    # Hash-style options live on the Configuration; Sidekiq delegates these
    # too (capsule.rb:30), and fetchers and gems handed a capsule read them.
    def [](key) = @config[key]

    def []=(key, val)
      @config[key] = val
    end

    def fetch(*, &) = @config.fetch(*, &)
    def key?(key) = @config.key?(key)
    alias has_key? key?
    def merge!(other) = @config.merge!(other)
    def dig(*keys) = @config.dig(*keys)

    def initialize(name, config)
      @name = name.to_s
      @config = config
      @concurrency = config[:concurrency] || 5
      @queues = ['default']
      @mode = :strict
      @weights = { 'default' => 0 }
      @fetcher = nil
      # One mutable Hash rather than two ivars: the pools are the only part of a
      # capsule that legitimately changes after Configuration#freeze! — fork
      # closes them, Launcher#stop releases them, an embedded host that boots
      # again rebuilds them. `Object#freeze` is shallow, so the Hash stays
      # writable and freezing a capsule keeps meaning "no more configuration"
      # instead of "these sockets are yours forever". Before this, a reset on a
      # frozen capsule disconnected the pool and then raised FrozenError on the
      # memo, leaving `redis_pool` answering with a shut-down pool for good.
      @pools = {}
      # Who built each of them, for Configuration's late `redis=` warning.
      # Mutable for the same reason.
      @pool_builders = {}
      @client_chain = nil
      @server_chain = nil
      @server_middleware_seen = []
      @prepared = false
      @watchdog = nil
    end

    def to_h
      { concurrency: @concurrency, mode: @mode, weights: @weights }
    end

    # Parses queue specs Sidekiq-style:
    #   %w[high default low]        → mode :strict,   weights all 0
    #   %w[high,3 default,2 low,1]  → mode :weighted, weights {q=>w}
    #   %w[a,1 b,1 c,1]             → mode :random,   weights all 1
    #   %w[a,2 b]                   → mode :weighted, unweighted b fetched as if 1
    #   %w[a,0 b,0]                 → mode :strict, 0 being the same as no weight
    # `@queues` is expanded by weight so a uniform shuffle gives weighted
    # fairness (e.g. ["high","high","high","default","default","low"]).
    def queues=(val)
      parsed = Array(val).map { |entry| parse_queue_entry(entry) }
      raise ArgumentError, 'queues cannot be empty' if parsed.empty?

      @weights = parsed.to_h
      @mode = detect_mode(parsed)
      @queues = expand_by_weight(parsed, @mode)
    end

    # Lossless `name[,weight]` specs (unlike `queues`, which is the
    # weight-expanded list). Lets Configuration#topology rebuild a slot that
    # round-trips back through `queues=` without flattening weights.
    def queue_specs
      @weights.map { |q, w| w.positive? ? "#{q},#{w}" : q }
    end

    # Materialize everything that lazy-inits via `||=` and default the fetcher,
    # BEFORE Configuration#freeze! freezes the capsule — otherwise the first
    # post-freeze access (a fetch tick, a middleware call) hits a nil fetcher
    # or FrozenErrors building a pool. The swarm's ChildBoot used to do this
    # by hand; centralizing it here covers the standalone CLI and embedded
    # paths too (the bug behind a nil `fetcher` in `exe/wurk`). Idempotent.
    def prepare!
      prepare_shared!
      @fetcher ||= build_fetcher
      # Here rather than in the constructor so a client-only process — a web
      # dyno building the same Configuration — allocates nothing, and so the
      # scanner thread a bounded job spawns belongs to the child that runs it.
      # The object itself holds no thread until something is bounded.
      @watchdog ||= Watchdog.new(self)
      redis_pool
      fetch_redis_pool
      self
    end

    # The half of `prepare!` a forking parent can run on every child's behalf:
    # the chains are a pure function of this capsule's identity, not of the slot
    # (queues + concurrency) a swarm child is assigned later, and `copy_for`
    # opens nothing. Run before the fork, the entries are allocated once and
    # inherited copy-on-write instead of rebuilt in every child.
    #
    # The rest of `prepare!` deliberately stays post-fork: both pools are sized
    # off the slot's concurrency and one built here would hand every child an
    # inherited socket, and `build_fetcher` fires the host's
    # `config[:fetch_setup]` hook, which is per-child — running it in the parent
    # would let a custom fetcher snapshot the wrong queues, or leak whatever the
    # hook opened across the fork. Idempotent.
    def prepare_shared!
      client_middleware
      refresh_server_middleware!
      # A second boot (a launcher run twice) finds the capsule frozen — the
      # flag is already set, so it is not written again.
      @prepared ||= true
      self
    end

    # What #prepare! builds its fetcher from. Asked by `wurk boot-check` too,
    # which must refuse what a boot would without running `config[:fetch_setup]`.
    def fetcher_class
      klass = @config[:fetch_class] || Wurk::Fetcher::Reliable
      klass.respond_to?(:new) ? klass : raise(ArgumentError, "fetch_class must be a class, got #{klass.inspect}")
    end

    # True once this capsule has been prepared to run jobs — `prepare_shared!`
    # in the swarm parent before the fork, `prepare!` in the child at boot.
    # Only then is the memoized chain the one the workers run, and only then
    # is it final: a middleware registered on the Configuration afterwards can
    # never reach it.
    def prepared?
      @prepared
    end

    # True when this capsule's server middleware chain has already been
    # snapshotted and that snapshot does not carry `klass`.
    #
    # The snapshot is the copy `server_middleware` memoized; a middleware
    # registered on the Configuration after that copy was taken can never
    # reach this capsule — which is what Wurk::Encryption.enable has to
    # detect before it seals arguments the workers could not open.
    #
    # Pure read: it never materializes the chain and has no side effects.
    def server_middleware_missing?(klass)
      chain = @server_chain
      return false unless chain

      !chain.exists?(klass)
    end

    def client_middleware
      chain = (@client_chain ||= @config.client_middleware.copy_for(self))
      yield chain if block_given?
      chain
    end

    def server_middleware
      # copy_for(self) — not dup — binds the chain's `@config` to this capsule,
      # so middleware that reach for `redis_pool`/`redis`/`logger` resolve them
      # instead of hitting `nil` (a plain dup leaves @config nil).
      chain = (@server_chain ||= begin
        config_chain = @config.server_middleware
        @server_middleware_seen = config_chain.entries.map(&:klass)
        config_chain.copy_for(self)
      end)
      yield chain if block_given?
      chain
    end

    # Headroom above `concurrency` for the main pool; the whole pool is then
    # floored at MIN_POOL_SIZE. Blocking BLMOVE fetch has its own pool
    # (#fetch_redis_pool), so the main pool serves only the background loops —
    # heartbeat, scheduled poller, leader election, cron, the two metrics
    # rollups, reaper, history, health probe — plus the host's own job-code
    # checkouts. `concurrency + 5` (floor 10) gives each an unstarvable slot;
    # the old `concurrency + 2` starved them once fetch also drew from here —
    # the #101 `0/N` pool-exhaustion incident. Override via `config.redis[:size]`.
    POOL_HEADROOM = 5
    MIN_POOL_SIZE = 10

    def redis_pool
      @pools[:main] ||= build_pool(:main, size: main_pool_size, name: "#{@name}-main")
    end

    # Dedicated pool for the reliable fetcher's blocking BLMOVE: one slot per
    # processor thread (`concurrency`), since at most that many threads park in
    # fetch at once. Keeping fetch off the main pool is what lets an idle worker
    # hold zero main-pool connections again.
    def fetch_redis_pool
      @pools[:fetch] ||= build_pool(:fetch, size: @concurrency, name: "#{@name}-fetch")
    end

    # Disconnect and drop cached pools. Called by Wurk::Swarm just before fork
    # (parent side: close inherited sockets), just after fork (child side:
    # rebuild lazily), and by Launcher#stop (release what this process held).
    # Connection_pool#shutdown is terminal, so dropping the reference is
    # required — `redis_pool` will rebuild.
    def reset_redis_pools!
      @pools.each_value(&:disconnect!)
      @pools.clear
      @pool_builders.clear
    end

    # The fork-path form: closes idle sockets but keeps every pool usable, for a
    # parent whose own threads may be mid-checkout.
    def reload_redis_pools!
      @pools.each_value(&:reload!)
    end

    def redis_pools_built?
      !@pools.empty?
    end

    # `path:line` of the code outside Wurk that made this capsule build its
    # first pool; nil when none is built.
    def redis_pool_builder = @pool_builders.each_value.first

    def redis(idempotent: false, &)
      PoolCheckout.with(redis_pool, idempotent, &)
    end

    # Checkout from the dedicated fetch pool. Only the reliable fetcher's
    # blocking BLMOVE uses this, so a parked fetch never holds a main-pool slot.
    def fetch_redis(idempotent: false, &)
      PoolCheckout.with(fetch_redis_pool, idempotent, &)
    end

    def lookup(name)
      @config.lookup(name)
    end

    # Empty-poll BLMOVE backoff for this capsule's reliable fetcher (Pro
    # super_fetch §3.3). nil → the fetcher falls back to its TIMEOUT default.
    def fetch_poll_interval
      @config[:fetch_poll_interval]
    end

    def logger
      @config.logger
    end

    # Middleware and fetchers hold a capsule as their `config` and report errors
    # through it, some from an `ensure` after `perform` returned: a NoMethodError
    # there sends a finished job to the retry set.
    def handle_exception(...) = @config.handle_exception(...)

    # No-op in OSS. Reserved for Pro/Ent hooks that need to flush per-capsule
    # state on shutdown. Manager#stop invokes this in `ensure` so the contract
    # is honored regardless of how stop unwinds.
    #
    # Spec: docs/target/sidekiq-free.md §5.
    def stop; end

    private

    # The Configuration's chain may have grown since this capsule copied it —
    # a middleware registered after the copy was taken would otherwise be
    # missing from the chain the workers run. Track classes already seen rather
    # than just those still present, so capsule-local removals stay removed.
    def refresh_server_middleware!
      copy = server_middleware
      return copy if frozen?

      global = @config.server_middleware.entries
      global.each_with_index do |entry, index|
        next if @server_middleware_seen.include?(entry.klass)

        @server_middleware_seen << entry.klass
        adopt_server_middleware(copy, entry, global.drop(index + 1)) unless copy.exists?(entry.klass)
      end
      copy
    end

    def adopt_server_middleware(copy, entry, followers)
      rebound = entry.dup
      rebound.config = self
      copy.entries.insert(refresh_position(copy, followers), rebound)
    end

    # Ahead of the first entry that follows it in the global chain, so a late
    # `prepend` still wraps what it was prepended to. -1 appends.
    def refresh_position(copy, followers)
      followers.each do |follower|
        position = copy.entries.index { |entry| entry.klass == follower.klass }
        return position if position
      end
      -1
    end

    # Drop-in fetch pluggability (spec §5 / §4.1): instantiate
    # `config[:fetch_class]` when the host set one — a custom or Pro fetcher —
    # else the default reliable BLMOVE fetcher (`Sidekiq::BasicFetch`). A
    # `config[:fetch_setup]` callable, if present, is handed the freshly built
    # fetcher so it can configure it before the manager starts pulling work.
    def build_fetcher
      fetcher = fetcher_class.new(self)
      setup = @config[:fetch_setup]
      setup.call(fetcher) if setup.respond_to?(:call)
      fetcher
    end

    # Accepts both the CLI/string form (`"name"` / `"name,weight"`) and the
    # nested-array form Sidekiq's YAML produces for weighted queues
    # (`:queues: - [critical, 2]` parses to `["critical", 2]`). Without the Array
    # branch a real sidekiq.yml crashes at boot with `Integer(): " 2]"` (#241).
    def parse_queue_entry(entry)
      if entry.is_a?(::Array)
        raise ArgumentError, "queue entry must be `[name]` or `[name, weight]`: `#{entry}`" if entry.size > 2

        return parse_pair_queue_entry(entry[0], entry[1], entry)
      end

      qname, weight_str = entry.to_s.split(',', 2)
      parse_pair_queue_entry(qname, weight_str, entry)
    end

    def parse_pair_queue_entry(name, weight, entry)
      qname = name.to_s.strip
      raise ArgumentError, "queue name cannot be empty: `#{entry}`" if qname.empty?
      return [qname, 0] if weight.nil?

      weight = queue_weight(weight, entry)
      raise ArgumentError, "queue weight must not be negative: `#{entry}`" if weight.negative?

      [qname, weight]
    end

    def queue_weight(weight, entry)
      Integer(weight)
    rescue ArgumentError, TypeError
      raise ArgumentError, "queue weight must be a whole number: `#{entry}`"
    end

    def detect_mode(parsed)
      weights = parsed.map(&:last)
      if weights.all?(&:zero?)
        :strict
      elsif weights.uniq.size == 1
        :random
      else
        :weighted
      end
    end

    def expand_by_weight(parsed, mode)
      return parsed.map(&:first) if %i[strict random].include?(mode)

      parsed.flat_map { |q, w| [q] * [w, 1].max }
    end

    # `config.redis = { size: N }` pins the main pool at N; otherwise
    # `concurrency + POOL_HEADROOM`, floored at MIN_POOL_SIZE.
    def main_pool_size
      @config.redis_config[:size] || [@concurrency + POOL_HEADROOM, MIN_POOL_SIZE].max
    end

    def build_pool(kind, size:, name:)
      @pool_builders[kind] = calling_code
      @config.new_redis_pool(size, name)
    end

    # The first frame outside Wurk, its Redis gems and Ruby's own library.
    def calling_code
      frame = caller_locations.find do |location|
        path = location.absolute_path || location.path
        path && !path.start_with?(*NOT_APP_CODE) && !REDIS_GEM_FRAME.match?(path)
      end
      frame && "#{frame.path}:#{frame.lineno}"
    end
  end
end
