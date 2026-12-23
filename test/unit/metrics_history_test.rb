# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/reply_dropping_proxy'
require 'securerandom'

class MetricsHistoryTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    super
    @at = ::Time.utc(2026, 5, 21, 14, 37, 12)
    # SecureRandom, not object_id: object_ids are recycled after GC, so a
    # later instance could inherit an earlier one's bucket field and see a
    # doubled count. A unique-per-instance class guarantees no field collision.
    @klass = "FooJob-#{SecureRandom.hex(8)}"
  end

  def teardown
    Wurk.redis do |c|
      drop_class_keys(c)
      drop_bucket_fields(c)
    end
  ensure
    super
  end

  # Histogram keys are class-named, so SCAN reaches them.
  def drop_class_keys(conn)
    cursor = '0'
    loop do
      cursor, keys = conn.call('SCAN', cursor, 'MATCH', "*#{@klass}*", 'COUNT', 500)
      conn.call('DEL', *keys) unless keys.empty?
      break if cursor == '0'
    end
  end

  # Per-class fields live in shared, non-class-named minute buckets that SCAN
  # can't reach. HDEL every field this instance could have written from every
  # bucket it could have written to: the fixed @at bucket and its predecessor
  # (record tests) AND the current-time bucket (middleware tests record at
  # Time.now). Matched by prefix, because some tests suffix @klass to compare
  # two class names inside one bucket.
  def drop_bucket_fields(conn)
    times = [@at, @at - 60, ::Time.now.utc]
    keys = times.flat_map { |t| [Wurk::Metrics::History.minute_key(t), Wurk::Metrics::History.ten_minute_key(t)] }
    keys.uniq.each do |key|
      mine = conn.call('HKEYS', key).select { |f| f.start_with?(@klass) }
      conn.call('HDEL', key, *mine) unless mine.empty?
    end
  end

  # ---- bucket key formatting -----------------------------------------------

  # Sidekiq 8.1's ExecutionTracker key: `j|%y%m%d|%-H:%M`.
  def test_minute_key_format
    assert_equal 'j|260521|14:37', Wurk::Metrics::History.minute_key(@at)
  end

  def test_minute_key_pads_the_minute_and_not_the_hour
    assert_equal 'j|260521|8:05', Wurk::Metrics::History.minute_key(::Time.utc(2026, 5, 21, 8, 5))
  end

  def test_ten_minute_key_format
    assert_equal 'j|260521|14:3', Wurk::Metrics::History.ten_minute_key(@at)
    assert_equal 'j|260521|8:0', Wurk::Metrics::History.ten_minute_key(::Time.utc(2026, 5, 21, 8, 5))
  end

  def test_minute_key_uses_utc
    local_time = ::Time.new(2026, 5, 22, 1, 31, 0, '+02:00')

    assert_equal 'j|260521|23:31', Wurk::Metrics::History.minute_key(local_time)
  end

  # ---- record() writes to both buckets -------------------------------------

  def test_record_writes_processed_counter_in_minute_bucket
    Wurk::Metrics::History.record(@klass, 42, success: true, at: @at)
    Wurk::Metrics::History.flush

    minute = Wurk::Metrics::History.minute_key(@at)
    val = Wurk.redis { |c| c.call('HGET', minute, "#{@klass}|p") }

    assert_equal '1', val
  end

  def test_record_writes_failed_counter_when_unsuccessful
    Wurk::Metrics::History.record(@klass, 8, success: false, at: @at)
    Wurk::Metrics::History.flush

    minute = Wurk::Metrics::History.minute_key(@at)
    val = Wurk.redis { |c| c.call('HGET', minute, "#{@klass}|f") }

    assert_equal '1', val
  end

  # Upstream's ExecutionTracker: `p` counts every execution, `f` the failures,
  # and `ms` only the executions that did not fail.
  def test_record_counts_failures_in_processed_and_times_only_successes
    Wurk::Metrics::History.record(@klass, 10, success: true, at: @at)
    Wurk::Metrics::History.record(@klass, 25, success: false, at: @at)
    Wurk::Metrics::History.flush

    assert_equal({ 'p' => '2', 'f' => '1', 'ms' => '10' }, minute_fields(@klass))
  end

  # An all-failure class/minute has no `ms` field, as upstream (track_time
  # never ran).
  def test_record_writes_no_ms_field_when_every_execution_failed
    Wurk::Metrics::History.record(@klass, 25, success: false, at: @at)
    Wurk::Metrics::History.flush

    assert_equal({ 'p' => '1', 'f' => '1' }, minute_fields(@klass))
  end

  # The 10-minute bucket (`j|YYMMDD|H:<tens>`) carries the same fields; a
  # minute-only key format never collides with it (`14:3` vs `14:03`).
  def test_record_writes_the_ten_minute_rollup_bucket
    Wurk::Metrics::History.record(@klass, 20, success: true, at: @at)
    Wurk::Metrics::History.record(@klass, 30, success: true, at: @at - 60)
    Wurk::Metrics::History.record(@klass, 30, success: false, at: @at)
    Wurk::Metrics::History.flush

    p, f, ms = Wurk.redis { |c| c.call('HMGET', 'j|260521|14:3', "#{@klass}|p", "#{@klass}|f", "#{@klass}|ms") }

    assert_equal %w[3 1 50], [p, f, ms]
    assert_nil(Wurk.redis { |c| c.call('HGET', 'j|260521|14:03', "#{@klass}|p") })
  end

  def test_record_sets_upstream_ttls
    Wurk::Metrics::History.record(@klass, 1, success: true, at: @at)
    Wurk::Metrics::History.flush

    short, mid, hist = Wurk.redis do |c|
      [Wurk::Metrics::History.minute_key(@at), Wurk::Metrics::History.ten_minute_key(@at),
       Wurk::Metrics::Histogram.key(@klass, @at)].map { |k| c.call('TTL', k) }
    end

    assert_in_delta Wurk::Metrics::History::SHORT_TERM, short, 60
    assert_in_delta Wurk::Metrics::History::MID_TERM, mid, 60
    assert_in_delta Wurk::Metrics::Histogram::HISTOGRAM_TTL, hist, 60
  end

  # A15: the 10-minute buckets' TTL is configurable; the key is not.
  def test_metrics_retention_sets_the_ten_minute_ttl_only
    Wurk.configuration.metrics_retention = 7 * 24 * 3600
    Wurk::Metrics::History.record(@klass, 1, success: true, at: @at)
    Wurk::Metrics::History.flush

    short, mid = Wurk.redis do |c|
      [Wurk::Metrics::History.minute_key(@at), Wurk::Metrics::History.ten_minute_key(@at)].map { |k| c.call('TTL', k) }
    end

    assert_in_delta 7 * 24 * 3600, mid, 60
    assert_in_delta Wurk::Metrics::History::SHORT_TERM, short, 60
  ensure
    Wurk.configuration.metrics_retention = nil
  end

  def test_metrics_retention_rejects_less_than_upstreams_three_days
    config = Wurk::Configuration.new

    assert_raises(ArgumentError) { config.metrics_retention = 3600 }
    assert_raises(ArgumentError) { config.metrics_retention = 'soon' }
    config.metrics_retention = 3 * 24 * 3600

    assert_equal 3 * 24 * 3600, config[:metrics_retention]
  end

  # wurk.yml reaches the config through merge!, and Configuration.new takes
  # options directly: neither may slip a sub-floor TTL past the setter.
  def test_metrics_retention_floor_holds_on_every_write_path
    assert_raises(ArgumentError) { Wurk::Configuration.new(metrics_retention: 60) }
    assert_raises(ArgumentError) { Wurk::Configuration.new.merge!(metrics_retention: 60) }
    assert_raises(ArgumentError) { Wurk::Configuration.new[:metrics_retention] = 60 }

    config = Wurk::Configuration.new(metrics_retention: 4 * 24 * 3600)
    config.merge!(metrics_retention: nil)

    assert_nil config[:metrics_retention]
  end

  # `h|<klass>-D-H:M` u16 counters, one per Histogram::BUCKET_INTERVALS slot;
  # successes only.
  def test_record_writes_the_runtime_histogram
    Wurk::Metrics::History.record(@klass, 5, success: true, at: @at)
    Wurk::Metrics::History.record(@klass, 19, success: true, at: @at)
    Wurk::Metrics::History.record(@klass, 280, success: true, at: @at)
    Wurk::Metrics::History.record(@klass, 999, success: false, at: @at)
    Wurk::Metrics::History.flush

    key = "h|#{@klass}-21-14:37"
    counts = Wurk.redis { |c| c.call('BITFIELD_RO', key, *Wurk::Metrics::Histogram::FETCH) }

    assert_equal 2, counts[0]
    assert_equal 1, counts[7]
    assert_equal 3, counts.sum
  end

  # ActiveJob payloads are keyed by the job they wrap, not the adapter class.
  def test_middleware_keys_activejob_payloads_by_the_wrapped_class
    before = ::Time.now.utc
    build_middleware.call(nil, { 'class' => 'Sidekiq::ActiveJob::Wrapper', 'wrapped' => @klass }, 'default') { :ok }
    Wurk::Metrics::History.flush

    assert_equal '1', middleware_fields(before, ::Time.now.utc)['p']
  end

  # Asserted on the fields a blank name would write, not on the bucket's
  # existence: the fixed-@at minute bucket is shared with every sibling in this
  # parallel class, so `EXISTS` on it answers "did anyone record this minute?"
  # — which is why it flaked. A blank name interpolates to a bare-pipe field
  # (`|p`) and to an hour key with an empty class segment; no real class name
  # reaches either.
  def test_record_ignores_blank_klass
    hist = Wurk::Metrics::Histogram.key('', @at)
    Wurk::Metrics::History.record(nil, 1, success: true, at: @at)
    Wurk::Metrics::History.record('', 1, success: true, at: @at)
    Wurk::Metrics::History.flush

    fields = Wurk.redis { |c| c.call('HKEYS', Wurk::Metrics::History.minute_key(@at)) }
    hist_exists = Wurk.redis { |c| c.call('EXISTS', hist) }

    assert_empty fields.grep(/\A\|/), 'a blank class must not write a bare-pipe field'
    assert_equal 0, hist_exists
  ensure
    Wurk.redis { |c| c.call('DEL', hist) }
  end

  def test_record_clamps_negative_duration_to_zero
    Wurk::Metrics::History.record(@klass, -50, success: true, at: @at)
    Wurk::Metrics::History.flush

    minute = Wurk::Metrics::History.minute_key(@at)
    val = Wurk.redis { |c| c.call('HGET', minute, "#{@klass}|ms") }

    assert_equal '0', val
  end

  # ---- in-process accumulation --------------------------------------------

  # The behavior change slice 02 signed off on: nothing reaches Redis until a
  # flush. Everything below it is about that staying invisible on the wire.
  #
  # Proven on the wire rather than by reading the bucket back empty: `record`
  # folds into the process-wide accumulator, which the argless `flush` in the
  # parallel siblings of this class also drains, so an absent key would prove
  # only that no sibling flushed in the window. The two halves use different
  # class names for the same reason — the recorded one stays in that shared
  # accumulator, and counting it twice here is not a failure worth asserting on.
  def test_record_writes_nothing_until_the_flush
    spy = Wurk::Test::CommandSpy.new(Wurk.redis_pool)
    Thread.current[:wurk_capsule] = spy
    Wurk::Metrics::History.record("#{@klass}Recorded", 42, success: true, at: @at)

    assert_equal 0, spy.count

    fold { |acc| acc.add(nil, @klass, bucket, 42, true) }

    assert_equal('1', minute_fields(@klass)['p'])
  ensure
    Thread.current[:wurk_capsule] = nil
  end

  # The whole trade: N executions must leave Redis in exactly the state N
  # individual pipelines left it in — same keys, same fields, same values.
  # Anything else is a dashboard that reads differently after the swap.
  def test_flushed_state_is_identical_to_per_execution_writes
    batched = "#{@klass}Batched"
    per_job = "#{@klass}PerJob"

    fold { |acc| 10.times { |i| execution(acc, batched, i) } }
    10.times { |i| fold { |acc| execution(acc, per_job, i) } }

    assert_equal({ 'p' => '10', 'f' => '3', 'ms' => '70' }, minute_fields(per_job))
    assert_equal minute_fields(per_job), minute_fields(batched)
    assert_equal ten_minute_fields(per_job), ten_minute_fields(batched)
    assert_equal histogram(per_job), histogram(batched)
  end

  # `HINCRBY <field> 0` would materialize a counter the per-job path never
  # created, and the read side would start reporting an `f: 0` series for
  # classes that have never failed.
  def test_flush_omits_an_outcome_that_never_happened
    fold { |acc| 3.times { acc.add(nil, @klass, bucket, 5, true) } }

    assert_equal %w[ms p], ten_minute_fields(@klass).keys.sort
    assert_equal %w[ms p], minute_fields(@klass).keys.sort
  end

  # Bucket attribution is decided when the job runs, not when the flush happens:
  # a drain carrying two minutes must land in two buckets, not in one.
  def test_flush_keeps_each_minute_in_its_own_bucket
    Wurk::Metrics::History.record(@klass, 5, success: true, at: @at)
    Wurk::Metrics::History.record(@klass, 5, success: true, at: @at - 60)
    Wurk::Metrics::History.flush

    %i[at prev].each do |which|
      key = Wurk::Metrics::History.minute_key(which == :at ? @at : @at - 60)

      assert_equal('1', Wurk.redis { |c| c.call('HGET', key, "#{@klass}|p") }, which.to_s)
    end
  end

  # 9 commands for one class in one minute: HINCRBY p + ms on each `j|`
  # bucket, BITFIELD + EXPIRE on the histogram, one EXPIRE per `j|` bucket, and
  # the EXPIRE that probes the connection. 100 executions must not cost 900.
  def test_a_flush_costs_nine_commands_regardless_of_execution_count
    spy = Wurk::Test::CommandSpy.new(Wurk.redis_pool)
    acc = Wurk::Metrics::Accumulator.new
    100.times { acc.add(spy, @klass, bucket, 5, true) }

    Wurk::Metrics::History.flush(acc)

    assert_equal 9, spy.count
  end

  # 21-K4: the `j|` buckets are shared by every class, so a flush EXPIREs each
  # once, after its HINCRBYs — Sidekiq 8.1's ExecutionTracker#flush shape — not
  # once per class: 50 classes are 6 commands each plus 2 and the probe.
  def test_a_flush_expires_each_shared_bucket_once
    spy = Wurk::Test::CommandSpy.new(Wurk.redis_pool)
    acc = Wurk::Metrics::Accumulator.new
    klasses = Array.new(50) { |i| "#{@klass}-#{i}" }
    klasses.each { |klass| acc.add(spy, klass, bucket, 5, true) }

    Wurk::Metrics::History.flush(acc)

    assert_equal (50 * 6) + 3, spy.count
    Wurk.redis do |c|
      assert_in_delta Wurk::Metrics::History::SHORT_TERM, c.call('TTL', Wurk::Metrics::History.minute_key(@at)), 60
      assert_in_delta Wurk::Metrics::History::MID_TERM, c.call('TTL', Wurk::Metrics::History.ten_minute_key(@at)), 60
    end
  end

  # An idle worker must not spend a round trip every FLUSH_INTERVAL just to say
  # nothing happened.
  def test_flushing_an_empty_accumulator_costs_no_round_trip
    spy = Wurk::Test::CommandSpy.new(Wurk.redis_pool)
    Thread.current[:wurk_capsule] = spy

    assert_nil Wurk::Metrics::History.flush(Wurk::Metrics::Accumulator.new)
    assert_equal 0, spy.count
  ensure
    Thread.current[:wurk_capsule] = nil
  end

  # A Redis nobody could reach must not eat the window.
  def test_an_unreachable_redis_keeps_the_counts
    acc = accumulate_through(unreachable_pool)

    Wurk::Test.with_constants(Wurk::RedisPool, CONN_BACKOFF_BASE: 0.0, CONN_BACKOFF_JITTER: 0.0) do
      assert_raises(RedisClient::CannotConnectError) { Wurk::Metrics::History.flush(acc) }
    end
    refute_predicate acc, :empty?
  end

  def test_a_pool_with_no_free_connection_keeps_the_counts
    pool = Wurk::RedisPool.new(size: 1, url: Wurk::Test.redis_url, name: 'starved', pool_timeout: 0.01)
    acc = accumulate_through(pool)

    pool.with do
      Thread.new { assert_raises(ConnectionPool::TimeoutError) { Wurk::Metrics::History.flush(acc) } }.join
    end

    refute_predicate acc, :empty?
    Wurk::Metrics::History.flush(acc)

    assert_equal({ 'p' => '1', 'ms' => '9' }, minute_fields(@klass))
  ensure
    pool&.disconnect!
  end

  def test_the_tick_after_a_failed_flush_writes_the_counts_it_kept
    acc = flaky_accumulator
    assert_raises(RedisClient::CannotConnectError) { Wurk::Metrics::History.flush(acc) }

    Wurk::Metrics::History.flush(acc)

    assert_equal('1', Wurk.redis { |c| c.call('HGET', Wurk::Metrics::History.minute_key(@at), "#{@klass}|p") })
  end

  # One pool's failure must not put the pools that already wrote back on the
  # retry list — HINCRBY would count them twice on the next tick.
  def test_a_failed_pool_does_not_drag_a_healthy_one_back_into_the_accumulator
    healthy = "#{@klass}Healthy"
    acc = Wurk::Metrics::Accumulator.new
    acc.add(nil, healthy, bucket, 1, true)
    acc.add(FlakyPool.new(Wurk.redis_pool), @klass, bucket, 1, true)

    assert_raises(RedisClient::CannotConnectError) { Wurk::Metrics::History.flush(acc) }
    Wurk::Metrics::History.flush(acc)

    assert_equal({ 'p' => '1', 'ms' => '1' }, minute_fields(healthy))
  end

  # The counts kept through an outage stay bounded, the newest minutes winning.
  def test_the_window_kept_through_an_outage_is_bounded
    cap = Wurk::Metrics::Accumulator::MAX_RETAINED_MINUTES
    pool = FlakyPool.new(Wurk.redis_pool)
    acc = Wurk::Metrics::Accumulator.new
    (cap + 40).times { |i| acc.add(pool, @klass, bucket + i, 1, true) }
    assert_raises(RedisClient::CannotConnectError) { Wurk::Metrics::History.flush(acc) }

    kept = acc.drain.fetch(pool).keys

    assert_equal cap, kept.size
    assert_equal bucket + cap + 39, kept.max
  end

  # A Redis restart leaves every pooled socket dead. That is found out before the
  # counts are sent, so it costs none of them.
  def test_a_connection_that_died_while_idle_loses_nothing
    pool = Wurk::RedisPool.new(size: 1, url: Wurk::Test.redis_url, name: 'stale')
    id = pool.with { |c| c.call('CLIENT', 'ID') }
    Wurk.redis { |c| c.call('CLIENT', 'KILL', 'ID', id) }

    Wurk::Metrics::History.flush(accumulate_through(pool))

    assert_equal({ 'p' => '1', 'ms' => '9' }, minute_fields(@klass))
  ensure
    pool&.disconnect!
  end

  # A server that stalls or drops the connection before the counts went out has
  # none of them, whatever the error looks like.
  def test_a_connection_lost_before_the_counts_were_sent_keeps_them
    proxy = Wurk::Test::ReplyDroppingProxy.new(Wurk::Test.redis_url)
    pool = Wurk::RedisPool.new(size: 1, url: proxy.url, name: 'stalled')
    proxy.drop_reply_to(/\A(?!.*HINCRBY).*(?:PING|EXPIRE)/m, times: 2)
    acc = accumulate_through(pool)

    assert_raises(RedisClient::ConnectionError) { Wurk::Metrics::History.flush(acc) }
    refute_predicate acc, :empty?
    Wurk::Metrics::History.flush(acc)

    assert_equal 2, proxy.dropped
    assert_equal({ 'p' => '1', 'ms' => '9' }, minute_fields(@klass))
  ensure
    pool&.disconnect!
    proxy&.stop!
  end

  # The server ran the pipeline and the reply was lost. Nobody can tell that from
  # a pipeline that never ran, so the counts are not sent again: neither by
  # redis-client's own reconnect nor by the next tick.
  def test_a_lost_reply_never_counts_twice
    proxy = Wurk::Test::ReplyDroppingProxy.new(Wurk::Test.redis_url)
    pool = Wurk::RedisPool.new(size: 1, url: proxy.url, name: 'lossy')
    proxy.drop_reply_to(/HINCRBY/, times: 1)
    acc = accumulate_through(pool)

    assert_raises(RedisClient::ConnectionError) { Wurk::Metrics::History.flush(acc) }
    Wurk::Metrics::History.flush(acc)

    assert_equal 1, proxy.dropped
    assert_equal({ 'p' => '1', 'ms' => '9' }, minute_fields(@klass))
  ensure
    pool&.disconnect!
    proxy&.stop!
  end

  # A command this server will never take (an ACL without BITFIELD, a key of
  # another type) used to put the whole window back, so every tick added it to
  # the buckets again.
  def test_a_refused_command_does_not_repeat_the_ones_that_landed
    Wurk.redis { |c| c.call('HSET', Wurk::Metrics::Histogram.key(@klass, @at), 'not', 'a bitfield') }
    acc = accumulate_through(nil)

    assert_raises(RedisClient::CommandError) { Wurk::Metrics::History.flush(acc) }
    3.times { Wurk::Metrics::History.flush(acc) }

    assert_equal({ 'p' => '1', 'ms' => '9' }, minute_fields(@klass))
    assert_predicate acc, :empty?
  end

  # Redis runs the rest of a pipeline past a refusal: what landed counts once,
  # what was refused is given up.
  def test_a_partly_applied_pipeline_keeps_what_landed_once
    other = "#{@klass}Other"
    Wurk.redis { |c| c.call('SET', Wurk::Metrics::History.ten_minute_key(@at), 'not a hash') }
    acc = accumulate_through(nil)
    acc.add(nil, other, bucket, 3, true)

    assert_raises(RedisClient::CommandError) { Wurk::Metrics::History.flush(acc) }
    Wurk::Metrics::History.flush(acc)

    assert_equal({ 'p' => '1', 'ms' => '9' }, minute_fields(@klass))
    assert_equal({ 'p' => '1', 'ms' => '3' }, minute_fields(other))
  ensure
    Wurk.redis { |c| c.call('DEL', Wurk::Metrics::History.ten_minute_key(@at)) }
  end

  # ConnectionPool#shutdown is one-way, so counts recorded through a pool that
  # has since been reset can never be written. Keeping them would re-raise on
  # every tick forever — the process-wide accumulator outlives any single pool
  # (a fork inherits it, `reset_redis_pools!` is host-callable).
  def test_a_shut_down_pool_drops_its_counts_instead_of_retrying_forever
    acc = Wurk::Metrics::Accumulator.new
    acc.add(shut_down_pool, @klass, bucket, 1, true)

    assert_nil Wurk::Metrics::History.flush(acc)
    assert_predicate acc, :empty?
  end

  # The dead pool is drained alongside live ones; it must not cost them their
  # flush, nor reach Flusher#tick as an error no operator can act on.
  def test_a_shut_down_pool_does_not_fail_the_pools_drained_with_it
    healthy = "#{@klass}Healthy"
    acc = Wurk::Metrics::Accumulator.new
    acc.add(shut_down_pool, @klass, bucket, 1, true)
    acc.add(nil, healthy, bucket, 1, true)

    assert_nil Wurk::Metrics::History.flush(acc)
    assert_equal({ 'p' => '1', 'ms' => '1' }, minute_fields(healthy))
  end

  # Raises once, then delegates — a Redis blip, not a dead server.
  class FlakyPool
    def initialize(pool)
      @pool = pool
      @failed = false
    end

    def with(&)
      return @pool.with(&) if @failed

      @failed = true
      raise RedisClient::CannotConnectError, 'redis down'
    end
  end

  # ---- middleware integration ---------------------------------------------

  def test_middleware_records_success_and_yields_return
    mw = build_middleware
    job = { 'class' => @klass }
    result = mw.call(nil, job, 'default') { :ok }
    Wurk::Metrics::History.flush

    assert_equal :ok, result
    minute = Wurk::Metrics::History.minute_key(::Time.now.utc)

    assert_equal('1', Wurk.redis { |c| c.call('HGET', minute, "#{@klass}|p") })
  end

  # #100: History must be on the server chain by default — no host-app
  # initializer required.
  def test_auto_registered_on_server_chain
    assert Wurk.configuration.server_middleware.exists?(Wurk::Metrics::History)
  end

  # An app that also registers History in an initializer must not double-count:
  # Chain#add removes any existing entry for the klass before appending, so
  # re-adding replaces rather than duplicates.
  def test_re_adding_history_keeps_a_single_entry
    chain = Wurk::Configuration.new.server_middleware
    chain.add(Wurk::Metrics::History)
    chain.add(Wurk::Metrics::History) # gem auto-registered, then app re-adds

    assert_equal(1, chain.entries.count { |e| e.klass == Wurk::Metrics::History })
  end

  # End-to-end through the default capsule's bound chain — exactly how the
  # Processor invokes it (lib/wurk/processor.rb:226). Running a job records the
  # minute bucket with no host-app initializer, because History is
  # auto-registered on boot. The record uses Time.now inside the middleware, so
  # accept either candidate minute to stay deterministic across a minute tick.
  def test_default_server_chain_records_without_initializer
    before = ::Time.now.utc
    Wurk.configuration.default_capsule.server_middleware.invoke(nil, { 'class' => @klass }, 'default') { :ok }
    Wurk::Metrics::History.flush

    assert recorded_processed_between?(before, ::Time.now.utc),
           'expected processed=1 in the minute bucket'
  end

  def test_middleware_records_failure_when_perform_raises
    mw = build_middleware
    job = { 'class' => @klass }
    assert_raises(::RuntimeError) do
      mw.call(nil, job, 'default') { raise 'boom' }
    end
    Wurk::Metrics::History.flush

    minute = Wurk::Metrics::History.minute_key(::Time.now.utc)

    assert_equal('1', Wurk.redis { |c| c.call('HGET', minute, "#{@klass}|f") })
  end

  # #394: InterruptHandler self-prepends, so Wurk::Job::Interrupted reaches this
  # middleware on its way out and used to be booked as a failure. It is neither
  # — the oracle books `p` + `ms` for a cooperative interruption and reserves
  # `f` for a real exception.
  def test_middleware_books_processed_not_failed_when_interrupted
    before = ::Time.now.utc
    assert_raises(Wurk::Job::Interrupted) do
      build_middleware.call(nil, { 'class' => @klass }, 'default') { raise Wurk::Job::Interrupted }
    end
    Wurk::Metrics::History.flush
    fields = middleware_fields(before, ::Time.now.utc)

    assert_equal '1', fields['p']
    assert_nil fields['f']
    assert fields.key?('ms'), 'expected the interrupted run to book its wall-clock into |ms'
  end

  # Guard against the rescue widening: an IterableJob that resumes and finishes
  # books a second `p`, so one interruption plus one completion is 2 `p` / 0 `f`.
  def test_middleware_books_a_second_processed_when_the_interrupted_job_resumes
    before = ::Time.now.utc
    mw = build_middleware
    assert_raises(Wurk::Job::Interrupted) do
      mw.call(nil, { 'class' => @klass }, 'default') { raise Wurk::Job::Interrupted }
    end
    mw.call(nil, { 'class' => @klass }, 'default') { :ok }
    Wurk::Metrics::History.flush
    fields = middleware_fields(before, ::Time.now.utc)

    assert_equal '2', fields['p']
    assert_nil fields['f']
  end

  # ---- #394 follow-up: real chain + chain-order regressions ---------------
  #
  # Everything above exercises History in isolation (`build_middleware`). The
  # isolated instance proves the rescue arm works; it can't prove *placement*
  # in the real chain doesn't undo it — InterruptHandler has to actually sit
  # outside History for Interrupted to still be `Wurk::Job::Interrupted` (not
  # already downgraded to `JobRetry::Skip`) by the time History sees it. These
  # run through `Wurk.configuration.default_capsule.server_middleware`, the
  # exact bound chain Processor invokes, so a future reorder trips them.

  # One interruption + one resume-and-complete through the real chain: the
  # first pass books `p`+`ms` (not `f`) via History's rescue arm, then
  # InterruptHandler converts to `JobRetry::Skip` on its way further out. The
  # second pass is an ordinary success. Net: 2 `p`, 0 `f` — same shape as the
  # isolated-middleware test above, proven end to end.
  def test_interrupted_job_through_the_real_chain_books_zero_f_and_two_p_after_resume
    before = ::Time.now.utc
    job = { 'class' => @klass, 'args' => [], 'jid' => SecureRandom.hex(12), 'queue' => 'default' }
    chain = Wurk.configuration.default_capsule.server_middleware

    assert_raises(Wurk::JobRetry::Skip) do
      chain.invoke(nil, job, 'default') { raise Wurk::Job::Interrupted }
    end
    chain.invoke(nil, job, 'default') { :ok }
    Wurk::Metrics::History.flush
    fields = middleware_fields(before, ::Time.now.utc)

    assert_equal '2', fields['p']
    assert_nil fields['f']
  end

  # Guard against the rescue widening in the other direction: a real error
  # through the full chain (not just the isolated middleware) still books
  # `f` (and `p`, which counts every execution) but no runtime.
  def test_genuine_failure_through_the_real_chain_still_books_f
    before = ::Time.now.utc
    job = { 'class' => @klass, 'args' => [], 'jid' => SecureRandom.hex(12), 'queue' => 'default' }
    chain = Wurk.configuration.default_capsule.server_middleware

    assert_raises(RuntimeError) do
      chain.invoke(nil, job, 'default') { raise 'boom' }
    end
    Wurk::Metrics::History.flush
    fields = middleware_fields(before, ::Time.now.utc)

    assert_equal({ 'p' => '1', 'f' => '1' }, fields)
  end

  # Chain-order invariant behind 00-semantics-signoff.md §1's "Limiter::
  # Rescheduled ... never reaching either middleware" claim: `Chain#invoke`
  # walks entries outside-in on the way *in*, but unwinds inside-out on the
  # way *out* (`lib/wurk/middleware/chain.rb#traverse`), so the entry with the
  # *lower* index sees an exception *last*, only after every higher-index
  # entry it wraps has already run its own rescue/ensure. Limiter is added at
  # `lib/wurk.rb` — `Wurk.configuration.server_middleware.add(Wurk::Limiter::ServerMiddleware)`
  # (:335) — and History at `lib/wurk.rb` —
  # `Wurk.configuration.server_middleware.add(Wurk::Metrics::History)` (:358).
  # Limiter's index is lower, so
  # `Wurk::Limiter::Rescheduled`, raised fresh from inside Limiter's own
  # `rescue` clause, is already outside History's (and Statsd's) stack frame
  # and can never be the exception their `call` sees. Reorder History ahead
  # of Limiter and this flips.
  def test_limiter_middleware_is_registered_outer_of_metrics_history
    klasses = Wurk.configuration.server_middleware.map(&:klass)
    limiter_i = klasses.index(Wurk::Limiter::ServerMiddleware)
    history_i = klasses.index(Wurk::Metrics::History)

    refute_nil limiter_i, 'Limiter::ServerMiddleware must be registered'
    refute_nil history_i, 'Metrics::History must be registered'
    assert_operator limiter_i, :<, history_i, 'Limiter must be OUTER (registered before) Metrics::History'
  end

  # What the chain-order invariant above does *not* cover: `Rescheduled`
  # itself is unreachable, but the `Wurk::Limiter::OverLimit` that *triggers*
  # it is raised deeper still (inside the job body, wrapped by History same as
  # any other exception) and unwinds *through* History before Limiter ever
  # gets a chance to convert it. History has no way to know, at that point,
  # whether Limiter will reschedule it (arguably neither success nor failure,
  # like a Skip) or re-raise it unchanged (`reschedule: 0` — a genuine
  # failure) or poison-brake it to the dead set — that decision happens one
  # frame further out. So today, a rate-limited-and-rescheduled job books an
  # `f` before Limiter ever raises `Rescheduled`, contradicting the "stays
  # unrecorded, unchanged" / "books nothing" premise in
  # docs/plans/2026/08/07/101-beyond-sidekiq/00-semantics-signoff.md §1 and
  # 01-metrics-interrupted-job.md step 4. This pins that verified, current
  # (not necessarily desired) behavior rather than the unverified assumption
  # — fixing it for real needs History to learn the outcome only Limiter
  # knows, which is a chain-order/coupling decision of its own, out of #394's
  # scope.
  def test_limiter_reschedule_through_the_real_chain_currently_books_a_failure
    before = ::Time.now.utc
    limiter = Wurk::Limiter.bucket("history-reschedule-#{@klass}", 1, :minute, wait_timeout: 0, reschedule: 5)
    limiter.within_limit {} # consume the only slot so the job below sees OverLimit
    job = { 'class' => @klass, 'args' => [], 'jid' => SecureRandom.hex(12), 'queue' => 'default' }
    chain = Wurk.configuration.default_capsule.server_middleware

    assert_raises(Wurk::Limiter::Rescheduled) do
      chain.invoke(nil, job, 'default') { limiter.within_limit { raise 'should not run' } }
    end
    Wurk::Metrics::History.flush
    fields = middleware_fields(before, ::Time.now.utc)

    assert_equal '1', fields['f'], 'OverLimit currently unwinds through History before Limiter converts it'
    assert_nil fields['ms']
  end

  # Recording is in-memory, so the failure the middleware has to swallow is no
  # longer a Redis blip (that moved to Flusher) but a payload it cannot key on —
  # here a `class` that isn't a String, which blows up on `#empty?`. The job's
  # return value must survive it and the error must reach the handler.
  def test_middleware_swallows_a_record_failure_post_perform
    reported = []
    cfg = Wurk::Configuration.new
    cfg.logger = Logger.new(IO::NULL)
    cfg.error_handlers << ->(ex, ctx, _cfg) { reported << [ex.class, ctx[:context]] }
    mw = Wurk::Metrics::History.new
    mw.config = cfg

    result = mw.call(nil, { 'class' => Object.new }, 'default') { :ok }

    assert_equal :ok, result
    assert_equal [[NoMethodError, 'Wurk::Metrics::History']], reported
  end

  private

  # The @at minute, as Accumulator keys it.
  def bucket
    @at.to_i / 60
  end

  # Folds executions into a throwaway accumulator and flushes it, so a test can
  # compare batched against per-execution writes without either one touching the
  # process-wide accumulator a parallel test is also using.
  def fold
    acc = Wurk::Metrics::Accumulator.new
    yield acc
    Wurk::Metrics::History.flush(acc)
  end

  # Execution `index` of a fixed ten: seven successes at 10ms, three failures
  # at 4ms. Same sequence whether it is folded into one flush or ten.
  def execution(acc, klass, index)
    index < 7 ? acc.add(nil, klass, bucket, 10, true) : acc.add(nil, klass, bucket, 4, false)
  end

  # A real pool that has been disconnected, the state Capsule#reset_redis_pools!
  # leaves behind — every checkout raises ConnectionPool::PoolShuttingDownError.
  def shut_down_pool
    Wurk::RedisPool.new(size: 1, url: Wurk::Test.redis_url, name: 'shut-down').tap(&:disconnect!)
  end

  # One execution behind a pool that fails its first checkout — a Redis blip,
  # not a dead server.
  def flaky_accumulator = accumulate_through(FlakyPool.new(Wurk.redis_pool))

  # One 9ms execution recorded through `pool`.
  def accumulate_through(pool)
    Wurk::Metrics::Accumulator.new.tap { |acc| acc.add(pool, @klass, bucket, 9, true) }
  end

  # Nothing listens on a port that was just given back.
  def unreachable_pool
    port = TCPServer.open('127.0.0.1', 0) { |server| server.addr[1] }
    Wurk::RedisPool.new(size: 1, url: "redis://127.0.0.1:#{port}", name: 'unreachable')
  end

  # This class's fields out of a shared bucket, prefix stripped, so two class
  # names in the same bucket compare directly.
  def minute_fields(klass)
    class_fields(Wurk::Metrics::History.minute_key(@at), klass)
  end

  def ten_minute_fields(klass)
    class_fields(Wurk::Metrics::History.ten_minute_key(@at), klass)
  end

  def class_fields(key, klass)
    hgetall(key).select { |field, _| field.start_with?("#{klass}|") }
                .transform_keys { |field| field.split('|', 2).last }
  end

  def histogram(klass)
    Wurk.redis { |c| c.call('BITFIELD_RO', Wurk::Metrics::Histogram.key(klass, @at), *Wurk::Metrics::Histogram::FETCH) }
  end

  # redis-client returns HGETALL as a Hash or a flat Array depending on version.
  def hgetall(key)
    raw = Wurk.redis { |c| c.call('HGETALL', key) }
    raw.is_a?(::Hash) ? raw : ::Hash[*raw]
  end

  def build_middleware
    mw = Wurk::Metrics::History.new
    mw.config = Wurk.configuration
    mw
  end

  # This class's fields out of whichever candidate minute bucket the middleware
  # landed in, prefix stripped. Merging both candidates is safe because @klass is
  # unique per test instance, so only one of them can hold its fields.
  def middleware_fields(started_at, ended_at)
    [started_at, ended_at].map { |t| Wurk::Metrics::History.minute_key(t) }.uniq.each_with_object({}) do |key, out|
      hgetall(key).each do |field, value|
        out[field.split('|', 2).last] = value if field.start_with?("#{@klass}|")
      end
    end
  end

  # The middleware records at its own Time.now, so the bucket lands in the
  # minute of either `started_at` or `ended_at` (the window around the invoke).
  # True if the processed counter shows 1 in either candidate minute bucket.
  def recorded_processed_between?(started_at, ended_at)
    [started_at, ended_at].map { |t| Wurk::Metrics::History.minute_key(t) }.uniq.any? do |minute|
      Wurk.redis { |c| c.call('HGET', minute, "#{@klass}|p") } == '1'
    end
  end
end
