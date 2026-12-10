# frozen_string_literal: true

require_relative '../test_helper'
require 'delegate'
require 'wurk/unique_jobs'
require 'wurk/client/buffered'

class ClientUniqueEnqueueFailureTest < Wurk::Test::UnitCase
  class Job
    include Wurk::Job

    sidekiq_options queue: 'unique-enqueue', lock: :until_executed, lock_ttl: 60, on_conflict: :log,
                    lock_args_method: ->(args) { [args.first] }
  end

  class LostReplyClient < Wurk::Client
    private

    def atomic_push(conn, payloads)
      payload = payloads.fetch(0)
      conn.call('LPUSH', "queue:#{payload.fetch('queue')}", Wurk.dump_json(payload))
      raise RedisClient::ConnectionError, 'lost enqueue reply'
    end
  end

  class SecondPipelineReplyLoss < SimpleDelegator
    def initialize(connection)
      super
      @pipelines = 0
    end

    def pipelined(&)
      @pipelines += 1
      result = __getobj__.pipelined(&)
      raise RedisClient::ConnectionError, 'lost second enqueue reply' if @pipelines == 2

      result
    end
  end

  class FaultingPool < SimpleDelegator
    def with
      __getobj__.with { |conn| yield SecondPipelineReplyLoss.new(conn) }
    end
  end

  def run(*args, &)
    Wurk::Client::Buffered.unbuffered { super(*args, &) }
  end

  def setup
    super
    Wurk::UniqueJobs.reset!
    Wurk.configuration.client_middleware.add(Wurk::UniqueJobs::Middleware::Client)
    @key = SecureRandom.hex(8)
  end

  def teardown
    Wurk.configuration.client_middleware.remove(Wurk::UniqueJobs::Middleware::Client)
    Wurk::UniqueJobs.reset!
    super
  end

  def test_releasing_an_invalid_enqueue_claim_allows_a_valid_retry
    assert_raises(ArgumentError) { Job.perform_async(@key, Object.new) }

    assert Job.perform_async(@key, 'valid')
    assert_nil Job.perform_async(@key, 'duplicate')
  end

  def test_releasing_unsubmitted_bulk_claims_allows_each_job_to_retry
    second = "#{@key}-second"
    assert_raises(ArgumentError) { Job.perform_bulk([[@key, 'valid'], [second, Object.new]]) }

    assert Job.perform_async(@key, 'valid')
    assert Job.perform_async(second, 'valid')
  end

  def test_an_aborted_batch_releases_its_unflushed_claim
    assert_raises(RuntimeError) do
      Wurk::Batch.new.jobs do
        assert Job.perform_async(@key, 'valid')
        raise 'abort batch before flush'
      end
    end

    assert Job.perform_async(@key, 'valid')
  end

  def test_a_lost_reply_preserves_the_claim_of_the_written_job
    assert_raises(RedisClient::ConnectionError) do
      LostReplyClient.new.push('class' => Job, 'args' => [@key])
    end

    assert_nil Job.perform_async(@key)
    assert_equal(1, Wurk.redis { |conn| conn.call('LLEN', 'queue:unique-enqueue') })
  end

  def test_partial_write_releases_only_the_unattempted_group
    client = Wurk::Client.new
    payloads = %w[first second third].map do |group|
      { 'class' => Job, 'queue' => "unique-enqueue-#{group}", 'args' => ["#{@key}-#{group}"] }
    end
    prepared = payloads.map { |payload| client.prepare_push(payload) }
    faulting = Wurk::Client.new(pool: FaultingPool.new(Wurk.configuration.redis_pool))

    assert_raises(RedisClient::ConnectionError) { faulting.push_prepared(prepared) }
    assert_nil client.push(payloads[0])
    assert_nil client.push(payloads[1])
    assert client.push(payloads[2])
    depths = Wurk.redis do |conn|
      payloads.map { |payload| conn.call('LLEN', "queue:#{payload.fetch('queue')}") }
    end

    assert_equal [1, 1, 1], depths
  end

  def test_enqueue_claim_value_stays_readable_as_a_lock_timestamp
    jid = Job.perform_async(@key)
    holder = Wurk.redis do |conn|
      payload = Wurk.load_json(conn.call('LINDEX', 'queue:unique-enqueue', 0))
      conn.call('HGET', Wurk::UniqueJobs::Key.new(payload.fetch('lock_digest')).locked, jid)
    end

    assert_match(/\A\d+\.\d{18}\z/, holder)
    assert_in_delta Time.now.to_f, Float(holder), 5
  end

  def test_an_old_acquisition_cannot_release_its_replacement
    item = { 'jid' => @key, 'class' => Job.name, 'queue' => 'unique-enqueue',
             'lock' => 'until_executed', 'lock_ttl' => 60, 'lock_digest' => "uniquejobs:#{@key}" }
    original = Wurk::UniqueJobs::Locksmith.new(item)
    replacement = Wurk::UniqueJobs::Locksmith.new(item)

    assert_equal [@key, true], original.lock_for_enqueue('enqueue:original')
    assert_equal [@key, false], replacement.lock_for_enqueue('enqueue:duplicate')
    Wurk.redis { |conn| conn.call('PEXPIREAT', original.key.locked, 1) }

    assert_equal [@key, true], replacement.lock_for_enqueue('enqueue:replacement')

    refute original.abandon_enqueue('enqueue:original')
    assert_predicate replacement, :locked?
  end
end
