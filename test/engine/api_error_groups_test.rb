# frozen_string_literal: true

require_relative '../engine_test_helper'
require 'wurk/web/dashboard/routes'

# The Retries and Dead sets by error (GET <set>/groups, POST
# <set>/groups/:group/:cmd) and retries spread over time (`spread`), through
# the engine and, where the transports could differ, the standalone mount.
class ApiErrorGroupsTest < Wurk::Test::EngineCase
  TIMEOUT = ['Net::ReadTimeout', 'timed out after 30s (request req_8Hk2LmQ9)'].freeze
  LIMIT = ::Wurk::Web::Dashboard::JobScan::LIMIT
  SWEEP = ::Wurk::Web::Dashboard::ApiActions::SWEEP_LIMIT

  def setup
    super
    header 'Sec-Fetch-Site', 'same-origin'
    ::Wurk.redis { |c| ::Wurk::Test.flush!(c) }
    ::Wurk::Web.reset_config!
  end

  def teardown
    ::Wurk::Web.reset_config!
    ::Wurk.redis { |c| ::Wurk::Test.flush!(c) }
  ensure
    super
  end

  # --- listing ------------------------------------------------------------------

  def test_groups_name_each_error_once_most_frequent_first
    seed('retry', 5) do |i|
      next failure('Net::ReadTimeout', "timed out after #{i}s (request req_#{i}Hk2LmQ9)") if i < 3

      failure('CardError', 'declined')
    end
    get '/wurk/api/retries/groups'

    assert_equal([['Net::ReadTimeout', 'timed out after Ns (request <id>)', 3], ['CardError', 'declined', 2]],
                 json[:groups].map { |group| group.values_at(:error_class, :message, :count) })
    assert_equal([5, 0, 5, nil, 0], json.values_at(:total, :cursor, :scanned, :next_cursor, :folded))
    assert_equal [{ klass: 'GroupJob', count: 3 }], json[:groups].first[:classes]
    assert_equal [1_700_000_000.0, 1_700_000_102.0], json[:groups].first.values_at(:first_at, :last_at)
  end

  # Counts from half a set are lower bounds, so the answer says where it stopped.
  def test_a_set_past_the_budget_is_grouped_a_stretch_at_a_time
    seed('dead', LIMIT + 500) { |i| failure('E', i < 500 ? 'old' : 'new') }
    get '/wurk/api/dead/groups'

    assert_equal([[%w[new], [LIMIT]], LIMIT], [columns(:message, :count), json[:next_cursor]])
    get "/wurk/api/dead/groups?cursor=#{json[:next_cursor]}"

    assert_equal([%w[old], [500]], columns(:message, :count))
    assert_equal([LIMIT, 500, nil], json.values_at(:cursor, :scanned, :next_cursor))
  end

  # A group shows the error, never the args, and names jobs as the lists do.
  def test_groups_show_nothing_a_redaction_hook_or_encryption_hides
    seed('retry', 2) { |i| failure('E', 'm').merge('args' => ['s3cret'], **(i.zero? ? { 'encrypt' => true } : {})) }
    with_redactor(->(_job) { ['[FILTERED]'] }) { get '/wurk/api/retries/groups' }

    assert_equal([2], json[:groups].map { |group| group[:count] })
    refute_includes last_response.body, 's3cret'
  end

  def test_a_listing_narrows_to_one_group
    seed('retry', 4) { |i| i.odd? ? failure(*TIMEOUT) : failure('CardError', 'declined') }
    id = group_id(*TIMEOUT)
    get "/wurk/api/retries/groups/#{id}"

    assert_equal([[3, 1], 2, true], [args, *json.values_at(:filtered_total, :filtered_total_exact)])
    get "/wurk/api/retries/groups/#{id}?substr=declined"

    assert_empty json[:entries], 'both have to match'
    get "/wurk/api/retries/groups/#{group_id('E', 'gone')}"

    assert_equal [[], 0], json.values_at(:entries, :filtered_total)
  end

  def test_a_malformed_group_is_refused_rather_than_ignored
    seed('retry', 2) { failure(*TIMEOUT) }
    ['x', 'a' * 17, 'A' * 16, "#{'a' * 16}\n"].each do |bad|
      get '/wurk/api/retries', { group: bad }

      assert_equal 400, last_response.status, bad.inspect
      post "/wurk/api/retries/all/delete?#{Rack::Utils.build_query(group: bad)}"

      assert_equal 400, last_response.status, bad.inspect
      post "/wurk/api/retries/groups/#{ERB::Util.url_encode(bad)}/delete"

      assert_equal 400, last_response.status, bad.inspect
    end
    assert_equal 2, ::Wurk::RetrySet.new.size
  end

  # --- acting on a group ----------------------------------------------------------

  def test_a_group_action_reaches_its_jobs_and_no_others
    seed('retry', 6) { |i| i.odd? ? failure(*TIMEOUT) : failure('CardError', 'declined') }
    post "/wurk/api/retries/groups/#{group_id(*TIMEOUT)}/kill"

    assert_equal({ ok: true, count: 3, matched: 3, done: true, cursor: 3 }, json)
    assert_equal(['CardError'], ::Wurk::RetrySet.new.map { |entry| entry['error_class'] }.uniq)
    assert_equal(['Net::ReadTimeout'], ::Wurk::DeadSet.new.map { |entry| entry['error_class'] }.uniq)

    post "/wurk/api/dead/groups/#{group_id(*TIMEOUT)}/retry"

    assert_equal 3, json[:count]
    assert_equal 3, ::Wurk::Queue.new('groups-q').size
    assert_equal 0, ::Wurk::DeadSet.new.size
  end

  # `all/<cmd>` with a group must not fall back to the whole set.
  def test_all_with_a_group_acts_on_the_group
    seed('dead', 4) { |i| i.odd? ? failure(*TIMEOUT) : failure('CardError', 'declined') }
    post "/wurk/api/dead/all/delete?group=#{group_id(*TIMEOUT)}"

    assert_equal 2, json[:count]
    assert_equal 2, ::Wurk::DeadSet.new.size
  end

  def test_a_group_past_one_request_is_finished_from_the_cursor
    seed('dead', (2 * SWEEP) + 10) { |i| i.odd? ? failure(*TIMEOUT) : failure('CardError', 'declined') }
    path = "/wurk/api/dead/groups/#{group_id(*TIMEOUT)}/delete"
    post path

    assert_equal([SWEEP, false], json.values_at(:count, :done))
    # What else happens to the set meanwhile: a new job of each kind on top.
    seed('dead', 2, from: 5_000) { |i| i.odd? ? failure(*TIMEOUT) : failure('CardError', 'declined') }
    post "#{path}?cursor=#{json[:cursor]}"

    assert_equal([5, true], json.values_at(:count, :done))
    left = ::Wurk::DeadSet.new.map { |entry| entry['error_class'] }.tally

    assert_equal({ 'CardError' => SWEEP + 6, 'Net::ReadTimeout' => 1 }, left)
  end

  def test_an_unknown_group_action_is_refused
    seed('dead', 1) { failure(*TIMEOUT) }
    %w[kill spread explode].each do |cmd|
      post "/wurk/api/dead/groups/#{group_id(*TIMEOUT)}/#{cmd}?minutes=5"

      assert_equal 400, last_response.status, cmd
    end
    assert_equal 1, ::Wurk::DeadSet.new.size
  end

  # --- spread ---------------------------------------------------------------------

  def test_spread_reschedules_later_retries_evenly_and_leaves_the_jobs_alone
    now = seed_retries_due_in(*Array.new(100) { |i| 7_200 + i })
    before = payloads
    post '/wurk/api/retries/all/spread?minutes=10'

    assert_equal([true, 100, 100, true, 0], json.values_at(:ok, :count, :matched, :done, :cursor))
    assert_in_delta now + 600, json[:until], 5
    assert_equal before, payloads, 'only the time changes'
    due = scores

    assert(due.all? { |at| at.between?(now - 1, json[:until]) })
    # Ten per minute, not a burst: each tenth of the window gets its tenth.
    assert_equal([10] * 10, due.map { |at| [((at - json[:until] + 600) / 60).floor, 9].min }.tally.sort.map(&:last))
  end

  def test_spread_keeps_the_time_of_a_retry_due_inside_the_window
    now = seed_retries_due_in(30, 7_200)
    post '/wurk/api/retries/all/spread?minutes=5'

    assert_equal([1, true], json.values_at(:count, :done))
    assert_in_delta now + 30, scores.find { |at| (at - now - 30).abs < 0.001 }, 0.001
  end

  # The window is fixed by the first request: the next one gets its end back.
  def test_a_long_spread_carries_on_to_the_same_end
    now = seed_retries_due_in(*Array.new(SWEEP + 20) { |i| 7_200 + i })
    post '/wurk/api/retries/all/spread?minutes=10'
    first = json

    assert_equal([SWEEP, false, 0], first.values_at(:count, :done, :cursor))
    post "/wurk/api/retries/all/spread?minutes=10&cursor=#{first[:cursor]}&until=#{first[:until]}"

    assert_equal([20, true, first[:until]], json.values_at(:count, :done, :until))
    assert_operator scores.max, :<=, first[:until]
    post "/wurk/api/retries/all/spread?minutes=1&until=#{now + 1_000_000}"

    assert_operator json[:until], :<=, ::Time.now.to_f + 60, '`until` cannot stretch the window'
  end

  # The rest of the jobs would all fall due at the end of the window, at once.
  def test_a_spread_whose_time_is_up_is_refused_and_moves_nothing
    now = seed_retries_due_in(7_200, 7_201)
    [now - 60, now + 5].each do |ends|
      post "/wurk/api/retries/all/spread?minutes=5&until=#{ends}"

      assert_equal 400, last_response.status
      assert_match(/run out/, json[:error])
    end
    assert_operator scores.min, :>, now + 7_000
  end

  def test_spread_narrows_to_a_group_or_a_filter
    now = seed_retries_due_in(*7_200..7_203) { |i| i.odd? ? failure(*TIMEOUT) : failure('CardError', 'declined') }
    post "/wurk/api/retries/groups/#{group_id(*TIMEOUT)}/spread?minutes=5"

    assert_equal 2, json[:count]
    assert_equal(2, scores.count { |at| at > now + 7_000 })
    post '/wurk/api/retries/all/spread?minutes=5&substr=declined'

    assert_equal 2, json[:count]
    assert_equal 0, ::Wurk::Queue.new('groups-q').size
  end

  # Deleted or picked up by the scheduler between the read and the write.
  def test_spread_does_not_bring_back_a_job_that_left
    seed_retries_due_in(7_200, 7_201)
    set = ::Wurk::RetrySet.new
    gone, stays = set.map(&:value)
    set.delete_by_value('retry', gone)

    assert_equal 1, set.spread([gone, stays], 10.0..20.0)
    refute_includes payloads, gone
  end

  def test_spread_needs_a_time_and_a_retry_set
    seed_retries_due_in(7_200)
    [nil, '', '0', '-5', 'soon', '1441'].each do |minutes|
      post "/wurk/api/retries/all/spread?#{Rack::Utils.build_query(minutes: minutes)}"

      assert_equal 400, last_response.status, minutes.inspect
    end
    post '/wurk/api/scheduled/all/spread?minutes=5'

    assert_equal 400, last_response.status
    post '/wurk/api/dead/all/spread?minutes=5'

    assert_equal 400, last_response.status
  end

  # --- gates, on both transports ----------------------------------------------------

  WRITES = ["/api/retries/groups/#{'a' * 16}/kill", "/api/dead/groups/#{'a' * 16}/delete",
            '/api/retries/all/spread?minutes=5'].freeze

  def test_every_new_write_is_refused_in_read_only_mode_and_reads_are_not
    ::Wurk::Web.configure { |config| config.read_only = true }

    WRITES.each { |path| assert_equal [403, 403], both(:post, path), path }
    assert_equal [200, 200], both(:get, '/api/dead/groups')
  end

  def test_every_new_route_asks_the_authorization_hook
    ::Wurk::Web.configure { |config| config.authorization { |_env, _verb, path| !path.include?('/api/') } }

    WRITES.each { |path| assert_equal [403, 403], both(:post, path), path }
    assert_equal [403, 403], both(:get, '/api/retries/groups')
  end

  def test_every_new_write_needs_the_same_origin
    WRITES.each do |path|
      assert_equal [403, 403], both(:post, path, site: 'cross-site'), path
      assert_equal [200, 200], both(:post, path), path
    end
  end

  private

  def json = ::JSON.parse(last_response.body, symbolize_names: true)

  def args = json[:entries].map { |row| row[:args].first }

  def columns(*names) = names.map { |name| json[:groups].map { |group| group[name] } }

  def scores = ::Wurk::RetrySet.new.map(&:score)

  def payloads = ::Wurk::RetrySet.new.map(&:value).sort

  def group_id(error_class, message)
    ::Wurk::Web::Dashboard::ErrorGroups::Fingerprints.new.of(error_class, message).id
  end

  def failure(error_class, message) = { 'error_class' => error_class, 'error_message' => message }

  # `count` failed jobs, job i at score 1.7e9 + i.
  def seed(key, count, from: 0)
    rows = Array.new(count) do |i|
      job = { 'class' => 'GroupJob', 'args' => [from + i], 'queue' => 'groups-q', 'jid' => format('%024x', from + i),
              'failed_at' => 1_700_000_000.0 + from + i, 'retried_at' => 1_700_000_100.0 + from + i, 'retry' => true }
      [1_700_000_000.0 + from + i, ::JSON.generate(job.merge(yield(i)))]
    end
    ::Wurk.redis { |c| rows.each_slice(1_000) { |slice| c.call('ZADD', key, *slice.flatten) } }
  end

  # Retries due `seconds` from now, in order; returns now.
  def seed_retries_due_in(*seconds)
    now = ::Time.now.to_f
    seconds.each_with_index do |delay, i|
      job = { 'class' => 'GroupJob', 'args' => [i], 'queue' => 'groups-q', 'jid' => format('%024x', i) }
      job.merge!(block_given? ? yield(i) : failure(*TIMEOUT))
      ::Wurk.redis { |c| c.call('ZADD', 'retry', now + delay, ::JSON.generate(job)) }
    end
    now
  end

  def with_redactor(hook)
    original = ::Wurk.configuration.instance_variable_get(:@options)
    ::Wurk.configuration.instance_variable_set(:@options, original.merge(redact_args: hook))
    yield
  ensure
    ::Wurk.configuration.instance_variable_set(:@options, original)
  end

  # The status of one request from the engine and from the standalone mount.
  def both(verb, path, site: 'same-origin')
    public_send(verb, "/wurk#{path}", {}, 'HTTP_SEC_FETCH_SITE' => site)
    env = Rack::MockRequest.env_for(path, method: verb.to_s.upcase, 'HTTP_SEC_FETCH_SITE' => site)
    status, _headers, body = ::Wurk::Web::PoolScope.scope { standalone.call(env) }
    body.close if body.respond_to?(:close)
    [last_response.status, status]
  end

  # `run Sidekiq::Web` without its handover to an engine that is loaded.
  def standalone = ::Wurk::Web.config.rack_app(::Wurk::Web.send(:standalone_app))
end
