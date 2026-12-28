# frozen_string_literal: true

require_relative '../test_helper'

class LuaTest < Wurk::Test::UnitCase
  parallelize_me!

  # Last ARGV of every batch script: the `EXPIRE ... NX` seconds each one
  # stamps on the keys it can create.
  TTL = Wurk::Batch::DEFAULT_EXPIRY_SECONDS
  OVERFLOW = Wurk::Metrics::Deaths::OVERFLOW

  LIB = File.expand_path('../../lib', __dir__)

  def setup
    super
    @pool = Wurk::RedisPool.new(size: 1, url: Wurk::Test.redis_url, timeout: 2, name: 'lua-test')
    @ns   = "luatest:#{Process.pid}:#{object_id}"
    @pool.with { |c| Wurk::Lua::Loader.script_load_all(c) }
  end

  def teardown
    @pool.with do |c|
      cursor = '0'
      loop do
        cursor, keys = c.call('SCAN', cursor, 'MATCH', "#{@ns}:*", 'COUNT', 500)
        c.call('DEL', *keys) unless keys.empty?
        break if cursor == '0'
      end
    end
    @pool.disconnect!
  ensure
    super
  end

  # --- registry shape ------------------------------------------------

  def test_scripts_registry_holds_expected_keys
    assert_equal(
      %i[zpopbyscore reliable_schedule_promote scheduled_claim scheduled_settle
         reliable_requeue requeue_unit reclaim_orphan
         batch_push batch_schedule batch_ack_success batch_ack_failed batch_ack_complete batch_invalidate
         batch_append_callback batch_clear_death batch_hold batch_kid_done batch_remove_jobs batch_delete
         batch_link_child callback_publish callback_recover callback_scan_checkpoint
         callback_plan_reserve callback_plan_prepare callback_plan_progress callback_plan_finish callback_root_publish
         terminal_claim terminal_death_ack terminal_due terminal_register terminal_replay terminal_settle
         fast_delete_window release_if_owner leader_campaign cron_claim_fire sidekiq_cron_claim
         limiter_register limiter_list_sweep
         limiter_concurrent_acquire limiter_concurrent_release limiter_concurrent_status
         limiter_bucket_acquire limiter_window_acquire limiter_window_status limiter_leaky_acquire
         limiter_points_acquire limiter_points_refund
         status_write debounce throttle_slot queue_slot fetch_slot fetch_first refresh_slots
         flow_create flow_advance flow_fail flow_abandon
         unique_jobs_queue_and_lock unique_jobs_queue unique_jobs_lock unique_jobs_unlock unique_jobs_delete
         unique_jobs_delete_by_digest unique_jobs_delete_job_by_digest unique_jobs_delete_job_from_set
         unique_jobs_refresh unique_jobs_release unique_jobs_reap
         unique_jobs_claim unique_jobs_abandon_enqueue unique_jobs_primed_ttl count_death kill_page].sort,
      Wurk::Lua::SCRIPTS.keys.sort
    )
  end

  def test_scripts_registry_is_frozen
    assert_predicate Wurk::Lua::SCRIPTS, :frozen?, 'SCRIPTS must be frozen to prevent mutation'
  end

  def test_every_script_source_is_a_non_empty_string
    Wurk::Lua::SCRIPTS.each do |name, src|
      assert_kind_of String, src, "#{name} source must be a String"
      refute_empty src, "#{name} source must not be empty"
    end
  end

  def test_shas_match_sha1_of_each_source
    Wurk::Lua::SCRIPTS.each do |name, src|
      expected = Digest::SHA1.hexdigest(src)

      assert_equal expected, Wurk::Lua::SHAS[name],
                   "#{name} SHA must equal SHA1(source)"
    end
  end

  def test_shas_is_frozen
    assert_predicate Wurk::Lua::SHAS, :frozen?, 'SHAS must be frozen'
  end

  # A registered script with no caller under lib/ is a phantom registration:
  # dead Lua shipped in every process and a SHA kept warm for nothing.
  # :zpopbyscore is exempt: Scheduled::Enq::LUA_ZPOPBYSCORE is public surface per
  # spec §16, though Enq now claims instead of popping.
  # lib/wurk/lua.rb is excluded — it declares the inline names as SCRIPTS
  # hash keys — and so is lib/wurk/lua/loader.rb: it consumes SCRIPTS
  # generically (SCRIPTS.fetch / SOURCE_LIST / script_load_all /
  # load_missing), so neither can ever prove a caller exists.
  def test_every_registered_script_has_a_ruby_caller_under_lib
    excluded = [File.join(LIB, 'wurk', 'lua.rb'), File.join(LIB, 'wurk', 'lua', 'loader.rb')]
    sources = Dir.glob(File.join(LIB, '**', '*.rb'))
                 .reject { |path| excluded.include?(path) }
                 .map { |path| File.read(path) }
    orphaned = (Wurk::Lua::SCRIPTS.keys - [:zpopbyscore]).reject { |name| sources.any? { |src| src.match?(/:#{name}\b/) } }

    assert_empty orphaned, "no :name caller under lib/ for: #{orphaned.sort.join(', ')}"
  end

  # --- scheduled_claim ---------------------------------------------------

  def test_scheduled_claim_leases_due_members_without_removing_them
    set_key = "#{@ns}:sched"
    Wurk.redis do |c|
      c.call('ZADD', set_key, 100, 'old', 200, 'mid', 900, 'future')
      seconds, micros = c.call('TIME')
      claimed = Wurk::Lua::Loader.eval_cached(c, :scheduled_claim, keys: [set_key], argv: [500, 60, 1])

      assert_equal ['old'], claimed
      assert_equal %w[mid future old], c.call('ZRANGE', set_key, 0, -1)
      assert_in_delta seconds.to_f + (micros.to_f / 1_000_000) + 60, c.call('ZSCORE', set_key, 'old').to_f, 5
    end
  end

  def test_scheduled_claim_returns_empty_when_nothing_is_due
    set_key = "#{@ns}:sched-empty"
    Wurk.redis do |c|
      c.call('ZADD', set_key, 900, 'future')

      assert_empty Wurk::Lua::Loader.eval_cached(c, :scheduled_claim, keys: [set_key], argv: [500, 60, 10])
    end
  end

  # --- zpopbyscore: verbatim from sidekiq-free.md §1.8 ---------------
  #
  # Wire-compat sanity check. Any whitespace edit changes the SHA and
  # forces all production processes to re-upload on first call. The exact
  # bytes below come from docs/target/sidekiq-free.md §1.8.

  def test_zpopbyscore_matches_spec_verbatim
    expected = <<~LUA
      local key, now = KEYS[1], ARGV[1]
      local jobs = redis.call("zrange", key, "-inf", now, "byscore", "limit", 0, 1)
      if jobs[1] then
        redis.call("zrem", key, jobs[1])
        return jobs[1]
      end
    LUA

    assert_equal expected, Wurk::Lua::ZPOPBYSCORE
  end

  # --- execution against real Redis ---------------------------------

  def test_zpopbyscore_pops_oldest_due_job
    set_key = "#{@ns}:retry"
    @pool.with do |c|
      c.call('ZADD', set_key, 100, 'jobA', 200, 'jobB', 300, 'jobC')
      result = Wurk::Lua::Loader.eval_cached(c, :zpopbyscore, keys: [set_key], argv: [250])

      assert_equal 'jobA', result
      assert_equal 2, c.call('ZCARD', set_key)
    end
  end

  def test_zpopbyscore_returns_nil_when_no_jobs_due
    set_key = "#{@ns}:retry"
    @pool.with do |c|
      c.call('ZADD', set_key, 1000, 'jobFuture')
      result = Wurk::Lua::Loader.eval_cached(c, :zpopbyscore, keys: [set_key], argv: [500])

      assert_nil result
      assert_equal 1, c.call('ZCARD', set_key)
    end
  end

  def test_reliable_schedule_promote_moves_due_jobs_to_their_queues
    sset = "#{@ns}:schedule"
    qset = "#{@ns}:queues"
    @pool.with do |c|
      c.call('ZADD', sset, 100, '{"queue":"alpha","jid":"a"}', 150, '{"queue":"beta","jid":"b"}',
             900, '{"queue":"alpha","jid":"future"}')
      count = Wurk::Lua::Loader.eval_cached(
        c, :reliable_schedule_promote,
        keys: [sset, qset, "#{@ns}:dead", "#{@ns}:deaths"],
        argv: [500, "#{@ns}:queue:", 1_700_000_000_000, 500, 500, OVERFLOW]
      )

      assert_equal 2, count
      assert_equal 1, c.call('LLEN', "#{@ns}:queue:alpha")
      assert_equal 1, c.call('LLEN', "#{@ns}:queue:beta")
      assert_equal 1, c.call('ZCARD', sset)
      assert_equal 2, c.call('SCARD', qset)
      c.call('DEL', "#{@ns}:queue:alpha", "#{@ns}:queue:beta")
    end
  end

  # Promotion stamps a fresh integer `enqueued_at` (ARGV[3]) — a scheduled job
  # arriving on an immediate queue must carry the promotion instant, matching
  # the default Ruby scheduler's push restamp (spec §7.1). The original stored
  # member is ZREM'd verbatim; the pushed copy keeps its original bytes and only
  # has its top-level `enqueued_at` string-patched in (never a full cjson re-encode).
  def test_reliable_schedule_promote_stamps_fresh_enqueued_at
    sset = "#{@ns}:schedule"
    qset = "#{@ns}:queues"
    now_ms = 1_700_000_000_000
    @pool.with do |c|
      c.call('ZADD', sset, 100, '{"queue":"alpha","jid":"a"}')
      Wurk::Lua::Loader.eval_cached(
        c, :reliable_schedule_promote, keys: [sset, qset, "#{@ns}:dead", "#{@ns}:deaths"],
                                       argv: [500, "#{@ns}:queue:", now_ms, 500, 500, OVERFLOW]
      )
      promoted = Wurk.load_json(c.call('LRANGE', "#{@ns}:queue:alpha", 0, -1).first)

      assert_equal now_ms, promoted['enqueued_at']
      assert_kind_of Integer, promoted['enqueued_at']
      assert_equal 'a', promoted['jid']
      c.call('DEL', "#{@ns}:queue:alpha")
    end
  end

  # Regression: promotion patches only `enqueued_at`, never a cjson round-trip —
  # cjson maps args to Lua doubles, dropping precision past 2^53 and reformatting
  # 15+ digit ints to scientific notation. Insert branch: schedule members are
  # stored with no `enqueued_at`, so it is inserted while args stay byte-for-byte.
  def test_reliable_schedule_promote_preserves_large_int_args_on_insert
    sset = "#{@ns}:schedule"
    big  = 9_007_199_254_740_993     # 2^53 + 1: not representable as an IEEE double
    snow = 1_533_231_640_038_055_945 # 19-digit snowflake id
    @pool.with do |c|
      c.call('ZADD', sset, 100, %({"class":"J","args":[#{big},#{snow}],"queue":"alpha","jid":"a"}))
      promote(c, sset)
      raw = c.call('LRANGE', "#{@ns}:queue:alpha", 0, -1).first

      assert_includes raw, snow.to_s, 'snowflake id must not reformat to scientific notation'
      assert_equal [big, snow], Wurk.load_json(raw)['args'], 'big int args must survive verbatim'
      c.call('DEL', "#{@ns}:queue:alpha")
    end
  end

  # Replace branch: retry members carry an `enqueued_at`; promotion swaps a fresh
  # stamp in place (exactly one key, no duplicate) while a large int arg stays exact.
  def test_reliable_schedule_promote_preserves_large_int_args_on_replace
    sset = "#{@ns}:schedule"
    big  = 9_007_199_254_740_993
    @pool.with do |c|
      c.call('ZADD', sset, 100, %({"class":"R","args":[#{big}],"queue":"beta","jid":"b","enqueued_at":1600000000000}))
      promote(c, sset)
      raw = c.call('LRANGE', "#{@ns}:queue:beta", 0, -1).first

      assert_equal [big], Wurk.load_json(raw)['args'], 'big int arg must survive verbatim'
      assert_equal 1_700_000_000_000, Wurk.load_json(raw)['enqueued_at'], 'stamp must be replaced in place'
      assert_equal 1, raw.scan('"enqueued_at"').size, 'replace must not leave a duplicate key'
      c.call('DEL', "#{@ns}:queue:beta")
    end
  end

  # A job arg is user data: a hash in it that happens to carry an
  # `enqueued_at` key, ahead of the top-level one or without it, keeps its value.
  # Key order is the producer's (a stock Sidekiq client writes its own), so the
  # top-level key can sit anywhere.
  def test_reliable_schedule_promote_restamps_only_the_top_level_enqueued_at
    sset = "#{@ns}:schedule"
    members = [
      '{"class":"R","args":[{"enqueued_at":5,"nested":{"enqueued_at":6}}],' \
      '"queue":"beta","jid":"a","enqueued_at":1600000000000}',
      %({"enqueued_at":1600000000000,"class":"R","args":[{"enqueued_at":5}],"queue":"beta","jid":"b"}),
      '{"class":"R","args":[{"enqueued_at":5},"x\\\\",{"enqueued_at":7}],"queue":"beta","jid":"c"}',
      '{"class":"R","args":["{\\"enqueued_at\\":5}",{"k\\"":[{"enqueued_at":8}]}],' \
      '"queue":"beta","enqueued_at":1.5e12,"jid":"d"}'
    ]
    @pool.with do |c|
      members.each_with_index { |m, i| c.call('ZADD', sset, 100 + i, m) }
      promote(c, sset)
      jobs = c.call('LRANGE', "#{@ns}:queue:beta", 0, -1).map { |raw| Wurk.load_json(raw) }.sort_by { |j| j['jid'] }

      assert_equal([1_700_000_000_000] * 4, jobs.map { |j| j['enqueued_at'] })
      assert_equal [{ 'enqueued_at' => 5, 'nested' => { 'enqueued_at' => 6 } }], jobs[0]['args']
      assert_equal [{ 'enqueued_at' => 5 }], jobs[1]['args']
      assert_equal [{ 'enqueued_at' => 5 }, 'x\\', { 'enqueued_at' => 7 }], jobs[2]['args']
      assert_equal ['{"enqueued_at":5}', { 'k"' => [{ 'enqueued_at' => 8 }] }], jobs[3]['args']
      c.call('DEL', "#{@ns}:queue:beta")
    end
  end

  # K6: a poison member scored below a valid one used to abort the script at
  # the same member on every sweep. It must land in dead (scored `now`) while
  # the valid member behind it still promotes.
  def test_reliable_schedule_promote_moves_poison_members_to_dead_and_continues
    sset = "#{@ns}:retry"
    dead = "#{@ns}:dead"
    poison = ['not json {', '42', '{"jid":"noq"}', '{"queue":7,"jid":"numq"}', '{"queue":null,"jid":"nullq"}']
    @pool.with do |c|
      poison.each_with_index { |m, i| c.call('ZADD', sset, 10 + i, m) }
      c.call('ZADD', sset, 100, '{"queue":"alpha","jid":"ok"}')

      assert_equal 6, promote(c, sset)
      assert_equal 0, c.call('ZCARD', sset)
      assert_equal(['ok'], c.call('LRANGE', "#{@ns}:queue:alpha", 0, -1).map { |raw| Wurk.load_json(raw)['jid'] })
      assert_equal poison.sort, c.call('ZRANGE', dead, 0, -1).sort
      assert_equal([500.0], poison.map { |m| c.call('ZSCORE', dead, m).to_f }.uniq)
      assert_equal({ '["unknown","unknown"]' => '5' }, c.call('HGETALL', "#{@ns}:deaths"))
    end
  end

  # The script counts its kills as lua/count_death.lua does: by class when the
  # payload names one (an empty `wrapped` falls back to `class`), into the
  # overflow field once the hash is full, and on the field Ruby would write, so
  # a pair Ruby already counted is never sent to overflow.
  def test_reliable_schedule_promote_counts_its_kills_by_class_up_to_the_cap
    sset = "#{@ns}:retry"
    @pool.with do |c|
      c.call('HSET', "#{@ns}:deaths", Wurk::Metrics::Deaths.field('class' => 'A/B'), 1)
      c.call('ZADD', sset, 10, '{"class":"A","jid":"1"}', 11, '{"class":"A","jid":"2"}',
             12, '{"wrapped":"","class":"W","jid":"3"}', 13, '{"class":"B","jid":"4"}',
             14, '{"class":"A/B","jid":"5"}')

      assert_equal 5, promote(c, sset, max_series: 3)
      assert_equal({ '["unknown","A\\/B"]' => '2', '["unknown","A"]' => '2', '["unknown","W"]' => '1',
                     OVERFLOW => '1' }, c.call('HGETALL', "#{@ns}:deaths"))
    end
  end

  # A count Redis refuses must not stop the ZREM, or the member is buried again
  # on every sweep and, since `retry` drains first, starves `schedule`.
  def test_reliable_schedule_promote_buries_even_when_the_count_is_refused
    sset = "#{@ns}:retry"
    @pool.with do |c|
      c.call('SET', "#{@ns}:deaths", 'not a hash')
      c.call('ZADD', sset, 10, 'not json {')

      assert_equal 1, promote(c, sset)
      assert_equal 0, c.call('ZCARD', sset)
      assert_equal ['not json {'], c.call('ZRANGE', "#{@ns}:dead", 0, -1)
    end
  end

  def test_batch_push_increments_counters_jids_and_queue
    bkey  = "#{@ns}:b-x"
    jids  = "#{@ns}:b-x-jids"
    list  = "#{@ns}:queue:default"
    qset  = "#{@ns}:queues"
    @pool.with do |c|
      Wurk::Lua::Loader.eval_cached(
        c, :batch_push,
        keys: [bkey, jids, list, qset, "#{@ns}:b-x-died", "#{@ns}:dead-batches"],
        argv: ['default', 'JID1', '{"jid":"JID1"}', 'x', TTL]
      )

      assert_equal '1', c.call('HGET', bkey, 'total')
      assert_equal '1', c.call('HGET', bkey, 'pending')
      assert_equal 1, c.call('SISMEMBER', jids, 'JID1')
      assert_equal 1, c.call('LLEN', list)
      assert_equal 1, c.call('SISMEMBER', qset, 'default')
      c.call('DEL', list)
    end
  end

  # SADD-guard idempotency: re-pushing a jid already in the live set (a retry
  # or scheduled promotion re-enqueueing a job that never left the batch) must
  # re-LPUSH the payload but must NOT recount total/pending — else pending
  # inflates past the acks and :success never fires (spec §2.3/§2.5).
  def test_batch_push_repush_of_live_jid_does_not_recount
    bkey = "#{@ns}:b-rp"
    jids = "#{@ns}:b-rp-jids"
    list = "#{@ns}:queue:default"
    qset = "#{@ns}:queues"
    keys = [bkey, jids, list, qset, "#{@ns}:b-rp-died", "#{@ns}:dead-batches"]
    argv = ['default', 'JID1', '{"jid":"JID1"}', 'rp', TTL]
    @pool.with do |c|
      2.times { Wurk::Lua::Loader.eval_cached(c, :batch_push, keys: keys, argv: argv) }

      assert_equal '1', c.call('HGET', bkey, 'total'), 're-push must not recount total'
      assert_equal '1', c.call('HGET', bkey, 'pending'), 're-push must not recount pending'
      assert_equal 1, c.call('SCARD', jids)
      assert_equal 2, c.call('LLEN', list), 're-push must still re-enqueue the payload'
      c.call('DEL', list)
    end
  end

  # The guard must not over-suppress: distinct jids each register once. Guards
  # §2.3 re-entrancy — `batch.jobs { ... }` adding siblings grows total.
  def test_batch_push_counts_each_distinct_jid
    bkey = "#{@ns}:b-dj"
    jids = "#{@ns}:b-dj-jids"
    list = "#{@ns}:queue:default"
    qset = "#{@ns}:queues"
    died = "#{@ns}:b-dj-died"
    dead = "#{@ns}:dead-batches"
    @pool.with do |c|
      %w[A B].each do |jid|
        Wurk::Lua::Loader.eval_cached(
          c, :batch_push, keys: [bkey, jids, list, qset, died, dead],
                          argv: ['default', jid, %({"jid":"#{jid}"}), 'dj', TTL]
        )
      end

      assert_equal '2', c.call('HGET', bkey, 'total')
      assert_equal '2', c.call('HGET', bkey, 'pending')
      assert_equal 2, c.call('SCARD', jids)
      c.call('DEL', list)
    end
  end

  # BATCH_SCHEDULE registers a scheduled-in-batch job at creation: counts
  # total/pending (SADD guard), SADDs the jid live, and ZADDs the payload onto
  # `schedule` — so `total` moves even though nothing hits a queue yet.
  def test_batch_schedule_registers_counts_jid_and_zadds
    sched = "#{@ns}:schedule"
    bkey  = "#{@ns}:b-s"
    jids  = "#{@ns}:b-s-jids"
    @pool.with do |c|
      Wurk::Lua::Loader.eval_cached(
        c, :batch_schedule, keys: [sched, bkey, jids], argv: ['1700000000.5', '{"jid":"JID1"}', 'JID1', TTL]
      )

      assert_equal '1', c.call('HGET', bkey, 'total')
      assert_equal '1', c.call('HGET', bkey, 'pending')
      assert_equal 1, c.call('SISMEMBER', jids, 'JID1')
      assert_equal '{"jid":"JID1"}', c.call('ZRANGE', sched, 0, -1).first
      assert_in_delta 1_700_000_000.5, c.call('ZSCORE', sched, '{"jid":"JID1"}').to_f, 0.001
      c.call('DEL', sched)
    end
  end

  # Same SADD-guard idempotency as batch_push: a jid already live re-ZADDs the
  # payload (a promotion that rescheduled, say) but must not recount.
  def test_batch_schedule_repush_of_live_jid_does_not_recount
    sched = "#{@ns}:schedule"
    bkey  = "#{@ns}:b-sr"
    jids  = "#{@ns}:b-sr-jids"
    argv  = ['1700000000', '{"jid":"JID1"}', 'JID1', TTL]
    @pool.with do |c|
      2.times { Wurk::Lua::Loader.eval_cached(c, :batch_schedule, keys: [sched, bkey, jids], argv: argv) }

      assert_equal '1', c.call('HGET', bkey, 'total'), 're-schedule must not recount total'
      assert_equal '1', c.call('HGET', bkey, 'pending'), 're-schedule must not recount pending'
      assert_equal 1, c.call('SCARD', jids)
      assert_equal 1, c.call('ZCARD', sched)
      c.call('DEL', sched)
    end
  end

  # #212: pushing a jid found in the died set is a manual retry of a dead
  # job — it rejoins the live set without recounting (total/pending already
  # include it), and draining the died set clears the death mark so a later
  # full drain can fire :success.
  def test_batch_push_dead_jid_rejoins_live_set_without_recount
    bkey = "#{@ns}:b-dr"
    jids = "#{@ns}:b-dr-jids"
    died = "#{@ns}:b-dr-died"
    dead = "#{@ns}:dead-batches"
    list = "#{@ns}:queue:default"
    @pool.with do |c|
      c.call('HSET', bkey, 'total', 1, 'pending', 1, 'death', 1)
      c.call('SADD', died, 'JID1')
      c.call('ZADD', dead, 1, 'dr')

      Wurk::Lua::Loader.eval_cached(
        c, :batch_push,
        keys: [bkey, jids, list, "#{@ns}:queues", died, dead],
        argv: ['default', 'JID1', '{"jid":"JID1"}', 'dr', TTL]
      )

      assert_equal '1', c.call('HGET', bkey, 'total')
      assert_equal '1', c.call('HGET', bkey, 'pending')
      assert_equal 1, c.call('SISMEMBER', jids, 'JID1')
      assert_equal 0, c.call('SCARD', died)
      assert_nil c.call('HGET', bkey, 'death'), 'death suppression must clear when died drains'
      assert_nil c.call('ZSCORE', dead, 'dr'), 'bid must leave dead-batches'
      assert_equal 1, c.call('LLEN', list)
      c.call('DEL', list)
    end
  end

  def test_batch_push_dead_jid_keeps_death_mark_while_other_dead_jids_remain
    bkey = "#{@ns}:b-dp"
    jids = "#{@ns}:b-dp-jids"
    died = "#{@ns}:b-dp-died"
    dead = "#{@ns}:dead-batches"
    list = "#{@ns}:queue:default"
    @pool.with do |c|
      c.call('HSET', bkey, 'total', 2, 'pending', 2, 'death', 1)
      c.call('SADD', died, 'JID1', 'JID2')
      c.call('ZADD', dead, 1, 'dp')

      Wurk::Lua::Loader.eval_cached(
        c, :batch_push,
        keys: [bkey, jids, list, "#{@ns}:queues", died, dead],
        argv: ['default', 'JID1', '{"jid":"JID1"}', 'dp', TTL]
      )

      assert_equal %w[JID2], c.call('SMEMBERS', died)
      assert_equal '1', c.call('HGET', bkey, 'death'), 'death mark must persist while a dead jid remains'
      refute_nil c.call('ZSCORE', dead, 'dp'), 'bid must stay in dead-batches'
      c.call('DEL', list)
    end
  end

  def test_batch_ack_success_decrements_pending_only_for_known_jid
    bkey = "#{@ns}:b-y"
    jids = "#{@ns}:b-y-jids"
    @pool.with do |c|
      c.call('HSET', bkey, 'total', 2, 'pending', 2)
      c.call('SADD', jids, 'A', 'B')

      assert_equal [1, 1, 1, 0], ack_success(c, "#{@ns}:b-y", 'A')
      assert_equal '1', c.call('HGET', bkey, 'pending')

      # A jid that is no longer live removed nothing but still reports the
      # batch's current state — the re-run re-drive reads it.
      assert_equal [0, 1, 1, 0], ack_success(c, "#{@ns}:b-y", 'ZZZ')
      assert_equal '1', c.call('HGET', bkey, 'pending')
    end
  end

  def test_batch_ack_success_reports_pending_child_batches
    base = "#{@ns}:b-yk"
    @pool.with do |c|
      c.call('HSET', base, 'total', 1, 'pending', 1)
      c.call('SADD', "#{base}-jids", 'A')
      c.call('SADD', "#{base}-pkids", 'child')

      assert_equal [1, 0, 0, 1], ack_success(c, base, 'A')
    end
  end

  # A straggler acking into a deleted batch must never look drained, or the
  # recovery fire would resurrect the hash.
  def test_batch_ack_success_reports_a_missing_batch_as_not_drained
    @pool.with do |c|
      _removed, _pending, live, kids = ack_success(c, "#{@ns}:b-ygone", 'A')

      assert_equal(-1, live)
      assert_equal(-1, kids)
      assert_equal 0, c.call('EXISTS', "#{@ns}:b-ygone")
    end
  end

  # A retry that finally succeeds clears the jid from the failed set and
  # decrements failures (currently-failing count converges).
  def test_batch_ack_success_clears_prior_failure
    bkey = "#{@ns}:b-yf"
    jids = "#{@ns}:b-yf-jids"
    failed = "#{@ns}:b-yf-failed"
    @pool.with do |c|
      c.call('HSET', bkey, 'total', 1, 'pending', 1, 'failures', 1)
      c.call('SADD', jids, 'A')
      c.call('SADD', failed, 'A')

      Wurk::Lua::Loader.eval_cached(c, :batch_ack_success, keys: [bkey, jids, failed, "#{bkey}-pkids"], argv: ['A'])

      assert_equal '0', c.call('HGET', bkey, 'failures')
      assert_equal 0, c.call('SISMEMBER', failed, 'A')
    end
  end

  # Transient failure: records the jid and bumps failures only on first add.
  def test_batch_ack_failed_records_currently_failing_idempotently
    bkey = "#{@ns}:b-fail"
    failed = "#{@ns}:b-fail-failed"
    keys = [bkey, failed, "#{@ns}:b-fail-jids"]
    @pool.with do |c|
      c.call('HSET', bkey, 'total', 1, 'pending', 1, 'failures', 0)
      c.call('SADD', keys.last, 'A')

      Wurk::Lua::Loader.eval_cached(c, :batch_ack_failed, keys: keys, argv: ['A', TTL])
      Wurk::Lua::Loader.eval_cached(c, :batch_ack_failed, keys: keys, argv: ['A', TTL])

      assert_equal '1', c.call('HGET', bkey, 'failures')
      assert_equal 1, c.call('SISMEMBER', failed, 'A')
    end
  end

  def test_batch_ack_complete_records_death_and_signals_first
    bkey   = "#{@ns}:b-d"
    jids   = "#{@ns}:b-d-jids"
    died   = "#{@ns}:b-d-died"
    failed = "#{@ns}:b-d-failed"
    @pool.with do |c|
      c.call('HSET', bkey, 'total', 2, 'pending', 2, 'failures', 0)
      c.call('SADD', jids, 'A', 'B')

      live, died_n, first = Wurk::Lua::Loader.eval_cached(
        c, :batch_ack_complete, keys: [bkey, jids, died, failed, "#{bkey}-pkids"], argv: ['A', TTL]
      )

      assert_equal 1, live
      assert_equal 1, died_n
      assert_equal 1, first
      # A job that dies without a prior transient failure leaves `failures`
      # untouched and lands in `died` only — not `failed` (spec §2.8).
      assert_equal '0', c.call('HGET', bkey, 'failures')
      assert_equal 1, c.call('SISMEMBER', died, 'A')
      assert_equal 0, c.call('SISMEMBER', failed, 'A')

      _live, _died_n, second_first = Wurk::Lua::Loader.eval_cached(
        c, :batch_ack_complete, keys: [bkey, jids, died, failed, "#{bkey}-pkids"], argv: ['B', TTL]
      )

      assert_equal 0, second_first
    end
  end

  # A job that was failing (in the failed set) then dies moves out of
  # currently-failing: failures decrements and the jid leaves the failed set.
  def test_batch_ack_complete_clears_prior_failure_on_death
    bkey   = "#{@ns}:b-df"
    jids   = "#{@ns}:b-df-jids"
    died   = "#{@ns}:b-df-died"
    failed = "#{@ns}:b-df-failed"
    @pool.with do |c|
      c.call('HSET', bkey, 'total', 1, 'pending', 1, 'failures', 1)
      c.call('SADD', jids, 'A')
      c.call('SADD', failed, 'A')

      Wurk::Lua::Loader.eval_cached(c, :batch_ack_complete, keys: [bkey, jids, died, failed, "#{bkey}-pkids"],
                                                            argv: ['A', TTL])

      assert_equal '0', c.call('HGET', bkey, 'failures')
      assert_equal 0, c.call('SISMEMBER', failed, 'A')
      assert_equal 1, c.call('SISMEMBER', died, 'A')
    end
  end

  # Spec §12: cancelled jobs count as successes, so they must still ack out
  # of the live set — invalidating may only flag the batch, never drop jids.
  def test_batch_invalidate_flags_hash_and_keeps_jids
    bkey = "#{@ns}:b-z"
    jids = "#{@ns}:b-z-jids"
    @pool.with do |c|
      c.call('HSET', bkey, 'total', 3, 'pending', 3)
      c.call('SADD', jids, 'A', 'B', 'C')

      assert_equal 1, Wurk::Lua::Loader.eval_cached(c, :batch_invalidate, keys: [bkey], argv: [])
      assert_equal 3, c.call('SCARD', jids)
      assert_equal '1', c.call('HGET', bkey, 'invalidated')
    end
  end

  def test_batch_invalidate_refuses_a_missing_batch
    @pool.with do |c|
      assert_equal 0, Wurk::Lua::Loader.eval_cached(c, :batch_invalidate, keys: ["#{@ns}:b-zgone"], argv: [])
      assert_equal 0, c.call('EXISTS', "#{@ns}:b-zgone")
    end
  end

  def test_batch_hold_counts_pending_once_per_sentinel
    base = "#{@ns}:b-h"
    @pool.with do |c|
      c.call('HSET', base, 'pending', 0)

      assert_equal 1, hold(c, base, 'hold:x')
      assert_equal 0, hold(c, base, 'hold:x')
      assert_equal '1', c.call('HGET', base, 'pending')
      assert_equal %w[hold:x], c.call('SMEMBERS', "#{base}-jids")
      assert_operator c.call('TTL', "#{base}-jids"), :>, 0
    end
  end

  def test_batch_kid_done_removes_the_child_and_reports_parent_state
    base = "#{@ns}:b-p"
    @pool.with do |c|
      c.call('HSET', base, 'pending', 0)
      c.call('SADD', "#{base}-pkids", 'k1', 'k2')

      assert_equal [0, 0, 1], kid_done(c, base, 'k1')
      assert_equal [0, 0, 0], kid_done(c, base, 'k2')
      assert_equal [0, 0, 0], kid_done(c, base, 'k2'), 'a re-run still reports the drained parent'
    end
  end

  def test_batch_kid_done_reports_a_missing_parent_as_not_drained
    @pool.with { |c| assert_equal [0, -1, -1], kid_done(c, "#{@ns}:b-pgone", 'k1') }
  end

  def test_batch_remove_jobs_moves_counters_by_the_jids_actually_removed
    base = "#{@ns}:b-r"
    @pool.with do |c|
      c.call('HSET', base, 'total', 3, 'pending', 3, 'failures', 1)
      c.call('SADD', "#{base}-jids", 'A', 'B', 'C')
      c.call('SADD', "#{base}-failed", 'B')

      assert_equal [2, 1, 1, 0], remove_jobs(c, base, 'A', 'B', 'NOPE')
      assert_equal %w[1 1 0], c.call('HMGET', base, 'total', 'pending', 'failures')
      assert_equal [0, 1, 1, 0], remove_jobs(c, base, 'A')
    end
  end

  def test_batch_delete_detaches_from_parent_and_tags
    child  = "#{@ns}:b-dc"
    parent = "#{@ns}:b-dp"
    tag    = "#{@ns}:tags:t"
    @pool.with do |c|
      c.call('HSET', child, 'total', 1)
      c.call('SADD', "#{child}-jids", 'A')
      c.call('HSET', parent, 'pending', 0)
      c.call('SADD', "#{parent}-kids", 'dc')
      c.call('SADD', "#{parent}-pkids", 'dc')
      c.call('SADD', tag, 'dc', 'other')
      c.call('ZADD', "#{@ns}:batches", 1, 'dc')

      result = Wurk::Lua::Loader.eval_cached(
        c, :batch_delete,
        keys: [child, "#{child}-jids", "#{@ns}:batches", "#{@ns}:dead-batches",
               parent, "#{parent}-jids", "#{parent}-pkids", "#{parent}-kids", tag],
        argv: ['dc', 2, '1']
      )

      assert_equal [0, 0, 0], result
      assert_equal 0, c.call('EXISTS', child, "#{child}-jids")
      assert_equal 0, c.call('SCARD', "#{parent}-kids")
      assert_equal %w[other], c.call('SMEMBERS', tag)
      assert_equal 0, c.call('ZCARD', "#{@ns}:batches")
    end
  end

  # Same event, same target, different options are three different callbacks —
  # dedup must key on the whole triple or it swallows legitimate registrations.
  def test_batch_append_callback_appends_distinct_triples
    bkey = "#{@ns}:b-cb1"
    @pool.with do |c|
      c.call('HSET', bkey, 'total', 0)

      [['success', 'A', {}], ['success', 'B', {}], ['success', 'A', { 'shard' => 1 }]].each do |entry|
        append_callback(c, bkey, entry)
      end

      assert_equal [['success', 'A', {}], ['success', 'B', {}], ['success', 'A', { 'shard' => 1 }]],
                   callbacks(c, bkey)
    end
  end

  # The seeded list is Ruby's `to_json` (what first flush writes) and so is
  # each appended entry, so a byte-for-byte entry comparison is the dedup.
  def test_batch_append_callback_skips_an_identical_triple
    bkey = "#{@ns}:b-cb2"
    entry = ['success', 'A', { 'shard' => 1 }]
    @pool.with do |c|
      c.call('HSET', bkey, 'callbacks', JSON.generate([entry]))

      50.times { append_callback(c, bkey, entry) }

      assert_equal [entry], callbacks(c, bkey)
    end
  end

  def test_batch_append_callback_returns_the_fired_flag_for_a_skipped_triple
    bkey = "#{@ns}:b-cb3"
    entry = ['success', 'A', {}]
    @pool.with do |c|
      c.call('HSET', bkey, 'callbacks', JSON.generate([entry]), 'success', '1')

      assert_equal '1', append_callback(c, bkey, entry)
    end
  end

  def test_batch_append_callback_refuses_a_new_triple_past_the_cap
    bkey = "#{@ns}:b-cb4"
    full = Array.new(Wurk::Batch::CALLBACKS_MAX) { |i| ['success', "C#{i}", {}] }
    @pool.with do |c|
      c.call('HSET', bkey, 'callbacks', JSON.generate(full))

      assert_equal(-2, append_callback(c, bkey, ['success', 'OVERFLOW', {}]))
      assert_equal full, callbacks(c, bkey)
    end
  end

  # The cap counts entries, not calls: a triple already in the list needs no
  # room, so a full list still answers it with the fired flag rather than -2.
  def test_batch_append_callback_still_dedups_at_the_cap
    bkey = "#{@ns}:b-cb5"
    full = Array.new(Wurk::Batch::CALLBACKS_MAX) { |i| ['success', "C#{i}", {}] }
    @pool.with do |c|
      c.call('HSET', bkey, 'callbacks', JSON.generate(full))

      assert_nil append_callback(c, bkey, full.last)
      assert_equal Wurk::Batch::CALLBACKS_MAX, callbacks(c, bkey).size
    end
  end

  # E30: the append must splice the stored text, never cjson round-trip it —
  # that rewrote 17-digit integers as doubles, `[]` as `{}` and escaped `/`,
  # in every entry already there, not just the new one.
  def test_batch_append_callback_preserves_stored_entries_byte_for_byte
    bkey = "#{@ns}:b-cb-exact"
    first = ['complete', 'A', { 'id' => 12_345_678_901_234_567, 'list' => [], 'url' => 'a/b', 'e' => '"q\\' }]
    second = ['success', 'B', { 'id' => 98_765_432_109_876_543, 'empty' => {}, 'nested' => [[]] }]
    @pool.with do |c|
      c.call('HSET', bkey, 'callbacks', JSON.generate([first]))

      append_callback(c, bkey, second)

      assert_equal JSON.generate([first, second]), c.call('HGET', bkey, 'callbacks')
      assert_equal [first, second], callbacks(c, bkey)
    end
  end

  def test_batch_append_callback_starts_an_empty_or_missing_array
    @pool.with do |c|
      ['[]', ''].each_with_index do |seed, i|
        bkey = "#{@ns}:b-cb-seed#{i}"
        c.call('HSET', bkey, 'callbacks', seed)
        append_callback(c, bkey, ['success', 'A', { 'x' => [] }])

        assert_equal '[["success","A",{"x":[]}]]', c.call('HGET', bkey, 'callbacks')
      end
    end
  end

  # -1 (gone) and -2 (capped) are distinct sentinels; the caller raises on one
  # and logs on the other.
  def test_batch_append_callback_refuses_a_missing_batch_hash
    @pool.with do |c|
      assert_equal(-1, append_callback(c, "#{@ns}:b-cb-gone", ['success', 'A', {}]))
    end
  end

  private

  def append_callback(conn, bkey, entry, max: Wurk::Batch::CALLBACKS_MAX)
    Wurk::Lua::Loader.eval_cached(conn, :batch_append_callback,
                                  keys: [bkey], argv: [JSON.generate(entry), entry[0], max])
  end

  def callbacks(conn, bkey)
    JSON.parse(conn.call('HGET', bkey, 'callbacks'))
  end

  def ack_success(conn, base, jid)
    Wurk::Lua::Loader.eval_cached(conn, :batch_ack_success,
                                  keys: [base, "#{base}-jids", "#{base}-failed", "#{base}-pkids"], argv: [jid])
  end

  def hold(conn, base, sentinel)
    Wurk::Lua::Loader.eval_cached(conn, :batch_hold, keys: [base, "#{base}-jids"], argv: [sentinel, TTL])
  end

  def kid_done(conn, base, child)
    Wurk::Lua::Loader.eval_cached(conn, :batch_kid_done,
                                  keys: [base, "#{base}-jids", "#{base}-pkids"], argv: [child])
  end

  def remove_jobs(conn, base, *jids)
    Wurk::Lua::Loader.eval_cached(conn, :batch_remove_jobs,
                                  keys: [base, "#{base}-jids", "#{base}-failed", "#{base}-pkids"], argv: jids)
  end

  def promote(conn, sset, now_ms = 1_700_000_000_000, max_series: 500)
    Wurk::Lua::Loader.eval_cached(
      conn, :reliable_schedule_promote,
      keys: [sset, "#{@ns}:queues", "#{@ns}:dead", "#{@ns}:deaths"],
      argv: [500, "#{@ns}:queue:", now_ms, 500, max_series, OVERFLOW]
    )
  end
end
