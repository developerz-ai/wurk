# frozen_string_literal: true

require_relative '../test_helper'

class WebSearchTest < Wurk::Test::UnitCase
  parallelize_me!

  # Members per seeding command (see #seed_queue / #seed_zset). The seed sizes
  # track production constants — SCAN_BUDGET is 20k, so the ZSET seed is 40k
  # members of ~250B — and one command carrying all of them is ~10MB of
  # protocol, enough for a server to drop the connection mid-write with EPIPE.
  # Batching keeps every command small at a cost of a few dozen round trips.
  SEED_CHUNK = 1_000

  # Sorted-set fixtures are scored this far OUT, never due. Search matches on
  # the payload, not the clock, and a due retry/schedule entry is what a
  # scheduled poller leaked from an earlier class in this worker's Redis DB
  # pops before the search runs — `retry` missing from
  # test_search_default_covers_every_store on main (run 34148124735, #522).
  NOT_DUE = 3600

  def setup
    super
    @ns = "wurksrch:#{Process.pid}:#{object_id}"
    @queue = "#{@ns}-q"
    @class_a = "JobAlpha@#{@ns}"
    @class_b = "JobBeta@#{@ns}"
    @needle = "marker-#{@ns}"
    @siblings = []
  end

  def teardown
    Wurk.redis do |c|
      c.call('DEL', "queue:#{@queue}")
      c.call('SREM', 'queues', @queue, *@siblings)
      cleanup_zset(c, 'retry')
      cleanup_zset(c, 'schedule')
      cleanup_zset(c, 'dead')
    end
  ensure
    super
  end

  def test_empty_substring_returns_no_hits
    hits = Wurk::Web::Search.new('').to_a

    assert_empty hits
  end

  def test_search_finds_queue_hit
    push_to_queue(@class_a, [@needle])
    push_to_queue(@class_b, ['no-match'])

    hits = Wurk::Web::Search.new(@needle, kinds: ['queues']).to_a

    assert_equal(
      { size: 1, kind: 'queue', name: @queue, klass: @class_a },
      { size: hits.size, kind: hits[0][:kind], name: hits[0][:name], klass: hits[0][:klass] }
    )
  end

  def test_search_finds_retry_hit
    jid = push_to_zset('retry', @class_a, [@needle])

    hits = Wurk::Web::Search.new(@needle, kinds: ['retry']).to_a

    assert_equal(
      { kind: 'retry', name: 'retry', jid: jid, score_class: Float },
      { kind: hits[0][:kind], name: hits[0][:name], jid: hits[0][:jid], score_class: hits[0][:score].class }
    )
  end

  # The filters on the set pages ignore case, so the search box does too.
  def test_search_ignores_case
    in_queue = push_bare_to_queue(@class_a, ['Net::ReadTimeout'])
    in_retry = push_bare_to_zset('retry', @class_a, ['net::readTIMEOUT'])

    hits = Wurk::Web::Search.new('NET::readtimeout', kinds: %w[queues retry]).to_a.select { |h| h[:klass] == @class_a }

    assert_equal [in_queue, in_retry].sort, hits.map { |h| h[:jid] }.sort
  end

  # Bytes another producer wrote that are not UTF-8 cannot be downcased.
  def test_search_reads_past_a_payload_that_is_not_utf8
    Wurk.redis { |c| c.call('RPUSH', "queue:#{@queue}", "{\"class\":\"\xFF\"}".b) }
    jid = push_bare_to_queue(@class_a, [@needle])

    assert_equal([jid], Wurk::Web::Search.new(@needle, kinds: ['queues']).to_a.map { |h| h[:jid] })
  end

  # Regression: SortedEntry is built from the raw JSON string, and JobRecord
  # only derived @queue from a pre-parsed Hash — so every retry/scheduled/dead
  # search hit reported `queue: nil` to the dashboard.
  def test_search_sorted_hit_carries_the_queue
    %w[retry schedule dead].each { |set| push_to_zset(set, @class_a, [@needle]) }

    queues = Wurk::Web::Search.new(@needle, kinds: %w[retry scheduled dead]).to_a.map { |h| h[:queue] }

    assert_equal [@queue] * 3, queues
  end

  def test_search_finds_scheduled_hit
    push_to_zset('schedule', @class_a, [@needle])

    hits = Wurk::Web::Search.new(@needle, kinds: ['scheduled']).to_a

    assert_equal 'scheduled', hits[0][:kind]
    assert_equal 'schedule', hits[0][:name]
  end

  def test_search_finds_dead_hit
    push_to_zset('dead', @class_a, [@needle])

    hits = Wurk::Web::Search.new(@needle, kinds: ['dead']).to_a

    assert_equal 'dead', hits[0][:kind]
    assert_equal 'dead', hits[0][:name]
  end

  def test_search_default_covers_every_store
    push_to_queue(@class_a, [@needle])
    push_to_zset('retry', @class_a, [@needle])
    push_to_zset('schedule', @class_a, [@needle])
    push_to_zset('dead', @class_a, [@needle])

    kinds = Wurk::Web::Search.new(@needle).to_a.map { |h| h[:kind] }.uniq.sort

    assert_equal %w[dead queue retry scheduled], kinds
  end

  def test_search_respects_limit
    5.times { push_to_zset('retry', @class_a, [@needle]) }

    hits = Wurk::Web::Search.new(@needle, kinds: ['retry'], limit: 2).to_a

    assert_equal 2, hits.size
  end

  # Stopping at `limit` with more hits left is a partial result like any
  # other bound — the UI must be told.
  def test_search_stopping_at_limit_with_more_hits_is_truncated
    3.times { push_to_zset('retry', @class_a, [@needle]) }

    search = Wurk::Web::Search.new(@needle, kinds: ['retry'], limit: 2)

    assert_equal 2, search.to_a.size
    assert_predicate search, :truncated?
  end

  def test_search_with_exactly_limit_hits_is_not_truncated
    2.times { push_to_zset('retry', @class_a, [@needle]) }

    search = Wurk::Web::Search.new(@needle, kinds: ['retry'], limit: 2)

    assert_equal 2, search.to_a.size
    refute_predicate search, :truncated?
  end

  # ZSCAN guarantees every element is returned at least once, not exactly
  # once (a rehash mid-scan repeats some). Replays the same member on two
  # pages to prove the hit is reported once.
  def test_search_drops_a_member_zscan_returns_twice
    push_to_zset('retry', @class_a, [@needle])
    real = Wurk.redis { |c| c.call('ZSCAN', 'retry', '0', 'COUNT', 1000) }[1]
    Thread.current[:wurk_capsule] = RepeatingZscan.new(Wurk.redis_pool, real)

    hits = Wurk::Web::Search.new(@needle, kinds: ['retry']).to_a

    assert_equal 1, hits.size
  ensure
    Thread.current[:wurk_capsule] = nil
  end

  def test_search_clamps_limit_to_max
    s = Wurk::Web::Search.new(@needle, limit: 99_999)

    assert_equal Wurk::Web::Search::MAX_LIMIT, s.limit
  end

  def test_search_invalid_kind_falls_back_to_defaults
    s = Wurk::Web::Search.new(@needle, kinds: ['bogus'])

    assert_equal Wurk::Web::Search::KINDS, s.kinds
  end

  def test_search_substring_no_match_returns_empty
    push_to_zset('retry', @class_a, ['something-else'])

    hits = Wurk::Web::Search.new('nope-not-here', kinds: ['retry']).to_a

    assert_empty(hits.select { |h| h[:klass] == @class_a })
  end

  # A full first page is not the end of the queue: here the only hit is the
  # first job of the second.
  def test_search_queue_pages_past_first_page
    seed_queue(Wurk::Web::Search::QUEUE_PAGE)
    Wurk.redis { |c| c.call('RPUSH', "queue:#{@queue}", Wurk.dump_json(bare_payload(@class_b, [@needle]))) }

    hits = Wurk::Web::Search.new(@needle, kinds: ['queues']).to_a

    assert_equal([@class_b], hits.map { |h| h[:klass] })
  end

  def test_search_small_queue_is_not_truncated
    push_to_queue(@class_a, [@needle])

    search = Wurk::Web::Search.new(@needle, kinds: ['queues'])
    search.to_a

    refute_predicate search, :truncated?
  end

  # A queue longer than the per-queue scan cap must stop early and flag
  # truncation rather than full-walk the LIST from a single keystroke.
  def test_search_truncates_queue_past_scan_cap
    seed_queue(Wurk::Web::Search::SCAN_LIMIT_PER_QUEUE + 1)

    search = Wurk::Web::Search.new("absent-#{@ns}", kinds: ['queues'])
    hits = search.to_a

    assert_empty(hits.select { |h| h[:name] == @queue })
    assert_predicate search, :truncated?
  end

  # A keystroke against a queue with thousands of non-matching jobs must never
  # full-walk the LIST: round trips stay bounded by the scan cap, not the
  # queue's real size. Thread-local Thread.current[:wurk_capsule] override (not
  # a global monkeypatch) so counting is safe under this class's parallelize_me!.
  #
  # Bounded against THIS test's queue key, never the request's total: the total
  # also carries one LLEN per member of the shared `queues` SET, which this test
  # does not own — a flat `2 + 100` failed at 104 on main (#522).
  def test_search_bounds_round_trips_on_a_huge_no_match_queue
    seed_queue(10_000)
    counter = RoundTripCounter.new(Wurk.redis_pool)
    Thread.current[:wurk_capsule] = counter

    search = Wurk::Web::Search.new("absent-#{@ns}", kinds: ['queues'])
    hits = search.to_a

    assert_empty hits
    assert_predicate search, :truncated?
    assert_queue_scan_capped(counter)
  ensure
    Thread.current[:wurk_capsule] = nil
  end

  # The same bound holds however many OTHER queues exist, including ones that
  # appear while the search runs: each sibling costs its own LLEN, and none of
  # them moves the cap on this test's queue.
  def test_search_queue_bound_ignores_sibling_queues
    seed_queue(10_000)
    @siblings = Array.new(20) { |i| "#{@ns}-sib-#{i}" }
    early, late = @siblings.each_slice(10).to_a
    Wurk.redis { |c| c.call('SADD', 'queues', *early) }
    counter = RoundTripCounter.new(Wurk.redis_pool)

    search = Wurk::Web::Search.new("absent-#{@ns}", kinds: ['queues'])
    hits = with_queues_added_during(late) do
      Thread.current[:wurk_capsule] = counter
      search.to_a
    end

    assert_empty hits
    assert_queue_scan_capped(counter)
    @siblings.each do |name|
      assert_operator counter.calls_against(Wurk::Keys.queue(name)).size, :<=, 1,
                      "an empty sibling queue costs at most its LLEN: #{name}"
    end
    assert(early.all? { |name| counter.calls_against(Wurk::Keys.queue(name)).any? },
           'siblings present when the search started must be scanned')
  ensure
    Thread.current[:wurk_capsule] = nil
  end

  # A no-match keystroke against a sorted set larger than the shared request
  # budget must stop at SCAN_BUDGET rather than ZSCAN the whole ZSET. Binds a
  # round-trip-counting capsule to this thread (not a global monkeypatch) so
  # counting is safe under this class's parallelize_me!.
  def test_search_bounds_scan_on_a_huge_no_match_sorted_set
    seed_size = 2 * Wurk::Web::Search::SCAN_BUDGET
    seed_zset('retry', seed_size)
    # Measured, not computed: ZSCAN's COUNT is a bucket hint, so a page carries
    # an arbitrary number of elements (Redis returns ~100 for COUNT 200 at this
    # size) and seed_size / ZSCAN_PAGE understates a real walk by ~2x.
    full_walk = count_zscan_pages('retry')
    counter = RoundTripCounter.new(Wurk.redis_pool)
    Thread.current[:wurk_capsule] = counter

    search = Wurk::Web::Search.new("absent-#{@ns}", kinds: ['retry'])
    hits = search.to_a

    assert_empty hits
    assert_predicate search, :truncated?
    # Strictly fewer round trips than walking the whole ZSET proves the scan
    # stops at the request budget, not at the set's real size.
    assert_operator counter.count, :<, full_walk
  ensure
    Thread.current[:wurk_capsule] = nil
  end

  # A few small pages, then full ones. Pages of 1,000 would save round trips, but one of
  # them can meet jobs of any size.
  def test_a_miss_reads_pages_of_two_hundred
    seed_queue(5_000)
    seed_zset('retry', 5_000)
    # Measured: how many entries a COUNT of 200 returns is up to the store.
    full_pages = count_zscan_pages('retry')
    counter = RoundTripCounter.new(Wurk.redis_pool)
    Thread.current[:wurk_capsule] = counter
    Wurk::Web::Search.new("absent-#{@ns}", kinds: %w[queues retry]).to_a

    assert_operator counter.calls_against(Wurk::Keys.queue(@queue)).size, :<=, 30
    assert_operator counter.calls_against('retry').size, :<=, full_pages + 4
  ensure
    Thread.current[:wurk_capsule] = nil
  end

  # Entries are as large as their arguments, so a count alone bounds nothing.
  def test_a_search_stops_after_so_many_bytes
    big = Wurk.dump_json(bare_payload(@class_a, ['x' * 330_000]))
    Wurk.redis do |c|
      c.call('SADD', 'queues', @queue)
      110.times { c.call('RPUSH', "queue:#{@queue}", big) }
      c.call('RPUSH', "queue:#{@queue}", Wurk.dump_json(bare_payload(@class_b, [@needle])))
    end
    search = Wurk::Web::Search.new(@needle, kinds: ['queues'])

    assert_empty(search.to_a.select { |hit| hit[:klass] == @class_b })
    assert_predicate search, :truncated?
  end

  # Queue payload with no enqueued_at / created_at exercises the nil sides
  # of `record.enqueued_at&.to_f` (line 115) and `record.created_at&.to_f`
  # (line 116) in queue_row.
  def test_search_queue_row_handles_missing_timestamps
    push_bare_to_queue(@class_a, [@needle])

    hits = Wurk::Web::Search.new(@needle, kinds: ['queues']).to_a

    assert_equal(
      { size: 1, enqueued_at: nil, created_at: nil },
      { size: hits.size, enqueued_at: hits[0][:enqueued_at], created_at: hits[0][:created_at] }
    )
  end

  # Sorted-set payload with no enqueued_at / created_at exercises the nil
  # sides of `entry.enqueued_at&.to_f` (line 128) and
  # `entry.created_at&.to_f` (line 129) in sorted_row.
  def test_search_sorted_row_handles_missing_timestamps
    push_bare_to_zset('retry', @class_a, [@needle])

    hits = Wurk::Web::Search.new(@needle, kinds: ['retry']).to_a

    assert_equal(
      { size: 1, enqueued_at: nil, created_at: nil },
      { size: hits.size, enqueued_at: hits[0][:enqueued_at], created_at: hits[0][:created_at] }
    )
  end

  private

  # Delegating pool that counts checkouts (one per `Wurk.redis` block) and
  # records every command as [command, key]. Doubles as its own
  # `Thread.current[:wurk_capsule]` binding (`#redis_pool` returns self) so a
  # test can measure round trips without a global monkeypatch.
  class RoundTripCounter
    attr_reader :count, :calls

    def initialize(pool)
      @pool = pool
      @count = 0
      @calls = []
    end

    def with
      @count += 1
      @pool.with { |conn| yield Recorder.new(conn, @calls) }
    end

    def calls_against(key) = @calls.select { |_, k| k == key }

    def redis_pool = self

    # Search only ever issues `call`; anything else should fail loudly here
    # rather than slip past the count.
    Recorder = Struct.new(:conn, :calls) do
      def call(*args, **, &)
        calls << [args[0].to_s.upcase, args[1]]
        conn.call(*args, **, &)
      end
    end
  end

  # Serves ZSCAN as two pages that both carry `page`, the shape Redis returns
  # when the set rehashes between cursor calls.
  class RepeatingZscan
    def initialize(pool, page)
      @pool = pool
      @page = page
    end

    def redis_pool = self

    def with
      @pool.with { |conn| yield Conn.new(conn, @page) }
    end

    Conn = Struct.new(:conn, :page) do
      def call(*args, **, &)
        return conn.call(*args, **, &) unless args[0].to_s.casecmp?('ZSCAN')

        [args[2] == '0' ? '7' : '0', page]
      end
    end
  end

  # One LLEN plus one LRANGE per QUEUE_PAGE up to SCAN_LIMIT_PER_QUEUE against
  # this test's queue — never proportional to its real size (10k would need
  # ~200 LRANGEs to full-walk) — and the queue list read exactly once.
  def assert_queue_scan_capped(counter)
    # Three more than fill the cap: pages start small.
    pages = (Wurk::Web::Search::SCAN_LIMIT_PER_QUEUE / Wurk::Web::Search::QUEUE_PAGE) + 3
    mine = counter.calls_against(Wurk::Keys.queue(@queue))

    assert_equal 1, mine.count { |cmd, _| cmd == 'LLEN' }, mine.inspect
    assert_operator mine.count { |cmd, _| cmd == 'LRANGE' }, :<=, pages, 'the scan must stop at the per-queue cap'
    assert_equal 1, counter.calls.count { |cmd, _| cmd == 'SMEMBERS' }, 'the queue list is read once'
  end

  # Runs the block while another thread SADDs `names` into the shared queue
  # list, the way an unrelated process would. The adder races the search on
  # purpose — the assertions must hold whichever adds land before the
  # SMEMBERS — and it has no capsule binding, so none of its round trips land
  # on the block's counter.
  def with_queues_added_during(names)
    started = ::Thread::Queue.new
    adder = Thread.new do
      started << true
      names.each { |name| Wurk.redis { |c| c.call('SADD', 'queues', name) } }
    end
    started.pop
    yield
  ensure
    adder&.join
  end

  # Bulk-seed a queue with `count` non-matching payloads so the scan-cap tests
  # can exceed SCAN_LIMIT_PER_QUEUE without thousands of calls.
  def seed_queue(count)
    payload = Wurk.dump_json(bare_payload(@class_a, ['filler']))
    Wurk.redis do |c|
      c.call('SADD', 'queues', @queue)
      Array.new(count, payload).each_slice(SEED_CHUNK) { |batch| c.call('RPUSH', "queue:#{@queue}", *batch) }
    end
  end

  # Bulk-seed a sorted set with `count` distinct non-matching members so the
  # scan-budget test can exceed SCAN_BUDGET without thousands of calls. A filler
  # class (not @class_a/@class_b) keeps teardown's cleanup_zset from ZREMing
  # them one-by-one; the worker's FLUSHDB clears them. Each payload carries a
  # unique jid, so no two members collide.
  def seed_zset(name, count)
    filler = "SearchFiller@#{@ns}"
    base = ::Time.now.to_f + NOT_DUE
    members = Array.new(count) { |i| [base + i, Wurk.dump_json(bare_payload(filler, ['filler']))] }
    Wurk.redis do |c|
      members.each_slice(SEED_CHUNK) { |batch| c.call('ZADD', name, *batch.flatten) }
    end
  end

  # ZSCAN pages needed to walk `name` end to end, at the page size the search
  # itself uses. Call before installing the RoundTripCounter — these round trips
  # are the baseline, not part of what's being measured.
  def count_zscan_pages(name)
    cursor = '0'
    pages = 0
    Wurk.redis do |c|
      loop do
        cursor, = c.call('ZSCAN', name, cursor, 'COUNT', Wurk::Web::Search::ZSCAN_PAGE)
        pages += 1
        break if cursor == '0'
      end
    end
    pages
  end

  def push_bare_to_queue(klass, args)
    payload = bare_payload(klass, args)
    Wurk.redis do |c|
      c.call('SADD', 'queues', @queue)
      c.call('LPUSH', "queue:#{@queue}", Wurk.dump_json(payload))
    end
    payload['jid']
  end

  def push_bare_to_zset(name, klass, args)
    payload = bare_payload(klass, args)
    Wurk.redis { |c| c.call('ZADD', name, (::Time.now.to_f + NOT_DUE).to_s, Wurk.dump_json(payload)) }
    payload['jid']
  end

  def bare_payload(klass, args)
    {
      'class' => klass,
      'args' => args,
      'queue' => @queue,
      'jid' => SecureRandom.hex(12),
      'retry_count' => 0
    }
  end

  def push_to_queue(klass, args)
    payload = job_payload(klass, args)
    Wurk.redis do |c|
      c.call('SADD', 'queues', @queue)
      c.call('LPUSH', "queue:#{@queue}", Wurk.dump_json(payload))
    end
    payload['jid']
  end

  def push_to_zset(name, klass, args)
    payload = job_payload(klass, args)
    Wurk.redis { |c| c.call('ZADD', name, (::Time.now.to_f + NOT_DUE).to_s, Wurk.dump_json(payload)) }
    payload['jid']
  end

  def job_payload(klass, args)
    {
      'class' => klass,
      'args' => args,
      'queue' => @queue,
      'jid' => SecureRandom.hex(12),
      'created_at' => ::Time.now.to_f,
      'enqueued_at' => ::Time.now.to_f,
      'retry_count' => 0
    }
  end

  def cleanup_zset(conn, key)
    conn.call('ZRANGEBYSCORE', key, '-inf', '+inf').each do |raw|
      parsed = begin
        Wurk.load_json(raw)
      rescue ::JSON::ParserError
        nil
      end
      next unless parsed.is_a?(Hash)
      next unless [@class_a, @class_b].include?(parsed['class'])

      conn.call('ZREM', key, raw)
    end
  end
end
