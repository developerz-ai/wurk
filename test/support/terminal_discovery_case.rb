# frozen_string_literal: true

require_relative '../test_helper'
require_relative 'terminal_discovery_fixture'
require 'stringio'

class TerminalDiscoveryCase < Wurk::Test::UnitCase
  Discovery = Wurk::Batch::TerminalDiscovery

  def setup
    super
    @queue = "terminal-discovery-#{Process.pid}-#{object_id}"
    @due = "#{@queue}:due"
    @body = "#{@queue}:body"
    @before = "#{@queue}:before"
    @after = "#{@queue}:after"
    @config = Wurk::Configuration.new
    @config.redis = { url: Wurk::Test.redis_url }
    @config.logger = Logger.new(StringIO.new)
    @reports = []
    @config.error_handlers.replace([->(error, context, _) { @reports << [error, context] }])
    @capsule = @config.default_capsule
    @capsule.queues = [@queue]
    @capsule.fetcher = Wurk::Fetcher::Reliable.new(@capsule)
    @pool = @capsule.redis_pool
    @cohort = Discovery::Cohort.new(job_class: WurkTerminalDiscoveryFixture::ProtocolWorker)
    @store = Discovery::Store.new(capsule: @capsule, journal: @due)
    @producer = Discovery::Producer.new(store: @store, cohort: @cohort)
    @config.death_handlers.replace([
                                     ->(*) { @pool.with { |connection| connection.call('INCR', @before) } },
                                     @producer,
                                     ->(*) { @pool.with { |connection| connection.call('INCR', @after) } }
                                   ])
    @config.server_middleware do |chain|
      chain.add Wurk::Batch::ServerMiddleware
      chain.prepend Discovery::ReplayGuard, @store, @cohort
    end
    @processor = Wurk::Processor.new(@capsule)
  end

  def teardown
    Thread.current.thread_variable_set(Wurk::Fetcher::Reliable::CLAIM_KEY, nil)
    @config.reset_redis_pools!
    Wurk::Processor::PROCESSED.reset
    Wurk::Processor::FAILURE.reset
    Wurk::Processor::WORK_STATE.clear
    super
  end

  private

  def accepted_receipt
    receipt = enqueue
    @processor.process_one
    @capsule.fetcher.flush_pending_acks
    receipt
  end

  def due_again(receipt, lease)
    @pool.with do |connection|
      connection.call('PEXPIREAT', lease, 1)
      connection.call('ZADD', @due, 'XX', 0, receipt.member)
    end
  end

  def enqueue(refusal: nil, legacy: false, body: @body)
    batch = Wurk::Batch.new
    jid = SecureRandom.hex(12)
    generation = SecureRandom.hex(12)
    receipt = Discovery::Receipt.new(bid: batch.bid, jid: jid, generation: generation)
    unless legacy
      @pool.with do |connection|
        connection.call('HSET', receipt.batch_key, '_wurk_ack_protocol', 'success-v1')
        connection.call('HSET', receipt.tokens_key, jid, generation)
        connection.call('EXPIRE', receipt.tokens_key, Wurk::Batch::DEFAULT_EXPIRY_SECONDS)
      end
    end
    klass = legacy ? WurkTerminalDiscoveryFixture::LegacyWorker : WurkTerminalDiscoveryFixture::ProtocolWorker
    args = legacy ? [body] : [generation, body, refusal]
    batch.jobs do
      Wurk::Client.new(pool: @pool).push('class' => klass, 'jid' => jid, 'queue' => @queue,
                                         'args' => args, 'retry' => false, 'bid' => batch.bid)
    end
    receipt
  end

  def private_queue = Wurk::Fetcher::Reliable.private_queue_name(Wurk::Keys.queue(@queue))
  def length(key) = @pool.with { |connection| connection.call('LLEN', key) }
  def value(key) = @pool.with { |connection| connection.call('GET', key) }
end
