# frozen_string_literal: true

require_relative '../engine_test_helper'
require_relative '../../bench/algo/support'
require 'wurk/web/dashboard/job_scan'

# The dashboard's filters and filtered bulk actions (rows 07-A12, 09-W4 and
# 09-W9 of docs/plans/2026/11/10/101-evidence-driven-improvement-sweep/):
# Dead/Retries filtered by error message or args and acted on as a whole,
# bulk `keys[]` resolved in one round trip, batches by tag and the dead-batches
# listing, oldest-first queue pages and `?days=N` history. Round trips are
# counted by AlgoBench::Tally on a web pool built for the test.
class ApiFiltersTest < Wurk::Test::EngineCase
  def setup
    super
    header 'Sec-Fetch-Site', 'same-origin'
    @pool = ::Wurk::RedisPool.new(size: 2, url: ::Wurk::Test.redis_url, middlewares: [AlgoBench::Tally])
    @pool.with do |conn|
      ::Wurk::Test.flush!(conn)
      # A script's first call on a server costs two more round trips than the rest.
      ::Wurk::Lua::Loader.load_missing(conn)
    end
  end

  def teardown
    @pool.with { |c| ::Wurk::Test.flush!(c) }
    @pool.disconnect!
  ensure
    super
  end

  # --- 07-A12: bulk keys[] ------------------------------------------------------

  # 100 keys were 100 serial ZRANGEBYSCOREs and then 100 deletes, or four
  # commands a kill. Both halves are pipelined now.
  def test_a_bulk_action_costs_pages_of_round_trips_not_one_per_job
    { 'delete' => 3, 'retry' => 9, 'kill' => 12 }.each do |cmd, budget|
      keys = seed_set('retry', 100)
      _, cost = tallied(:post, '/wurk/api/retries', cmd: cmd, keys: keys)

      assert_equal 100, json[:count]
      assert_equal 100, cost.by_command['zrangebyscore']
      assert_operator cost.round_trips, :<=, budget, "#{cmd}: #{cost.inspect}"
      assert_equal 0, ::Wurk::RetrySet.new.size
    end
    assert_equal 100, ::Wurk::DeadSet.new.size
    assert_equal 100, ::Wurk::Queue.new('filters-q').size
  end

  def test_kill_all_costs_pages_of_round_trips
    seed_set('retry', 100)
    _, cost = tallied(:post, '/wurk/api/retries/all/kill')

    assert_equal 100, json[:count]
    assert_operator cost.round_trips, :<=, 16, cost.inspect
    assert_equal 100, ::Wurk::DeadSet.new.size
  end

  def test_add_to_queue_on_a_whole_set_costs_pages_of_round_trips
    seed_set('schedule', 100)
    _, cost = tallied(:post, '/wurk/api/scheduled/all/add_to_queue')

    assert_equal 100, json[:count]
    assert_operator cost.round_trips, :<=, 12, cost.inspect
    assert_equal 100, ::Wurk::Queue.new('filters-q').size
  end

  def test_bulk_action_skips_keys_that_match_nothing
    keys = seed_set('dead', 2)
    post '/wurk/api/dead', cmd: 'delete', keys: [*keys, '1.0|gone', 'no-pipe', '5|']

    assert_equal 2, json[:count]
  end

  # --- 09-W4: filter by error message or args ------------------------------------

  def test_dead_listing_filters_by_error_message_and_by_args
    seed_set('dead', 6) do |i|
      { 'error_message' => i.even? ? "Timeout talking to db#{i}" : 'boom', 'args' => [i, "user-#{i}@x.io"] }
    end

    get '/wurk/api/dead?substr=timeout'

    assert_equal [4, 2, 0], arg_column(:entries)
    assert_equal 3, json[:filtered_total]
    assert json[:filtered_total_exact]

    get "/wurk/api/dead?substr=#{CGI.escape('user-3@x')}"

    assert_equal [3], arg_column(:entries)
  end

  # `failed_at` is written by the first failure and `retried_at` by each later
  # one, in epoch seconds or milliseconds depending on the Sidekiq that wrote it.
  def test_a_row_says_when_the_job_first_failed_and_was_last_retried
    seed_set('retry', 2) { |i| i.zero? ? {} : { 'failed_at' => 1_700_000_100_000, 'retried_at' => 1_700_000_200.5 } }
    get '/wurk/api/retries'

    assert_equal([[1_700_000_100.0, 1_700_000_200.5], [nil, nil]],
                 json[:entries].map { |row| row.values_at(:failed_at, :retried_at) })
    get "/wurk/api/retries/#{CGI.escape("1700000001.0|#{format('%024x', 2)}")}"

    assert_equal [1_700_000_100.0, 1_700_000_200.5], json.values_at(:failed_at, :retried_at)
  end

  def test_retries_listing_filters_by_error_class
    seed_set('retry', 3) { |i| { 'error_class' => i == 1 ? 'Net::ReadTimeout' : 'RuntimeError' } }

    get '/wurk/api/retries?substr=net::read'

    assert_equal [1], arg_column(:entries)
  end

  # A no-match filter over a set bigger than the scan budget stops at the
  # budget, in ~25 round trips rather than one per 50 rows.
  def test_filter_on_a_set_past_the_budget_stops_at_the_budget
    seed_set('dead', ::Wurk::Web::Dashboard::JobScan::LIMIT + 5_000)
    _, cost = tallied(:get, '/wurk/api/dead?substr=nowhere-to-be-found')

    assert_empty json[:entries]
    refute json[:filtered_total_exact]
    assert_operator cost.round_trips, :<=, 25, cost.inspect
  end

  # An error whose only job lies past the budget: the listing has to say how far
  # it read and where to go on, or it reads as "no such job".
  def test_a_match_past_the_budget_is_found_by_carrying_on
    budget = ::Wurk::Web::Dashboard::JobScan::LIMIT
    seed_set('retry', budget + 1_000) { |i| i.zero? ? { 'error_class' => 'OpenSSL::SSL::SSLError' } : {} }

    get '/wurk/api/retries?substr=sslerror'

    assert_equal [[], 0, false], json.values_at(:entries, :filtered_total, :filtered_total_exact)
    assert_equal [0, budget, budget], json.values_at(:cursor, :scanned, :next_cursor)

    get "/wurk/api/retries?substr=sslerror&cursor=#{json[:next_cursor]}"

    assert_equal [0], arg_column(:entries)
    assert_equal [budget, 1_000, nil], json.values_at(:cursor, :scanned, :next_cursor)
    refute json[:filtered_total_exact], 'the count covers only what was read from the cursor on'
  end

  def test_a_filter_too_long_is_refused_by_every_endpoint_that_takes_one
    seed_set('retry', 1)
    long = 'a' * 501
    %w[retries scheduled dead queues/filters-q search batches flows limiters metrics].each do |path|
      get "/wurk/api/#{path}?substr=#{long}"

      assert_equal [400, 'substr is too long (max 500 characters)'], [last_response.status, json[:error]], path
    end
    post "/wurk/api/retries/all/delete?substr=#{long}"

    assert_equal [400, 1], [last_response.status, ::Wurk::RetrySet.new.size]
    get "/wurk/api/retries?substr=#{long.chop}"

    assert_equal 200, last_response.status
  end

  def test_a_filter_that_is_not_utf8_is_refused_by_both_mounts
    seed_set('retry', 1)
    standalone = ::Wurk::Web.config.rack_app(::Wurk::Web.send(:standalone_app))
    %w[retries scheduled dead queues/filters-q search batches flows limiters metrics].each do |path|
      get "/wurk/api/#{path}?substr=%FF"

      assert_equal 400, last_response.status, path
      status, _, body = standalone.call(::Rack::MockRequest.env_for("/api/#{path}?substr=%FF"))

      assert_equal [400, 'substr is not valid UTF-8'], [status, ::JSON.parse(body.each.to_a.join)['error']], path
    end
  end

  # Rails files an array under `_json`, where no action looks for a filter.
  def test_a_json_body_that_is_no_object_deletes_nothing
    seed_set('retry', 1)
    ['[{"substr":"no-such-job"}]', '"no-such-job"'].each do |body|
      post '/wurk/api/retries/all/delete', body, 'CONTENT_TYPE' => 'application/json'

      assert_equal [400, 1], [last_response.status, ::Wurk::RetrySet.new.size], body
    end
  end

  # What a client can put in a payload that a page cannot show.
  ODD = {
    'failed_at' => 'yesterday', 'retried_at' => [1], 'enqueued_at' => 'soon', 'created_at' => { 'a' => 1 },
    'class' => { 'not' => 'a name' }, 'jid' => 12, 'queue' => ['q'], 'args' => 5, 'retry_count' => 'many',
    'error_class' => 7, 'error_message' => { 'nested' => true }, 'error_backtrace' => 3, 'tags' => 'x',
    'display_class' => [], 'wrapped' => 9, 'encrypt' => 'yes'
  }.freeze
  WRAPPER = 'ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper'
  ODD_JOBS = [
    *ODD.map { |field, value| { field => value } }, ODD, { 'args' => [Float::MAX, 'lone \ud800'] },
    { 'class' => WRAPPER, 'args' => 5 }, { 'class' => WRAPPER, 'args' => [{ 'arguments' => 'text' }] },
    { 'class' => WRAPPER, 'wrapped' => 'ActionMailer::MailDeliveryJob', 'args' => [{ 'arguments' => 3 }] }
  ].freeze

  def test_an_odd_value_in_one_job_costs_its_field_and_not_the_page
    ODD_JOBS.each do |odd|
      raw = ::JSON.generate(job(1, 'filters-q').merge(odd))
      spellings = [raw, raw.sub('\\\\ud800', '\\ud800'), raw.sub('"filters-q"', "\"\xFF\"").b]

      spellings.each { |text| assert_pages_stand(odd, text) }
    end
  end

  def test_pages_of_a_filtered_listing_are_pages_of_its_matches
    seed_set('dead', 30) { |i| { 'error_message' => i.even? ? 'keep' : 'drop' } }

    get '/wurk/api/dead?substr=keep&count=10&page=1'

    assert_equal [8, 6, 4, 2, 0], arg_column(:entries)
    assert_equal [15, 30, nil], json.values_at(:filtered_total, :scanned, :next_cursor)
  end

  # Most rows do not match, and one that does not is never parsed.
  def test_a_filter_miss_costs_no_parse_per_row
    seed_set('dead', 2_000)
    get '/wurk/api/dead?substr=warm-up'
    before = GC.stat(:total_allocated_objects)
    get '/wurk/api/dead?substr=nowhere'

    assert_operator (GC.stat(:total_allocated_objects) - before) / 2_000.0, :<, 10
  end

  def test_all_retry_with_substr_retries_only_the_matches
    seed_set('dead', 5) { |i| { 'error_message' => i < 2 ? 'Timeout' : 'boom' } }
    post '/wurk/api/dead/all/retry?substr=timeout'

    assert_equal({ ok: true, count: 2, matched: 2, done: true, cursor: 3 }, json)
    assert_equal 3, ::Wurk::DeadSet.new.size
    assert_equal 2, ::Wurk::Queue.new('filters-q').size
  end

  # As one kill does, and as a kill of picked rows does. "Kill all" with no
  # filter is Sidekiq's kill_all, which notifies nobody.
  def test_a_filtered_kill_fires_the_death_handlers_and_kill_all_does_not
    seed_set('retry', 3) { |i| { 'error_message' => i.zero? ? 'boom' : 'Timeout' } }
    batch_death = seed_batch_member

    assert_equal(%w[2 3 batched], killed_by('/wurk/api/retries/all/kill?substr=timeout'))
    assert_equal 1, ::Wurk::Batch::Status.new(batch_death).data['dead_jids'].size
    assert_empty killed_by('/wurk/api/retries/all/kill')
    assert_equal 4, ::Wurk::DeadSet.new.size
  end

  # The count is what this request killed, not what the filter matched when it
  # looked: here another tab gets to one of the jobs in between.
  def test_a_filtered_kill_counts_only_the_jobs_it_killed
    seed_set('retry', 3)
    taken = ::Wurk::RetrySet.new.first.value
    ::Wurk::DeadSet.class_eval { alias_method :__kill_page, :kill_page }
    ::Wurk::DeadSet.define_method(:kill_page) do |*args, **opts|
      ::Wurk.redis { |c| c.call('ZREM', 'retry', taken) }
      __kill_page(*args, **opts)
    end
    post '/wurk/api/retries/all/kill?substr=boom'

    assert_equal [true, 2, 3, 0], json.values_at(:ok, :count, :matched, :cursor)
    assert_equal 2, ::Wurk::DeadSet.new.size
  ensure
    ::Wurk::DeadSet.class_eval { alias_method :kill_page, :__kill_page }
    ::Wurk::DeadSet.remove_method(:__kill_page)
  end

  def test_all_delete_with_substr_leaves_the_rest
    seed_set('retry', 4) { |i| { 'args' => [i, i.odd? ? 'acct-9' : 'acct-1'] } }
    post '/wurk/api/retries/all/delete?substr=acct-9'

    assert_equal 2, json[:count]
    assert_equal([0, 2], ::Wurk::RetrySet.new.map { |e| e.args.first }.sort)
  end

  def test_all_add_to_queue_with_substr_and_an_unknown_cmd
    seed_set('schedule', 3) { |i| { 'args' => [i, i.zero? ? 'now' : 'later'] } }
    post '/wurk/api/scheduled/all/add_to_queue?substr=now'

    assert_equal 1, json[:count]
    assert_equal 2, ::Wurk::ScheduledSet.new.size

    post '/wurk/api/scheduled/all/explode?substr=now'

    assert_equal 400, last_response.status
  end

  # Past SWEEP_LIMIT matches a request stops, answers done: false and a
  # cursor; sending it back carries on until done.
  def test_filtered_sweep_resumes_from_its_cursor
    limit = ::Wurk::Web::Dashboard::ApiActions::SWEEP_LIMIT
    seed_set('dead', (2 * limit) + 10) { |i| { 'error_message' => i.even? ? 'keep' : 'drop' } }
    post '/wurk/api/dead/all/delete?substr=drop'
    first = json

    assert_equal [limit, false], [first[:count], first[:done]]
    post "/wurk/api/dead/all/delete?substr=drop&cursor=#{first[:cursor]}"

    assert_equal [5, true], [json[:count], json[:done]]
    assert_equal(['keep'], ::Wurk::DeadSet.new.map { |e| e['error_message'] }.uniq)
    assert_equal limit + 5, ::Wurk::DeadSet.new.size
  end

  # --- 09-W9: batches, queue direction, days --------------------------------------

  def test_batches_filter_by_tag_newest_first
    seed_batch('b1', 1, tags: %w[red])
    seed_batch('b2', 2, tags: %w[red blue])
    seed_batch('b3', 3, tags: %w[blue])
    ::Wurk.redis { |c| c.call('SADD', 'tags:red', 'expired-bid') }

    get '/wurk/api/batches?tag=red'

    assert_equal 2, json[:total]
    assert_equal(%w[b2 b1], json[:batches].map { |row| row[:bid] })

    get '/wurk/api/batches?tag=red&page=1&count=1'

    assert_equal(%w[b1], json[:batches].map { |row| row[:bid] })

    get '/wurk/api/batches?tag=none'

    assert_equal [0, []], [json[:total], json[:batches]]
  end

  def test_dead_batches_listing_and_tag_within_it
    seed_batch('b1', 1, tags: %w[red])
    seed_batch('b2', 2, tags: %w[red])
    seed_batch('b3', 3)
    ::Wurk.redis do |c|
      c.call('ZADD', 'dead-batches', 10, 'b1')
      c.call('ZADD', 'dead-batches', 11, 'b3')
    end

    get '/wurk/api/batches?dead=1'

    assert_equal(%w[b3 b1], json[:batches].map { |row| row[:bid] })

    get '/wurk/api/batches?dead=true&tag=red'

    assert_equal(%w[b1], json[:batches].map { |row| row[:bid] })
  end

  def test_queue_direction_asc_lists_oldest_first
    ::Wurk.redis do |c|
      c.call('SADD', 'queues', 'dir')
      7.times { |i| c.call('LPUSH', 'queue:dir', ::JSON.generate(job(i, 'dir'))) }
    end

    get '/wurk/api/queues/dir?count=3&direction=asc'

    assert_equal [0, 1, 2], arg_column(:jobs)
    get '/wurk/api/queues/dir?count=3&page=2&direction=asc'

    assert_equal [6], arg_column(:jobs)
    get '/wurk/api/queues/dir?count=3&page=5&direction=asc'

    assert_empty json[:jobs]
    get '/wurk/api/queues/dir?count=3'

    assert_equal [6, 5, 4], arg_column(:jobs)
    get '/wurk/api/queues/dir?count=2&direction=asc&substr=CostJob&page=1'

    assert_equal [2, 3], arg_column(:jobs)
  end

  def test_history_days_sets_the_window
    get '/wurk/api/history/1h?days=3'

    assert_equal 3 * 86_400, json[:window]
    get '/wurk/api/history/1h?days=999&window=2h'

    assert_equal 180 * 86_400, json[:window]
    get '/wurk/api/history/1h?days=x&window=2h'

    assert_equal 7200, json[:window]
    get '/wurk/api/queue-history/1h?days=2'

    assert_equal 2 * 86_400, json[:window]
  end

  private

  # A retry of a job that belongs to a batch; returns the batch's bid.
  def seed_batch_member
    ::Wurk.redis do |c|
      c.call('ZADD', 'batches', 1, 'kill-bid')
      c.call('HSET', 'b-kill-bid', 'total', '1', 'pending', '1', 'created_at', '1700000000.0')
      c.call('SADD', 'b-kill-bid-jids', 'batched')
      payload = job(9, 'filters-q').merge('jid' => 'batched', 'bid' => 'kill-bid', 'error_message' => 'Timeout')
      c.call('ZADD', 'retry', 1, ::JSON.generate(payload))
    end
    'kill-bid'
  end

  # The jids (short) whose death handlers a POST to `path` fired.
  def killed_by(path)
    jids = []
    handler = ->(job, _error) { jids << job['jid'] }
    ::Wurk.configuration.death_handlers << handler
    post path

    assert_equal 200, last_response.status
    jids.map { |jid| jid.sub(/\A0+/, '') }.sort
  ensure
    ::Wurk.configuration.death_handlers.delete(handler)
  end

  def json = ::JSON.parse(last_response.body, symbolize_names: true)

  # Every page a job is shown on answers, with the good job beside it.
  def assert_pages_stand(odd, raw)
    good = ::JSON.generate(job(2, 'filters-q'))
    ::Wurk.redis do |c|
      ::Wurk::Test.flush!(c)
      c.call('SADD', 'queues', 'filters-q')
      c.call('RPUSH', 'queue:filters-q', good, raw)
      %w[retry schedule dead].each { |set| c.call('ZADD', set, 1, good, 2, raw) }
    end
    ['retries', 'retries?substr=filter', 'retries/groups', 'scheduled', 'dead', 'queues', 'queues/filters-q', 'stats',
     'search?substr=filter'].each do |path|
      get "/wurk/api/#{path}"

      assert_equal 200, last_response.status, "#{path} with #{odd}: #{last_response.body[0, 200]}"
    end
    get '/wurk/api/retries'

    assert_equal 2, json[:entries].size
  end

  def arg_column(key) = json[key].map { |row| row[:args].first }

  def job(index, queue)
    { 'class' => 'CostJob', 'args' => [index], 'queue' => queue, 'jid' => format('%024x', index + 1),
      'created_at' => 1_700_000_000.0, 'enqueued_at' => 1_700_000_000.0 + index, 'retry' => true }
  end

  # `count` entries of `key`, entry i at score 1.7e9 + i, the block adding to
  # each payload. Returns their "<score>|<jid>" keys.
  def seed_set(key, count)
    entries = Array.new(count) do |i|
      payload = job(i, 'filters-q').merge('error_class' => 'RuntimeError', 'error_message' => 'boom')
      payload.merge!(yield(i)) if block_given?
      [1_700_000_000.0 + i, payload]
    end
    ::Wurk.redis do |c|
      entries.each_slice(1_000) do |slice|
        c.call('ZADD', key, *slice.flat_map { |score, payload| [score, ::JSON.generate(payload)] })
      end
    end
    entries.map { |score, payload| "#{score}|#{payload['jid']}" }
  end

  def seed_batch(bid, score, tags: [])
    ::Wurk.redis do |c|
      c.call('ZADD', 'batches', score, bid)
      c.call('HSET', "b-#{bid}", 'total', '1', 'pending', '1', 'created_at', '1700000000.0',
             'tags', ::JSON.generate(tags))
      tags.each { |tag| c.call('SADD', "tags:#{tag}", bid) }
    end
  end

  # [body, AlgoBench::Count] of a request served from the tallied web pool.
  def tallied(verb, path, params = {})
    @pool.with { |c| c.call('PING') }
    cost = AlgoBench.count do
      with_tallied_web_pool { public_send(verb, path, params) }
    end
    [last_response.body, cost]
  end

  def with_tallied_web_pool
    pool = @pool
    config = ::Wurk.configuration
    config.define_singleton_method(:web_redis_pool) { pool }
    yield
  ensure
    config.singleton_class.remove_method(:web_redis_pool)
  end
end
