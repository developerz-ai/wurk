# frozen_string_literal: true

require_relative '../engine_test_helper'

# `config[:redact_args]` in the dashboard JSON: the queue and retry listings
# show the hook's array, while the payload in Redis stays byte-for-byte what
# was pushed.
class ApiRedactionTest < Wurk::Test::EngineCase
  parallelize_me!

  REDACTOR = ->(job) { [job['args'].first, '[FILTERED]'] }

  def setup
    super
    @ns = "wurkredact:#{::Process.pid}:#{object_id}"
    @queue = "#{@ns}-q"
    # The dummy app's options may already be frozen by an earlier boot path;
    # the hook is read per request, so a swapped-in copy is enough.
    @original = ::Wurk.configuration.instance_variable_get(:@options)
    @options = @original.merge(redact_args: REDACTOR)
    ::Wurk.configuration.instance_variable_set(:@options, @options)
    @retry_members = []
  end

  def teardown
    ::Wurk.configuration.instance_variable_set(:@options, @original)
    ::Wurk.redis do |c|
      c.call('DEL', "queue:#{@queue}")
      c.call('SREM', 'queues', @queue)
      # `retry` is shared with every other test on this DB; only our own member goes.
      c.call('ZREM', 'retry', *@retry_members) unless @retry_members.empty?
    end
  ensure
    super
  end

  def test_queue_listing_shows_redacted_args_and_redis_is_untouched
    raw = push('queue')
    get "/wurk/api/queues/#{@queue}"

    assert_equal 200, last_response.status
    job = JSON.parse(last_response.body)['jobs'].find { |j| j['jid'] == 'redact-jid' }

    assert_equal ['user-1', '[FILTERED]'], job['args']
    refute_includes last_response.body, 's3cret'
    assert_equal([raw], ::Wurk.redis { |c| c.call('LRANGE', "queue:#{@queue}", 0, -1) })
  end

  def test_retry_listing_shows_redacted_args
    push('retry')
    get '/wurk/api/retries'

    assert_equal 200, last_response.status
    entry = JSON.parse(last_response.body)['entries'].find { |e| e['jid'] == 'redact-jid' }

    assert_equal ['user-1', '[FILTERED]'], entry['args']
  end

  # A search that found the job by a value the hook hides would confirm the
  # guess, however the row is then shown.
  def test_search_and_filters_cannot_find_a_job_by_a_hidden_value
    push('queue')
    push('retry')
    { 's3cret' => 0, 'password' => 0, 'user-1' => 2, 'redactjob' => 2 }.each do |typed, found|
      get '/wurk/api/search', { substr: typed }
      hits = JSON.parse(last_response.body)['hits'].count { |hit| hit['jid'] == 'redact-jid' }

      assert_equal found, hits, "search for #{typed}"
      get '/wurk/api/retries', { substr: typed }
      entries = JSON.parse(last_response.body)['entries'].count { |entry| entry['jid'] == 'redact-jid' }

      assert_equal found / 2, entries, "filter by #{typed}"
    end
  end

  # A payload carries its arguments more than once: a unique lock's copy, its
  # digest, current attributes. Only what the page shows may answer.
  def test_search_does_not_confirm_a_hidden_value_through_another_field
    copies = { 'lock_args' => ['s3cret'], 'unique_digest' => 'uniq:s3cret', 'cattr' => { 'token' => 's3cret' },
               'tags' => ['s3cret'] }
    push('retry', copies)
    [{ substr: 's3cret' }, { substr: 'uniq:' }, { substr: 's3cretZ' }].each do |params|
      get '/wurk/api/search', params

      assert_equal 0, JSON.parse(last_response.body)['total'], params.inspect
    end
  end

  # Encryption hides the last argument with no hook installed.
  def test_search_does_not_confirm_an_encrypted_argument_through_another_field
    @options[:redact_args] = nil
    push('retry', 'encrypt' => true, 'lock_args' => ['s3cret'], 'args' => %w[user-1 sealed])
    { 's3cret' => 0, 'sealed' => 0, 'user-1' => 1, 'encrypted data' => 1 }.each do |typed, found|
      get '/wurk/api/search', { substr: typed }

      assert_equal found, JSON.parse(last_response.body)['total'], typed
    end
  end

  def test_search_finds_a_job_by_the_mask_it_shows
    push('retry')
    get '/wurk/api/search', { substr: '[filtered]' }

    assert_equal 1, JSON.parse(last_response.body)['total']
  end

  def test_a_job_that_says_it_is_not_encrypted_is_found_by_any_field
    @options[:redact_args] = nil
    push('retry', 'encrypt' => false, 'tags' => ['vip-tag'])
    get '/wurk/api/search', { substr: 'vip-tag' }

    assert_equal 1, JSON.parse(last_response.body)['total']
  end

  # A refused job quotes its arguments in the error.
  def test_a_refused_job_does_not_show_its_arguments
    push('retry', 'class' => nil)
    header 'Sec-Fetch-Site', 'same-origin'
    post '/wurk/api/retries/all/retry?substr=redact-jid'

    assert_equal 422, last_response.status
    assert_equal(['ArgumentError'], JSON.parse(last_response.body)['failed'].map { |failure| failure['error'] })
  end

  def test_raising_hook_fails_closed
    @options[:redact_args] = ->(_job) { raise 'boom' }
    push('queue')
    get "/wurk/api/queues/#{@queue}"

    job = JSON.parse(last_response.body)['jobs'].find { |j| j['jid'] == 'redact-jid' }

    assert_equal Wurk::Redact::FAILED, job['args']
    refute_includes last_response.body, 's3cret'
  end

  private

  def push(where, extra = {})
    raw = ::Wurk.dump_json({ 'class' => 'RedactJob', 'queue' => @queue, 'jid' => 'redact-jid',
                             'args' => ['user-1', { 'password' => 's3cret' }],
                             'created_at' => Time.now.to_f, 'enqueued_at' => Time.now.to_f }.merge(extra))
    ::Wurk.redis do |c|
      if where == 'queue'
        c.call('SADD', 'queues', @queue)
        c.call('LPUSH', "queue:#{@queue}", raw)
      else
        c.call('ZADD', 'retry', Time.now.to_f.to_s, raw)
        @retry_members << raw
      end
    end
    raw
  end
end
