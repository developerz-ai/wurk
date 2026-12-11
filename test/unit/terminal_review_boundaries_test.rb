# frozen_string_literal: true

require_relative '../support/terminal_discovery_case'
require_relative '../support/terminal_review_fixture'
require 'open3'
require 'rbconfig'
class TerminalReviewBoundariesTest < TerminalDiscoveryCase
  def test_transient_authority_read_does_not_register_death_before_perform
    receipt = successful_delivery
    original = @store.method(:state)
    calls = 0
    @store.define_singleton_method(:state) do |delivery|
      calls += 1
      raise RedisClient::ReadTimeoutError, 'synthetic authority timeout' if calls == 1

      original.call(delivery)
    end
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal '1', value(@body)
    assert_equal 0, length(private_queue)
    assert_empty @store.due(10)
    assert_nil value(@before)
    assert_equal 2, calls
    assert_equal 1, @store.state(receipt)
  end

  def test_body_storage_failure_still_uses_the_normal_terminal_policy
    receipt = successful_delivery(klass: WurkTerminalReviewFixture::ReadFailureWorker)
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal '1', value(@body)
    assert_equal [receipt.member], @store.due(10)
    assert_equal '1', value(@before)
    assert_equal 0, length(private_queue)
  end

  def test_shutdown_in_first_required_handler_does_not_ack_the_original_delivery
    enqueue
    @config.death_handlers[1] = ->(*) { raise Wurk::Shutdown }
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 1, length(private_queue)
    assert_equal '1', value(@body)
    assert_equal '1', value(@before)
    assert_nil value(@after)
  end

  def test_other_terminal_delivery_cannot_project_a_replaced_generation_death_witness
    first = successful_delivery
    other = Discovery::Receipt.new(bid: first.bid, jid: SecureRandom.hex(12), generation: SecureRandom.hex(12))
    @pool.with do |conn|
      conn.call('HSET', first.tokens_key, other.jid, other.generation)
      conn.call('SADD', "#{first.batch_key}-jids", other.jid)
      conn.call('HSET', first.batch_key, 'pending', '2', 'total', '2')
      conn.call('SADD', "#{first.batch_key}-failed", first.jid)
      conn.call('HSET', first.batch_key, 'failures', '1')
    end
    @store.register(first)
    claim = @store.claim(first)
    script = Wurk::Lua::SCRIPTS.fetch(:terminal_death_ack)
    marker = '-- wurk-death-ack-committed:'
    halted = script.sub(marker, "error('injected after first death commit')\n#{marker}")
    keys = death_keys(first, claim)
    assert_raises(RedisClient::CommandError) do
      @pool.with { |conn| conn.call('EVAL', halted, keys.size, *keys, first.jid, Wurk::Batch::DEFAULT_EXPIRY_SECONDS, first.generation, claim.token) }
    end
    @pool.with { |conn| conn.call('HSET', first.tokens_key, first.jid, 'replacement-generation') }
    @store.register(other)
    next_claim = @store.claim(other)
    @pool.with do |conn|
      next_claim.acknowledge(conn, bid: other.bid, jid: other.jid, expiry: Wurk::Batch::DEFAULT_EXPIRY_SECONDS)

      assert_equal 1, conn.call('SISMEMBER', "#{first.batch_key}-jids", first.jid)
      assert_equal 0, conn.call('SISMEMBER', "#{first.batch_key}-died", first.jid)
      assert_equal 1, conn.call('SISMEMBER', "#{first.batch_key}-died", other.jid)
      assert_equal conn.call('SCARD', "#{first.batch_key}-failed").to_s, conn.call('HGET', first.batch_key, 'failures')
    end
  end

  def test_actual_reaper_retires_committed_success_without_repeating_its_body
    receipt = successful_delivery
    @pool.with do |conn|
      conn.call('HSET', receipt.batch_key, 'callbacks', JSON.dump([['success', 'ReviewCallback', {}]]),
                'callback_queue', @queue)
    end
    library = File.expand_path('../../lib', __dir__)
    fixture = File.expand_path('../support/terminal_review_fixture', __dir__)
    program = <<~CHILD
      config = Wurk.configuration
      config.redis = {url: ARGV.fetch(0)}
      config.logger = Logger.new(IO::NULL)
      capsule = config.default_capsule
      capsule.queues = [ARGV.fetch(1)]
      capsule.fetcher = Wurk::Fetcher::Reliable.new(capsule)
      discovery = Wurk::Batch::TerminalDiscovery
      cohort = discovery::Cohort.new(job_class: WurkTerminalReviewFixture::SuccessWorker)
      store = discovery::Store.new(capsule: capsule, journal: ARGV.fetch(2))
      config.server_middleware do |chain|
        chain.add Wurk::Batch::ServerMiddleware
        chain.prepend discovery::ReplayGuard, store, cohort
      end
      jid = ARGV.fetch(3)
      Wurk::Lua::Loader.singleton_class.prepend(Module.new do
        define_method(:eval_cached) do |conn, name, keys:, argv:|
          result = super(conn, name, keys: keys, argv: argv)
          exit!(75) if name == :batch_ack_success && argv.first == jid
          result
        end
      end)
      Wurk::Processor.new(capsule).process_one
      raise 'did not reach native success commit'
    CHILD
    output, error, status = Open3.capture3({ 'COVERAGE' => nil }, RbConfig.ruby, '-I', library, '-r', fixture,
                                           '-rlogger', '-e', program, Wurk::Test.redis_url, @queue, @due, receipt.jid)

    assert_equal 75, status.exitstatus, "#{output}\n#{error}"
    assert_equal '1', value(@body)
    assert_equal 1, Wurk::Fetcher::Reaper.new(@config, grace: 0).reclaim!
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 0, length(private_queue)
    assert_equal '1', value(@body)
    assert_empty @store.due(10)
    assert_equal 1, length(Wurk::Keys.queue(@queue))
  end

  def test_success_commit_replay_finishes_its_interrupted_cleanup
    receipt = successful_delivery
    interrupt_success(receipt)

    assert_equal(1, @pool.with { |conn| conn.call('SISMEMBER', "#{receipt.batch_key}-jids", receipt.jid) })
    assert_equal 1, @store.state(receipt)
    assert_equal(0, @pool.with { |conn| conn.call('SISMEMBER', "#{receipt.batch_key}-jids", receipt.jid) })
    assert_nil(@pool.with { |conn| conn.call('HGET', receipt.batch_key, '_wurk_success_ack') })
    assert_equal('0', @pool.with { |conn| conn.call('HGET', receipt.batch_key, 'pending') })
  end

  def test_completed_delivery_replay_cannot_clean_a_newer_generations_live_member
    first = successful_delivery
    other = Discovery::Receipt.new(bid: first.bid, jid: SecureRandom.hex(12), generation: SecureRandom.hex(12))
    @pool.with do |conn|
      conn.call('HSET', first.tokens_key, other.jid, other.generation)
      conn.call('SADD', "#{first.batch_key}-jids", other.jid)
      conn.call('HSET', first.batch_key, 'pending', '2', 'total', '2')
      Wurk::Batch.ack_success(conn, other.bid, other.jid, generation: other.generation)
    end
    interrupt_success(first)
    @pool.with do |conn|
      conn.call('HDEL', first.tokens_key, first.jid)
      conn.call('HSET', first.batch_key, 'pending', '1')
    end

    assert_equal 1, @store.state(other)
    @pool.with do |conn|
      assert_equal first.jid, conn.call('HGET', first.batch_key, '_wurk_success_ack')
      conn.call('HSET', first.tokens_key, first.jid, 'new-generation')
    end

    assert_equal 2, @store.state(first)
    assert_equal 1, @store.state(other)
    fresh = Discovery::Receipt.new(bid: first.bid, jid: first.jid, generation: 'new-generation')

    assert_equal 0, @store.state(fresh)
    @pool.with do |conn|
      assert_equal 1, conn.call('SISMEMBER', "#{first.batch_key}-jids", first.jid)
      assert_equal '1', conn.call('HGET', first.batch_key, 'pending')
      assert_equal first.jid, conn.call('HGET', first.batch_key, '_wurk_success_ack')
      assert_equal first.generation, conn.call('HGET', first.batch_key, "_wurk_success_generation:#{first.jid}")

      Wurk::Batch.ack_success(conn, fresh.bid, fresh.jid, generation: fresh.generation)

      assert_nil conn.call('HGET', first.batch_key, '_wurk_success_ack')
      assert_equal '0', conn.call('HGET', first.batch_key, 'pending')
      assert_equal fresh.generation, conn.call('HGET', first.batch_key, "_wurk_success_generation:#{first.jid}")
    end
  end

  def test_missing_authority_holds_without_inventing_a_terminal_failure
    receipt = successful_delivery
    @pool.with { |conn| conn.call('HDEL', receipt.tokens_key, receipt.jid) }
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 1, length(private_queue)
    assert_nil value(@body)
    assert_nil value(@before)
    assert_empty @store.due(10)
  end

  def test_repeated_authority_timeouts_can_shutdown_without_retiring_source
    successful_delivery
    reads = Queue.new
    @store.define_singleton_method(:state) do |_receipt|
      reads << true
      raise RedisClient::ReadTimeoutError, 'synthetic authority timeout'
    end
    thread = Thread.new { @processor.process_one }
    reads.pop
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until thread.backtrace&.any? { |line| line.include?('sleep') }
      flunk 'processor did not enter retry backoff' if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      Thread.pass
    end
    thread.raise(Wurk::Shutdown)

    assert thread.join(5), 'processor did not exit on shutdown'
    @capsule.fetcher.flush_pending_acks

    assert_equal 1, length(private_queue)
    assert_nil value(@body)
    assert_nil value(@before)
  ensure
    thread&.kill
  end

  def test_serialized_receipt_spoof_cannot_replace_the_authoritative_ephemeral_generation
    receipt = successful_delivery
    @pool.with do |conn|
      raw = conn.call('LINDEX', Wurk::Keys.queue(@queue), 0)
      job = Wurk.load_json(raw)
      job['_wurk_terminal_receipt'] = { 'bid' => receipt.bid, 'jid' => receipt.jid, 'generation' => 'forged' }
      conn.call('LSET', Wurk::Keys.queue(@queue), 0, Wurk.dump_json(job))
    end
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal(receipt.generation, @pool.with do |conn|
      conn.call('HGET', receipt.batch_key, "_wurk_success_generation:#{receipt.jid}")
    end)
    assert_equal '1', value(@body)
    assert_equal 0, length(private_queue)
  end

  def test_missing_success_generation_authority_preserves_the_interrupted_witness
    receipt = successful_delivery
    interrupt_success(receipt)
    @pool.with do |conn|
      conn.call('HDEL', receipt.tokens_key, receipt.jid)
      assert_raises(RedisClient::CommandError) { Wurk::Batch.ack_success(conn, receipt.bid, 'another-job') }
      assert_equal receipt.jid, conn.call('HGET', receipt.batch_key, '_wurk_success_ack')
      assert_equal 1, conn.call('SISMEMBER', "#{receipt.batch_key}-jids", receipt.jid)
    end
  end

  def test_missing_death_generation_authority_preserves_the_interrupted_witness
    first = successful_delivery
    other = Discovery::Receipt.new(bid: first.bid, jid: SecureRandom.hex(12), generation: SecureRandom.hex(12))
    @pool.with do |conn|
      conn.call('HSET', first.tokens_key, other.jid, other.generation)
      conn.call('SADD', "#{first.batch_key}-jids", other.jid)
      conn.call('HSET', first.batch_key, 'pending', '2', 'total', '2')
    end
    @store.register(first)
    claim = @store.claim(first)
    marker = '-- wurk-death-ack-committed:'
    halted = Wurk::Lua::SCRIPTS.fetch(:terminal_death_ack).sub(marker,
                                                               "error('injected death cleanup stop')\n#{marker}")
    keys = death_keys(first, claim)
    assert_raises(RedisClient::CommandError) do
      @pool.with { |conn| conn.call('EVAL', halted, keys.size, *keys, first.jid, Wurk::Batch::DEFAULT_EXPIRY_SECONDS, first.generation, claim.token) }
    end
    @pool.with { |conn| conn.call('HDEL', first.tokens_key, first.jid) }
    @store.register(other)
    next_claim = @store.claim(other)
    @pool.with do |conn|
      assert_raises(RedisClient::CommandError) do
        next_claim.acknowledge(conn, bid: other.bid, jid: other.jid, expiry: Wurk::Batch::DEFAULT_EXPIRY_SECONDS)
      end
      assert_equal first.jid, conn.call('HGET', first.batch_key, '_wurk_death_ack')
      assert_equal 1, conn.call('SISMEMBER', "#{first.batch_key}-jids", first.jid)
    end
  end

  def test_invalid_explicit_success_generation_does_not_fall_back_to_legacy_ack
    receipt = successful_delivery
    @pool.with do |conn|
      [false, 1, '', []].each do |invalid|
        assert_raises(ArgumentError) { Wurk::Batch.ack_success(conn, receipt.bid, receipt.jid, generation: invalid) }
      end
      assert_equal '1', conn.call('HGET', receipt.batch_key, 'pending')
      assert_equal 1, conn.call('SISMEMBER', "#{receipt.batch_key}-jids", receipt.jid)
    end
  end

  def test_ephemeral_authority_is_restored_even_when_the_body_raises
    receipt = successful_delivery
    job = @pool.with { |conn| Wurk.load_json(conn.call('LINDEX', Wurk::Keys.queue(@queue), 0)) }
    previous = Object.new
    job.instance_variable_set(:@wurk_terminal_receipt, previous)
    guard = Discovery::ReplayGuard.new(@store, @cohort)
    assert_raises(WurkTerminalDiscoveryFixture::Failure) do
      guard.call(nil, job, @queue) do
        assert_equal receipt, job.instance_variable_get(:@wurk_terminal_receipt)
        raise WurkTerminalDiscoveryFixture::Failure, 'synthetic body failure'
      end
    end
    assert_same previous, job.instance_variable_get(:@wurk_terminal_receipt)
  end

  private

  def interrupt_success(receipt)
    script = Wurk::Lua::SCRIPTS.fetch(:batch_ack_success)
    marker = '-- wurk-success-ack-committed:'
    halted = script.sub(marker, "error('injected success cleanup interruption')\n#{marker}")
    base = receipt.batch_key
    keys = [base, "#{base}-jids", "#{base}-failed", "#{base}-pkids", receipt.tokens_key]
    assert_raises(RedisClient::CommandError) do
      @pool.with { |conn| conn.call('EVAL', halted, keys.size, *keys, receipt.jid, receipt.generation) }
    end
  end

  def successful_delivery(klass: WurkTerminalReviewFixture::SuccessWorker)
    @cohort = Discovery::Cohort.new(job_class: klass)
    @config.death_handlers[1] = Discovery::Producer.new(store: @store, cohort: @cohort)
    @config.server_middleware do |chain|
      chain.remove Discovery::ReplayGuard
      chain.prepend Discovery::ReplayGuard, @store, @cohort
    end
    batch = Wurk::Batch.new
    receipt = Discovery::Receipt.new(bid: batch.bid, jid: SecureRandom.hex(12), generation: SecureRandom.hex(12))
    @pool.with do |conn|
      conn.call('HSET', receipt.batch_key, '_wurk_ack_protocol', 'success-v1')
      conn.call('HSET', receipt.tokens_key, receipt.jid, receipt.generation)
    end
    batch.jobs do
      Wurk::Client.new(pool: @pool).push('class' => klass, 'jid' => receipt.jid, 'queue' => @queue,
                                         'args' => [receipt.generation, @body], 'retry' => false, 'bid' => receipt.bid)
    end
    receipt
  end

  def death_keys(receipt, claim)
    base = receipt.batch_key
    [base, "#{base}-jids", "#{base}-died", "#{base}-failed", "#{base}-pkids", receipt.tokens_key, claim.key]
  end
end
