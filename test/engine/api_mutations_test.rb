# frozen_string_literal: true

require_relative '../engine_test_helper'

# Drives the Web UI mutation endpoints (issue #102, spec §25.4) against the
# booted dummy app and real Redis: retry/delete/kill/add_to_queue/clear across the
# retry, scheduled, and dead sets plus per-queue clear/delete.
#
# Like ApiEndpointsTest we talk to the engine via Rack::Test and read
# `last_response` directly.
#
# Intra-class serial: many tests POST `/wurk/api/<set>/all/<cmd>`, and those
# endpoints drain the *global* retry/scheduled/dead zsets (wire-compat with
# Sidekiq — we can't namespace them per test). A parallel `test_all_retry_*`
# can therefore re-enqueue another test's pushed jid before that test's
# `test_all_kill_*` calls kill, so kill drains an empty zset and the jid lands
# in a queue instead of dead. Exposed by COVERAGE-mode timing (CI failure on
# #209) but pre-existing. Cross-class parallelism via minitest-parallel_fork
# is unaffected — each worker still gets its own Redis DB.
class ApiMutationsTest < Wurk::Test::EngineCase
  def setup
    super
    # SameOriginGuard 403s unsafe methods lacking this header; a same-origin SPA
    # fetch always sends it, so default it for every mutation in this suite.
    header 'Sec-Fetch-Site', 'same-origin'
    @ns = "wurkmut:#{::Process.pid}:#{object_id}"
    @queue = "#{@ns}-q"
    @class_name = "ApiMutationJob@#{@ns}"
  end

  def teardown
    ::Wurk.redis do |conn|
      conn.call('DEL', "queue:#{@queue}")
      conn.call('SREM', 'queues', @queue)
      conn.call('SREM', ::Wurk::Keys::PAUSED_SET, @queue)
      cleanup_zset(conn, 'retry')
      cleanup_zset(conn, 'schedule')
      cleanup_zset(conn, 'dead')
    end
    ::Wurk::Web.reset_config!
  ensure
    super
  end

  # --- Retries: single ----------------------------------------------------

  def test_retry_single_reenqueues_job
    score, jid = push_to_zset('retry')
    post "/wurk/api/retries/#{ekey(score, jid)}", { cmd: 'retry' }

    assert_ok
    assert_equal 1, json_body[:count]
    assert_empty fetch_set('retry')
    assert queue_has_jid?(jid), 'expected job re-enqueued onto its queue'
  end

  def test_delete_single_removes_from_retry_set
    score, jid = push_to_zset('retry')
    post "/wurk/api/retries/#{ekey(score, jid)}", { cmd: 'delete' }

    assert_ok
    assert_empty fetch_set('retry')
    refute queue_has_jid?(jid), 'delete must not re-enqueue'
  end

  def test_kill_single_moves_to_dead_set
    score, jid = push_to_zset('retry')
    post "/wurk/api/retries/#{ekey(score, jid)}", { cmd: 'kill' }

    assert_ok
    assert_empty fetch_set('retry')
    assert(fetch_set('dead').any? { |j| j['jid'] == jid }, 'expected job in dead set')
  end

  def test_single_unknown_action_is_400
    score, jid = push_to_zset('retry')
    post "/wurk/api/retries/#{ekey(score, jid)}", { cmd: 'nope' }

    assert_equal 400, last_response.status
  end

  def test_single_unknown_key_is_404
    post "/wurk/api/retries/#{ekey(123.0, 'deadbeef')}", { cmd: 'retry' }

    assert_equal 404, last_response.status
  end

  # --- Retries: bulk + all ------------------------------------------------

  def test_bulk_delete_removes_each_key
    a = push_to_zset('retry')
    b = push_to_zset('retry')
    post '/wurk/api/retries', { keys: ["#{a[0]}|#{a[1]}", "#{b[0]}|#{b[1]}"], cmd: 'delete' }

    assert_ok
    assert_equal 2, json_body[:count]
    assert_empty fetch_set('retry')
  end

  def test_all_retry_drains_set
    push_to_zset('retry')
    push_to_zset('retry')
    post '/wurk/api/retries/all/retry'

    assert_ok
    assert_operator json_body[:count], :>=, 2
    assert_empty fetch_set('retry')
  end

  def test_all_delete_clears_set
    push_to_zset('retry')
    post '/wurk/api/retries/all/delete'

    assert_ok
    assert_empty fetch_set('retry')
  end

  def test_all_kill_moves_to_dead
    _score, jid = push_to_zset('retry')
    post '/wurk/api/retries/all/kill'

    assert_ok
    assert_empty fetch_set('retry')
    assert(fetch_set('dead').any? { |j| j['jid'] == jid })
  end

  def test_all_unknown_action_is_400
    push_to_zset('retry')
    post '/wurk/api/retries/all/frobnicate'

    assert_equal 400, last_response.status
    assert_equal 1, fetch_set('retry').size, 'unknown all-action must not mutate'
  end

  def test_dead_all_kill_is_rejected
    push_to_zset('dead')
    post '/wurk/api/dead/all/kill'

    assert_equal 400, last_response.status
    assert_equal 1, fetch_set('dead').size
  end

  def test_bulk_deduplicates_repeated_keys
    score, jid = push_to_zset('retry')
    key = "#{score}|#{jid}"
    post '/wurk/api/retries', { keys: [key, key], cmd: 'retry' }

    assert_ok
    assert_equal 1, json_body[:count], 'duplicate keys must act on the entry once'
    assert_empty fetch_set('retry')
  end

  # --- Bulk key-count cap (bulk_entry_action: > 1000 keys) -----------------

  # Over the cap must 400 with the exact error and apply nothing — the cap is
  # checked before any entry is resolved or touched, so one REAL key rides
  # along with the junk keys and must survive the request.
  def test_bulk_over_cap_is_400_and_applies_nothing
    score, jid = push_to_zset('retry')
    post '/wurk/api/retries', { keys: junk_keys + ["#{score}|#{jid}"], cmd: 'delete' }

    assert_equal 400, last_response.status
    assert_equal 'too many keys (max 1000)', json_body[:error]
    assert_equal [jid], fetch_set('retry').map { |j| j['jid'] }, 'a capped request must not mutate'
  end

  # Exactly at the cap must be applied, not rejected: the boundary is `>`, and
  # the whole batch (the UI can select across several pages) goes through.
  def test_bulk_exactly_at_cap_is_applied
    entries = Array.new(1000) do
      payload = job_payload
      score = ::Time.now.to_f + 3600
      [score, payload['jid'], ::Wurk.dump_json(payload)]
    end
    ::Wurk.redis do |conn|
      entries.each { |score, _jid, raw| conn.call('ZADD', 'retry', score.to_s, raw) }
    end
    post '/wurk/api/retries', { keys: entries.map { |score, jid, _raw| "#{score}|#{jid}" }, cmd: 'retry' }

    assert_ok
    assert json_body[:ok]
    assert_equal 1000, json_body[:count]
    assert_empty fetch_set('retry')
    assert_equal 1000, ::Wurk::Queue.new(@queue).size, 'the whole batch must land on its queue'
  end

  def test_scheduled_bulk_over_cap_is_400
    score, jid = push_to_zset('schedule')
    post '/wurk/api/scheduled', { keys: junk_keys + ["#{score}|#{jid}"], cmd: 'delete' }

    assert_equal 400, last_response.status
    assert_equal 'too many keys (max 1000)', json_body[:error]
    assert_equal [jid], fetch_set('schedule').map { |j| j['jid'] }, 'a capped request must not mutate'
  end

  def test_dead_bulk_over_cap_is_400
    score, jid = push_to_zset('dead')
    post '/wurk/api/dead', { keys: junk_keys + ["#{score}|#{jid}"], cmd: 'delete' }

    assert_equal 400, last_response.status
    assert_equal 'too many keys (max 1000)', json_body[:error]
    assert_equal [jid], fetch_set('dead').map { |j| j['jid'] }, 'a capped request must not mutate'
  end

  # K20: one entry the client rejects (tags not an Array — stock Sidekiq rejects
  # it too) must not 500 the request with the rest of the batch unapplied. The
  # bad entry stays in its set and is reported; the good one is retried.
  def test_bulk_retry_reports_a_rejected_entry_and_applies_the_rest
    bad = push_to_zset('retry', tags: 'not-an-array')
    good = push_to_zset('retry')
    post '/wurk/api/retries', { keys: [bad, good].map { |sc, jid| "#{sc}|#{jid}" }, cmd: 'retry' }

    assert_equal 422, last_response.status
    assert_equal 1, json_body[:count]
    assert_equal(["#{bad[0]}|#{bad[1]}"], json_body[:failed].map { |f| f[:key] })
    assert_equal([bad[1]], fetch_set('retry').map { |j| j['jid'] }, 'the rejected entry must stay in its set')
    assert queue_has_jid?(good[1])

    body = json_body

    assert_equal %i[count failed ok], body.keys.sort
    assert_same false, body[:ok]
    assert_kind_of Array, body[:failed]
    body[:failed].each do |failure|
      assert_equal %i[error key], failure.keys.sort
      assert_equal "#{bad[0]}|#{bad[1]}", failure[:key]
      assert_kind_of String, failure[:error]
      refute_empty failure[:error]
    end

    # Derive the prose notation from the response, independently pinning keys above.
    fields = body.map do |key, value|
      case key
      when :ok then "#{key}: #{value}"
      when :failed then "#{key}: [{#{value.first.keys.join(', ')}}]"
      else key.to_s
      end
    end
    shape = "{#{fields.join(', ')}}"
    routes = File.read(File.expand_path('../../config/routes.rb', __dir__))
    job_set_comment = routes[/^\s*# Job-set mutations.*?(?=^\s*# Listings)/m]

    refute_nil job_set_comment, 'missing job-set response comment'
    responses = job_set_comment[/# Responses:.*\z/m]

    refute_nil responses, 'missing job-set Responses excerpt'
    ledger = File.read(File.expand_path('../../docs/idea/parity-divergences.md', __dir__))
    section_pattern = /^## Dashboard bulk actions report per-entry failures with HTTP 422\s*\n.*?(?=^## |\z)/m
    section = ledger[section_pattern]

    refute_nil section, 'missing Dashboard bulk actions HTTP 422 section'

    [[responses, shape], [section, "422 #{shape}"]].each do |excerpt, expected|
      documented_shapes = excerpt.scan(/`([^`]+)`/).flatten.map { |text| text.gsub(/\s+/, '') }

      assert_includes documented_shapes, expected.gsub(/\s+/, '')
    end
  end

  def test_single_retry_of_a_rejected_entry_is_422_and_keeps_it
    score, jid = push_to_zset('retry', tags: 'not-an-array')
    post "/wurk/api/retries/#{ekey(score, jid)}", { cmd: 'retry' }

    assert_equal 422, last_response.status
    assert_equal 0, json_body[:count]
    assert_equal([jid], fetch_set('retry').map { |j| j['jid'] })
  end

  def test_scheduled_all_add_to_queue_continues_past_a_rejected_entry
    bad = push_to_zset('schedule', tags: 'not-an-array')
    good = push_to_zset('schedule')
    post '/wurk/api/scheduled/all/add_to_queue'

    assert_equal 422, last_response.status
    assert_equal([bad[1]], fetch_set('schedule').map { |j| j['jid'] })
    assert queue_has_jid?(good[1])
  end

  # A Redis error is not a per-entry failure: it still reaches the 503 handler
  # rather than being reported against every remaining key.
  def test_bulk_redis_error_is_503_not_a_per_entry_failure
    score, jid = push_to_zset('retry')
    # The class's own method: once a test of this process has called reliable_push!, a
    # prepended one is found first, and putting that back here would make it call itself.
    original = ::Wurk::Client.instance_method(:push_prepared)
    original = original.super_method until original.owner == ::Wurk::Client
    ::Wurk::Client.define_method(:push_prepared) { |*| raise RedisClient::CannotConnectError, 'down' }
    post '/wurk/api/retries', { keys: ["#{score}|#{jid}"], cmd: 'retry' }

    assert_equal 503, last_response.status
    assert_equal([jid], fetch_set('retry').map { |j| j['jid'] })
  ensure
    ::Wurk::Client.define_method(:push_prepared, original)
  end

  # --- Scheduled ----------------------------------------------------------

  def test_scheduled_add_to_queue_single
    score, jid = push_to_zset('schedule')
    post "/wurk/api/scheduled/#{ekey(score, jid)}", { cmd: 'add_to_queue' }

    assert_ok
    assert_empty fetch_set('schedule')
    assert queue_has_jid?(jid)
  end

  def test_scheduled_all_add_to_queue_drains_set
    push_to_zset('schedule')
    push_to_zset('schedule')
    post '/wurk/api/scheduled/all/add_to_queue'

    assert_ok
    assert_empty fetch_set('schedule')
  end

  # clear_set UNLINKs the whole target zset (wire-compat), so "unrelated
  # entries survive" can only hold across OTHER zsets: the retry and dead
  # entries seeded here must be untouched by a scheduled-set clear.
  def test_scheduled_all_delete_clears_only_the_schedule_set
    push_to_zset('schedule')
    push_to_zset('schedule')
    _retry_score, retry_jid = push_to_zset('retry')
    _dead_score, dead_jid = push_to_zset('dead')
    post '/wurk/api/scheduled/all/delete'

    assert_ok
    assert_equal 2, json_body[:count]
    assert_empty fetch_set('schedule')
    assert_equal [retry_jid], fetch_set('retry').map { |j| j['jid'] }, 'retry set must survive a scheduled clear'
    assert_equal [dead_jid], fetch_set('dead').map { |j| j['jid'] }, 'dead set must survive a scheduled clear'
  end

  def test_scheduled_kill_is_rejected
    score, jid = push_to_zset('schedule')
    post "/wurk/api/scheduled/#{ekey(score, jid)}", { cmd: 'kill' }

    assert_equal 400, last_response.status
  end

  # --- Scheduled: bulk (POST /wurk/api/scheduled) --------------------------

  # The bulk collection POST shares the retries contract: repeated keys are
  # deduplicated, so the entry is acted on once and counted once.
  def test_scheduled_bulk_deduplicates_repeated_keys
    score, jid = push_to_zset('schedule')
    key = "#{score}|#{jid}"
    post '/wurk/api/scheduled', { keys: [key, key], cmd: 'add_to_queue' }

    assert_ok
    assert_equal 1, json_body[:count], 'duplicate keys must act on the entry once'
    assert_empty fetch_set('schedule')
    assert_equal 1, ::Wurk::Queue.new(@queue).size, 'the entry must be enqueued exactly once'
    assert queue_has_jid?(jid)
  end

  # One entry the client rejects (tags not an Array — stock Sidekiq rejects
  # it too) must not 500 the request with the rest of the batch unapplied.
  # The bad entry stays in its set and is reported; the good one is applied.
  def test_scheduled_bulk_reports_a_rejected_entry_and_applies_the_rest
    bad = push_to_zset('schedule', tags: 'not-an-array')
    good = push_to_zset('schedule')
    post '/wurk/api/scheduled', { keys: [bad, good].map { |sc, jid| "#{sc}|#{jid}" }, cmd: 'add_to_queue' }

    assert_equal 422, last_response.status
    refute json_body[:ok]
    assert_equal 1, json_body[:count]
    assert_equal(["#{bad[0]}|#{bad[1]}"], json_body[:failed].map { |f| f[:key] })
    assert_equal([bad[1]], fetch_set('schedule').map { |j| j['jid'] }, 'the rejected entry must stay in its set')
    assert queue_has_jid?(good[1])
  end

  # An unknown key resolves to nothing and is skipped silently — the same
  # contract the retries bulk route has: no error, and `count` reports only
  # the entries that actually resolved.
  def test_scheduled_bulk_skips_unknown_keys
    score, jid = push_to_zset('schedule')
    post '/wurk/api/scheduled', { keys: ["#{score}|#{jid}", '9999999999.0|nosuchjid'], cmd: 'add_to_queue' }

    assert_ok
    assert json_body[:ok]
    assert_equal 1, json_body[:count], 'count must report only the resolved entry'
    assert_empty fetch_set('schedule')
    assert queue_has_jid?(jid)
  end

  # --- Dead (morgue) ------------------------------------------------------

  def test_dead_retry_single_reenqueues
    score, jid = push_to_zset('dead')
    post "/wurk/api/dead/#{ekey(score, jid)}", { cmd: 'retry' }

    assert_ok
    assert_empty fetch_set('dead')
    assert queue_has_jid?(jid)
  end

  def test_dead_all_retry
    push_to_zset('dead')
    post '/wurk/api/dead/all/retry'

    assert_ok
    assert_empty fetch_set('dead')
  end

  # clear_set UNLINKs the whole target zset (wire-compat), so "unrelated
  # entries survive" can only hold across OTHER zsets: the retry and
  # scheduled entries seeded here must be untouched by a dead-set clear.
  def test_dead_all_delete_clears_only_the_dead_set
    push_to_zset('dead')
    push_to_zset('dead')
    _retry_score, retry_jid = push_to_zset('retry')
    _sched_score, sched_jid = push_to_zset('schedule')
    post '/wurk/api/dead/all/delete'

    assert_ok
    assert_equal 2, json_body[:count]
    assert_empty fetch_set('dead')
    assert_equal [retry_jid], fetch_set('retry').map { |j| j['jid'] }, 'retry set must survive a dead clear'
    assert_equal [sched_jid], fetch_set('schedule').map { |j| j['jid'] }, 'schedule set must survive a dead clear'
  end

  def test_dead_delete_single_removes_only_the_selected_job
    _score, keep_jid = push_to_zset('dead')
    score, jid = push_to_zset('dead')
    post "/wurk/api/dead/#{ekey(score, jid)}", { cmd: 'delete' }

    assert_ok
    assert json_body[:ok]
    assert_equal 1, json_body[:count]
    assert_equal [keep_jid], fetch_set('dead').map { |j| j['jid'] }, 'the sibling dead job must survive'
    refute queue_has_jid?(jid), 'delete must not re-enqueue'
  end

  # --- Dead: bulk (POST /wurk/api/dead) ------------------------------------

  # The bulk collection POST shares the retries contract: repeated keys are
  # deduplicated, so the entry is acted on once and counted once.
  def test_dead_bulk_deduplicates_repeated_keys
    score, jid = push_to_zset('dead')
    key = "#{score}|#{jid}"
    post '/wurk/api/dead', { keys: [key, key], cmd: 'retry' }

    assert_ok
    assert_equal 1, json_body[:count], 'duplicate keys must act on the entry once'
    assert_empty fetch_set('dead')
    assert_equal 1, ::Wurk::Queue.new(@queue).size, 'the entry must be enqueued exactly once'
    assert queue_has_jid?(jid)
  end

  # One entry the client rejects (tags not an Array — stock Sidekiq rejects
  # it too) must not 500 the request with the rest of the batch unapplied.
  # The bad entry stays in its set and is reported; the good one is applied.
  def test_dead_bulk_reports_a_rejected_entry_and_applies_the_rest
    bad = push_to_zset('dead', tags: 'not-an-array')
    good = push_to_zset('dead')
    post '/wurk/api/dead', { keys: [bad, good].map { |sc, jid| "#{sc}|#{jid}" }, cmd: 'retry' }

    assert_equal 422, last_response.status
    refute json_body[:ok]
    assert_equal 1, json_body[:count]
    assert_equal(["#{bad[0]}|#{bad[1]}"], json_body[:failed].map { |f| f[:key] })
    assert_equal([bad[1]], fetch_set('dead').map { |j| j['jid'] }, 'the rejected entry must stay in its set')
    assert queue_has_jid?(good[1])
  end

  # An unknown key resolves to nothing and is skipped silently — the same
  # contract the retries bulk route has: no error, and `count` reports only
  # the entries that actually resolved.
  def test_dead_bulk_skips_unknown_keys
    score, jid = push_to_zset('dead')
    post '/wurk/api/dead', { keys: ["#{score}|#{jid}", '9999999999.0|nosuchjid'], cmd: 'retry' }

    assert_ok
    assert json_body[:ok]
    assert_equal 1, json_body[:count], 'count must report only the resolved entry'
    assert_empty fetch_set('dead')
    assert queue_has_jid?(jid)
  end

  # --- Queues -------------------------------------------------------------

  def test_clear_queue_empties_list
    push_to_queue
    post "/wurk/api/queues/#{@queue}/clear"

    assert_ok
    assert_equal 0, ::Wurk::Queue.new(@queue).size
  end

  def test_delete_queue_job_by_jid
    jid = push_to_queue
    post "/wurk/api/queues/#{@queue}/delete", { jid: jid }

    assert_ok
    refute queue_has_jid?(jid)
  end

  def test_delete_queue_job_unknown_is_404
    push_to_queue
    post "/wurk/api/queues/#{@queue}/delete", { jid: 'no-such-jid' }

    assert_equal 404, last_response.status
  end

  # Queue#delete_job raises ArgumentError on a blank jid; that is the
  # client's malformed request, not a 500.
  def test_delete_queue_job_without_a_jid_is_400
    jid = push_to_queue
    post "/wurk/api/queues/#{@queue}/delete"

    assert_equal 400, last_response.status
    assert_equal({ 'error' => 'jid required' }, ::JSON.parse(last_response.body))
    assert queue_has_jid?(jid)
  end

  # --- Per-queue pause / unpause (#114) -----------------------------------

  def test_pause_queue_sets_paused
    post "/wurk/api/queues/#{@queue}/pause"

    assert_ok
    assert json_body[:paused], 'response should report paused: true'
    assert_predicate ::Wurk::Queue.new(@queue), :paused?
  end

  def test_unpause_queue_clears_paused
    ::Wurk::Queue.new(@queue).pause!
    post "/wurk/api/queues/#{@queue}/unpause"

    assert_ok
    refute json_body[:paused], 'response should report paused: false'
    refute_predicate ::Wurk::Queue.new(@queue), :paused?
  end

  def test_read_only_blocks_pause
    ::Wurk::Web.configure { |c| c.read_only = true }
    post "/wurk/api/queues/#{@queue}/pause"

    assert_equal 403, last_response.status
    refute_predicate ::Wurk::Queue.new(@queue), :paused?, 'read-only must not mutate'
  end

  # --- Read-only / forgery ------------------------------------------------

  def test_read_only_blocks_mutation
    ::Wurk::Web.configure { |c| c.read_only = true }
    score, jid = push_to_zset('retry')
    post "/wurk/api/retries/#{ekey(score, jid)}", { cmd: 'delete' }

    assert_equal 403, last_response.status
    assert_equal 1, fetch_set('retry').size, 'read-only must not mutate'
  end

  # W6 (#548): user-chosen ids containing a dot must reach the action, not
  # 404 as a route miss with `.b` swallowed as a format.
  def test_reset_limiter_accepts_a_dotted_name
    name = "#{@ns}.limiter"
    ::Wurk.redis { |c| c.call('SET', "lmtr-cs:#{name}", '1') }

    post "/wurk/api/limiters/#{name}/reset"

    assert_equal 200, last_response.status, last_response.body[0, 300]
    assert_equal(0, ::Wurk.redis { |c| c.call('EXISTS', "lmtr-cs:#{name}") })
  end

  def test_cron_routes_accept_a_dotted_loop_id
    lid = "#{@ns}.loop"
    %w[pause unpause enqueue].each do |cmd|
      post "/wurk/api/cron/#{lid}/#{cmd}"

      assert_equal 'unknown loop', json_body[:error], "cron/:lid/#{cmd} did not reach the action"
    end
    get "/wurk/api/cron/#{lid}/history"

    assert_equal lid, json_body[:lid]
  end

  def test_flow_and_batch_routes_accept_a_dotted_id
    get "/wurk/api/flows/#{@ns}.f"

    assert_equal 'unknown flow', json_body[:error]

    post "/wurk/api/flows/#{@ns}.f/abandon"

    assert_equal 'unknown flow', json_body[:error]

    get "/wurk/api/batches/#{@ns}.b"

    assert_equal 'unknown batch', json_body[:error]
  end

  private

  def json_body = ::JSON.parse(last_response.body, symbolize_names: true)

  # URL-encodes the "<score>|<jid>" route key exactly as the SPA does
  # (encodeURIComponent) so the `|` survives Rack::Test's URI parser.
  def ekey(score, jid) = ::CGI.escape("#{score}|#{jid}")

  # 1000 unique never-seeded "<score>|<jid>" strings, one short of the bulk
  # cap (the tests append a real key to cross it). Unique because the
  # controller dedups `keys` BEFORE checking the cap — duplicates would shrink
  # the list under it and turn the request into a small, allowed batch.
  def junk_keys
    base = ::Time.now.to_f + 3600
    Array.new(1000) { |i| "#{base + i}|#{SecureRandom.hex(12)}" }
  end

  def assert_ok
    assert_equal 200, last_response.status, "non-200 response: body=#{last_response.body[0, 500]}"
  end

  def job_payload
    {
      'class' => @class_name,
      'args' => [1, 2],
      'queue' => @queue,
      'jid' => SecureRandom.hex(12),
      'created_at' => ::Time.now.to_f,
      'enqueued_at' => ::Time.now.to_f,
      'retry_count' => 1,
      'error_class' => 'RuntimeError',
      'error_message' => 'boom'
    }
  end

  def push_to_queue
    payload = job_payload
    ::Wurk.redis do |c|
      c.call('SADD', 'queues', @queue)
      c.call('LPUSH', "queue:#{@queue}", ::Wurk.dump_json(payload))
    end
    payload['jid']
  end

  # Returns [score, jid] so callers can build the "<score>|<jid>" route key.
  #
  # Seeded an hour OUT, never due: no test in this file depends on the entry
  # being due (the API acts on the key, not the clock), and a due entry in the
  # worker's shared Redis DB is exactly what a scheduled poller still running
  # from an earlier class pops before the request lands — `count: 0` on
  # `test_bulk_deduplicates_repeated_keys` on main, 2026-09-03.
  def push_to_zset(name, **extra)
    payload = job_payload.merge(extra.transform_keys(&:to_s))
    score = ::Time.now.to_f + 3600
    ::Wurk.redis { |c| c.call('ZADD', name, score.to_s, ::Wurk.dump_json(payload)) }
    [score, payload['jid']]
  end

  # Parsed payloads for this test's class only, across a whole zset.
  def fetch_set(name)
    ::Wurk.redis { |c| c.call('ZRANGEBYSCORE', name, '-inf', '+inf') }
          .map { |raw| ::Wurk.load_json(raw) }
          .select { |h| h['class'] == @class_name }
  end

  def queue_has_jid?(jid)
    !::Wurk::Queue.new(@queue).find_job(jid).nil?
  end

  def cleanup_zset(conn, key)
    conn.call('ZRANGEBYSCORE', key, '-inf', '+inf').each do |raw|
      parsed = begin
        ::Wurk.load_json(raw)
      rescue ::JSON::ParserError
        nil
      end
      next unless parsed.is_a?(Hash) && parsed['class'] == @class_name

      conn.call('ZREM', key, raw)
    end
  end
end
