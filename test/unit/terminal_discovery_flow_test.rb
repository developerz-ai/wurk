# frozen_string_literal: true

require_relative '../support/terminal_discovery_case'

class TerminalDiscoveryFlowTest < TerminalDiscoveryCase
  def test_real_producer_refusal_keeps_the_same_delivery_and_acceptance_is_discoverable
    receipt = enqueue(refusal: @due)
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 1, length(private_queue), 'required registration refusal must retain its source delivery'
    assert_equal '1', value(@body)
    assert_equal '1', value(@before)
    assert_nil value(@after)
    assert_equal('string', @pool.with { |connection| connection.call('TYPE', @due) })
    @pool.with { |connection| connection.call('DEL', @due) }
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 0, length(private_queue)
    assert_equal '1', value(@body)
    assert_equal '1', value(@before)
    assert_equal '1', value(@after)
    assert_equal([receipt.member], @pool.with { |connection| connection.call('ZRANGE', @due, 0, -1) })
    assert_equal(1, @pool.with { |connection| connection.call('SISMEMBER', "#{receipt.batch_key}-jids", receipt.jid) })
    assert_equal 1, Discovery::Scanner.new(store: @store).call.fetch(:completed)
    assert_equal(%w[1 0], @pool.with do |connection|
      connection.call('HMGET', receipt.batch_key, 'death', 'failures')
    end)
    assert_equal([receipt.jid], @pool.with { |connection| connection.call('SMEMBERS', "#{receipt.batch_key}-died") })
    assert_equal(0, @pool.with { |connection| connection.call('ZCARD', @due) })
    failures = @reports.select { |_, context| context[:context] == 'Job raised exception' }

    assert_equal 1, failures.size
    assert_instance_of WurkTerminalDiscoveryFixture::Failure, failures.first.first
  end

  def test_lost_registration_reply_retains_delivery_and_retries_the_same_accepted_intent
    receipt = enqueue
    store_class = Class.new(Discovery::Store) do
      def register(receipt)
        result = super
        unless @lost_reply
          @lost_reply = true
          raise RedisClient::ReadTimeoutError, 'synthetic reply lost after registration'
        end
        result
      end
    end
    store = store_class.new(capsule: @capsule, journal: @due)
    @config.death_handlers[1] = Discovery::Producer.new(store: store, cohort: @cohort)
    @processor.process_one

    assert_equal 1, length(private_queue)
    assert_equal '1', value(@body)
    assert_equal [receipt.member], @store.due(10)
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 0, length(private_queue)
    assert_equal '1', value(@body)
    assert_equal 1, Discovery::Scanner.new(store: @store).call.fetch(:completed)
  end

  def test_full_journal_holds_the_next_job_until_a_bounded_scan_frees_capacity
    @store = Discovery::Store.new(capsule: @capsule, journal: @due, capacity: 1)
    @config.death_handlers[1] = Discovery::Producer.new(store: @store, cohort: @cohort)
    first = enqueue(body: "#{@body}:first")
    @processor.process_one
    @capsule.fetcher.flush_pending_acks
    second = enqueue(body: "#{@body}:second")
    @processor.process_one

    assert_equal 1, length(private_queue)
    assert_equal '1', value("#{@body}:second")
    assert_equal([first.member], @pool.with { |connection| connection.call('ZRANGE', @due, 0, -1) })
    assert_equal 1, Discovery::Scanner.new(store: @store, limit: 1).call.fetch(:completed)
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal '1', value("#{@body}:second")
    assert_equal([second.member], @pool.with { |connection| connection.call('ZRANGE', @due, 0, -1) })
    assert_equal 0, length(private_queue)
  end

  def test_legacy_work_keeps_the_native_handler_even_when_the_new_journal_is_refused
    @pool.with { |connection| connection.call('SET', @due, 'not a protocol journal') }
    receipt = enqueue(legacy: true)
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal '1', value(@body)
    assert_equal 0, length(private_queue)
    assert_equal('string', @pool.with { |connection| connection.call('TYPE', @due) })
    assert_equal([receipt.jid], @pool.with { |connection| connection.call('SMEMBERS', "#{receipt.batch_key}-died") })
    assert_nil @processor.instance_variable_get(:@terminal_registration)
  end

  def test_scanner_uses_a_fixed_bounded_due_snapshot
    receipts = 3.times.map do |index|
      receipt = enqueue(body: "#{@body}:#{index}")
      @processor.process_one
      @capsule.fetcher.flush_pending_acks
      receipt
    end

    result = Discovery::Scanner.new(store: @store, limit: 1).call

    assert_equal 1, result.fetch(:selected)
    assert_equal 1, result.fetch(:completed)
    assert_equal(2, @pool.with { |connection| connection.call('ZCARD', @due) })
    assert_equal 2, Discovery::Scanner.new(store: @store, limit: 2).call.fetch(:completed)
    assert_equal(0, @pool.with { |connection| connection.call('ZCARD', @due) })
    receipts.each do |receipt|
      assert_equal(%w[1 0], @pool.with do |connection|
        connection.call('HMGET', receipt.batch_key, 'death', 'failures')
      end)
    end
  end

  def test_expired_claim_cannot_mutate_terminal_state_or_settle_a_replacement
    receipt = accepted_receipt
    first = @store.claim(receipt)
    due_again(receipt, first.key)
    replacement = @store.claim(receipt)

    @store.with_context do
      refute Wurk::Batch::DeathHandler.record(receipt.bid, receipt.jid, replay: true, fence: first)
    end
    assert_equal 0, @store.settle(first)
    assert_equal replacement.token, value(replacement.key)
    assert_equal(1, @pool.with { |connection| connection.call('SISMEMBER', "#{receipt.batch_key}-jids", receipt.jid) })
    @store.with_context do
      assert Wurk::Batch::DeathHandler.record(receipt.bid, receipt.jid, replay: true, fence: replacement)
    end
    assert_equal 1, @store.settle(replacement)
  end

  def test_changed_generation_fences_the_actual_native_death_mutation
    receipt = accepted_receipt
    claim = @store.claim(receipt)
    @pool.with { |connection| connection.call('HSET', receipt.tokens_key, receipt.jid, 'replacement-generation') }

    @store.with_context do
      refute Wurk::Batch::DeathHandler.record(receipt.bid, receipt.jid, replay: true, fence: claim)
    end
    assert_equal 1, @store.settle(claim)
    assert_equal(1, @pool.with { |connection| connection.call('SISMEMBER', "#{receipt.batch_key}-jids", receipt.jid) })
    assert_equal(0, @pool.with { |connection| connection.call('SISMEMBER', "#{receipt.batch_key}-died", receipt.jid) })
    assert_nil(@pool.with { |connection| connection.call('HGET', receipt.batch_key, 'death') })
    assert_equal 2, @store.state(receipt)
  end

  def test_projection_refusal_keeps_the_accepted_intent_for_another_lease
    receipt = accepted_receipt
    @pool.with { |connection| connection.call('SET', "#{receipt.batch_key}-died", 'synthetic projection refusal') }
    result = Discovery::Scanner.new(store: @store).call

    assert_equal 1, result.fetch(:retained)
    assert_equal(1, @pool.with { |connection| connection.call('ZCARD', @due) })
    assert_equal 1, @store.state(receipt), 'accepted intent suppresses replay even while projection is refused'
    @pool.with { |connection| connection.call('DEL', "#{receipt.batch_key}-died") }
    lease = "#{@due}:lease:#{Digest::SHA256.hexdigest(receipt.member)}"
    due_again(receipt, lease)

    assert_equal 1, Discovery::Scanner.new(store: @store).call.fetch(:completed)
    assert_equal '1', value(@body)
  end

  def test_claim_checks_the_current_due_score_and_repeat_registration_does_not_reset_it
    receipt = accepted_receipt

    assert_equal [receipt.member], @store.due(10)
    seconds, micros = @pool.with { |connection| connection.call('TIME') }
    future = (seconds.to_i * 1000) + (micros.to_i / 1000) + 60_000
    @pool.with { |connection| connection.call('ZADD', @due, 'XX', future, receipt.member) }

    assert_nil @store.claim(receipt)
    assert_equal 1, @store.register(receipt)
    assert_equal future, @pool.with { |connection| connection.call('ZSCORE', @due, receipt.member) }.to_i
    assert_empty @store.due(10)
    @pool.with { |connection| connection.call('ZREM', @due, receipt.member) }

    assert_nil @store.claim(receipt)
  end

  def test_unadmitted_protocol_delivery_is_held_before_its_body_can_run
    receipt = enqueue
    @pool.with { |connection| connection.call('SREM', "#{receipt.batch_key}-jids", receipt.jid) }
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_nil value(@body)
    assert_equal 1, length(private_queue)
    assert_equal('none', @pool.with { |connection| connection.call('TYPE', @due) })
    assert_nil @processor.instance_variable_get(:@terminal_registration)
    assert_nil value(@before), 'missing run authority must not be registered as a job death'
  end

  def test_receipts_and_cohorts_reject_invalid_authority
    assert_raises(Discovery::InvalidReceipt) { Discovery::Receipt.parse('{"version":1}') }
    assert_raises(Discovery::InvalidReceipt) { Discovery::Receipt.parse('[2,"bid","jid","generation"]') }
    assert_raises(Discovery::InvalidReceipt) { Discovery::Receipt.parse('[1,"bid","jid",""]') }
    assert_raises(Discovery::InvalidReceipt) { Discovery::Cohort.new(job_class: Class.new) }
    assert_raises(Discovery::InvalidReceipt) { Discovery::Cohort.new(job_class: String, generation_arg: -1) }
    assert_raises(Discovery::InvalidReceipt) { Discovery::Scanner.new(store: @store, limit: 0) }
    assert_raises(Discovery::InvalidReceipt) { Discovery::Store.new(capsule: @capsule, journal: '') }
    assert_raises(Discovery::InvalidReceipt) { Discovery::Store.new(capsule: @capsule, journal: @due, lease_ms: 0) }

    producer = Discovery::Producer.new(store: @store, cohort: @cohort)
    malformed = { 'class' => WurkTerminalDiscoveryFixture::ProtocolWorker.name, 'args' => {} }
    failure = assert_raises(Wurk::JobRetry::TerminalRegistrationFailed) { producer.call(malformed, nil) }

    assert_instance_of Discovery::InvalidReceipt, failure.cause
    assert_empty @store.due(1)
  end

  def test_requiring_components_does_not_install_them_in_the_global_runtime
    refute(Wurk.configuration.death_handlers.any?(Discovery::Producer))
    refute Wurk.configuration.server_middleware.exists?(Discovery::ReplayGuard)
  end
end
