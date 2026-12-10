# frozen_string_literal: true

require_relative '../test_helper'
require 'stringio'
require 'open3'
require 'rbconfig'
require 'io/wait'
require_relative '../support/terminal_registration_worker'

class TerminalRegistrationHoldTest < Wurk::Test::UnitCase
  class Failure < StandardError; end

  class Worker
    include Wurk::Worker

    sidekiq_options retry: false

    def perform(counter)
      Wurk.redis { |connection| connection.call('INCR', counter) }
      raise Failure, 'original terminal failure'
    end
  end

  def setup
    super
    @queue = "terminal-hold-#{Process.pid}-#{object_id}"
    @body = "#{@queue}:body"
    @before = "#{@queue}:before"
    @after = "#{@queue}:after"
    @journal = "#{@queue}:journal"
    @config = Wurk::Configuration.new
    @config.redis = { url: Wurk::Test.redis_url }
    @config.logger = Logger.new(StringIO.new)
    @reports = []
    @observations = []
    @registration_calls = 0
    @registration_observations = []
    @config.error_handlers.replace([->(error, context, _) { @reports << [error, context] }])
    @config.death_handlers.replace([
                                     lambda do |job, error|
                                       @pool.with { |connection| connection.call('INCR', @before) }
                                       @observations << [job.dup, error]
                                     end,
                                     lambda do |job, error|
                                       @registration_calls += 1
                                       @registration_observations << [job.dup, error]
                                       @pool.with do |connection|
                                         connection.call('ZADD', @journal, 'NX', 0, job.fetch('jid'))
                                       end
                                     rescue RedisClient::Error => e
                                       raise Wurk::JobRetry::TerminalRegistrationFailed, e.message
                                     end,
                                     ->(*) { @pool.with { |connection| connection.call('INCR', @after) } }
                                   ])
    @capsule = @config.default_capsule
    @capsule.queues = [@queue]
    @capsule.fetcher = Wurk::Fetcher::Reliable.new(@capsule)
    @pool = @capsule.redis_pool
    @processor = Wurk::Processor.new(@capsule)
    @pool.with { |connection| connection.call('SET', @journal, 'synthetic registration refusal') }
  end

  def teardown
    Thread.current.thread_variable_set(Wurk::Fetcher::Reliable::CLAIM_KEY, nil)
    @config.reset_redis_pools!
    Wurk::Processor::PROCESSED.reset
    Wurk::Processor::FAILURE.reset
    Wurk::Processor::WORK_STATE.clear
    super
  end

  def test_refused_registration_holds_delivery_then_retries_only_bookkeeping
    payload = enqueue
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 1, length(private_queue), 'a registration refusal must retain the original delivery'
    assert_equal 0, length(Wurk::Keys.queue(@queue))
    assert_equal '1', value(@body)
    assert_equal '1', value(@before)
    assert_nil value(@after)
    assert_equal 0, Wurk::Fetcher::SelfReconcile.new(@config, confirm: 0).sweep

    @pool.with { |connection| connection.call('DEL', @journal) }
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 0, length(private_queue)
    assert_equal '1', value(@body)
    assert_equal '1', value(@before), 'completed earlier handlers cannot be replayed'
    assert_equal '1', value(@after)
    assert_equal([payload.fetch('jid')], @pool.with { |connection| connection.call('ZRANGE', @journal, 0, -1) })
    job_failures = @reports.select { |_, context| context[:context] == 'Job raised exception' }

    assert_equal 1, job_failures.size
    assert_instance_of Failure, job_failures.first.first
    assert_equal 'original terminal failure', job_failures.first.first.message
  end

  def test_saturation_keeps_one_hold_and_does_not_fetch_the_backlog
    original = enqueue
    @processor.process_one
    held = @processor.instance_variable_get(:@terminal_registration).last
    20.times { enqueue }
    pauses = []
    without_backoff do |captured|
      5.times { @processor.process_one }
      pauses = captured
    end
    reconciler = Wurk::Fetcher::SelfReconcile.new(@config, confirm: 0)

    assert_equal [0, 0], [reconciler.sweep, reconciler.sweep]
    assert_same held, @processor.instance_variable_get(:@terminal_registration).last
    assert_equal 20, length(Wurk::Keys.queue(@queue))
    assert_equal 1, length(private_queue)
    assert_equal '1', value(@body)
    assert_equal '1', value(@before)
    assert_nil value(@after)
    assert_equal [1] * 5, pauses
    assert_equal 6, @registration_calls

    @pool.with { |connection| connection.call('DEL', @journal) }
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal '1', value(@body), 'the bookkeeping retry itself cannot fetch another job'
    assert_equal([original.fetch('jid')], @pool.with { |connection| connection.call('ZRANGE', @journal, 0, -1) })
  end

  def test_exhausted_retry_metadata_and_morgue_write_are_not_replayed
    payload = enqueue(retry: 0)
    @processor.process_one
    without_backoff { 2.times { @processor.process_one } }
    @pool.with { |connection| connection.call('DEL', @journal) }
    @processor.process_one
    @capsule.fetcher.flush_pending_acks
    observations = @registration_observations.map(&:first)

    assert_equal 1, observations.map { |job|
      job.values_at('retry_count', 'failed_at', 'error_class', 'error_message')
    }.uniq.size
    assert_equal 0, observations.first.fetch('retry_count')
    assert_equal Failure.name, observations.first.fetch('error_class')
    assert_equal 'original terminal failure', observations.first.fetch('error_message')
    assert_same @observations.first.last, @registration_observations.last.last
    dead = @pool.with { |connection| connection.call('ZRANGE', Wurk::Keys::DEAD, 0, -1) }

    assert_equal(1, dead.count { |raw| Wurk.load_json(raw)['jid'] == payload.fetch('jid') })
    assert_equal '1', value(@body)
    assert_equal '1', value(@before)
  end

  def test_a_later_required_handler_resumes_without_replaying_completed_handlers
    second_journal = "#{@journal}:second"
    second_calls = 0
    @pool.with { |connection| connection.call('SET', second_journal, 'synthetic second refusal') }
    @config.death_handlers.insert(2, lambda do |job, _|
      second_calls += 1
      @pool.with { |connection| connection.call('ZADD', second_journal, 'NX', 0, job.fetch('jid')) }
    rescue RedisClient::Error => e
      raise Wurk::JobRetry::TerminalRegistrationFailed, e.message
    end)
    enqueue
    @processor.process_one
    @pool.with { |connection| connection.call('DEL', @journal) }
    without_backoff { @processor.process_one }

    assert_equal 2, @registration_calls
    assert_equal 1, second_calls
    assert_nil value(@after)
    @pool.with { |connection| connection.call('DEL', second_journal) }
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 2, @registration_calls, 'the first required handler already completed'
    assert_equal 2, second_calls
    assert_equal '1', value(@before)
    assert_equal '1', value(@after)
    assert_equal '1', value(@body)
  end

  def test_accepted_registration_with_lost_reply_retries_the_idempotent_write_only
    calls = 0
    @config.death_handlers[1] = lambda do |job, _|
      calls += 1
      @pool.with { |connection| connection.call('ZADD', @journal, 'NX', 0, job.fetch('jid')) }
      raise Wurk::JobRetry::TerminalRegistrationFailed, 'synthetic lost registration reply' if calls == 1
    end
    @pool.with { |connection| connection.call('DEL', @journal) }
    enqueue
    @processor.process_one

    assert_equal 1, length(private_queue)
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 2, calls
    assert_equal(1, @pool.with { |connection| connection.call('ZCARD', @journal) })
    assert_equal '1', value(@body)
    assert_equal '1', value(@before)
    assert_equal '1', value(@after)
  end

  def test_ordinary_host_death_hook_errors_keep_the_report_and_continue_policy
    @config.death_handlers[1] = ->(*) { raise RedisClient::CannotConnectError, 'ordinary host hook failure' }
    enqueue
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal 0, length(private_queue)
    assert_nil @processor.instance_variable_get(:@terminal_registration)
    assert_equal '1', value(@after)
    assert_equal(1, @reports.count { |_, context| context[:context] == 'Error calling death handler' })
  end

  def test_stopping_makes_one_final_attempt_then_leaves_the_delivery_reclaimable
    enqueue
    @processor.process_one
    @processor.terminate
    without_backoff do |pauses|
      @processor.send(:run)

      assert_empty pauses, 'shutdown cannot add a retry sleep'
    end

    assert_equal 2, @registration_calls
    assert_nil @processor.instance_variable_get(:@terminal_registration)
    assert_nil Thread.current.thread_variable_get(Wurk::Fetcher::Reliable::CLAIM_KEY)
    assert_equal 1, length(private_queue)
    reconciler = Wurk::Fetcher::SelfReconcile.new(@config, confirm: 0)

    assert_equal [0, 1], [reconciler.sweep, reconciler.sweep]
    assert_equal 1, length(Wurk::Keys.queue(@queue))
    @pool.with { |connection| connection.call('DEL', @journal) }
    replacement = Wurk::Processor.new(@capsule)
    replacement.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal '2', value(@body), 'losing volatile terminal intent permits at-least-once replay'
  end

  def test_stopping_can_finish_the_registration_without_running_the_body_again
    enqueue
    @processor.process_one
    @pool.with { |connection| connection.call('DEL', @journal) }
    @processor.terminate
    @processor.send(:run)

    assert_equal 2, @registration_calls
    assert_equal 0, length(private_queue)
    assert_equal '1', value(@body)
    assert_equal '1', value(@before)
    assert_equal '1', value(@after)
  end

  def test_shutdown_during_registration_retry_cannot_turn_a_refusal_into_an_ack
    ready, signal = IO.pipe
    release = Queue.new
    calls = 0
    @config.death_handlers[1] = lambda do |job, _|
      calls += 1
      if calls == 2
        signal.write('.')
        signal.flush
        release.pop
      end
      @pool.with { |connection| connection.call('ZADD', @journal, 'NX', 0, job.fetch('jid')) }
    rescue RedisClient::Error => e
      raise Wurk::JobRetry::TerminalRegistrationFailed, e.message
    end
    enqueue
    @processor.start

    assert ready.wait_readable(5), 'processor never reached its registration retry'
    assert_equal '.', ready.read(1)
    @pool.with { |connection| connection.call('DEL', @journal) }
    @processor.kill(false)
    release << true

    assert @processor.thread.join(5), 'processor did not finish its protected bookkeeping frame'

    assert_equal(1, @pool.with { |connection| connection.call('ZCARD', @journal) })
    assert_equal 0, length(private_queue)
    assert_equal '1', value(@body)
    assert_equal '1', value(@before)
  ensure
    release << true if release
    if @processor.thread
      @processor.kill(false) if @processor.thread.alive?
      @processor.thread.join(5)
    end
    [ready, signal].compact.each(&:close)
  end

  def test_shutdown_at_a_later_hook_keeps_progress_of_completed_earlier_hooks
    first_ready, first_signal = IO.pipe
    later_ready, later_signal = IO.pipe
    first_release = Queue.new
    later_release = Queue.new
    observer = "#{@queue}:observer"
    second_journal = "#{@journal}:second"
    first_registration = @config.death_handlers.fetch(1)
    @config.death_handlers[1] = lambda do |job, error|
      first_registration.call(job, error)
    rescue Wurk::JobRetry::TerminalRegistrationFailed
      if @registration_calls == 1
        first_signal.write('.')
        first_signal.flush
        first_release.pop
      end
      raise
    end
    later_calls = 0
    @config.death_handlers.insert(2, ->(*) { @pool.with { |connection| connection.call('INCR', observer) } })
    @config.death_handlers.insert(3, lambda do |job, _|
      later_calls += 1
      if later_calls == 1
        later_signal.write('.')
        later_signal.flush
        later_release.pop
      end
      @pool.with { |connection| connection.call('ZADD', second_journal, 'NX', 0, job.fetch('jid')) }
    rescue RedisClient::Error => e
      raise Wurk::JobRetry::TerminalRegistrationFailed, e.message
    end)
    enqueue
    @processor.start

    assert first_ready.wait_readable(5), 'first registration did not refuse'
    first_ready.read(1)
    @pool.with { |connection| connection.call('DEL', @journal) }
    first_release << true

    assert later_ready.wait_readable(5), 'later registration was not reached'
    later_ready.read(1)
    @processor.kill(false)
    later_release << true

    assert @processor.thread.join(5), 'processor did not leave the later registration'

    assert_equal 2, @registration_calls
    assert_equal '1', value(observer), 'a completed host hook must not run again after interruption'
    assert_equal '1', value(@before)
    assert_equal '1', value(@after)
    assert_equal '1', value(@body)
    assert_equal(1, @pool.with { |connection| connection.call('ZCARD', second_journal) })
  ensure
    first_release << true if first_release
    later_release << true if later_release
    if @processor.thread
      @processor.kill(false) if @processor.thread.alive?
      @processor.thread.join(5)
    end
    [first_ready, first_signal, later_ready, later_signal].compact.each(&:close)
  end

  def test_hard_process_loss_leaves_the_original_delivery_for_the_real_reaper
    payload = enqueue(class: WurkTerminalRegistrationFixture::Worker.name)
    program = <<~RUBY
      require 'json'
      config = Wurk.configuration
      config.redis = { url: ARGV.fetch(0) }
      config.logger = Logger.new(IO::NULL)
      journal = ARGV.fetch(2)
      config.death_handlers.replace([lambda do |job, _|
        config.redis { |connection| connection.call('ZADD', journal, 'NX', 0, job.fetch('jid')) }
      rescue RedisClient::Error => error
        raise Wurk::JobRetry::TerminalRegistrationFailed, error.message
      end])
      capsule = config.default_capsule
      capsule.queues = [ARGV.fetch(1)]
      capsule.fetcher = Wurk::Fetcher::Reliable.new(capsule)
      processor = Wurk::Processor.new(capsule)
      processor.process_one
      capsule.fetcher.flush_pending_acks
      reconcile = Wurk::Fetcher::SelfReconcile.new(config, confirm: 0)
      private_queue = Wurk::Fetcher::Reliable.private_queue_name(Wurk::Keys.queue(ARGV.fetch(1)))
      puts JSON.generate('private_queue' => private_queue, 'reconcile' => [reconcile.sweep, reconcile.sweep])
      STDOUT.flush
      STDIN.read
    RUBY
    fixture = File.expand_path('../support/terminal_registration_worker', __dir__)
    Open3.popen3({ 'COVERAGE' => nil }, RbConfig.ruby, '-rbundler/setup', '-Ilib', '-r', fixture,
                 '-e', program, Wurk::Test.redis_url, @queue, @journal) do |input, output, _errors, waiter|
      assert output.wait_readable(10), 'child did not reach its held terminal boundary'
      receipt = JSON.parse(output.readline)

      assert_equal [0, 0], receipt.fetch('reconcile')
      child_queue = receipt.fetch('private_queue')

      assert_equal([Wurk.dump_json(payload)], @pool.with do |connection|
        connection.call('LRANGE', child_queue, 0, -1)
      end)
      assert_equal '1', value(@body)
      Process.kill('KILL', waiter.pid)

      assert waiter.join(5), 'owned child did not exit after KILL'
      assert_predicate waiter.value, :signaled?
      assert_equal Signal.list.fetch('KILL'), waiter.value.termsig
      input.close

      assert_equal 1, Wurk::Fetcher::Reaper.new(@config, grace: 0).reclaim!
      assert_equal 0, length(child_queue)
      @pool.with { |connection| connection.call('DEL', @journal) }
      @processor.process_one
      @capsule.fetcher.flush_pending_acks

      assert_equal '2', value(@body), 'a replacement cannot recover an intent that was never durably written'
      assert_equal 0, length(Wurk::Keys.queue(@queue))
    ensure
      Process.kill('KILL', waiter.pid) if waiter.alive?
      waiter.join(5)
    end
  end

  private

  def without_backoff
    pauses = []
    @processor.define_singleton_method(:sleep) { |seconds| pauses << seconds }
    yield pauses
  ensure
    @processor.singleton_class.remove_method(:sleep)
  end

  def enqueue(**fields)
    payload = { 'class' => Worker.name, 'jid' => SecureRandom.hex(12), 'queue' => @queue,
                'args' => [@body], 'retry' => false }.merge(fields.transform_keys(&:to_s))
    @pool.with { |connection| connection.call('LPUSH', Wurk::Keys.queue(@queue), Wurk.dump_json(payload)) }
    payload
  end

  def private_queue = Wurk::Fetcher::Reliable.private_queue_name(Wurk::Keys.queue(@queue))
  def length(key) = @pool.with { |connection| connection.call('LLEN', key) }
  def value(key) = @pool.with { |connection| connection.call('GET', key) }
end
