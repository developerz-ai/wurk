# frozen_string_literal: true

require_relative '../test_helper'
require 'stringio'

# Drives Wurk::Processor against a real Reliable fetcher + real Redis. Each
# test owns a unique public queue/private list and a fresh job class so
# parallel runs can't collide on either Redis state or constant lookup.
class ProcessorTest < Wurk::Test::UnitCase
  parallelize_me!

  # Named (marshalable) non-StandardError so `run`'s `rescue Exception` path
  # fires without StandardError/Shutdown swallowing it earlier in the stack.
  class FatalBoom < Exception; end # rubocop:disable Lint/InheritException

  # Stands in for an async raise delivered the instant after the entry is
  # published — the seam `SharedWorkState#track` has to cover.
  class RaisingWorkState < Wurk::Processor::SharedWorkState
    def set(tid, hash)
      super
      raise FatalBoom, 'async raise right after the write'
    end
  end

  def setup
    super
    @queue_name = "pt-#{Process.pid}-#{object_id}"
    @public_queue = "#{Wurk::Keys::QUEUE_PREFIX}#{@queue_name}"
    @config = Wurk::Configuration.new
    @config.logger = ::Logger.new(IO::NULL)
    @capsule = Wurk::Capsule.new('test', @config)
    @capsule.queues = [@queue_name]
    @capsule.fetcher = Wurk::Fetcher::Reliable.new(@capsule)
    @pool = @capsule.redis_pool
    @processors = []
    @processor = new_processor
    @dead_members = []
  end

  def teardown
    @processors.each { |p| stop_processor(p) }
    @pool.with do |conn|
      conn.call('DEL', @public_queue, private_queue)
      conn.call('ZREM', Wurk::Keys::DEAD, *@dead_members) unless @dead_members.empty?
    end
  ensure
    Wurk::Processor::PROCESSED.reset
    Wurk::Processor::FAILURE.reset
    Wurk::Processor::WORK_STATE.clear
    super
  end

  # --- initialization / lifecycle flags --------------------------------

  def test_initialize_sets_capsule_and_default_stopping_false
    assert_same @capsule, @processor.capsule
    refute_predicate @processor, :stopping?
  end

  def test_terminate_flips_stopping
    @processor.terminate

    assert_predicate @processor, :stopping?
  end

  def test_kill_flips_stopping_without_thread
    @processor.kill

    assert_predicate @processor, :stopping?
  end

  # terminate/kill with a live thread present exercise the non-nil branch
  # (line 42/53 else) and the wait true/false sides (line 44/56).

  def test_terminate_no_wait_with_thread_returns_immediately
    @processor.start
    @processor.terminate(false) # @done flips; loop exits between jobs

    assert_predicate @processor, :stopping?
    # join so the thread doesn't outlive the test (loop blocks up to the
    # fetcher's ~2s BLMOVE before noticing @done).
    @processor.thread.join(5)
  end

  def test_terminate_wait_true_joins_thread
    @processor.start
    @processor.terminate(true) # wait => @thread.value

    assert_predicate @processor, :stopping?
    refute_predicate @processor.thread, :alive?
  end

  def test_kill_no_wait_with_thread_raises_shutdown
    # Block inside perform so Wurk::Shutdown is raised within `process` (caught
    # by its `rescue Wurk::Shutdown`) rather than after `run` returns.
    klass = define_worker_blocking
    enqueue(class: klass.name, args: [])
    @processor.start
    klass.started_latch.pop
    @processor.kill(false) # raises Wurk::Shutdown into thread, no join

    assert_predicate @processor, :stopping?
    @processor.thread.join(2)
  end

  def test_kill_wait_true_joins_thread
    klass = define_worker_blocking
    enqueue(class: klass.name, args: [])
    @processor.start
    klass.started_latch.pop
    @processor.kill(true) # wait => @thread.value after raising Shutdown

    assert_predicate @processor, :stopping?
    refute_predicate @processor.thread, :alive?
  end

  # --- run loop callback (line 140 / 142 / 145, then + else of &.) -------

  def test_run_invokes_callback_on_clean_exit
    called = []
    processor = new_processor { |p| called << p }
    processor.start
    processor.terminate(true)

    assert_equal [processor], called
  end

  def test_run_without_callback_exits_cleanly
    processor = new_processor # nil callback => &. short-circuits
    processor.start
    processor.terminate(true)

    refute_predicate processor.thread, :alive?
  end

  # A Shutdown raised *during perform* is caught by `process`'s inner
  # `rescue Wurk::Shutdown` (it leaves the UoW un-acked) and `run` continues
  # to its clean exit. To exercise `run`'s own `rescue Wurk::Shutdown`
  # (line 141-142) the Shutdown must escape `process_one`, so stub it.

  def test_run_invokes_callback_on_shutdown
    called = []
    processor = new_processor { |_p| called << :shutdown }
    processor.define_singleton_method(:process_one) { raise Wurk::Shutdown }
    processor.start
    processor.thread.join(2)

    assert_equal [:shutdown], called
    refute_predicate processor.thread, :alive?
  end

  def test_run_without_callback_on_shutdown_exits_cleanly
    processor = new_processor # nil callback in Shutdown rescue
    processor.define_singleton_method(:process_one) { raise Wurk::Shutdown }
    processor.start
    processor.thread.join(2)

    refute_predicate processor.thread, :alive?
  end

  # In-flight Shutdown: caught by `process` (line 180), UoW stays in the
  # private list for reclaim on reboot — the documented two-stage kill.
  def test_kill_during_perform_leaves_uow_unacked
    klass = define_worker_blocking
    enqueue(class: klass.name, args: [])
    @processor.start
    klass.started_latch.pop
    @processor.kill(true)

    assert_equal 1, llen(private_queue), 'Shutdown mid-perform must not ack the UoW'
  end

  # run's `rescue Exception` re-raises after the callback. fetch and process
  # both swallow StandardError/Shutdown, so to hit line 143-146 we need a
  # non-StandardError, non-Shutdown error escaping process_one. Stub fetch to
  # raise such an error directly on the processor instance.

  def test_run_invokes_callback_then_reraises_on_fatal_error
    called = []
    processor = new_processor { |_p| called << :fatal }
    processor.define_singleton_method(:fetch) { raise FatalBoom, 'fatal' }
    processor.start
    # run re-raises (line 146); Thread#join propagates it to the caller.
    assert_raises(FatalBoom) { processor.thread.join(2) }

    assert_equal [:fatal], called
    refute_predicate processor.thread, :alive?
  end

  def test_run_without_callback_reraises_on_fatal_error
    processor = new_processor # nil callback in Exception rescue
    processor.define_singleton_method(:fetch) { raise FatalBoom, 'fatal' }
    processor.start
    assert_raises(FatalBoom) { processor.thread.join(2) }

    refute_predicate processor.thread, :alive?
  end

  # --- held ACKs at stop ------------------------------------------------

  # A processor's last job is the trap the ACK piggyback sets: it finishes,
  # hands its LREM to the fetcher, and the run loop then exits without ever
  # fetching again. Nothing else would send it, and a finished job is no longer
  # in flight, so Manager#hard_shutdown can't see it either — it would sit in
  # the private list until the next boot's reaper ran it a second time.
  def test_run_sends_a_held_ack_when_the_loop_stops
    klass = define_worker_recording
    enqueue(class: klass.name, args: [])
    @processor.process_one
    @processor.terminate

    assert_equal 1, llen(private_queue), 'precondition: the ACK is held, not sent'

    @processor.send(:run)

    assert_equal [[]], klass.sink
    assert_equal 0, llen(private_queue)
  end

  # Before the callback, not after it: the callback drops this Processor from
  # the Manager's pool, which is what lets Manager#stop return and close the
  # capsule's Redis pool out from under the flush.
  def test_a_held_ack_is_sent_before_the_stop_callback_fires
    klass = define_worker_recording
    enqueue(class: klass.name, args: [])
    private_at_callback = nil
    processor = new_processor { |_p| private_at_callback = llen(private_queue) }
    processor.process_one
    processor.terminate

    processor.send(:run)

    assert_equal 0, private_at_callback
  end

  # The flush is the last thing a dying thread does; a Redis blip there must be
  # reported, not turned into a thread that dies with an exception.
  def test_a_failed_stop_flush_is_reported_not_raised
    errors = []
    @config.error_handlers.replace([->(ex, _ctx, _cfg) { errors << ex }])
    @capsule.fetcher.define_singleton_method(:flush_pending_acks) { raise 'redis down' }
    @processor.terminate

    @processor.send(:run)

    assert_equal 1, errors.size
  end

  # A fetcher plugged in via config[:fetch_class] need not defer anything, so it
  # need not answer the flush at all.
  def test_run_tolerates_a_fetcher_that_does_not_defer
    @capsule.fetcher = Object.new
    called = []
    processor = new_processor { |p| called << p }
    processor.terminate

    processor.send(:run)

    assert_equal [processor], called
  end

  # --- successful processing -------------------------------------------

  def test_process_one_runs_perform_and_acks
    klass = define_worker_recording
    enqueue(class: klass.name, args: [1, 'two', { 'k' => 'v' }])

    @processor.process_one
    settle_acks

    assert_equal [1, 'two', { 'k' => 'v' }], klass.sink.first
    assert_equal 0, llen(private_queue), 'expected UoW to be acked'
    assert_equal 0, llen(@public_queue)
  end

  # --- poison-pill counter (F6) -----------------------------------------

  # What a reclaim leaves behind (Fetcher::OrphanReclaim), without the move.
  def record_recovery(jid)
    @pool.with { |c| c.call('INCR', Wurk::Middleware::PoisonPill.counter_key(jid)) }
  end

  # A job that runs to completion must leave no recovery counter behind: the
  # ACK drops `super_fetch:recovered:<jid>` so the next reclaim of that jid
  # starts from one.
  def test_process_one_clears_the_poison_pill_recovery_counter
    klass = define_worker_recording
    payload = enqueue(class: klass.name, args: [])
    record_recovery(payload['jid'])

    assert_equal 1, Wurk::Middleware::PoisonPill.recovery_count(payload['jid'])

    @processor.process_one
    settle_acks

    assert_equal 0, Wurk::Middleware::PoisonPill.recovery_count(payload['jid'])
  end

  # The F6 loss scenario end to end: three reclaims, one healthy run, a fourth
  # reclaim. Without the clear the fourth crosses RECOVERY_THRESHOLD and the
  # job is silently dead-set even though it has never failed.
  def test_reclaims_around_a_successful_run_do_not_reach_the_poison_threshold
    klass = define_worker_recording
    payload = enqueue(class: klass.name, args: [])
    json = Wurk.dump_json(payload)
    3.times { record_recovery(payload['jid']) }

    @processor.process_one
    settle_acks

    orphan = "#{@public_queue}|other-host|999999|nonce|0"
    @pool.with { |c| c.call('RPUSH', orphan, json) }
    Wurk::Fetcher::OrphanReclaim.new(@config).call(orphan, @public_queue, json)

    assert_equal 1, Wurk::Middleware::PoisonPill.recovery_count(payload['jid'])
    assert_equal 0, dead_count_for(payload['jid']), 'a job that completed must not be killed as a poison pill'
  end

  # The counter is retired by the ACK, not by `perform` returning: a job that
  # raised and booked a retry still proved it does not take the process down,
  # which is the only thing the poison pill is looking for.
  def test_failed_job_that_books_a_retry_also_clears_the_counter
    klass = define_worker_raising(RuntimeError, 'boom')
    payload = enqueue(class: klass.name, args: [], retry: true)
    record_recovery(payload['jid'])

    @processor.process_one
    settle_acks

    assert_equal 0, Wurk::Middleware::PoisonPill.recovery_count(payload['jid'])
  end

  # The other side of that line: an interrupted job is never acked, so its
  # counter survives to be bumped again by the reclaim — a job that keeps
  # taking its worker down still reaches the threshold.
  def test_job_interrupted_mid_perform_keeps_its_poison_pill_counter
    klass = define_worker_blocking
    payload = enqueue(class: klass.name, args: [])
    record_recovery(payload['jid'])
    @processor.start
    klass.started_latch.pop
    @processor.kill(true)

    assert_equal 1, llen(private_queue), 'precondition: an interrupted job is not acked'
    assert_equal 1, Wurk::Middleware::PoisonPill.recovery_count(payload['jid'])
  end

  # Fetchers plugged in via config[:fetch_class] hand back their own UnitOfWork
  # with no jid slot; the Processor must still run and ACK the job.
  def test_process_one_acks_a_unit_of_work_that_carries_no_jid_slot
    klass = define_worker_recording
    acked = []
    uow = Struct.new(:job, :queue_name).new(json_for(klass), @queue_name)
    uow.define_singleton_method(:acknowledge) { acked << :ack }
    @processor.define_singleton_method(:fetch) { uow }

    @processor.process_one

    assert_equal [[]], klass.sink
    assert_equal [:ack], acked
  end

  def test_process_one_assigns_jid_and_context_on_instance
    klass = define_worker_capturing_self
    enqueue(class: klass.name, args: [], jid: 'abc123')

    @processor.process_one

    captured = klass.sink.first

    assert_equal 'abc123', captured[:jid]
    assert_same @processor, captured[:ctx]
  end

  def test_process_one_records_perform_exception_in_retry_set_and_acks
    klass = define_worker_raising(RuntimeError, 'boom')
    payload = enqueue(class: klass.name, args: [], retry: true)

    @processor.process_one
    settle_acks

    assert_equal 0, llen(private_queue), 'retrier handles → UoW must ack'
    refute_nil take_retry_entry_for(payload['jid']), 'expected JobRetry to ZADD the failure into retry'
  end

  def test_process_one_acks_on_jobretry_handled
    klass = define_worker_raising(Wurk::JobRetry::Handled, 'handled')
    enqueue(class: klass.name, args: [])

    @processor.process_one
    settle_acks

    assert_equal 0, llen(private_queue), 'Handled should be treated as a clean exit'
  end

  def test_process_one_acks_on_jobretry_skip
    klass = define_worker_raising(Wurk::JobRetry::Skip, 'skip')
    enqueue(class: klass.name, args: [])

    @processor.process_one
    settle_acks

    assert_equal 0, llen(private_queue)
  end

  # --- job failures reach config.error_handlers (Sidekiq "Job raised exception")

  class JobBoom < StandardError; end

  def test_a_failed_job_reaches_every_error_handler_once
    first = []
    second = []
    @config.error_handlers.replace([->(ex, ctx, _cfg) { first << [ex, ctx] },
                                    ->(ex, ctx, _cfg) { second << [ex, ctx] }])
    klass = define_worker_raising(JobBoom, 'kaboom')
    payload = enqueue(class: klass.name, args: [], retry: true)

    @processor.process_one
    take_retry_entry_for(payload['jid'])

    [first, second].each do |calls|
      assert_equal 1, calls.size
      ex, ctx = calls.first

      assert_instance_of JobBoom, ex
      assert_equal 'Job raised exception', ctx[:context]
      assert_equal payload['jid'], ctx[:job]['jid']
    end
  end

  def test_a_job_with_retries_disabled_is_reported_too
    seen = []
    @config.error_handlers.replace([->(ex, ctx, _cfg) { seen << [ex.class, ctx[:context]] }])
    klass = define_worker_raising(JobBoom, 'kaboom')
    payload = enqueue(class: klass.name, args: [], retry: false)

    @processor.process_one

    assert_equal [[JobBoom, 'Job raised exception']], seen
    assert_equal 0, dead_count_for(payload['jid'])
  end

  def test_a_skip_is_not_reported
    seen = []
    @config.error_handlers.replace([->(ex, _ctx, _cfg) { seen << ex }])
    klass = define_worker_raising(Wurk::JobRetry::Skip, 'skip')
    enqueue(class: klass.name, args: [])

    @processor.process_one

    assert_empty seen
  end

  # --- capsule thread-local --------------------------------------------

  def test_a_job_resolves_wurk_redis_to_its_own_capsule_pool
    klass = base_worker
    klass.class_eval { define_method(:perform) { |*| self.class.sink << Wurk.redis_pool } }
    enqueue(class: klass.name, args: [])
    @processor.start
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    Thread.pass while klass.sink.empty? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    @processor.terminate(true)

    assert_same @capsule.redis_pool, klass.sink.first
  end

  def test_run_restores_the_callers_capsule_thread_local
    @processor.terminate
    Thread.current[:wurk_capsule] = :outer

    @processor.send(:run)

    assert_equal :outer, Thread.current[:wurk_capsule]
  ensure
    Thread.current[:wurk_capsule] = nil
  end

  # --- an exception that escapes the retry layer -------------------------
  # The owner is alive, so the reaper never reclaims its private list; a job
  # left there sits until the process restarts.

  def test_a_retry_layer_failure_requeues_the_job
    errors = []
    @config.error_handlers.replace([->(ex, ctx, _cfg) { errors << [ex.class, ctx[:context]] }])
    retrier = @processor.instance_variable_get(:@retrier)
    retrier.define_singleton_method(:schedule_retry) { |*| raise RedisClient::ConnectionError, 'blip' }
    klass = define_worker_raising(JobBoom, 'kaboom')
    payload = enqueue(class: klass.name, args: [], retry: true)

    @processor.process_one
    settle_acks

    assert_equal 1, llen(@public_queue), 'job back on its public queue'
    assert_equal 0, llen(private_queue), 'and out of the live owner\'s private list'
    assert_equal payload['jid'], Wurk.load_json(@pool.with { |c| c.call('LINDEX', @public_queue, 0) })['jid']
    assert_equal [[RedisClient::ConnectionError, 'Internal exception!']], errors
  end

  def test_a_failed_requeue_is_reported_not_raised
    errors = []
    @config.error_handlers.replace([->(_ex, ctx, _cfg) { errors << ctx[:context] }])
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    processor = new_processor
    processor.instance_variable_get(:@retrier).define_singleton_method(:global) { |*| raise RedisClient::ConnectionError, 'down' }
    uow = Struct.new(:job, :queue_name) do
      def requeue = raise(RedisClient::ConnectionError, 'still down')
      def acknowledge = raise('must not ack')
    end.new(json_for(base_worker), @queue_name)

    processor.send(:process, uow)

    assert_equal ['Internal exception!', 'Error requeueing a job after an internal exception'], errors
    assert_match(/ERROR.*Could not requeue/, log.string, 'a parked job has to be visible at ERROR')
  end

  # #3: the job failed while Redis was down, and neither the retry booking nor
  # the requeue could be written. Once Redis is back, it is found.
  def test_a_job_whose_requeue_failed_is_recovered_by_the_reconcile
    @config.capsules['test'] = @capsule
    @capsule.queues = [@queue_name]
    retrier = @processor.instance_variable_get(:@retrier)
    retrier.define_singleton_method(:schedule_retry) { |*| raise RedisClient::ConnectionError, 'down' }
    klass = define_worker_raising(JobBoom, 'kaboom')
    enqueue(class: klass.name, args: [], retry: true)
    uow = @capsule.fetcher.retrieve_work
    uow.define_singleton_method(:requeue) { raise RedisClient::ConnectionError, 'still down' }

    @processor.send(:process, uow)
    settle_acks

    assert_equal 1, llen(private_queue), 'still parked in the private list'
    reconcile = Wurk::Fetcher::SelfReconcile.new(@config, confirm: 0)

    assert_equal 0, reconcile.sweep
    assert_equal 1, reconcile.sweep
    assert_equal 1, llen(@public_queue)
    assert_equal 0, llen(private_queue)
  ensure
    @config.capsules.delete('test')
  end

  # --- poison payloads ---------------------------------------------------
  # Each would otherwise go back to the tail of its queue, which is the next
  # fetch: a hot loop re-running `perform` and starving what is behind it.

  NON_OBJECT_PAYLOADS = ['[1,2,3]', '123', 'true', 'null', '"hello"'].freeze

  NON_OBJECT_PAYLOADS.each do |payload|
    define_method("test_#{payload.delete('^a-z0-9')}_goes_to_the_morgue_reported_once") do
      errors = capture_errors
      member = payload
      @dead_members << member
      @pool.with { |c| c.call('LPUSH', @public_queue, member) }

      @processor.process_one
      settle_acks

      assert_equal 0, llen(@public_queue)
      assert_equal 0, llen(private_queue)
      assert_includes @pool.with { |c| c.call('ZRANGE', Wurk::Keys::DEAD, 0, -1) }, member
      assert_equal [[JSON::ParserError, 'Invalid JSON']], errors
    end
  end

  UNBOOKABLE = {
    'retry_count_string' => { retry: true, retry_count: 'oops' },
    'failed_at_string' => { retry: true, retry_for: 10, failed_at: 'x', retry_count: 1 }
  }.freeze

  UNBOOKABLE.each do |name, fields|
    define_method("test_a_job_with_#{name}_runs_once_and_dies") do
      assert_dies_once(fields)
    end
  end

  def test_args_that_cannot_be_serialized_into_a_retry_run_once_and_die
    runs = []
    klass = define_worker_failing_after(runs)
    jid = SecureRandom.hex(12)
    raw = %({"jid":"#{jid}","class":"#{klass.name}","args":["a\xFF"],"queue":"#{@queue_name}","retry":true})
    errors = capture_errors
    @dead_members << raw
    @pool.with { |c| c.call('LPUSH', @public_queue, raw) }

    @processor.process_one
    settle_acks

    assert_equal 1, runs.size
    assert_equal 0, llen(@public_queue)
    assert_equal 0, llen(private_queue)
    assert_equal 1, dead_count_for(jid)
    assert_equal ['Internal exception!'], errors.map(&:last)
  end

  # Redis blipping says nothing about the job: it runs again rather than dying.
  [RedisClient::ConnectionError, RedisClient::OutOfMemoryError, ConnectionPool::TimeoutError,
   ConnectionPool::PoolShuttingDownError].each do |error|
    define_method("test_#{error.name.split('::').last.downcase}_booking_a_retry_never_kills_the_job") do
      retrier = @processor.instance_variable_get(:@retrier)
      retrier.define_singleton_method(:schedule_retry) { |*| raise error, 'transient' }
      klass = define_worker_raising(JobBoom, 'kaboom')
      payload = enqueue(class: klass.name, args: [], retry: true)

      @processor.process_one
      settle_acks

      assert_equal 1, llen(@public_queue), 'back on its queue'
      assert_equal 0, dead_count_for(payload['jid'])
    end
  end

  # A process-level condition is no verdict on the job either.
  def test_no_memory_while_booking_a_retry_never_kills_the_job
    retrier = @processor.instance_variable_get(:@retrier)
    retrier.define_singleton_method(:schedule_retry) { |*| raise NoMemoryError, 'failed to allocate' }
    klass = define_worker_raising(JobBoom, 'kaboom')
    payload = enqueue(class: klass.name, args: [], retry: true)

    @processor.process_one
    settle_acks

    assert_equal 1, llen(@public_queue)
    assert_equal 0, dead_count_for(payload['jid'])
  end

  # A persistent Redis refusal must not re-run `perform` as fast as the thread
  # can loop.
  def test_putting_a_job_back_pauses_before_the_next_fetch
    retrier = @processor.instance_variable_get(:@retrier)
    retrier.define_singleton_method(:schedule_retry) { |*| raise RedisClient::CommandError, 'WRONGTYPE' }
    klass = define_worker_raising(JobBoom, 'kaboom')
    enqueue(class: klass.name, args: [], retry: true)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    @processor.process_one

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :>=, 0.9
  end

  # The kill failing leaves the job where it was: no ACK, no loss.
  def test_a_failed_kill_leaves_the_job_in_the_private_list
    errors = capture_errors
    enqueue(class: 'NoSuch', args: [], retry: true, retry_count: 'oops')
    original = Wurk::DeadSet.instance_method(:kill)
    Wurk::DeadSet.define_method(:kill) { |*, **| raise RedisClient::ConnectionError, 'down' }

    @processor.process_one
    settle_acks

    assert_equal 1, llen(private_queue)
    assert_equal ['Internal exception!', 'Error killing a job after an internal exception'], errors.map(&:last)
  ensure
    Wurk::DeadSet.define_method(:kill, original)
    @pool.with { |c| c.call('DEL', private_queue) }
  end

  # `perform` returned, then bookkeeping after it (a unique unlock, a batch's
  # ack) lost Redis. The work is done, and for a job that logs in to a bank or
  # sends an email a second run is the harm: ACK it and report, at any retry.
  [false, 0, true, 3].each do |retry_option|
    define_method(:"test_a_store_outage_after_perform_runs_the_job_once_with_retry_#{retry_option}") do
      deaths = []
      errors = []
      @config.error_handlers.replace([->(ex, ctx, _cfg) { errors << [ex, ctx] }])
      @config.death_handlers << ->(job, ex) { deaths << [job['jid'], ex.class] }
      @capsule.server_middleware.add(failing_after_yield_middleware, RedisClient::CannotConnectError.new('down'))
      klass = define_worker_recording
      payload = enqueue(class: klass.name, args: [1], retry: retry_option)

      2.times do
        @processor.process_one
        settle_acks
      end

      assert_equal [[1]], klass.sink
      assert_empty deaths
      assert_equal 0, dead_count_for(payload['jid'])
      assert_equal 0, llen(@public_queue)
      assert_equal 0, llen(private_queue)
      assert_equal(0, @pool.with { |c| c.call('ZCARD', Wurk::Keys::RETRY) })
      error, context = errors.fetch(0)

      assert_instance_of Wurk::FinishedJobCleanup::BookkeepingFailed, error
      assert_instance_of RedisClient::CannotConnectError, error.cause
      assert_includes error.message, payload['jid']
      assert_equal payload['jid'], context[:job]['jid']
    end
  end

  # Every Redis failure, including the ones a failover answers with.
  [RedisClient::WrongTypeError.new('WRONGTYPE'), RedisClient::OutOfMemoryError.new('OOM'),
   RedisClient::ReadOnlyError.new('READONLY'), ConnectionPool::TimeoutError.new('pool')].each do |failure|
    define_method(:"test_#{failure.class.name.split('::').last}_after_perform_runs_the_job_once") do
      capture_errors
      deaths = []
      @config.death_handlers << ->(job, _ex) { deaths << job['jid'] }
      @capsule.server_middleware.add(failing_after_yield_middleware, failure)
      klass = define_worker_recording
      enqueue(class: klass.name, args: [1], retry: true)

      2.times do
        @processor.process_one
        settle_acks
      end

      assert_equal [[1]], klass.sink
      assert_empty deaths
      assert_equal 0, llen(@public_queue)
      assert_equal 0, llen(private_queue)
      assert_equal(0, @pool.with { |c| c.call('ZCARD', Wurk::Keys::RETRY) })
    end
  end

  # sidekiq-unique-jobs runs `perform` inside its own `Sidekiq.redis` block. The
  # pool replays a block on a connect error, which here would mean `perform`.
  def test_a_pool_block_wrapping_perform_is_not_replayed
    capture_errors
    failed = false
    wrapper = Class.new do
      include Wurk::Middleware::ServerMiddleware

      define_method(:call) do |*, &block|
        @pool_under_test.with do
          block.call
          next if failed

          failed = true
          raise RedisClient::CannotConnectError, 'down'
        end
      end

      def initialize(pool) = @pool_under_test = pool
    end
    @capsule.server_middleware.add(wrapper, @pool)
    klass = define_worker_recording
    enqueue(class: klass.name, args: [1], retry: false)

    @processor.process_one
    settle_acks

    assert_equal [[1]], klass.sink
    assert_equal 0, llen(@public_queue)
    assert_equal 0, llen(private_queue)
  end

  # A hard shutdown landing in the unwind after `perform`: finished is finished.
  def test_a_shutdown_after_perform_acks_the_job
    capture_errors
    @capsule.server_middleware.add(failing_after_yield_middleware, Wurk::Shutdown.new)
    klass = define_worker_recording
    enqueue(class: klass.name, args: [1], retry: false)

    @processor.process_one
    settle_acks

    assert_equal [[1]], klass.sink
    assert_equal 0, llen(@public_queue)
    assert_equal 0, llen(private_queue)
  end

  # The ACK that cannot be sent stays held, so the live owner's reconcile does
  # not take the finished job for a stranded one and run it again.
  def test_a_finished_job_whose_ack_is_still_held_is_not_reconciled_back
    capture_errors
    @capsule.server_middleware.add(failing_after_yield_middleware, RedisClient::CannotConnectError.new('down'))
    klass = define_worker_recording
    enqueue(class: klass.name, args: [1], retry: false)
    @processor.process_one
    reconcile = Wurk::Fetcher::SelfReconcile.new(@config, confirm: 0)

    2.times { assert_equal 0, reconcile.sweep }

    assert_equal 1, llen(private_queue)
    assert_equal 0, llen(@public_queue)
    settle_acks

    assert_equal 0, llen(private_queue)
    assert_equal [[1]], klass.sink
  end

  # The same outage before `perform` ran is the job failing to run: the retry
  # policy decides, as before.
  def test_a_store_outage_before_perform_still_goes_through_the_retry_policy
    deaths = []
    @config.death_handlers << ->(job, ex) { deaths << [job['jid'], ex.class] }
    @capsule.server_middleware.add(failing_before_yield_middleware, RedisClient::CannotConnectError.new('down'))
    klass = define_worker_recording
    payload = enqueue(class: klass.name, args: [1], retry: false)

    @processor.process_one
    settle_acks

    assert_empty klass.sink
    assert_equal [[payload['jid'], RedisClient::CannotConnectError]], deaths
    assert_equal 0, llen(@public_queue)
  end

  # A job killed here fires death handlers: a batch has to hear about it, or it
  # never completes.
  def test_a_killed_job_fires_the_death_handlers
    deaths = []
    original = Wurk.configuration.death_handlers.dup
    Wurk.configuration.death_handlers << ->(job, ex) { deaths << [job['jid'], ex.class] }
    klass = define_worker_raising(JobBoom, 'kaboom')
    payload = enqueue(class: klass.name, args: [], retry: true, retry_count: 'oops')
    @dead_members << Wurk.dump_json(payload)

    @processor.process_one

    assert_equal [[payload['jid'], TypeError]], deaths
  ensure
    Wurk.configuration.death_handlers.replace(original)
  end

  # --- Thread.exit inside a job ------------------------------------------

  def test_thread_exit_in_a_job_tells_the_manager
    exits = []
    processor = Wurk::Processor.new(@capsule) { |p| exits << p }
    @processors << processor
    klass = base_worker
    klass.define_method(:perform) { Thread.exit }
    enqueue(class: klass.name, args: [])

    processor.start
    processor.thread.join(5)

    assert_equal [processor], exits
    assert_equal 1, llen(private_queue), 'the job stays for the reconcile to find'
    assert_nil processor.thread.thread_variable_get(Wurk::Fetcher::Reliable::CLAIM_KEY)
    @pool.with { |c| c.call('DEL', private_queue) }
  end

  def test_the_manager_replaces_a_processor_lost_to_thread_exit
    capsule = @capsule
    capsule.concurrency = 1
    manager = Wurk::Manager.new(capsule)
    klass = base_worker
    klass.define_method(:perform) { Thread.exit }
    enqueue(class: klass.name, args: [])
    first = manager.workers.first
    manager.start
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep 0.01 until manager.workers.first != first || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

    refute_same first, manager.workers.first
    assert_predicate manager.workers.first.thread, :alive?
  ensure
    manager&.stop(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1)
    @pool.with { |c| c.call('DEL', private_queue) }
  end

  def test_a_job_whose_log_level_the_logger_cannot_apply_still_runs
    @config.logger = Class.new(::Logger) { undef_method :with_level }.new(IO::NULL)
    processor = new_processor
    klass = define_worker_recording
    enqueue(class: klass.name, args: [1], log_level: 'debug')

    processor.process_one
    settle_acks

    assert_equal [[1]], klass.sink
    assert_equal 0, llen(private_queue)
  end

  # --- malformed JSON --------------------------------------------------

  def test_process_one_routes_unparseable_payload_to_dead_set
    payload = "{not-json-#{@queue_name}"
    @dead_members << payload
    @pool.with { |c| c.call('LPUSH', @public_queue, payload) }

    @processor.process_one
    settle_acks

    members = @pool.with { |c| c.call('ZRANGE', Wurk::Keys::DEAD, 0, -1) }

    assert_includes members, payload
    assert_equal 0, llen(private_queue), 'parse-fail must still ack'
  end

  def test_process_one_does_not_raise_on_parse_fail
    payload = "definitely-not-json-#{@queue_name}"
    @dead_members << payload
    @pool.with { |c| c.call('LPUSH', @public_queue, payload) }

    @processor.process_one
    settle_acks

    assert_equal 0, llen(private_queue)
  end

  # The malformed-JSON path routes through DeadSet#kill_raw, so it trims like
  # send_to_morgue does (spec §31.8: trim on every kill). A 1970-epoch entry is
  # far older than the default dead_timeout (180d) and must be evicted.
  def test_process_one_trims_dead_set_on_parse_fail
    ancient = "ancient-#{@queue_name}"
    @dead_members << ancient
    @pool.with { |c| c.call('ZADD', Wurk::Keys::DEAD, 1.0, ancient) }

    payload = "{still-not-json-#{@queue_name}"
    @dead_members << payload
    @pool.with { |c| c.call('LPUSH', @public_queue, payload) }

    @processor.process_one

    assert_includes @pool.with { |c| c.call('ZRANGE', Wurk::Keys::DEAD, 0, -1) }, payload
    assert_nil @pool.with { |c| c.call('ZSCORE', Wurk::Keys::DEAD, ancient) },
               'malformed-JSON path must trim expired dead entries'
  end

  # --- middleware integration -----------------------------------------

  def test_server_middleware_runs_around_perform
    seen = []
    @capsule.server_middleware.add(recording_middleware_class, seen)
    klass = define_worker_appending(seen, :perform)
    enqueue(class: klass.name, args: [])

    @processor.process_one

    assert_equal %i[before perform after], seen
  end

  def test_process_one_skips_bid_when_instance_lacks_setter
    # Worker mixes in `bid=`; undef it on this subclass so dispatch takes the
    # `respond_to?(:bid=)` == false branch (line 213 else).
    klass = define_worker_recording
    klass.send(:undef_method, :bid=)

    refute_respond_to klass.new, :bid=
    enqueue(class: klass.name, args: ['ok'], bid: 'B123')

    @processor.process_one
    settle_acks

    assert_equal ['ok'], klass.sink.first
    assert_equal 0, llen(private_queue), 'job without bid= setter must still ack'
  end

  # --- dispatch onion: reloader + interrupt masks ----------------------

  # The framework default is `proc { |&b| b.call }` — an identity wrapper whose
  # block parameter forces the dispatch block to be reified into a Proc on
  # every job. Processor swaps it for an equivalent that yields instead.
  def test_default_reloader_is_swapped_for_a_non_reifying_identity
    reloader = reloader_of(@processor)

    refute_kind_of Proc, reloader
    assert_equal(:from_block, reloader.call { :from_block })
  end

  def test_absent_reloader_falls_back_to_the_same_identity
    @config[:reloader] = nil
    reloader = reloader_of(new_processor)

    assert_equal 'Wurk::Processor::IdentityReloader', reloader.name
    assert_equal(:from_block, reloader.call { :from_block })
  end

  # Only the untouched default is swapped: Rails hands us its own reloader and
  # every job has to run inside it.
  def test_host_supplied_reloader_is_used_verbatim_and_wraps_perform
    sink = []
    custom = proc do |&inner|
      sink << :enter
      inner.call
      sink << :leave
    end
    @config[:reloader] = custom
    processor = new_processor
    klass = define_worker_appending(sink, :perform)
    enqueue(class: klass.name, args: [])

    processor.process_one

    assert_same custom, reloader_of(processor)
    assert_equal %i[enter perform leave], sink
  end

  # Both masks are constant for the life of the process; the inline literals
  # they replaced allocated two Hashes per job (Sidekiq hoists the same pair).
  def test_ignore_shutdown_interrupts_is_a_frozen_constant
    mask = Wurk::Processor.const_get(:IGNORE_SHUTDOWN_INTERRUPTS)

    assert_equal({ Wurk::Shutdown => :never }, mask)
    assert_predicate mask, :frozen?
  end

  def test_allow_shutdown_interrupts_is_a_frozen_constant
    mask = Wurk::Processor.const_get(:ALLOW_SHUTDOWN_INTERRUPTS)

    assert_equal({ Wurk::Shutdown => :immediate }, mask)
    assert_predicate mask, :frozen?
  end

  # --- counters / WORK_STATE ------------------------------------------

  def test_processed_counter_increments_on_success
    Wurk::Processor::PROCESSED.reset
    klass = define_worker_recording
    enqueue(class: klass.name, args: [])

    @processor.process_one

    assert_equal 1, Wurk::Processor::PROCESSED.reset
  end

  def test_failure_counter_increments_on_exception
    Wurk::Processor::FAILURE.reset
    klass = define_worker_raising(RuntimeError, 'x')
    payload = enqueue(class: klass.name, args: [], retry: true)

    @processor.process_one

    found = @pool.with do |c|
      c.call('ZRANGE', Wurk::Keys::RETRY, 0, -1).find { |raw| raw.include?(%("jid":"#{payload['jid']}")) }
    end
    @pool.with { |c| c.call('ZREM', Wurk::Keys::RETRY, found) } if found

    assert_equal 1, Wurk::Processor::FAILURE.reset
  end

  # A deploy interrupts every running iterable job. Each is back on its queue to
  # resume, so none of them failed (Sidekiq 8.1.8, #7103).
  def test_an_interrupted_job_is_processed_but_not_failed
    @capsule.server_middleware.add(Wurk::Middleware::InterruptHandler)

    assert_equal({ processed: 1, failed: 0 }, count_run(define_worker_raising(Wurk::Job::Interrupted, 'stopping')))
    assert_equal 1, llen(@public_queue), 'the interrupted job went back to its queue'
  end

  def test_an_interrupted_job_is_not_logged_as_a_failure
    log = StringIO.new
    @config.logger = ::Logger.new(log, formatter: ->(_severity, _time, _progname, message) { "#{message}\n" })
    @capsule.server_middleware.add(Wurk::Middleware::InterruptHandler)
    enqueue(class: define_worker_raising(Wurk::Job::Interrupted, 'stopping').name, args: [])

    new_processor.process_one

    assert_equal %w[start], log.string.lines(chomp: true)
  end

  # The one JobRetry::Skip that counts: Enterprise's documentation does not say,
  # so an over-limit run keeps the count it has in Metrics::History.
  def test_an_over_limit_job_that_is_rescheduled_still_counts_as_failed
    @capsule.server_middleware.add(Wurk::Limiter::ServerMiddleware)
    limiter = Wurk::Limiter.bucket("over-#{object_id}", 1, :minute, wait_timeout: 0)
    limiter.within_limit { :uses_up_the_minute }
    klass = base_worker
    klass.define_method(:perform) { |*| limiter.within_limit { raise 'unreachable' } }

    assert_equal({ processed: 1, failed: 1 }, count_run(klass))
    assert_equal 1, take_scheduled_entries_for(klass).size, 'the over-limit job was rescheduled'
  end

  # It is settled like any Skip, acked with no retry booked, and it failed for good.
  def test_a_job_a_middleware_sent_to_the_dead_set_counts_as_failed
    assert_equal({ processed: 1, failed: 1 }, count_run(define_worker_raising(Wurk::JobRetry::Dead, 'dead')))
    settle_acks

    assert_equal 0, llen(private_queue)
    assert_equal(0, @pool.with { |c| c.call('ZCARD', Wurk::Keys::RETRY) })
  end

  def test_a_middleware_that_skips_the_job_is_not_a_failure
    assert_equal({ processed: 1, failed: 0 }, count_run(define_worker_raising(Wurk::JobRetry::Skip, 'skip')))
  end

  def test_work_state_populated_during_perform_and_cleared_after
    klass = define_worker_snapshotting_work_state
    enqueue(class: klass.name, args: [])

    @processor.process_one

    snap = klass.sink.first

    refute_empty snap
    assert_equal @queue_name, snap.values.first[:queue]
    assert_equal 0, Wurk::Processor::WORK_STATE.size
  end

  # The retract has to survive the failure path too: `stats` re-raises through
  # the retrier, and a stranded entry there would pin the payload of every job
  # that ever raised.
  def test_work_state_cleared_when_perform_raises
    klass = define_worker_raising(RuntimeError, 'boom')
    payload = enqueue(class: klass.name, args: [], retry: true)

    @processor.process_one
    take_retry_entry_for(payload['jid'])

    refute_includes Wurk::Processor::WORK_STATE.dup.keys, @processor.tid
  end

  # `stats` keys WORK_STATE with `tid` (memoized per thread, `component_test.rb`
  # covers the memo itself) — two jobs run back-to-back on the same thread must
  # publish under the identical key, not a fresh one per job.
  def test_work_state_key_is_stable_across_jobs_on_the_same_thread
    klass = define_worker_snapshotting_work_state
    enqueue(class: klass.name, args: [])
    enqueue(class: klass.name, args: [])

    @processor.process_one
    @processor.process_one

    keys = klass.sink.map { |snap| snap.keys.first }

    assert_equal 2, keys.size
    assert_equal keys[0], keys[1]
  end

  # A job run from a different thread must publish under a different tid, or
  # two processors racing on separate threads would clobber each other's
  # WORK_STATE entry.
  def test_work_state_key_differs_across_threads
    klass = define_worker_snapshotting_work_state
    enqueue(class: klass.name, args: [])
    enqueue(class: klass.name, args: [])

    @processor.process_one
    Thread.new { @processor.process_one }.join

    keys = klass.sink.map { |snap| snap.keys.first }

    refute_equal keys[0], keys[1]
  end

  # --- Counter ---------------------------------------------------------

  def test_counter_increments_by_one_by_default
    c = Wurk::Processor::Counter.new

    assert_equal 1, c.incr
  end

  def test_counter_increments_by_amount
    c = Wurk::Processor::Counter.new
    c.incr(3)

    assert_equal 4, c.incr
  end

  def test_counter_reset_returns_value_and_zeroes
    c = Wurk::Processor::Counter.new
    c.incr(5)

    assert_equal 5, c.reset
    assert_equal 0, c.reset
  end

  def test_counter_is_thread_safe
    c = Wurk::Processor::Counter.new
    threads = Array.new(10) { Thread.new { 1_000.times { c.incr } } }
    threads.each(&:join)

    assert_equal 10_000, c.reset
  end

  # --- SharedWorkState -------------------------------------------------

  def test_shared_work_state_set_records_payload
    s = Wurk::Processor::SharedWorkState.new
    s.set('tid-1', queue: 'q', payload: 'p', run_at: 1)

    assert_equal({ queue: 'q', payload: 'p', run_at: 1 }, s.dup['tid-1'])
  end

  def test_shared_work_state_delete_removes_entry
    s = Wurk::Processor::SharedWorkState.new
    s.set('tid-1', queue: 'q', payload: 'p', run_at: 1)
    s.delete('tid-1')

    assert_equal 0, s.size
  end

  def test_shared_work_state_clear
    s = Wurk::Processor::SharedWorkState.new
    3.times { |i| s.set("tid-#{i}", queue: 'q', payload: 'p', run_at: i) }
    s.clear

    assert_equal 0, s.size
  end

  def test_shared_work_state_dup_is_a_snapshot
    s = Wurk::Processor::SharedWorkState.new
    s.set('a', x: 1)
    snap = s.dup
    s.set('b', x: 2)

    assert_equal %w[a], snap.keys
  end

  # --- SharedWorkState#track (RAII) ------------------------------------

  def test_track_publishes_for_the_duration_of_the_block
    s = Wurk::Processor::SharedWorkState.new
    seen = s.track('tid-1', queue: 'q', payload: 'p', run_at: 1) { s.dup }

    assert_equal({ queue: 'q', payload: 'p', run_at: 1 }, seen['tid-1'])
    assert_equal 0, s.size
  end

  def test_track_returns_the_block_value
    s = Wurk::Processor::SharedWorkState.new

    assert_equal :done, s.track('tid-1', queue: 'q') { :done }
  end

  # Non-StandardError, so nothing between here and the ensure can swallow it.
  def test_track_clears_when_the_block_raises
    s = Wurk::Processor::SharedWorkState.new

    assert_raises(FatalBoom) { s.track('tid-1', queue: 'q') { raise FatalBoom, 'boom' } }
    assert_equal 0, s.size
  end

  # The window `track` exists to close: with the publish one line above a
  # `begin`, a raise landing between the write and the ensure frame — an
  # async `Thread#raise` from a host timeout, say — stranded the entry for the
  # life of the process (payload String retained, heartbeat `busy` inflated).
  def test_track_clears_when_a_raise_lands_right_after_the_write
    s = RaisingWorkState.new

    assert_raises(FatalBoom) { s.track('tid-1', queue: 'q') { flunk 'block must not run' } }
    assert_equal 0, s.size
  end

  # --- compat ---------------------------------------------------------

  def test_aliased_under_sidekiq_namespace
    assert_same Wurk::Processor, Sidekiq::Processor
  end

  private

  def capture_errors
    errors = []
    @config.error_handlers.replace([->(ex, ctx, _cfg) { errors << [ex.class, ctx[:context]] }])
    errors
  end

  def define_worker_failing_after(runs)
    klass = base_worker
    klass.define_method(:perform) do |*|
      runs << :ran
      raise JobBoom, 'kaboom'
    end
    klass
  end

  def assert_dies_once(fields)
    errors = capture_errors
    runs = []
    klass = define_worker_failing_after(runs)
    payload = enqueue(class: klass.name, args: [], **fields)
    @dead_members << Wurk.dump_json(payload)

    @processor.process_one
    settle_acks

    assert_equal 1, runs.size, 'perform at most once'
    assert_equal 0, llen(@public_queue)
    assert_equal 0, llen(private_queue)
    assert_equal 1, dead_count_for(payload['jid'])
    assert_equal ['Internal exception!'], errors.map(&:last)
  end

  def new_processor(&block)
    Wurk::Processor.new(@capsule, &block).tap { |p| @processors << p }
  end

  # Which reloader a Processor settled on is an internal decision (see
  # Processor#resolve_reloader) with no public reader.
  def reloader_of(processor)
    processor.instance_variable_get(:@reloader)
  end

  # `kill(true)` would block in `@thread.value` with no timeout, so teardown
  # asks for the raise only and does its own bounded wait below.
  def stop_processor(processor)
    processor.kill(false)
  rescue Exception # rubocop:disable Lint/RescueException
    nil
  ensure
    join_quietly(processor.thread)
  end

  # A few tests deliberately drive their processor's thread to die with
  # FatalBoom (a non-StandardError); #join re-raises that stored exception
  # every time it's called on the already-dead thread, so this rescues broadly
  # — a raising join still means the thread is gone. Only a join that times out
  # needs the Thread#kill fallback.
  def join_quietly(thread)
    return if thread.nil?
    return if thread.join(2)

    thread.kill
    thread.join(1)
  rescue Exception # rubocop:disable Lint/RescueException
    nil
  end

  # The ACK rides the next fetch, so a test that drives a single `process_one`
  # has to settle it before asserting on the private list or the poison-pill
  # counter. A running processor settles it on its next fetch, or — when there
  # is no next fetch — in Processor#run's ensure.
  def count_run(klass)
    Wurk::Processor::PROCESSED.reset
    Wurk::Processor::FAILURE.reset
    enqueue(class: klass.name, args: [], retry: true)
    @processor.process_one
    { processed: Wurk::Processor::PROCESSED.reset, failed: Wurk::Processor::FAILURE.reset }
  end

  def take_scheduled_entries_for(klass)
    @pool.with do |c|
      mine = c.call('ZRANGE', Wurk::Keys::SCHEDULE, 0, -1).select { |raw| raw.include?(%("class":"#{klass.name}")) }
      mine.each { |raw| c.call('ZREM', Wurk::Keys::SCHEDULE, raw) }
    end
  end

  def settle_acks
    @capsule.fetcher.flush_pending_acks
  end

  def private_queue
    Wurk::Fetcher::Reliable.private_queue_name(@public_queue)
  end

  def enqueue(payload)
    payload = { 'jid' => SecureRandom.hex(6), 'queue' => @queue_name }.merge(payload.transform_keys(&:to_s))
    @pool.with { |c| c.call('LPUSH', @public_queue, Wurk.dump_json(payload)) }
    payload
  end

  def llen(key)
    @pool.with { |c| c.call('LLEN', key) }
  end

  # A job payload that is never pushed to Redis — for the stubbed-fetch tests.
  def json_for(klass)
    Wurk.dump_json('class' => klass.name, 'args' => [], 'queue' => @queue_name, 'jid' => SecureRandom.hex(6))
  end

  # JobRetry ZADDs the rewritten payload into the canonical `retry` ZSET, which
  # every test in this worker shares — so this takes the entry back out as it
  # reads it.
  def take_retry_entry_for(jid)
    entry = @pool.with do |c|
      c.call('ZRANGE', Wurk::Keys::RETRY, 0, -1).find { |raw| raw.include?(%("jid":"#{jid}")) }
    end
    @pool.with { |c| c.call('ZREM', Wurk::Keys::RETRY, entry) } if entry
    entry
  end

  def dead_count_for(jid)
    @pool.with do |c|
      c.call('ZRANGE', Wurk::Keys::DEAD, 0, -1).count { |raw| raw.include?(jid) }
    end
  end

  # --- worker fixtures ------------------------------------------------
  # Each helper builds a one-off Worker subclass with a unique constant name
  # so parallel tests can't collide on Object.const_get lookup.

  def define_worker_recording
    klass = base_worker
    klass.class_eval do
      define_method(:perform) { |*args| self.class.sink << args }
    end
    klass
  end

  def define_worker_capturing_self
    klass = base_worker
    klass.class_eval do
      define_method(:perform) { self.class.sink << { jid: jid, ctx: @_context } }
    end
    klass
  end

  def define_worker_raising(error_class, message)
    klass = base_worker
    klass.define_singleton_method(:error_class) { error_class }
    klass.define_singleton_method(:error_message) { message }
    klass.class_eval do
      define_method(:perform) { |*| raise self.class.error_class, self.class.error_message }
    end
    klass
  end

  def define_worker_appending(sink, token)
    klass = base_worker
    klass.define_singleton_method(:external_sink) { sink }
    klass.define_singleton_method(:token) { token }
    klass.class_eval do
      define_method(:perform) { |*| self.class.external_sink << self.class.token }
    end
    klass
  end

  # Signals when perform starts, then blocks until Wurk::Shutdown is raised
  # into the thread. `started_latch.pop` lets the test wait for mid-flight.
  def define_worker_blocking
    klass = base_worker
    latch = Queue.new
    klass.define_singleton_method(:started_latch) { latch }
    klass.class_eval do
      define_method(:perform) do |*|
        self.class.started_latch << :started
        sleep
      end
    end
    klass
  end

  def define_worker_snapshotting_work_state
    klass = base_worker
    klass.class_eval do
      define_method(:perform) { |*| self.class.sink << Wurk::Processor::WORK_STATE.dup }
    end
    klass
  end

  # Fresh, uniquely-named Worker class with a class-level `sink` array.
  def base_worker
    klass = Class.new { include Wurk::Worker }
    klass.instance_variable_set(:@sink, [])
    klass.define_singleton_method(:sink) { @sink }
    Object.const_set(unique_worker_name, klass)
    klass
  end

  def unique_worker_name
    "PT_Worker_#{Process.pid}_#{object_id}_#{SecureRandom.hex(4)}"
  end

  def failing_after_yield_middleware
    Class.new do
      include Wurk::Middleware::ServerMiddleware

      def initialize(error) = @error = error

      def call(_instance, _job, _queue)
        yield
        raise @error
      end
    end
  end

  def failing_before_yield_middleware
    Class.new do
      include Wurk::Middleware::ServerMiddleware

      def initialize(error) = @error = error

      def call(*) = raise(@error)
    end
  end

  # Records :before/:after around `yield` into the seeded sink array.
  def recording_middleware_class
    Class.new do
      include Wurk::Middleware::ServerMiddleware

      def initialize(sink)
        @sink = sink
      end

      def call(_instance, _job, _queue)
        @sink << :before
        yield
        @sink << :after
      end
    end
  end
end
