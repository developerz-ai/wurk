# frozen_string_literal: true

require_relative 'sidekiq_cron_observability_test'
require 'delegate'

class SidekiqCronTest
  class CronClaimTrace
    attr_reader :claim_batches, :events
    attr_accessor :serial_claims

    def initialize(pool)
      @pool = pool
      reset
    end

    def reset
      @serial_claims = 0
      @claim_batches = []
      @events = []
    end

    def redis_pool = self

    def with
      @pool.with { |conn| yield Connection.new(conn, self) }
    end

    class Connection < SimpleDelegator
      def initialize(conn, trace)
        super(conn)
        @trace = trace
      end

      # The Redis compatibility layer handles ltrim dynamically and does not
      # advertise it to SimpleDelegator's respond_to? check.
      def ltrim(*) = __getobj__.ltrim(*)

      def zscore(*)
        @trace.serial_claims += 1
        @trace.events << :claim
        __getobj__.zscore(*)
      end

      def pipelined(*)
        probe = nil
        result = __getobj__.pipelined(*) do |pipe|
          probe = Pipeline.new(pipe, @trace)
          yield probe
        end
        @trace.claim_batches << probe.claims if probe.claims.positive?
        result
      end
    end

    class Pipeline < SimpleDelegator
      attr_reader :claims

      def initialize(pipe, trace)
        super(pipe)
        @trace = trace
        @claims = 0
      end

      def zscore(*) = call('ZSCORE', *)

      def call(verb, *)
        if verb.to_s.upcase == 'ZSCORE'
          @claims += 1
          @trace.events << :claim
        end
        __getobj__.call(verb, *)
      end
    end
  end

  def with_cron_logger(logger)
    original = Sidekiq.logger
    Sidekiq.logger = logger
    yield
  ensure
    Sidekiq.logger = original
  end

  def test_outcome_logging_failure_does_not_interrupt_accepted_attempt_persistence_or_return
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    observed = []
    logger = Logger.new(IO::NULL)
    logger.define_singleton_method(:debug) do |*|
      observed << job.jid_history_from_redis.map { |row| row.fetch('jid') }
      raise IOError, 'synthetic log sink unavailable'
    end
    jid = with_cron_logger(logger) { w05_time(slot + 10) { job.enqueue! } }

    assert_equal [[jid]], observed
    assert_equal([jid], job.jid_history_from_redis.map { |row| row.fetch('jid') })
    assert_equal slot + 10, Sidekiq::Cron::Job.find(job.name).last_enqueue_time
    assert_equal jid, JSON.parse(redis('LINDEX', 'queue:low', 0)).fetch('jid')
  end

  def test_outcome_logging_failure_does_not_interrupt_refused_attempt_history
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    logger = Logger.new(IO::NULL)
    logger.define_singleton_method(:warn) { |*| raise IOError, 'synthetic log sink unavailable' }
    Wurk.configuration.client_middleware.add(W05Refusal)
    result = with_cron_logger(logger) { w05_time(slot + 10) { job.enqueue! } }

    assert_nil result
    assert_equal([nil], job.jid_history_from_redis.map { |row| row.fetch('jid') })
    assert_equal slot + 10, Sidekiq::Cron::Job.find(job.name).last_enqueue_time
    assert_equal 0, queued('low')
  ensure
    Wurk.configuration.client_middleware.remove(W05Refusal)
  end

  def test_outcome_logger_cannot_mask_the_original_bookkeeping_error
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    job.define_singleton_method(:add_jid_history) { |_| raise ArgumentError, 'synthetic history error' }
    logger = Logger.new(IO::NULL)
    logger.define_singleton_method(:debug) { |*| raise IOError, 'synthetic log sink unavailable' }
    error = assert_raises(ArgumentError) do
      with_cron_logger(logger) { w05_time(slot + 10) { job.enqueue! } }
    end

    assert_equal 'synthetic history error', error.message
    assert_equal 1, queued('low')
  end

  def test_missed_claim_reads_are_batched_after_due_jobs_and_skipped_on_repeated_misses
    Sidekiq::Cron.configure { |config| config.reschedule_grace_period = 60 }
    slot = Time.utc(2030, 1, 1, 12)
    jobs = Array.new(105) { |index| w05_create(slot, name: "late-#{index}") }
    w05_time(slot - 1) do
      Sidekiq::Cron::Job.create(entry('name' => 'due-last', 'cron' => '* * * * * UTC'))
    end
    due = Sidekiq::Cron::Job.find('due-last')
    trace = CronClaimTrace.new(Wurk.redis_pool)
    original_due = due.method(:test_and_enqueue_for_time!)
    due.define_singleton_method(:test_and_enqueue_for_time!) do |time|
      result = original_due.call(time)
      trace.events << :due_complete
      result
    end
    jobs << due
    original_all = Sidekiq::Cron::Job.method(:all)
    Sidekiq::Cron::Job.define_singleton_method(:all) { |*| jobs }
    previous = Thread.current[:wurk_capsule]
    Thread.current[:wurk_capsule] = trace
    poller = Wurk::SidekiqCron::Poller.new(Wurk.configuration)
    w05_time(slot + 61) { poller.enqueue(slot + 61) }

    assert_equal 0, trace.serial_claims
    assert_equal 105, trace.claim_batches.sum
    assert_equal 2, trace.claim_batches.size
    assert(trace.claim_batches.all? { |size| size <= 100 })
    assert_operator trace.events.index(:due_complete), :<, trace.events.index(:claim)
    trace.reset
    w05_time(slot + 62) { poller.enqueue(slot + 62) }

    assert_equal 0, trace.serial_claims
    assert_empty trace.claim_batches
    assert_equal 1, queued('low')
  ensure
    Thread.current[:wurk_capsule] = previous
    Sidekiq::Cron::Job.define_singleton_method(:all, original_all) if original_all
  end

  def test_missed_observation_remembers_only_the_last_slot_when_clock_moves_back
    Sidekiq::Cron.configure { |config| config.reschedule_grace_period = 60 }
    slot = Time.utc(2030, 1, 1, 12)
    w05_create(slot)
    poller = Wurk::SidekiqCron::Poller.new(Wurk.configuration)
    Wurk::Metrics::ProcessCounters.reset!
    poller.enqueue(slot + 61)
    poller.enqueue(slot + 86_400 + 61)
    poller.enqueue(slot + 62)

    assert_equal 3, Wurk::Metrics::ProcessCounters.value([:cron_missed_grace, 'sidekiq_cron'])
    assert_equal 1, poller.instance_variable_get(:@missed_slots).size
  end

  class BrokenCronStatsd
    def increment(metric, **)
      raise ArgumentError, 'synthetic cron Statsd failure' if metric.start_with?('sidekiq.cron.')
    end
  end

  def with_broken_cron_telemetry(&)
    config = Wurk.configuration
    original_sink = config.dogstatsd
    original_handlers = config.error_handlers.dup
    logger = Logger.new(IO::NULL)
    logger.define_singleton_method(:error) { |*| raise IOError, 'synthetic error logger failure' }
    config.error_handlers.clear
    config.dogstatsd = -> { BrokenCronStatsd.new }
    Wurk::Metrics::Statsd.reset!
    Wurk::Metrics::ProcessCounters.reset!
    with_cron_logger(logger, &)
  ensure
    config.error_handlers.replace(original_handlers)
    config.dogstatsd = original_sink
    Wurk::Metrics::Statsd.reset!
  end

  def test_cron_telemetry_reporter_failure_cannot_lose_accepted_bookkeeping
    job = w05_create(Time.utc(2030, 1, 1, 12))
    jid = with_broken_cron_telemetry { job.enqueue! }

    refute_nil jid
    assert_equal([jid], job.jid_history_from_redis.map { |row| row.fetch('jid') })
    assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_enqueue_outcomes, %w[sidekiq_cron accepted]])
  end

  def test_cron_telemetry_reporter_failure_cannot_lose_refused_bookkeeping
    job = w05_create(Time.utc(2030, 1, 1, 12))
    Wurk.configuration.client_middleware.add(W05Refusal)
    result = with_broken_cron_telemetry { job.enqueue! }

    assert_nil result
    assert_equal([nil], job.jid_history_from_redis.map { |row| row.fetch('jid') })
    assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_enqueue_outcomes, %w[sidekiq_cron refused]])
  ensure
    Wurk.configuration.client_middleware.remove(W05Refusal)
  end

  def test_cron_telemetry_reporter_failure_cannot_mask_the_push_error
    job = w05_create(Time.utc(2030, 1, 1, 12))
    Wurk.configuration.client_middleware.add(W05PushError)
    error = assert_raises(ArgumentError) { with_broken_cron_telemetry { job.enqueue! } }

    assert_equal 'synthetic push failure', error.message
    assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_errors, %w[sidekiq_cron push]])
  ensure
    Wurk.configuration.client_middleware.remove(W05PushError)
  end

  def test_cron_telemetry_reporter_failure_cannot_mask_the_bookkeeping_error
    job = w05_create(Time.utc(2030, 1, 1, 12))
    job.define_singleton_method(:add_jid_history) { |_| raise ArgumentError, 'synthetic history error' }
    error = assert_raises(ArgumentError) { with_broken_cron_telemetry { job.enqueue! } }

    assert_equal 'synthetic history error', error.message
    assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_enqueue_outcomes, %w[sidekiq_cron accepted]])
    assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_errors, %w[sidekiq_cron bookkeeping]])
  end

  def test_cron_telemetry_reporter_failure_cannot_interrupt_remaining_miss_observations
    Sidekiq::Cron.configure { |config| config.reschedule_grace_period = 60 }
    slot = Time.utc(2030, 1, 1, 12)
    w05_create(slot, name: 'one')
    w05_create(slot, name: 'two')
    with_broken_cron_telemetry { Wurk::SidekiqCron::Poller.new(Wurk.configuration).enqueue(slot + 61) }

    assert_equal 2, Wurk::Metrics::ProcessCounters.value([:cron_missed_grace, 'sidekiq_cron'])
  end
end
