# frozen_string_literal: true

require_relative '../test_helper'

class ScheduledClockTest < Wurk::Test::UnitCase
  ENQUEUERS = { default: Wurk::Scheduled::Enq, reliable: Wurk::Scheduled::ReliableEnq }.freeze

  def setup
    super
    @config = Wurk::Configuration.new
    @config.logger = Logger.new(IO::NULL)
    @pool = @config.default_capsule.redis_pool
    @set = "clock:#{Process.pid}:#{object_id}"
    @queue = "#{@set}:queue"
  end

  def teardown
    @config.reset_redis_pools!
  ensure
    super
  end

  ENQUEUERS.each do |name, klass|
    [-120, 120].each do |offset|
      define_method("test_#{name}_server_due_time_#{offset.negative? ? 'behind' : 'ahead'}") do
        assert_due_promotion(klass, offset)
      end
    end

    define_method("test_#{name}_fixed_cutoff") { assert_fixed_cutoff(klass) }
    define_method("test_#{name}_timestamp_origins") { assert_timestamp_origins(klass) }
    define_method("test_#{name}_bounded_clock_reads") { assert_bounded_clock_reads(klass) }
    define_method("test_#{name}_idle_round_trips") { assert_idle_round_trips(klass) }
  end

  def test_failed_clock_snapshot_preserves_the_set_and_drains_its_sibling
    now = server_time
    insert(now - 2, 'due')
    sibling = "#{@set}:sibling"
    @pool.with { |conn| conn.call('ZADD', sibling, (now - 2).to_s, member('sibling')) }
    original = @config.method(:redis)
    first = true
    @config.define_singleton_method(:redis) do |**options, &block|
      if first
        first = false
        raise RedisClient::CannotConnectError, 'clock unavailable'
      end
      original.call(**options, &block)
    end
    Wurk::Scheduled::Enq.new(@config).enqueue_jobs([@set, sibling])

    assert_equal([member('due')], @pool.with { |conn| conn.call('ZRANGE', @set, 0, -1) })
    assert_equal(0, @pool.with { |conn| conn.call('ZCARD', sibling) })
    assert_equal(1, @pool.with { |conn| conn.call('LLEN', "queue:#{@queue}") })
  end

  private

  def server_time
    @pool.with do |conn|
      seconds, micros = conn.call('EVAL', 'return redis.call("TIME")', 0)
      seconds.to_i + micros.to_i.fdiv(1_000_000)
    end
  end

  def member(jid)
    Wurk.dump_json('class' => 'ClockJob', 'args' => [], 'jid' => jid, 'queue' => @queue)
  end

  def insert(score, jid, set: @set)
    @pool.with { |conn| conn.call('ZADD', set, score.to_s, member(jid)) }
  end

  def batch_size(klass)
    klass == Wurk::Scheduled::Enq ? klass::CLAIM_BATCH : klass::PROMOTE_BATCH
  end

  def assert_due_promotion(klass, offset)
    now = server_time
    insert(now - 2, 'due')
    insert(now + 30, 'future')
    enq = skewed_enqueuer(klass, offset)
    enq.enqueue_jobs([@set])
    queued = @pool.with do |conn|
      conn.call('LRANGE', "queue:#{@queue}", 0, -1).map { |raw| Wurk.load_json(raw)['jid'] }
    end

    assert_equal ['due'], queued
    assert_equal([member('future')], @pool.with { |conn| conn.call('ZRANGE', @set, 0, -1) })
  end

  def skewed_enqueuer(klass, offset)
    enq = klass.new(@config)
    enq.singleton_class.prepend(Module.new do
      define_method(:real_time) { super() + offset }
      define_method(:real_ms) { super() + (offset * 1000) }
    end)
    enq
  end

  def assert_idle_round_trips(klass)
    @pool.with { |conn| Wurk::Lua::Loader.script_load_all(conn) }
    commands = []
    recorder = Wurk::Test::RecordingPool.new(@pool, commands)
    @config.default_capsule.define_singleton_method(:redis_pool) { recorder }
    klass.new(@config).enqueue_jobs([@set, "#{@set}:empty"])

    assert_equal %w[EVALSHA EVALSHA], commands.map(&:first)
  end

  def assert_bounded_clock_reads(klass)
    batch = batch_size(klass)
    now = server_time
    (batch + 1).times { |index| insert(now - 2, "due-#{index}") }
    commands = []
    recorder = Wurk::Test::RecordingPool.new(@pool, commands)
    @config.default_capsule.define_singleton_method(:redis_pool) { recorder }
    klass.new(@config).enqueue_jobs([@set, "#{@set}:empty"])

    assert_equal(0, commands.count { |command| command.first == 'TIME' })
    assert_equal(batch + 1, @pool.with { |conn| conn.call('LLEN', "queue:#{@queue}") })
  end

  def assert_timestamp_origins(klass)
    now = server_time
    insert(now - 2, 'due')
    @pool.with { |conn| conn.call('ZADD', @set, (now - 1).to_s, 'not json {') }
    enq = skewed_enqueuer(klass, 120)
    # Default Client owns its arrival stamp separately from the enqueuer.
    if klass == Wurk::Scheduled::Enq
      client = enq.instance_variable_get(:@client)
      client.singleton_class.prepend(Module.new { def now_in_millis = super + 120_000 })
    end
    enq.enqueue_jobs([@set])
    queued = @pool.with { |conn| Wurk.load_json(conn.call('LINDEX', "queue:#{@queue}", 0)) }

    assert_in_delta (now + 120) * 1000, queued.fetch('enqueued_at'), 2000

    dead_at = @pool.with { |conn| conn.call('ZSCORE', Wurk::Keys::DEAD, 'not json {').to_f }

    assert_in_delta now + 120, dead_at, 2
  end

  def assert_fixed_cutoff(klass)
    now = server_time
    batch_size(klass).times { |index| insert(now - 2, "due-#{index}") }
    sibling = "#{@set}:sibling"
    cutoffs = capture_cutoffs(klass, sibling) { klass.new(@config).enqueue_jobs([@set, sibling]) }

    assert_equal([member('later')], @pool.with { |conn| conn.call('ZRANGE', @set, 0, -1) })
    assert_equal 1, cutoffs.uniq.size
    assert_equal(0, @pool.with { |conn| conn.call('ZCARD', sibling) })
    newest = @pool.with { |conn| conn.call('LINDEX', "queue:#{@queue}", 0) }

    assert_equal 'sibling', Wurk.load_json(newest).fetch('jid')

    klass.new(@config).enqueue_jobs([@set])

    assert_equal(0, @pool.with { |conn| conn.call('ZCARD', @set) })
  end

  def capture_cutoffs(klass, sibling)
    script = klass == Wurk::Scheduled::Enq ? :scheduled_claim : :reliable_schedule_promote
    original = Wurk::Lua::Loader.method(:eval_cached)
    cutoffs = []
    probe = -> { insert_later_due(sibling) }
    source_set = @set
    wrapper = lambda do |conn, name, keys:, argv:|
      result = original.call(conn, name, keys: keys, argv: argv)
      if name == script && keys.first == source_set
        cutoffs << result.first
        probe.call if cutoffs.size == 1
      end
      result
    end
    Wurk::Lua::Loader.define_singleton_method(:eval_cached, wrapper)
    yield
    cutoffs
  ensure
    Wurk::Lua::Loader.define_singleton_method(:eval_cached, original)
  end

  def insert_later_due(sibling)
    due = server_time + 0.03
    insert(due, 'later')
    insert(due, 'sibling', set: sibling)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    while server_time <= due
      raise 'server clock did not progress' if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    end
  end
end
