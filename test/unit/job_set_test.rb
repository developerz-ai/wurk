# frozen_string_literal: true

require_relative '../test_helper'
require 'securerandom'

# Drives Wurk::SortedSet + Wurk::JobSet against a real Redis sorted set.
#
# Parallel safety: every test operates on a per-instance ZSET named
# "retry-<pid>-<object_id>". Where `kill_all` writes to the global `dead`
# ZSET (because production `JobSet#kill_all` instantiates `DeadSet.new` with
# the canonical key), we track those payloads in `@dead_members` and ZREM
# them in teardown so we don't leak across runs.
class JobSetTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    super
    @ns           = "#{Process.pid}-#{object_id}"
    @set          = Wurk::RetrySet.new("retry-#{@ns}")
    @pool         = Wurk.configuration.redis_pool
    @dead_members = []
    @queues       = []
    @batches      = []
  end

  def teardown
    @pool.with do |c|
      c.call('UNLINK', @set.name)
      @dead_members.each { |m| c.call('ZREM', 'dead', m) }
      @batches.each { |bid| c.call('UNLINK', *Wurk::Batch.keys_for(bid)) }
      @queues.each do |q|
        c.call('DEL', "queue:#{q}")
        c.call('SREM', 'queues', q)
      end
    end
  ensure
    super
  end

  # --- SortedSet ---------------------------------------------------------

  def test_size_is_zcard
    add_member
    add_member

    assert_equal 2, @set.size
  end

  def test_clear_unlinks
    add_member

    assert @set.clear
    assert_equal 0, @set.size
  end

  def test_bomb_aliases_clear
    add_member

    assert @set.public_send(:💣)
    assert_equal 0, @set.size
    assert_equal Wurk::SortedSet.instance_method(:clear), Wurk::SortedSet.instance_method(:💣)
  end

  def test_default_name_is_retry
    assert_equal 'retry', Wurk::RetrySet.new.name
  end

  def test_as_json_returns_name
    assert_equal({ name: @set.name }, @set.as_json)
  end

  def test_includes_enumerable
    assert_includes Wurk::SortedSet.ancestors, Enumerable
  end

  # --- scan --------------------------------------------------------------

  def test_scan_yields_matching_entries
    jid = SecureRandom.hex(12)
    add_member(jid: jid, score: 42.0)
    yielded = []
    @set.scan(jid) { |entry| yielded << entry }

    assert_equal [jid], yielded.map(&:jid)
    assert_kind_of Wurk::SortedEntry, yielded.first
    assert_in_delta 42.0, yielded.first.score
  end

  def test_scan_returns_enumerator_without_block
    assert_kind_of Enumerator, @set.scan('nonexistent')
  end

  # E31: the Enumerator form used to yield raw [json, score] pairs, so
  # `scan('Foo').each(&:retry)` raised NoMethodError on an Array.
  def test_scan_enumerator_yields_sorted_entries
    jid = SecureRandom.hex(12)
    add_member(jid: jid)

    assert_equal [jid], @set.scan(jid).map(&:jid)
  end

  def test_scan_keeps_a_caller_supplied_glob
    add_member(jid: 'globAAAtail')
    add_member(jid: 'globBBBtail')
    add_member(jid: 'nomatch')

    assert_equal %w[globAAAtail globBBBtail], @set.scan('*"glob*tail"*').map(&:jid).sort
    assert_empty @set.scan('*AAA').to_a, 'a glob is passed through, not re-wrapped in *…*'
  end

  # ZSCAN returns a non-zero cursor (multi-page)
  # once the ZSET exceeds Redis's listpack encoding threshold
  # (zset-max-listpack-entries default 128), so the loop iterates without
  # breaking on the first page. SCAN may yield a member twice while the new
  # hashtable is still rehashing (documented Redis behaviour, and Sidekiq's
  # scan passes repeats through too), so the count is of distinct jids.
  def test_scan_spans_multiple_pages
    jids = Array.new(150) { |i| format('pagescan%03d', i) }
    jids.each_with_index { |jid, i| add_member(score: i.to_f, jid: jid) }

    yielded = @set.scan('pagescan', 10).map(&:jid)

    assert_equal jids, yielded.uniq.sort
  end

  # --- each --------------------------------------------------------------

  def test_each_yields_sorted_entries
    add_member
    entries = @set.to_a

    refute_empty entries
    assert_kind_of Wurk::SortedEntry, entries.first
  end

  def test_each_returns_reverse_score_order
    add_member(score: 100.0)
    add_member(score: 300.0)
    add_member(score: 200.0)
    scores = @set.to_a.map(&:score)

    assert_equal scores.sort.reverse, scores
  end

  # Each with no block returns an Enumerator
  # rather than iterating.
  def test_each_returns_enumerator_without_block
    assert_kind_of Enumerator, @set.each
  end

  # A first page that is exactly PAGE_SIZE full
  # forces a second ZRANGE page (slice.size < PAGE_SIZE is false), so the
  # loop increments the page counter instead of breaking.
  def test_each_pages_past_first_full_page
    total = Wurk::SortedSet::PAGE_SIZE + 5
    total.times { |i| add_member(score: i.to_f) }

    count = @set.each { |_e| }

    assert_equal total, count
    assert_equal total, @set.to_a.size
  end

  # E1: removing yielded entries shifts later ranks up; the fixed-offset pager
  # used to skip a page's worth per page (120 → 50 left behind).
  [Wurk::RetrySet, Wurk::ScheduledSet, Wurk::DeadSet].each do |klass|
    define_method(:"test_each_delete_empties_a_#{klass.name.split('::').last}") do
      set = klass.new("#{klass.name.split('::').last.downcase}-#{@ns}")
      @pool.with do |c|
        120.times { |i| c.call('ZADD', set.name, i, Wurk.dump_json(base_item('jid' => format('del%03d', i)))) }
      end
      seen = []
      set.each do |entry|
        seen << entry.jid
        entry.delete
      end

      assert_equal 0, set.size
      assert_equal 120, seen.uniq.size
    ensure
      @pool.with { |c| c.call('UNLINK', set.name) }
    end
  end

  # --- schedule ----------------------------------------------------------

  def test_schedule_zadds_payload
    message = base_item
    @set.schedule(::Time.now.to_f + 60, message)
    payload = Wurk.dump_json(message)

    refute_nil(@pool.with { |c| c.call('ZSCORE', @set.name, payload) })
  end

  # --- pop_each ----------------------------------------------------------

  def test_pop_each_drains_in_score_order
    private_set = test_private_set
    seed_private(private_set, [[200, 'b'], [100, 'a'], [300, 'c']])
    yielded = []
    private_job_set(private_set).pop_each { |value, score| yielded << [Wurk.load_json(value)['jid'], score] }

    assert_equal %w[a b c], yielded.map(&:first)
    assert_equal [100.0, 200.0, 300.0], yielded.map(&:last)
  ensure
    @pool.with { |c| c.call('DEL', private_set) }
  end
  # --- fetch -------------------------------------------------------------

  def test_fetch_by_numeric_score
    add_member(score: 1234.5)
    entries = @set.fetch(1234.5)

    refute_empty entries
    assert(entries.all? { |e| (e.score - 1234.5).abs < 0.0001 })
  end

  def test_fetch_by_time
    score = ::Time.now.to_f + 42
    add_member(score: score)
    entries = @set.fetch(::Time.at(score))

    refute_empty entries
  end

  def test_fetch_by_range
    score = 5_000.0 + rand(1_000)
    add_member(score: score)
    entries = @set.fetch((score - 1)..(score + 1))

    refute_empty entries
  end

  def test_fetch_filters_by_jid
    jid = SecureRandom.hex(12)
    add_member(score: 9999.0, jid: jid)
    add_member(score: 9999.0)

    entries = @set.fetch(9999.0, jid)

    assert_equal 1, entries.size
    assert_equal jid, entries.first.jid
  end

  # A bulk push gives every job of a slice one score, so a bracket can hold
  # thousands: only the job asked for is worth parsing.
  def test_finding_a_job_by_jid_parses_no_other_job_at_its_score
    jid = SecureRandom.hex(12)
    50.times { add_member(score: 9999.0) }
    add_member(score: 9999.0, jid: jid)

    assert_equal(1, parses { assert_equal [jid], @set.fetch(9999.0, jid).map(&:jid) })
    assert_equal(1, parses { assert_equal [jid], @set.fetch(9998..10_000, jid).map(&:jid) })
    assert_equal(1, parses { assert_equal [jid], @set.fetch_pairs([[9999.0, jid]]).map(&:jid) })
    assert_equal(1, parses { assert @set.delete_by_jid(9999.0, jid) })
    assert_equal(0, parses { assert_empty @set.fetch(9999.0, jid) })
  end

  # The jid in another job's args is that job's argument, not its identity.
  def test_a_job_that_only_mentions_the_jid_is_not_that_job
    jid = SecureRandom.hex(12)
    seed_private(@set.name, [[9999.0, SecureRandom.hex(12), { 'args' => [jid] }]])

    assert_empty @set.fetch(9999.0, jid)
    assert_empty @set.fetch_pairs([[9999.0, jid]])
    refute @set.delete_by_jid(9999.0, jid)
  end

  # Custom jids: each of these is written differently inside the payload.
  def test_finds_a_jid_that_json_escapes
    { 'say "hi"' => '"say \\"hi\\""', 'order/7' => '"order\\/7"', 'café' => '"caf\\u00e9"' }.each do |jid, written|
      @pool.with { |c| c.call('ZADD', @set.name, 9999.0, %({"class":"J","args":[],"jid":#{written}})) }

      assert_equal [jid], @set.fetch(9999.0, jid).map(&:jid)
      assert_equal [jid], @set.fetch_pairs([[9999.0, jid]]).map(&:jid)
      assert @set.delete_by_jid(9999.0, jid)
    end
  end

  def test_fetch_raises_on_bad_score
    assert_raises(ArgumentError) { @set.fetch('not a score') }
  end

  # --- fetch_pairs -------------------------------------------------------

  def test_fetch_pairs_resolves_every_pair_in_one_pipeline
    a = SecureRandom.hex(12)
    b = SecureRandom.hex(12)
    add_member(score: 1.0, jid: a)
    add_member(score: 1.0, jid: SecureRandom.hex(12))
    add_member(score: 2.0, jid: b)
    spy = Wurk::Test::CommandSpy.new(Wurk.redis_pool)
    Thread.current[:wurk_capsule] = spy

    found = @set.fetch_pairs([[1.0, a], [2.0, b], [3.0, a], [2.0, a]])

    assert_equal [a, b], found.map(&:jid)
    assert_equal 4, spy.count
    assert_empty @set.fetch_pairs([])
  ensure
    Thread.current[:wurk_capsule] = nil
  end

  # --- find_job ----------------------------------------------------------

  # Walks COUNT 1000 per ZSCAN rather than #scan's upstream default of 100.
  def test_find_job_scans_a_thousand_at_a_time
    jid = SecureRandom.hex(12)
    add_member(jid: jid)
    counts = []
    @set.define_singleton_method(:scan) do |match, count = 100, &blk|
      counts << count
      super(match, count, &blk)
    end

    assert_equal jid, @set.find_job(jid).jid
    assert_equal [1000], counts
  end

  def test_find_job_returns_entry_for_known_jid
    jid = SecureRandom.hex(12)
    add_member(jid: jid)

    entry = @set.find_job(jid)

    refute_nil entry
    assert_equal jid, entry.jid
  end

  def test_find_job_returns_nil_for_unknown_jid
    assert_nil @set.find_job('deadbeef' * 3)
  end

  # ZSCAN MATCH glob matches a payload because
  # the search string appears as a substring (here inside args), but that
  # entry's actual jid field differs, so the `return entry if ...` guard is
  # false and the scan continues — ultimately returning nil.
  def test_find_job_skips_substring_match_with_different_jid
    needle = SecureRandom.hex(12)
    decoy = base_item('jid' => SecureRandom.hex(12), 'args' => ["wraps-#{needle}-here"])
    payload = Wurk.dump_json(decoy)
    @pool.with { |c| c.call('ZADD', @set.name, 5.0, payload) }

    assert_nil @set.find_job(needle)
  end

  # --- delete_by_value ---------------------------------------------------

  def test_delete_by_value_removes_exact_payload
    payload = add_member

    assert @set.delete_by_value(@set.name, payload)
    assert_equal(0, @pool.with { |c| c.call('ZSCORE', @set.name, payload) }.to_i)
  end

  def test_delete_by_value_returns_false_for_missing
    refute @set.delete_by_value(@set.name, 'never-existed')
  end

  # --- delete_by_jid -----------------------------------------------------

  def test_delete_by_jid_removes_member
    jid = SecureRandom.hex(12)
    payload = add_member(score: 4242.0, jid: jid)

    assert @set.delete_by_jid(4242.0, jid)
    assert_equal(0, @pool.with { |c| c.call('ZSCORE', @set.name, payload) }.to_i)
  end

  def test_delete_aliases_delete_by_jid
    jid = SecureRandom.hex(12)
    add_member(score: 7777.0, jid: jid)

    assert @set.delete(7777.0, jid)
  end

  def test_delete_by_jid_returns_false_when_no_match
    refute @set.delete_by_jid(0.123, 'never')
  end

  # A single row sits at the
  # requested score, it parses cleanly, but its jid differs from the one we ask
  # to delete — so `next unless parsed && parsed['jid'] == jid` fires `next`,
  # the loop exhausts, and delete_by_jid returns false. (Equal-score ZREM
  # ordering is lexical-by-member, so a two-member variant couldn't guarantee
  # the non-matching row is visited first; one decoy row makes it certain.)
  def test_delete_by_jid_skips_parsed_row_with_different_jid
    score = 6161.0
    decoy = add_member(score: score) # random jid != the one we delete

    refute @set.delete_by_jid(score, SecureRandom.hex(12))
    refute_nil(@pool.with { |c| c.call('ZSCORE', @set.name, decoy) }, 'decoy must remain — no ZREM should have fired')
  end

  # --- remove_job --------------------------------------------------------

  def test_remove_job_via_entry
    payload = add_member
    entry = Wurk::SortedEntry.new(@set, 100.0, payload)

    assert @set.remove_job(entry)
  end

  # --- retry_all ---------------------------------------------------------

  def test_retry_all_drains_set_and_pushes_to_queues
    queue = unique_queue
    private_set = test_private_set
    rows = (0...3).map { |i| [10 + i, "ra-#{i}-#{@ns}", { 'queue' => queue }] }
    seed_private(private_set, rows)
    count = private_job_set(private_set).retry_all

    assert_equal 3, count
    assert_drained(private_set, into_queue: queue, expected: 3)
  ensure
    @pool.with { |c| c.call('DEL', private_set) }
  end

  # With reliable_push! an open outage circuit takes a push into memory. The
  # page is already out of the set by then, so a crash would lose it.
  def test_retry_all_behind_an_open_reliable_push_circuit_reaches_redis
    queue = unique_queue
    private_set = test_private_set
    seed_private(private_set, (0...3).map { |i| [10 + i, "rc-#{i}-#{@ns}", { 'queue' => queue }] })
    Wurk::Client.reliable_push!
    Wurk::Client::Buffered.reset!
    Wurk::Client::Buffered.circuit.trip(@pool)

    assert_equal 3, private_job_set(private_set).retry_all
    assert_equal 0, Wurk::Client::Buffered.buffer_size
    assert_drained(private_set, into_queue: queue, expected: 3)
  ensure
    Wurk::Client::Buffered.reset!
    @pool.with { |c| c.call('DEL', private_set) }
  end

  # Enumerable#take, which upstream's sets answer: a private helper of that
  # name used to shadow it.
  def test_take_is_enumerables
    private_set = test_private_set
    seed_private(private_set, (0...3).map { |i| [10 + i, "tk-#{i}-#{@ns}"] })

    assert_equal 2, private_job_set(private_set).take(2).size
  ensure
    @pool.with { |c| c.call('DEL', private_set) }
  end

  # K29: a job that re-fails straight back into the set (same jid, new bytes)
  # used to keep `until size.zero?` spinning, pinning the dashboard's Puma
  # thread. Each job is now retried once per call.
  def test_retry_all_retries_a_job_that_refails_at_once_only_once
    queue = unique_queue
    private_set = test_private_set
    seed_private(private_set, [[10, "rf-0-#{@ns}", { 'queue' => queue }], [11, "rf-1-#{@ns}", { 'queue' => queue }]])
    set = refailing_job_set(private_set)

    assert_equal 2, set.retry_all
    assert_equal(2, @pool.with { |c| c.call('LLEN', "queue:#{queue}") })
    assert_equal 2, set.size, 'the re-failed copies wait for the next retry_all'
  ensure
    @pool.with { |c| c.call('DEL', private_set, "queue:#{queue}") }
  end

  # K20 follow-up: one entry the push rejects (remove_job restores it and
  # re-raises) must not 500 "Retry All" with the rest of the set untouched.
  def test_retry_all_skips_a_rejected_entry_and_finishes_the_rest
    queue = unique_queue
    private_set = test_private_set
    rows = (0...3).map { |i| [10 + i, "rj-#{i}-#{@ns}", { 'queue' => queue }] }
    seed_private(private_set, rows)
    set = rejecting_job_set(private_set, "rj-1-#{@ns}") { raise ArgumentError, 'rejected by client' }
    reported = capture_handled_exceptions { assert_equal 2, set.retry_all }

    assert_equal(2, @pool.with { |c| c.call('LLEN', "queue:#{queue}") })
    assert_equal ["rj-1-#{@ns}"], set.map(&:jid), 'the rejected entry is back in the set'
    assert_equal [ArgumentError], reported.map(&:class)
  ensure
    @pool.with { |c| c.call('DEL', private_set, "queue:#{queue}") }
  end

  # A lost connection fails every later entry the same way, so it still raises.
  def test_retry_all_lets_a_connection_error_propagate
    private_set = test_private_set
    seed_private(private_set, [[10, "ce-0-#{@ns}"]])
    set = rejecting_job_set(private_set, "ce-0-#{@ns}") { raise RedisClient::ConnectionError, 'gone' }

    assert_raises(RedisClient::ConnectionError) { set.retry_all }
  ensure
    @pool.with { |c| c.call('DEL', private_set) }
  end

  # The batched path (no hooked per-entry method) holds the same three rules.
  def test_batched_retry_all_retries_a_job_that_refails_at_once_only_once
    queue = unique_queue
    private_set = test_private_set
    seed_private(private_set, [[10, "brf-0-#{@ns}", { 'queue' => queue }], [11, "brf-1-#{@ns}", { 'queue' => queue }]])
    pool = @pool
    refail = lambda do |job|
      next unless job['jid'].to_s.end_with?(@ns)

      pool.with { |c| c.call('ZADD', private_set, 500, Wurk.dump_json(job.merge('retry_count' => 9))) }
    end
    set = private_job_set(private_set)

    assert_equal(2, with_client_hook(refail) { set.retry_all })
    assert_equal(2, @pool.with { |c| c.call('LLEN', "queue:#{queue}") })
    assert_equal 2, set.size, 'the re-failed copies wait for the next retry_all'
  ensure
    @pool.with { |c| c.call('DEL', private_set, "queue:#{queue}") }
  end

  def test_batched_retry_all_skips_a_rejected_entry_and_finishes_the_rest
    queue = unique_queue
    private_set = test_private_set
    seed_private(private_set, (0...3).map { |i| [10 + i, "brj-#{i}-#{@ns}", { 'queue' => queue }] })
    set = private_job_set(private_set)
    reject = ->(job) { raise ArgumentError, 'rejected by client' if job['jid'] == "brj-1-#{@ns}" }
    reported = capture_handled_exceptions { assert_equal(2, with_client_hook(reject) { set.retry_all }) }

    assert_equal(2, @pool.with { |c| c.call('LLEN', "queue:#{queue}") })
    assert_equal ["brj-1-#{@ns}"], set.map(&:jid), 'the rejected entry is back in the set'
    assert_equal [ArgumentError], reported.map(&:class)
  ensure
    @pool.with { |c| c.call('DEL', private_set, "queue:#{queue}") }
  end

  def test_batched_retry_all_puts_the_page_back_and_raises_on_a_lost_connection
    queue = unique_queue
    private_set = test_private_set
    payloads = seed_private(private_set, (0...3).map { |i| [10 + i, "bce-#{i}-#{@ns}", { 'queue' => queue }] })
    set = private_job_set(private_set)
    lose = ->(job) { raise RedisClient::ConnectionError, 'gone' if job['jid'] == "bce-1-#{@ns}" }

    assert_raises(RedisClient::ConnectionError) { with_client_hook(lose) { set.retry_all } }
    assert_equal payloads.sort, @pool.with { |c| c.call('ZRANGE', private_set, 0, -1) }.sort
    assert_equal(0, @pool.with { |c| c.call('LLEN', "queue:#{queue}") })
  ensure
    @pool.with { |c| c.call('DEL', private_set, "queue:#{queue}") }
  end

  # Review of #917: the page's ZREMs run in one pipeline, then a miss falls
  # back to #delete_by_jid. When that fallback raises, the entries the
  # pipeline already removed must go back, or they are gone for good.
  def test_batched_take_puts_back_what_it_removed_when_a_fallback_raises
    private_set = test_private_set
    payloads = seed_private(private_set, (0...3).map { |i| [10 + i, "tkf-#{i}-#{@ns}"] })
    set = private_job_set(private_set)
    entries = set.to_a.sort_by(&:score)
    # Same jid, other bytes: its ZREM misses and the fallback runs.
    entries[1] = Wurk::SortedEntry.new(set, entries[1].score, "#{entries[1].value} ")
    set.define_singleton_method(:delete_by_jid) { |*| raise RedisClient::ConnectionError, 'gone' }

    assert_raises(RedisClient::ConnectionError) { set.send(:remove_page, entries) }
    assert_equal payloads.sort, @pool.with { |c| c.call('ZRANGE', private_set, 0, -1) }.sort
  ensure
    @pool.with { |c| c.call('DEL', private_set) }
  end

  # The same, with one fallback succeeding before a later one raises: the
  # job the first fallback removed must come back too.
  def test_batched_take_puts_back_an_earlier_fallback_when_a_later_one_raises
    private_set = test_private_set
    payloads = seed_private(private_set, (0...4).map { |i| [10 + i, "tkg-#{i}-#{@ns}"] })
    set = private_job_set(private_set)
    entries = set.to_a.sort_by(&:score)
    [1, 2].each { |i| entries[i] = Wurk::SortedEntry.new(set, entries[i].score, "#{entries[i].value} ") }
    real = set.method(:delete_by_jid)
    calls = 0
    set.define_singleton_method(:delete_by_jid) do |*a|
      (calls += 1) == 1 ? real.call(*a) : raise(RedisClient::ConnectionError, 'gone')
    end

    assert_raises(RedisClient::ConnectionError) { set.send(:remove_page, entries) }
    assert_equal 2, calls
    # Restored as the bytes read, which here carry the space that forced the miss.
    jids = @pool.with { |c| c.call('ZRANGE', private_set, 0, -1) }.map { |v| Wurk.load_json(v)['jid'] }

    assert_equal(payloads.map { |v| Wurk.load_json(v)['jid'] }.sort, jids.sort)
  ensure
    @pool.with { |c| c.call('DEL', private_set) }
  end

  def test_batched_retry_all_counts_a_job_middleware_halted_as_retried
    queue = unique_queue
    private_set = test_private_set
    seed_private(private_set, (0...2).map { |i| [10 + i, "bh-#{i}-#{@ns}", { 'queue' => queue }] })
    set = private_job_set(private_set)
    halt = ->(job) { :halt if job['jid'] == "bh-0-#{@ns}" }

    assert_equal(2, with_client_hook(halt) { set.retry_all })
    assert_equal 0, set.size
    assert_equal(1, @pool.with { |c| c.call('LLEN', "queue:#{queue}") })
  ensure
    @pool.with { |c| c.call('DEL', private_set, "queue:#{queue}") }
  end

  # A group whose write fails goes back whole and is reported; other queues'
  # groups still land.
  def test_batched_retry_all_puts_back_a_group_whose_write_fails
    good = unique_queue
    bad = unique_queue
    private_set = test_private_set
    rows = [[10, "bw-0-#{@ns}", { 'queue' => good }], [11, "bw-1-#{@ns}", { 'queue' => bad }],
            [12, "bw-2-#{@ns}", { 'queue' => bad }]]
    seed_private(private_set, rows)
    client = Wurk::Client.new
    client.define_singleton_method(:push_prepared) do |payloads|
      raise ArgumentError, 'refused' if payloads.first['queue'] == bad

      super(payloads)
    end
    set = private_job_set(private_set)
    count = nil
    reported = capture_handled_exceptions do
      Wurk::Client.define_singleton_method(:new) { |*| client }
      count = set.retry_all
    ensure
      Wurk::Client.singleton_class.remove_method(:new)
    end

    assert_equal 1, count
    assert_equal(1, @pool.with { |c| c.call('LLEN', "queue:#{good}") })
    assert_equal ["bw-1-#{@ns}", "bw-2-#{@ns}"], set.map(&:jid).sort
    assert_equal [ArgumentError], reported.map(&:class)
  ensure
    @pool.with { |c| c.call('DEL', private_set, "queue:#{good}", "queue:#{bad}") }
  end

  # Upstream's per-entry loop, against the batched one: the same jobs land in
  # the same queues with the same retry_count.
  def test_batched_retry_all_pushes_what_the_per_entry_path_pushes
    batched_q = unique_queue
    rows = ->(q) { (0...120).map { |i| [10 + i, "eq-#{i}-#{@ns}", { 'queue' => q, 'retry_count' => 3 }] } }
    batched_set = test_private_set
    seed_private(batched_set, rows.call(batched_q))
    per_entry_q = unique_queue
    per_entry_set = test_private_set
    seed_private(per_entry_set, rows.call(per_entry_q))

    assert_equal 120, private_job_set(batched_set).retry_all
    assert_equal 120, hooked_job_set(per_entry_set).retry_all
    pushed = lambda do |q|
      raw = @pool.with { |c| c.call('LRANGE', "queue:#{q}", 0, -1) }
      raw.map { |job| Wurk.load_json(job).except('enqueued_at', 'queue', 'created_at') }
    end

    assert_equal pushed.call(per_entry_q), pushed.call(batched_q)
  ensure
    @pool.with { |c| c.call('DEL', batched_set, per_entry_set) }
  end

  def test_kill_all_skips_an_entry_whose_kill_fails
    private_set = test_private_set
    payloads = seed_private(private_set, [[10, "kf-0-#{@ns}"], [11, "kf-1-#{@ns}"]])
    @dead_members.concat(payloads)
    set = hooked_job_set(private_set)
    failing = "kf-0-#{@ns}"
    set.define_singleton_method(:each) do |&blk|
      super() do |entry|
        entry.define_singleton_method(:remove_job) { raise ArgumentError, 'refused' } if entry.jid == failing
        blk.call(entry)
      end
    end
    count = nil
    reported = capture_handled_exceptions { count = set.kill_all(notify_failure: false) }

    assert_equal 1, count
    assert_equal [failing], set.map(&:jid), 'the failed entry stays in its set'
    assert_equal [ArgumentError], reported.map(&:class)
  ensure
    @pool.with { |c| c.call('DEL', private_set) }
  end

  # --- kill_all ----------------------------------------------------------

  def test_kill_all_moves_entries_to_dead
    private_set = test_private_set
    rows = (0...3).map { |i| [10 + i, "ka-#{i}-#{@ns}"] }
    payloads = seed_private(private_set, rows)
    count = private_job_set(private_set).kill_all
    @dead_members.concat(payloads)

    assert_equal 3, count
    assert_drained(private_set, into_dead: payloads)
  ensure
    @pool.with { |c| c.call('DEL', private_set) }
  end

  # notify_failure: true is `each(&:kill)`: one death-handler call per entry.
  def test_kill_all_notify_true_fires_death_handlers_per_entry
    private_set = seed_killable_set('kadh')

    with_death_handler do |received|
      private_job_set(private_set).kill_all(notify_failure: true)

      mine = received.select { |jid, _| jid.end_with?(@ns) }

      assert_equal 2, mine.size
      assert(mine.values.all? { |ex| ex.message == Wurk::DeadSet::API_KILL_MESSAGE })
    end
  ensure
    @pool.with { |c| c.call('DEL', private_set) } if private_set
  end

  # E7: Sidekiq 8 defaults notify_failure to false (spec §19.5); the
  # dashboard's Kill All used to fire every death handler once per job.
  def test_kill_all_defaults_to_no_death_handlers
    private_set = seed_killable_set('kadf')

    with_death_handler do |received|
      assert_equal 2, private_job_set(private_set).kill_all

      assert_empty(received.select { |jid, _| jid.end_with?(@ns) })
    end
  ensure
    @pool.with { |c| c.call('DEL', private_set) } if private_set
  end

  def test_kill_all_trims_the_dead_set_once
    private_set = seed_killable_set('kat')
    trims = count_dead_set_trims { private_job_set(private_set).kill_all }

    assert_equal 1, trims
  ensure
    @pool.with { |c| c.call('DEL', private_set) } if private_set
  end

  # --- bulk --------------------------------------------------------------

  def test_bulk_applies_each_action_to_the_entries_it_is_given
    queue = unique_queue
    rows = (0...3).map { |i| [10 + i, "bk-#{i}-#{@ns}", { 'queue' => queue, 'retry_count' => 3 }] }

    { retry: 2, add_to_queue: 3 }.each do |action, retry_count|
      @set.clear
      seed_private(@set.name, rows)

      assert_equal 2, @set.bulk(action, @set.first(2))
      assert_equal ["bk-0-#{@ns}"], @set.map(&:jid)
      pushed = @pool.with { |c| c.call('LRANGE', "queue:#{queue}", 0, 1) }

      assert_equal([retry_count], pushed.map { |raw| Wurk.load_json(raw)['retry_count'] }.uniq)
    end
    assert_equal 1, @set.bulk(:delete, @set.to_a)
    assert_equal 0, @set.size
  end

  # A job another process took since the entries were read is neither acted on
  # again nor counted.
  def test_bulk_counts_only_the_jobs_it_moved
    queue = unique_queue
    %i[retry add_to_queue delete kill].each do |action|
      payloads = seed_private(@set.name, (0...2).map { |i| [10 + i, "gone-#{i}-#{@ns}", { 'queue' => queue }] })
      @dead_members.concat(payloads)
      entries = @set.to_a
      @pool.with { |c| c.call('ZREM', @set.name, payloads.first) }

      assert_equal 1, @set.bulk(action, entries), action.to_s
    end
    assert_equal(2, @pool.with { |c| c.call('LLEN', "queue:#{queue}") })
  end

  def test_bulk_kill_fires_the_death_handlers_of_each_job
    set = private_job_set(seed_killable_set('bkdh'))

    with_death_handler do |received|
      set.bulk(:kill, set.to_a)

      assert_equal(2, received.count { |jid, _| jid.end_with?(@ns) })
    end
  end

  # A lock gem that drops a duplicate halts its push. The job is gone, as in
  # Sidekiq, so its batch must not go on waiting for it.
  def test_a_job_middleware_halts_on_the_batched_path_leaves_its_batch
    queue = unique_queue
    jids = (0...3).map { |i| "hb-#{i}-#{@ns}" }
    halt = ->(job) { :halt if job['jid'] == jids[1] }

    { retry_all: :retry_all.to_proc, bulk: ->(set) { set.bulk(:add_to_queue, set.to_a) } }.each do |name, act|
      bid = seed_batch("#{name}-#{@ns}", jids)
      seed_private(@set.name, jids.map.with_index { |jid, i| [10 + i, jid, { 'queue' => queue, 'bid' => bid }] })

      assert_equal(3, with_client_hook(halt) { act.call(@set) }, name.to_s)
      assert_equal [jids[0], jids[2]], @pool.with { |c| c.call('SMEMBERS', "b-#{bid}-jids") }.sort, name.to_s
      assert_equal 0, @set.size
    end
  end

  # Halted, but only to be pushed again for later: the job is still on its way,
  # so its batch goes on waiting and nothing is reported as dropped.
  def test_a_job_middleware_puts_off_on_the_batched_path_stays_in_its_batch
    jids = %W[po-0-#{@ns} po-1-#{@ns}]
    queue = unique_queue
    bid = seed_batch("po-#{@ns}", jids)
    seed_private(@set.name, jids.map.with_index { |jid, i| [10 + i, jid, { 'queue' => queue, 'bid' => bid }] })
    put_off = lambda do |job|
      next if job['jid'] != jids[1] || job['at']

      Wurk::Client.new.push(job.merge('at' => Time.now.to_f + 3600))
      :halt
    end

    assert_equal(2, with_client_hook(put_off) { @set.retry_all })
    assert_equal jids, @pool.with { |c| c.call('SMEMBERS', "b-#{bid}-jids") }.sort
    assert_equal 0, @set.size
    assert_equal(1, @pool.with { |c| c.call('LLEN', "queue:#{queue}") })
  ensure
    Wurk::ScheduledSet.new.scan(jids[1]).each(&:delete)
  end

  # When the batch cannot be told, the job is not gone after all.
  def test_a_halted_job_goes_back_when_its_batch_cannot_be_told
    seed_private(@set.name, (0...3).map { |i| [10 + i, "hr-#{i}-#{@ns}", { 'queue' => unique_queue }] })
    halt = ->(job) { :halt if job['jid'] == "hr-1-#{@ns}" }
    { RedisClient::ConnectionError => 3, RedisClient::CommandError => 1 }.each do |error, back|
      entries = @set.to_a.each do |entry|
        entry.define_singleton_method(:release_after_halted_push) { raise error, 'no batch' }
      end
      act = -> { with_client_hook(halt) { @set.bulk(:retry, entries) { |*| nil } } }
      error == RedisClient::ConnectionError ? assert_raises(error, &act) : act.call

      assert_equal back, @set.size, error.name
      assert_includes @set.map(&:jid), "hr-1-#{@ns}"
    end
  end

  # Every job of a failed group is named, where a sweep reports the group once.
  def test_bulk_yields_the_jobs_an_action_failed_for
    queue = unique_queue
    seed_private(@set.name, (0...3).map { |i| [10 + i, "bf-#{i}-#{@ns}", { 'queue' => queue }] })
    reject = ->(job) { raise ArgumentError, 'rejected by client' if job['jid'] == "bf-1-#{@ns}" }
    failed = []
    count = with_client_hook(reject) do
      @set.bulk(:retry, @set.to_a) { |entries, error| failed.concat(entries.map { |e| [e.jid, error.message] }) }
    end

    assert_equal 2, count
    assert_equal [["bf-1-#{@ns}", 'rejected by client']], failed
    assert_equal ["bf-1-#{@ns}"], @set.map(&:jid)
  end

  # sidekiq-unique-jobs releases a job's lock from the per-entry removal, which
  # a page would go around.
  def test_bulk_takes_each_entry_through_a_hooked_removal
    set = hooked_job_set(seed_killable_set('bkhk'))
    removed = []
    set.define_singleton_method(:remove_job) { |entry| super(entry).tap { removed << entry.jid } }

    assert_equal 2, set.bulk(:kill, set.to_a)
    assert_equal ["bkhk-0-#{@ns}", "bkhk-1-#{@ns}"], removed.sort
    assert_equal 0, set.size
  end

  def test_kill_all_notify_false_skips_death_handlers
    private_set = seed_killable_set('kanf')

    with_death_handler do |received|
      private_job_set(private_set).kill_all(notify_failure: false)

      assert_empty(received.select { |jid, _| jid.end_with?(@ns) })
    end
  ensure
    @pool.with { |c| c.call('DEL', private_set) } if private_set
  end

  private

  def assert_drained(set_name, into_queue: nil, expected: nil, into_dead: nil)
    assert_equal(0, @pool.with { |c| c.call('ZCARD', set_name) })
    assert_equal(expected, @pool.with { |c| c.call('LLEN', "queue:#{into_queue}") }) if into_queue

    Array(into_dead).each { |p| refute_nil(@pool.with { |c| c.call('ZSCORE', 'dead', p) }) }
  end

  # An open batch waiting for `jids`; returns its bid.
  def seed_batch(bid, jids)
    @batches << bid
    @pool.with do |c|
      c.call('HSET', "b-#{bid}", 'total', jids.size, 'pending', jids.size, 'created_at', '1700000000.0')
      c.call('SADD', "b-#{bid}-jids", *jids)
    end
    bid
  end

  # Payloads parsed on this thread while the block runs.
  def parses(&)
    methods = []
    TracePoint.new(:call) { |tp| methods << tp.method_id }.enable(target_thread: Thread.current, &)
    methods.count(:load_json)
  end

  def add_member(score: 100.0, jid: nil)
    jid ||= SecureRandom.hex(12)
    item = base_item('jid' => jid)
    payload = Wurk.dump_json(item)
    @pool.with { |c| c.call('ZADD', @set.name, score, payload) }
    payload
  end

  def base_item(extra = {})
    {
      'class' => 'JobSetTestJob',
      'args' => [],
      'queue' => 'default',
      'jid' => SecureRandom.hex(12),
      'created_at' => Time.now.to_f
    }.merge(extra)
  end

  # Seed a (score, jid[, extra]) triple-list into a private ZSET. Returns
  # the raw JSON payloads in input order so callers can assert on them.
  def seed_private(set_name, rows)
    payloads = rows.map do |row|
      _score, jid, extra = row
      Wurk.dump_json(base_item({ 'jid' => jid }.merge(extra || {})))
    end
    @pool.with do |c|
      rows.zip(payloads).each { |(score, _jid, _e), payload| c.call('ZADD', set_name, score, payload) }
    end
    payloads
  end

  def private_job_set(set_name)
    Class.new(Wurk::JobSet) { define_method(:initialize) { super(set_name) } }.new
  end

  # A private set with #remove_job overridden, the way a gem hooks it: its
  # retry_all takes SortedEntry#retry per entry, where the helpers below hook.
  def hooked_job_set(set_name)
    Class.new(Wurk::JobSet) do
      define_method(:initialize) { super(set_name) }
      define_method(:remove_job) { |entry| super(entry) }
    end.new
  end

  # Client middleware calling `hook` with each job, for the batched
  # retry_all's fault tests. `hook` returning :halt drops the job.
  class HookMiddleware
    class << self
      attr_accessor :hook
    end

    def call(_worker, job, _queue, _pool)
      return nil if HookMiddleware.hook&.call(job) == :halt

      yield
    end
  end

  def with_client_hook(hook, &)
    mutex = Wurk::Test::GLOBAL_STATE_MUTEX
    return install_client_hook(hook, &) if mutex.owned?

    mutex.synchronize { install_client_hook(hook, &) }
  end

  def install_client_hook(hook)
    HookMiddleware.hook = hook
    Wurk.configuration.client_middleware.add(HookMiddleware)
    yield
  ensure
    Wurk.configuration.client_middleware.remove(HookMiddleware)
    HookMiddleware.hook = nil
  end

  # A private set whose entries, once retried, land straight back in the set
  # with a bumped retry_count — what a job that raises on its first line does
  # between two pages of a retry_all.
  def refailing_job_set(set_name)
    pool = @pool
    set = hooked_job_set(set_name)
    set.define_singleton_method(:each) do |&blk|
      super() do |entry|
        entry.define_singleton_method(:retry) do
          super()
          refailed = Wurk.load_json(value).merge('retry_count' => (item['retry_count'] || 0) + 1)
          pool.with { |c| c.call('ZADD', set_name, score + 100, Wurk.dump_json(refailed)) }
        end
        blk.call(entry)
      end
    end
    set
  end

  # A private set whose entry `jid` fails its retry the way a rejected push
  # does: removed, then the push raises inside remove_job (which restores it).
  def rejecting_job_set(set_name, jid, &failure)
    set = hooked_job_set(set_name)
    set.define_singleton_method(:each) do |&blk|
      super() do |entry|
        entry.define_singleton_method(:retry) { send(:remove_job, &failure) } if entry.jid == jid
        blk.call(entry)
      end
    end
    set
  end

  # Errors JobSet reports through handle_exception, from this test's sets only
  # (the handler list is process-global and this class is parallel).
  def capture_handled_exceptions
    reported = []
    handler = ->(ex, ctx, _cfg) { reported << ex if ctx[:context].to_s.include?(@ns) }
    Wurk::Test::GLOBAL_STATE_MUTEX.synchronize do
      Wurk.configuration.error_handlers << handler
      yield
    ensure
      Wurk.configuration.error_handlers.delete(handler)
    end
    reported
  end

  def test_private_set
    "wurktest-jobset-#{@ns}-#{rand(1_000_000)}"
  end

  # Two-entry private set whose jids end with @ns so handler captures can be
  # filtered. Returns the set name; payloads are tracked for dead cleanup.
  def seed_killable_set(prefix)
    private_set = test_private_set
    rows = (0...2).map { |i| [10 + i, "#{prefix}-#{i}-#{@ns}"] }
    @dead_members.concat(seed_private(private_set, rows))
    private_set
  end

  # Registers a jid-keyed capture handler for the block — keyed by jid
  # because the handler list is process-global and this class is parallel.
  def with_death_handler
    received = {}
    handler = ->(job, ex) { received[job['jid']] = ex }
    Wurk.configuration.death_handlers << handler
    yield received
  ensure
    Wurk.configuration.death_handlers.delete(handler)
  end

  # Counts DeadSet#trim calls on every DeadSet built during the block.
  def count_dead_set_trims
    trims = 0
    original_new = Wurk::DeadSet.method(:new)
    Wurk::Test::GLOBAL_STATE_MUTEX.synchronize do
      Wurk::DeadSet.define_singleton_method(:new) do |*args|
        original_new.call(*args).tap do |dead|
          dead.define_singleton_method(:trim) do |**kw|
            trims += 1
            super(**kw)
          end
        end
      end
      yield
    ensure
      Wurk::DeadSet.singleton_class.send(:remove_method, :new)
    end
    trims
  end

  def unique_queue
    q = "js-q-#{@ns}-#{@queues.size}"
    @queues << q
    q
  end
end
