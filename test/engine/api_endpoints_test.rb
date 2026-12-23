# frozen_string_literal: true

require_relative '../engine_test_helper'
require 'wurk/web/dashboard/stream_concurrency_guard'

# Drives Wurk::ApiController against the booted dummy app. The dashboard
# wire-shape is the contract for every frontend page (Task #49+); these
# tests assert each endpoint's JSON keys match what the SPA queries against.
#
# We talk to the engine via Rack::Test (the helper mixes it into EngineCase),
# so all assertions read `last_response` directly — `assert_response` relies on
# ActionDispatch's `@response` ivar which Rack::Test does not populate.
class ApiEndpointsTest < Wurk::Test::EngineCase
  parallelize_me!

  def setup
    super
    @ns = "wurkapi:#{::Process.pid}:#{object_id}"
    @queue = "#{@ns}-q"
    @class_name = "ApiEndpointJob@#{@ns}"
    @pool = ::Wurk.configuration.redis_pool
  end

  def teardown
    @pool.with do |conn|
      conn.call('DEL', "queue:#{@queue}")
      conn.call('SREM', 'queues', @queue)
      cleanup_zset(conn, 'retry')
      cleanup_zset(conn, 'schedule')
      cleanup_zset(conn, 'dead')
    end
  ensure
    super
  end

  STATS_KEYS = %i[
    processed failed expired enqueued busy scheduled retries dead
    processes concurrency latency queues
  ].freeze

  def test_stats_payload_includes_every_documented_key
    get '/wurk/api/stats'

    assert_ok
    assert_equal STATS_KEYS.sort, (json_body.keys & STATS_KEYS).sort
  end

  def test_stats_payload_uses_numeric_types
    get '/wurk/api/stats'
    payload = json_body

    assert_kind_of Float, payload[:latency]
  end

  def test_stats_payload_includes_queues_array
    push_to_queue
    get '/wurk/api/stats'
    payload = json_body

    assert_kind_of Array, payload[:queues]
    row = payload[:queues].find { |q| q[:name] == @queue }

    refute_nil row, "expected queue #{@queue} embedded in stats payload"
    assert_equal({ size: 1, paused: false }, row.slice(:size, :paused))
    assert_kind_of Numeric, row[:latency]
  end

  def test_queues_returns_array_of_summaries
    push_to_queue
    get '/wurk/api/queues'

    assert_ok
    row = json_body.find { |q| q[:name] == @queue }

    refute_nil row, "expected queue #{@queue} in response"
    assert_equal({ name: @queue, size: 1, paused: false }, row.slice(:name, :size, :paused))
  end

  def test_queues_reports_how_many_live_processes_subscribe
    push_to_queue
    identity = "consumers-host:1:#{object_id}"
    Wurk.redis do |conn|
      conn.call('SADD', Wurk::Keys::PROCESSES, identity)
      conn.call('HSET', identity, 'info', ::JSON.generate('queues' => [@queue]))
    end

    get '/wurk/api/queues'

    assert_equal 1, json_body.find { |q| q[:name] == @queue }[:consumers]
    Wurk.redis { |conn| conn.call('SREM', Wurk::Keys::PROCESSES, identity) }
    get '/wurk/api/queues'

    assert_equal 0, json_body.find { |q| q[:name] == @queue }[:consumers]
  ensure
    Wurk.redis { |conn| conn.call('DEL', identity) }
  end

  def test_queue_returns_jobs_page_envelope
    push_to_queue
    get "/wurk/api/queues/#{@queue}?count=10&page=0"

    assert_ok
    assert_equal({ name: @queue, size: 1, page: 0, count: 10 }, json_body.slice(:name, :size, :page, :count))
  end

  def test_queue_returns_job_record_with_canonical_fields
    jid = push_to_queue
    get "/wurk/api/queues/#{@queue}"
    job = json_body[:jobs].first

    assert_equal({ jid: jid, klass: @class_name, queue: @queue }, job.slice(:jid, :klass, :queue))
  end

  def test_queue_substr_filter
    push_to_queue
    get "/wurk/api/queues/#{@queue}?substr=does-not-match-anything-xyz"

    assert_ok
    assert_empty json_body[:jobs]
  end

  # --- §4.7 encrypted-arg redaction in the Web UI --------------------------
  # The serializer/search paths funnel through JobRecord#display_args; these
  # assert the rendered payload masks the envelope (not just redact_args in
  # isolation) and never leaks ciphertext. Masking keys off the envelope
  # SHAPE, so the pushed jobs deliberately omit the `encrypt` flag.

  def test_queue_masks_encrypted_last_arg
    push_encrypted_to_queue
    get "/wurk/api/queues/#{@queue}"

    assert_ok
    job = json_body[:jobs].find { |j| j[:klass] == @class_name }

    assert_equal [99, '[encrypted data]'], job[:args]
    assert_no_envelope_leak
  end

  def test_dead_masks_encrypted_last_arg
    push_encrypted_to_zset('dead')
    get '/wurk/api/dead'

    assert_ok
    entry = json_body[:entries].find { |e| e[:klass] == @class_name }

    assert_equal [99, '[encrypted data]'], entry[:args]
    assert_no_envelope_leak
  end

  def test_search_masks_encrypted_last_arg
    jid = push_encrypted_to_queue
    get "/wurk/api/search?substr=#{jid}"

    assert_ok
    hit = json_body[:hits].find { |h| h[:jid] == jid }

    refute_nil hit
    assert_equal [99, '[encrypted data]'], hit[:args]
    assert_no_envelope_leak
  end

  def test_non_encrypted_args_render_unchanged
    push_to_queue
    get "/wurk/api/queues/#{@queue}"

    assert_ok
    job = json_body[:jobs].find { |j| j[:klass] == @class_name }

    assert_equal [1, 2], job[:args]
  end

  def test_retries_returns_paged_envelope
    push_to_zset('retry')
    get '/wurk/api/retries?count=5'

    assert_ok
    entry = json_body[:entries].find { |e| e[:klass] == @class_name }

    refute_nil entry
    assert_kind_of Float, entry[:score]
  end

  # W5 (#548): a ?page= past MAX_PAGE is clamped; the response names the page
  # actually served and the deepest one reachable so the SPA can adopt both.
  def test_listing_reports_clamped_page_and_max_page
    max = ::Wurk::Api::Pagination::MAX_PAGE
    get "/wurk/api/retries?page=#{max + 4000}&count=5"

    assert_ok
    assert_equal max, json_body[:page]
    assert_equal max, json_body[:max_page]

    get "/wurk/api/queues/#{@queue}?page=#{max * 10}"

    assert_equal max, json_body[:page]
    assert_equal max, json_body[:max_page]
  end

  # W10 (#548): `total` stays the whole set (what the "… all" actions hit);
  # a filtered list also reports how many rows matched.
  def test_filtered_listing_reports_filtered_total
    4.times { push_to_zset('retry') }
    get "/wurk/api/retries?count=10&substr=#{CGI.escape(@class_name)}"

    assert_ok
    assert_equal 4, json_body[:filtered_total]
    assert json_body[:filtered_total_exact], 'a fully walked set must report an exact count'
    assert_operator json_body[:total], :>=, json_body[:filtered_total]
  end

  # The confirm before "Kill matching" quotes this count, so it covers every
  # match the scan can reach, not the first page of them.
  def test_filtered_total_counts_past_the_page
    3.times { push_to_zset('retry') }
    get "/wurk/api/retries?count=2&substr=#{CGI.escape(@class_name)}"

    assert_equal 2, json_body[:entries].size
    assert_equal 3, json_body[:filtered_total]
    assert json_body[:filtered_total_exact]
  end

  def test_filtered_total_is_a_lower_bound_past_the_scan_limit
    page = { page: 0, count: 5, substr: 'needle' }
    rows = Array.new(::Wurk::Api::Pagination::FILTER_SCAN_LIMIT + 1) { { klass: 'Hay', jid: 'x' } }
    ::Wurk::Api::Pagination.slice(rows, page) { |row| row }

    assert_equal({ filtered_total: 0, filtered_total_exact: false },
                 ::Wurk::Api::Pagination.meta(page).slice(:filtered_total, :filtered_total_exact))
  end

  def test_unfiltered_listing_omits_filtered_total
    get '/wurk/api/retries?count=5'

    refute json_body.key?(:filtered_total)
  end

  def test_scheduled_returns_paged_envelope
    push_to_zset('schedule')
    get '/wurk/api/scheduled'

    assert_ok
    payload = json_body

    assert_operator payload[:total], :>=, 1
    assert(payload[:entries].any? { |e| e[:klass] == @class_name })
  end

  def test_dead_returns_paged_envelope
    push_to_zset('dead')
    get '/wurk/api/dead'

    assert_ok
    payload = json_body

    assert_operator payload[:total], :>=, 1
    assert(payload[:entries].any? { |e| e[:klass] == @class_name })
  end

  def test_processes_returns_array
    get '/wurk/api/processes'

    assert_ok
    assert_kind_of Array, json_body
  end

  def test_process_row_carries_host_facts_and_beat
    identity = seed_process
    get '/wurk/api/processes'

    assert_ok
    row = json_body.find { |p| p[:identity] == identity }

    refute_nil row, 'expected seeded process in list'
    assert_equal 'api-host', row[:hostname]
    assert_equal 'AMD EPYC 7702P', row[:cpu_model]
    assert_equal 64, row[:cores]
    assert_equal 16_777_216, row[:memory_total_kb]
    assert_in_delta 2.0, row[:cpu_limit]
    assert_equal 4_194_304, row[:memory_limit_kb]
    assert_equal 'k8s-node-1', row[:node]
    assert row.key?(:node_zone), 'node_zone rides the row even when unset'
    assert_nil row[:node_zone]
    assert_in_delta Time.now.to_f, row[:beat], 5
    assert_equal({ busy: 2, concurrency: 10, rss: 262_144 }, row.slice(:busy, :concurrency, :rss))
  ensure
    cleanup_process(identity)
  end

  def test_process_row_leader_flag_matches_dear_leader_key
    identity = seed_process
    ::Wurk.redis { |c| c.call('SET', 'dear-leader', identity) }
    get '/wurk/api/processes'

    assert_ok
    row = json_body.find { |p| p[:identity] == identity }

    refute_nil row
    assert row[:leader]
  ensure
    ::Wurk.redis { |c| c.call('DEL', 'dear-leader') }
    cleanup_process(identity)
  end

  def test_process_row_leader_false_for_non_leader_process
    identity = seed_process
    ::Wurk.redis { |c| c.call('SET', 'dear-leader', 'someone-else') }
    get '/wurk/api/processes'

    assert_ok
    row = json_body.find { |p| p[:identity] == identity }

    refute_nil row
    refute row[:leader]
  ensure
    ::Wurk.redis { |c| c.call('DEL', 'dear-leader') }
    cleanup_process(identity)
  end

  def test_workers_lists_in_flight_jobs_per_process
    identity = seed_process(work: true)
    get '/wurk/api/workers'

    assert_ok
    row = json_body.find { |w| w[:process_id] == identity }

    refute_nil row, 'expected seeded work row'
    assert_equal 'tid-1', row[:thread_id]
    assert_equal @class_name, row[:klass]
    assert_equal @queue, row[:queue]
    assert_in_delta Time.now.to_f, row[:run_at], 10
  ensure
    cleanup_process(identity)
  end

  def test_batches_envelope
    get '/wurk/api/batches'

    assert_ok
    payload = json_body

    assert_kind_of Array, payload[:batches]
    assert_equal 0, payload[:page]
  end

  def test_batches_row_carries_status_and_progress
    bid = seed_batch
    get '/wurk/api/batches'

    assert_ok
    row = json_body[:batches].find { |b| b[:bid] == bid }

    refute_nil row, 'expected seeded batch in list'
    assert_equal({ bid: bid, total: 10, pending: 4, failures: 1 }, row.slice(:bid, :total, :pending, :failures))
    refute row[:complete]
  ensure
    cleanup_batch(bid)
  end

  def test_batch_detail_by_bid
    bid = seed_batch
    get "/wurk/api/batches/#{bid}"

    assert_ok
    payload = json_body

    assert_equal bid, payload[:bid]
    assert_equal 10, payload[:total]
    assert_equal 'Nightly export', payload[:description]
    assert_kind_of Array, payload[:failed_jids]
  ensure
    cleanup_batch(bid)
  end

  def test_batch_detail_unknown_bid_returns_404
    get "/wurk/api/batches/no-such-batch-#{@ns}"

    assert_equal 404, last_response.status
    assert_equal 'unknown batch', json_body[:error]
  end

  def test_limiters_envelope
    name = seed_limiter
    get '/wurk/api/limiters'

    assert_ok
    row = json_body[:limiters].find { |r| r[:name] == name }

    assert_equal({ name: name, type: 'concurrent' }, row.slice(:name, :type))
    # #16: each row carries the uniform live status keys (concurrent merges
    # extra metric counters on top; asserted in the counters test).
    assert_equal(%i[available? limit reset_at used],
                 row[:status].slice(:used, :limit, :reset_at, :available?).keys.sort)
  ensure
    cleanup_limiter(name)
  end

  def test_limiter_row_carries_concurrent_status_counters
    name = seed_limiter
    ::Wurk.redis { |c| c.call('HSET', "lmtr-stats:#{name}", 'held', '3', 'immediate', '120', 'overages', '2') }
    get '/wurk/api/limiters'

    assert_ok
    status = json_body[:limiters].find { |r| r[:name] == name }[:status]

    assert_equal({ held: 3, immediate: 120, overages: 2, reclaimed: 0 },
                 status.slice(:held, :immediate, :overages, :reclaimed))
  ensure
    ::Wurk.redis { |c| c.call('DEL', "lmtr-stats:#{name}") }
    cleanup_limiter(name)
  end

  def test_limiters_pagination_second_page_offsets
    names = (0..2).map { |i| seed_limiter(i.to_s) }
    first = limiter_page_names(0)
    second = limiter_page_names(1)

    assert_equal 2, first.size
    assert_empty(first & second)
  ensure
    names&.each { |n| cleanup_limiter(n) }
  end

  def test_cron_array
    lid = seed_cron_loop
    get '/wurk/api/cron'

    assert_ok
    row = json_body.find { |r| r[:lid] == lid }

    assert_equal(
      { schedule: '* * * * *', klass: @class_name, queue: 'default' },
      row.slice(:schedule, :klass, :queue)
    )
  ensure
    cleanup_cron_loop(lid)
  end

  def test_cron_row_carries_last_fire_at
    lid = seed_cron_loop
    fired_at = ::Time.now.to_i - 30
    push_fire_history(lid, fired_at)
    get '/wurk/api/cron'

    assert_ok
    row = json_body.find { |r| r[:lid] == lid }

    assert_equal fired_at, row[:last_fire_at]
  ensure
    ::Wurk.redis { |c| c.call('DEL', "#{::Wurk::Cron::HISTORY_PREFIX}#{lid}") }
    cleanup_cron_loop(lid)
  end

  # #117: the Periodic page's history modal fetches this — [fired_at, jid]
  # tuples, newest-first (LPUSH order), which the SPA renders as relative time
  # + jid. (api_controller#cron_history)
  def test_cron_history_returns_entries_newest_first
    lid = seed_cron_loop
    older = ::Time.now.to_i - 120
    newer = ::Time.now.to_i - 10
    push_fire_history(lid, older)
    push_fire_history(lid, newer)

    get "/wurk/api/cron/#{lid}/history"

    assert_ok
    assert_equal lid, json_body[:lid]
    assert_equal [[newer, 'abc123'], [older, 'abc123']], json_body[:history]
  ensure
    ::Wurk.redis { |c| c.call('DEL', "#{::Wurk::Cron::HISTORY_PREFIX}#{lid}") }
    cleanup_cron_loop(lid)
  end

  def test_cron_history_empty_for_loop_without_runs
    lid = seed_cron_loop

    get "/wurk/api/cron/#{lid}/history"

    assert_ok
    assert_empty json_body[:history]
  ensure
    cleanup_cron_loop(lid)
  end

  def test_metrics_returns_top_jobs
    get '/wurk/api/metrics?minutes=5'

    assert_ok
    payload = json_body

    assert_equal %i[minutes top_jobs], payload.keys.sort
    assert_equal 5, payload[:minutes]
    assert_kind_of Array, payload[:top_jobs]
  end

  # Past the 30-day ceiling (43200 minutes) the answer is 400, not a
  # silently clamped window.
  def test_metrics_rejects_window_past_thirty_days
    get '/wurk/api/metrics?minutes=99999'

    assert_equal 400, last_response.status
    assert_match(/minutes/, json_body[:error])
  end

  # The dashboard's 7d/30d tabs: the requested window is served (promoted
  # onto the 10-minute buckets) and echoed back, not clamped to 8 hours.
  def test_metrics_serves_seven_and_thirty_day_windows
    get '/wurk/api/metrics?minutes=10080'

    assert_ok
    assert_equal 10_080, json_body[:minutes]

    get '/wurk/api/metrics?minutes=43200'

    assert_ok
    assert_equal 43_200, json_body[:minutes]
  end

  # Regression (#726 review): the promoted window must not reach past the
  # minutes the response echoes. The write at now-497min lands one 10-minute
  # bucket before where a 490-minute window starts; the old hours-rounded
  # promotion (9h = 54 buckets) counted it, inflating top_jobs past the
  # echoed 490 minutes.
  def test_metrics_promoted_window_excludes_data_outside_the_window
    klass = "PromotedWindowJob@#{@ns}"
    now = ::Time.now
    ::Wurk::Metrics::History.record(klass, 5, success: true, at: now)
    ::Wurk::Metrics::History.record(klass, 7, success: true, at: now - (497 * 60))
    ::Wurk::Metrics::History.flush

    get '/wurk/api/metrics?minutes=490'

    assert_ok
    assert_equal 490, json_body[:minutes]
    row = json_body[:top_jobs].find { |r| r[:klass] == klass }

    refute_nil row, 'the in-window execution must surface in top_jobs'
    assert_equal 1, row[:processed]
  ensure
    outside = now - (497 * 60)
    keys = [now, outside].flat_map do |t|
      [::Wurk::Metrics::History.minute_key(t), ::Wurk::Metrics::History.ten_minute_key(t)]
    end.uniq
    ::Wurk.redis do |c|
      keys.each { |key| c.call('HDEL', key, "#{klass}|p", "#{klass}|f", "#{klass}|ms") }
    end
  end

  # A non-numeric `?minutes=` is not a client error: the endpoint serves the
  # 60-minute default (metrics_window_raw's rescue), same as no param at all.
  def test_metrics_falls_back_to_default_window_on_unparseable_minutes
    get '/wurk/api/metrics?minutes=abc'

    assert_ok
    assert_equal 60, json_body[:minutes]
  end

  # docs/metrics.md promises a non-positive window answers 400, not a 500
  # from the Query layer's "minutes must be positive" guard.
  def test_metrics_rejects_non_positive_window
    get '/wurk/api/metrics?minutes=0'

    assert_equal 400, last_response.status
    assert_match(/positive/, json_body[:error])

    get '/wurk/api/metrics?minutes=-5'

    assert_equal 400, last_response.status
    assert_match(/positive/, json_body[:error])
  end

  # `?hours=` is the window parameter the SPA's Metrics page sends; the
  # response echoes the requested hours and their minutes equivalent.
  def test_metrics_serves_hours_window
    get '/wurk/api/metrics?hours=24'

    assert_ok
    assert_equal 1440, json_body[:minutes]
    assert_equal 24, json_body[:hours]
  end

  def test_history_returns_recharts_series
    epoch, key = seed_history_minute(processed: 12, failed: 3, ms: 400)
    get '/wurk/api/history/1m?window=24h'

    assert_ok
    point = json_body[:series].find { |row| row[:at] == epoch }

    assert_equal({ at: epoch, processed: 12, failed: 3, runtime_ms: 400 }, point)
  ensure
    ::Wurk.redis { |c| c.call('DEL', key) } if key
  end

  def test_history_rejects_unknown_bucket
    get '/wurk/api/history/2m?window=1h'

    assert_equal 400, last_response.status
    assert_match(/bucket/, json_body[:error])
  end

  def test_history_snapshots_returns_stream_points
    ::Wurk.redis { |c| c.call('XADD', 'history:metrics', '*', 'processed', '5', 'enqueued', '3') }
    get '/wurk/api/history/snapshots?limit=10'

    assert_ok
    point = json_body[:snapshots].last

    assert_equal({ processed: 5, enqueued: 3 }, point.slice(:processed, :enqueued))
  ensure
    ::Wurk.redis { |c| c.call('DEL', 'history:metrics') }
  end

  def test_queue_history_returns_per_queue_gauge_series
    name = "qmqh-#{@ns}"
    epoch, key = seed_queue_metric(name, size: 8, latency: 4.5)
    get '/wurk/api/queue-history/1m?window=24h'

    assert_ok
    row = json_body[:queues].find { |q| q[:name] == name }

    refute_nil row, 'seeded queue should appear in the series'

    point = row[:points].find { |p| p[:at] == epoch }

    assert_equal({ at: epoch, size: 8, latency: 4.5 }, point)
  ensure
    cleanup_queue_metric(name, key)
  end

  def test_queue_history_totals_every_queue_per_bucket
    epoch = (::Time.now.to_i / 60) * 60
    fields = Array.new(30) { |i| ["qmqt-#{@ns}-#{i}|sz", 7] }.flatten
    ::Wurk.redis { |c| c.call('HSET', "qm|1m|#{epoch}", *fields) }
    get '/wurk/api/queue-history/1m?window=1h'

    assert_ok
    assert_equal 60, json_body[:totals].size
    assert_operator json_body[:totals].find { |p| p[:at] == epoch }[:size], :>=, 210
  ensure
    ::Wurk.redis { |c| c.call('HDEL', "qm|1m|#{epoch}", *fields.each_slice(2).map(&:first)) }
  end

  def test_queue_history_supports_single_queue_filter
    name = "qmqf-#{@ns}"
    _epoch, key = seed_queue_metric(name, size: 3, latency: 1.0)
    get "/wurk/api/queue-history/1m?window=1h&queue=#{name}"

    assert_ok
    refute_includes json_body, :totals
    assert_equal([name], json_body[:queues].map { |q| q[:name] })
  ensure
    cleanup_queue_metric(name, key)
  end

  # The Queues page charts its deepest queues, which `queue=` can only name one
  # of and no name at all would pick alphabetically.
  def test_queue_history_narrows_to_several_queues
    names = %w[a b c].map { |suffix| "qmqs-#{@ns}-#{suffix}" }
    keys = names.map { |name| seed_queue_metric(name, size: 3, latency: 1.0).last }
    get '/wurk/api/queue-history/1m', { window: '1h', queues: names.last(2) }

    assert_ok
    assert_equal(names.last(2), json_body[:queues].map { |q| q[:name] })
  ensure
    names.zip(keys).each { |name, key| cleanup_queue_metric(name, key) }
  end

  def test_queue_history_rejects_unknown_bucket
    get '/wurk/api/queue-history/9z?window=1h'

    assert_equal 400, last_response.status
    assert_match(/bucket/, json_body[:error])
  end

  # The SSE stream emits one `event: stats` tick and closes when
  # `?max_duration=0` is supplied. Production callers omit the param and the
  # loop runs until `STREAM_MAX_DURATION`.
  def test_stream_sets_sse_headers
    get '/wurk/api/stream?max_duration=0&tick=0'

    assert_match %r{text/event-stream}, last_response.content_type.to_s
    assert_equal 'no-cache', last_response.headers['Cache-Control']
  end

  def test_stream_emits_stats_event_with_payload
    get '/wurk/api/stream?max_duration=0&tick=0'
    payload_line = last_response.body.lines.find { |l| l.start_with?('data: ') }
    decoded = ::JSON.parse(payload_line.delete_prefix('data: '))

    assert_includes last_response.body, 'event: stats'
    assert decoded.key?('processed'), "decoded payload missing :processed key, got #{decoded.keys.inspect}"
  end

  # With every stream slot held, the next connection is refused with 503 +
  # Retry-After instead of pinning another Puma thread. Slots are filled/freed
  # directly so the assertion is deterministic (no real concurrency needed).
  def test_stream_503_when_at_concurrent_cap
    cap = ::Wurk::Web::Dashboard::StreamConcurrencyGuard.max_streams
    cap.times { ::Wurk::Web::Dashboard::StreamConcurrencyGuard.acquire }

    get '/wurk/api/stream?max_duration=0&tick=0'

    assert_equal 503, last_response.status
    assert_equal ::Wurk::Web::Dashboard::StreamConcurrencyGuard::RETRY_AFTER_SECONDS.to_s,
                 last_response.headers['Retry-After']
  ensure
    cap.times { ::Wurk::Web::Dashboard::StreamConcurrencyGuard.release }
  end

  private

  def json_body
    ::JSON.parse(last_response.body, symbolize_names: true)
  end

  def assert_ok
    assert_equal 200, last_response.status, "non-200 response: body=#{last_response.body[0, 500]}"
  end

  def push_to_queue
    payload = job_payload
    ::Wurk.redis do |c|
      c.call('SADD', 'queues', @queue)
      c.call('LPUSH', "queue:#{@queue}", ::Wurk.dump_json(payload))
    end
    payload['jid']
  end

  def push_to_zset(name)
    payload = job_payload
    ::Wurk.redis do |c|
      c.call('ZADD', name, ::Time.now.to_f.to_s, ::Wurk.dump_json(payload))
    end
    payload['jid']
  end

  def job_payload
    {
      'class' => @class_name,
      'args' => [1, 2],
      'queue' => @queue,
      'jid' => SecureRandom.hex(12),
      'created_at' => ::Time.now.to_f,
      'enqueued_at' => ::Time.now.to_f,
      'retry_count' => 0,
      'error_class' => 'RuntimeError',
      'error_message' => 'boom'
    }
  end

  # A crypto envelope shaped like Wurk::Encryption.encrypt's output. The
  # ct/iv/tag base64 below double as canaries in assert_no_envelope_leak.
  def encrypted_envelope
    {
      ::Wurk::Encryption::ENVELOPE_MARKER => true,
      'v' => 1,
      'iv' => 'aXYtY2FuYXJ5',
      'ct' => 'Y3QtY2FuYXJ5',
      'tag' => 'dGFnLWNhbmFyeQ=='
    }
  end

  def push_encrypted_to_queue
    payload = job_payload.merge('args' => [99, encrypted_envelope])
    ::Wurk.redis do |c|
      c.call('SADD', 'queues', @queue)
      c.call('LPUSH', "queue:#{@queue}", ::Wurk.dump_json(payload))
    end
    payload['jid']
  end

  def push_encrypted_to_zset(name)
    payload = job_payload.merge('args' => [99, encrypted_envelope])
    ::Wurk.redis { |c| c.call('ZADD', name, ::Time.now.to_f.to_s, ::Wurk.dump_json(payload)) }
    payload['jid']
  end

  # No part of the envelope — marker or any base64 field — may survive into
  # a rendered Web UI payload.
  def assert_no_envelope_leak
    body = last_response.body

    [::Wurk::Encryption::ENVELOPE_MARKER, 'aXYtY2FuYXJ5', 'Y3QtY2FuYXJ5', 'dGFnLWNhbmFyeQ=='].each do |marker|
      refute_includes body, marker, "envelope fragment #{marker.inspect} leaked into Web UI payload"
    end
  end

  def push_fire_history(lid, fired_at)
    ::Wurk.redis do |c|
      c.call('LPUSH', "#{::Wurk::Cron::HISTORY_PREFIX}#{lid}", ::Wurk.dump_json([fired_at, 'abc123']))
    end
  end

  # Mirrors a real heartbeat's wire shape: identity in the `processes` SET,
  # info JSON + per-beat fields in the identity HASH, and (optionally) one
  # in-flight job in the `:work` mirror exactly as Processor publishes it
  # (payload is the raw job JSON string, run_at an epoch int).
  def seed_process(work: false)
    identity = "api-host:99:#{@ns}"
    info = {
      'hostname' => 'api-host', 'started_at' => ::Time.now.to_f - 120, 'pid' => 99,
      'tag' => @ns, 'concurrency' => 10, 'queues' => [@queue], 'labels' => [],
      'identity' => identity, 'version' => ::Wurk::VERSION, 'embedded' => false,
      'cpu_model' => 'AMD EPYC 7702P', 'cores' => 64, 'memory_total_kb' => 16_777_216,
      'cpu_limit' => 2.0, 'memory_limit_kb' => 4_194_304, 'node' => 'k8s-node-1'
    }
    ::Wurk.redis do |c|
      c.call('SADD', ::Wurk::Keys::PROCESSES, identity)
      c.call(
        'HSET', identity,
        'info', ::Wurk.dump_json(info), 'concurrency', '10', 'busy', '2',
        'beat', ::Time.now.to_f.to_s, 'quiet', 'false', 'rss', '262144', 'rtt_us', '150'
      )
      seed_work(c, identity) if work
    end
    identity
  end

  def seed_work(conn, identity)
    payload = ::Wurk.dump_json('class' => @class_name, 'args' => [1], 'queue' => @queue, 'jid' => "jid-#{@ns}")
    entry = ::Wurk.dump_json('queue' => @queue, 'payload' => payload, 'run_at' => ::Time.now.to_i)
    conn.call('HSET', "#{identity}:work", 'tid-1', entry)
  end

  def cleanup_process(identity)
    return if identity.nil?

    ::Wurk.redis do |c|
      c.call('SREM', ::Wurk::Keys::PROCESSES, identity)
      c.call('DEL', identity, "#{identity}:work")
    end
  end

  def seed_batch
    bid = "bid-#{@ns}"[0, 24]
    ::Wurk.redis do |c|
      c.call('ZADD', 'batches', ::Time.now.to_f.to_s, bid)
      c.call(
        'HSET', "b-#{bid}",
        'total', '10', 'pending', '4', 'failures', '1',
        'created_at', ::Time.now.to_f.to_s, 'description', 'Nightly export'
      )
      # Status#complete? recomputes from the live jids set when the `complete`
      # field is absent; seed live jids so the batch reads as in-progress.
      c.call('SADD', "b-#{bid}-jids", 'j1', 'j2', 'j3', 'j4')
    end
    bid
  end

  def cleanup_batch(bid)
    ::Wurk.redis do |c|
      c.call('ZREM', 'batches', bid)
      c.call('DEL', "b-#{bid}", "b-#{bid}-jids", "b-#{bid}-failed", "b-#{bid}-died", "b-#{bid}-kids")
    end
  end

  def seed_limiter(suffix = '')
    name = "lmt-#{@ns}#{suffix}"
    ::Wurk.redis do |c|
      c.call('SADD', ::Wurk::Limiter::LIST_KEY, name)
      c.call('HSET', "lmtr:#{name}", 'type', 'concurrent', 'fingerprint', 'fp', 'options', '{"limit":5}')
    end
    name
  end

  def cleanup_limiter(name)
    ::Wurk.redis do |c|
      c.call('SREM', ::Wurk::Limiter::LIST_KEY, name)
      c.call('DEL', "lmtr:#{name}")
    end
  end

  def limiter_page_names(page)
    get "/wurk/api/limiters?page=#{page}&count=2"

    assert_ok
    json_body[:limiters].map { |r| r[:name] }
  end

  # `jr|1m|<epoch>` is a global (non-namespaced) key, so offset the minute by
  # this fork's pid/object_id to avoid colliding with a parallel worker; a 24h
  # query window still covers it. Returns [epoch, key].
  def seed_history_minute(processed:, failed:, ms:)
    minutes_back = 1 + ((::Process.pid ^ object_id) % 1000)
    epoch = ((::Time.now.to_i / 60) * 60) - (minutes_back * 60)
    key = "jr|1m|#{epoch}"
    ::Wurk.redis { |c| c.call('HSET', key, 'p', processed, 'f', failed, 'ms', ms) }
    [epoch, key]
  end

  def seed_queue_metric(name, size:, latency:)
    minutes_back = 1 + ((::Process.pid ^ object_id) % 1000)
    epoch = ((::Time.now.to_i / 60) * 60) - (minutes_back * 60)
    key = "qm|1m|#{epoch}"
    ::Wurk.redis do |c|
      c.call('SADD', 'queues', name)
      c.call('HSET', key, "#{name}|sz", size, "#{name}|lt", latency)
    end
    [epoch, key]
  end

  def cleanup_queue_metric(name, key)
    return unless key

    ::Wurk.redis do |c|
      c.call('DEL', key)
      c.call('SREM', 'queues', name)
    end
  end

  def seed_cron_loop
    lid = "lid-#{@ns}"[0, 16]
    ::Wurk.redis do |c|
      c.call('SADD', ::Wurk::Cron::PERIODIC_KEY, lid)
      c.call(
        'HSET', "#{::Wurk::Cron::LOOP_PREFIX}#{lid}",
        'schedule', '* * * * *',
        'klass', @class_name,
        'options', '{}',
        'tz', '',
        'paused', '0'
      )
    end
    lid
  end

  def cleanup_cron_loop(lid)
    ::Wurk.redis do |c|
      c.call('SREM', ::Wurk::Cron::PERIODIC_KEY, lid)
      c.call('DEL', "#{::Wurk::Cron::LOOP_PREFIX}#{lid}")
    end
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
