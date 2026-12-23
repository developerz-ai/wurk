# frozen_string_literal: true

require_relative '../test_helper'
require 'wurk/api/app'
require 'json'
require 'yaml'

# Which job values `POST /v1/jobs` and `/v1/jobs/bulk` take. The API stores what
# a Ruby producer could store: a value is refused only when it cannot be written
# or could never run. Anything narrower breaks a producer whose jobs run today,
# because a worker ignores most options it cannot read, and which ones depends on
# its logger, its middleware and whether it is Wurk or stock Sidekiq.
class ApiJobValuesTest < Wurk::Test::UnitCase
  parallelize_me!

  TOKEN = 'api-job-values-token-0123456789'
  SPEC = YAML.safe_load_file(File.expand_path('../../docs/api/openapi.yaml', __dir__)).dig('components', 'schemas')

  # One value of every JSON type.
  SAMPLES = {
    'boolean' => true, 'integer' => 3, 'number' => 1.5, 'string' => 'sample', 'array' => ['a'], 'object' => { 'a' => 1 }
  }.freeze
  # Read by the worker alone, so nothing here can say a value is wrong.
  UNCHECKED = %w[queue retry backtrace dead retry_queue expires_in encrypt unique_for unique_until log_level locale
                 wrapped].freeze

  def self.properties(schema)
    schema.fetch('allOf', [schema]).reduce({}) do |all, part|
      part = SPEC.fetch(part['$ref'].split('/').last) if part['$ref']
      all.merge(part.fetch('properties', {}))
    end
  end

  def setup
    super
    @queue = "q-#{Process.pid}-#{object_id}"
  end

  def teardown
    Wurk::Unique.disable!
    super
  end

  # --- The published contract --------------------------------------------

  def test_the_contract_lists_the_keys_the_server_allows
    job = self.class.properties(SPEC.fetch('JobRequest')).keys
    bulk = self.class.properties(SPEC.fetch('BulkRequest')).keys

    assert_equal Wurk::API::Validation::JOB_KEYS.sort, job.sort
    # `collapse` decides per job, so a bulk push refuses it.
    assert_equal (Wurk::API::Validation::JOB_KEYS + Wurk::API::Validation::BULK_KEYS - ['collapse']).sort, bulk.sort
  end

  def test_every_type_the_contract_declares_is_accepted
    self.class.properties(SPEC.fetch('JobOptions')).each do |key, schema|
      Array(schema['type']).each do |type|
        status, body = post('/v1/jobs', key => SAMPLES.fetch(type))

        assert_equal 201, status, "#{key} as #{type}: #{body['detail']}"
      end
    end
  end

  # --- Values that must stay accepted ------------------------------------

  def test_an_option_of_another_type_is_stored_as_it_came
    UNCHECKED.each do |key|
      [*SAMPLES.values, false, nil, 0, -1, 0.5, 10**20, '5', 'two words', 'x' * 256, "a\nb"].each do |value|
        next if key == 'queue' && value.nil?
        # The I18n middleware fills an empty locale once any test of the process has loaded it.
        next if key == 'locale' && !value

        status, body = post('/v1/jobs', key => value)

        assert_equal 201, status, "#{key}: #{value.inspect} was refused: #{body['detail']}"
        assert_operator value, :eql?, stored(body['jid'])[key], key unless key == 'queue'
      end
    end
  end

  def test_other_values_that_ran_before_still_do
    [['tags', [1, nil]], ['timeout', 10**20], ['deadline', 10**20], %w[retry_for 5], ['at', -1]].each do |key, value|
      assert_equal 201, post('/v1/jobs', key => value).first, "#{key}: #{value.inspect}"
    end
    [['batch_size', 1.5], ['batch_size', nil], ['batch_size', false], ['spread_interval', 10**20]].each do |key, value|
      assert_equal 201, post('/v1/jobs/bulk', 'args' => [[1], [2]], key => value).first, "#{key}: #{value.inspect}"
    end
  end

  # --- Values that never worked ------------------------------------------

  # 1e400 parses as Infinity, which JSON cannot write back.
  def test_a_number_too_large_for_json_is_refused
    (UNCHECKED - ['queue']).each { |key| assert_refused '/v1/jobs', %("args":[],"#{key}":1e400) }
    assert_refused '/v1/jobs', '"args":[1e400]'
    assert_refused '/v1/jobs/bulk', '"args":[[1],[-1e400]]'
  end

  def test_a_time_that_never_comes_is_refused
    assert_refused '/v1/jobs', '"args":[],"at":1e400'
    assert_refused '/v1/jobs/bulk', '"args":[[1],[2]],"at":[5,1e400]'
    assert_refused '/v1/jobs/bulk', '"args":[[1],[2]],"spread_interval":1e400'
  end

  def test_text_that_is_not_utf8_is_refused
    assert_includes assert_refused('/v1/jobs', %("args":["\xFF"])), 'UTF-8'
    assert_includes assert_refused('/v1/jobs', %("args":[],"locale":"\xFF")), 'UTF-8'
  end

  def test_a_batch_size_that_is_not_a_number_is_refused
    ['"x"', '"5"', 'true', '[]', '{}', '1e400', '-1e400', '100000000000000000000', '0', '-5'].each do |size|
      assert_refused '/v1/jobs/bulk', %("args":[[1],[2]],"batch_size":#{size})
    end
  end

  # `unique_for` becomes the TTL of a Redis key only where unique jobs are on.
  # Everywhere else it is one more option nobody reads.
  def test_a_lock_redis_cannot_hold_is_refused_where_locks_are_taken
    values = %w[0 -1 0.5 100000000000000000000]

    values.each { |value| assert_equal 201, post('/v1/jobs', 'unique_for' => JSON.parse(value)).first, value }

    clear
    Wurk::Unique.enable!(Wurk::Configuration.new)

    [*values, '1e400', '"0"'].each { |value| assert_refused '/v1/jobs', %("args":[],"unique_for":#{value}) }
    assert_refused '/v1/jobs', '"args":[],"unique_for":60,"at":100000000000000000000'
    # Each with its own arguments: a default chain that an earlier test left the middleware
    # in takes these locks, and the same job again would be a duplicate.
    [60, 1.5, '60', true, false, 'x'].each do |value|
      assert_equal 201, post('/v1/jobs', 'args' => [value.inspect], 'unique_for' => value).first, value.inspect
    end
  end

  private

  def assert_refused(path, fields)
    status, body = post_raw(path, %({"class":"JobValues","queue":"#{@queue}",#{fields}}))

    assert_equal [400, 'invalid_request'], [status, body['type']], fields
    assert_equal 0, queued.size, fields
    body['detail']
  end

  def queued = Wurk.redis { |conn| conn.call('LRANGE', "queue:#{@queue}", 0, -1) }
  def clear = Wurk.redis { |conn| conn.call('DEL', "queue:#{@queue}") }

  def stored(jid) = queued.map { |raw| JSON.parse(raw) }.find { |job| job['jid'] == jid } || {}

  def post(path, options)
    post_raw(path, JSON.generate({ 'class' => 'JobValues', 'args' => [], 'queue' => @queue }.merge(options)))
  end

  def post_raw(path, raw)
    env = Rack::MockRequest.env_for(path, method: 'POST', input: raw.b)
    env['HTTP_AUTHORIZATION'] = "Bearer #{TOKEN}"
    status, _headers, body = app.call(env)
    [status, JSON.parse(body.join)]
  end

  def app
    @app ||= Wurk::API::App.new(config: Wurk::Configuration.new.tap { |c| c.api_token(TOKEN, scopes: %i[admin]) })
  end
end
