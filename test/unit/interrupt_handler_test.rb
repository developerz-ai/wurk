# frozen_string_literal: true

require_relative '../test_helper'
require 'open3'

# Wurk::Middleware::InterruptHandler against real Redis and the real reliable
# fetcher. MiddlewareBuiltinsTest already pins the wire shape (RPUSH cmd/key/
# payload) against a fake pool; this proves the ordering effect that shape is
# for: F7 regressed when the repush used LPUSH (head of queue) instead of
# RPUSH (tail) — the interrupted job landed *behind* whatever backlog was
# already sitting in the queue instead of being the very next fetch, since
# the fetcher's LMOVE pops from the tail (RIGHT). The one exception is a run that
# used up `max_iteration_runtime`: there the backlog is meant to get its turn.
#
# Spec: docs/target/sidekiq-free.md §10.3 (IterableJob interrupt/resume).
class InterruptHandlerTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    super
    @ns      = "irqh-#{Process.pid}-#{object_id}"
    @qname   = "irqh-#{@ns}"
    @rqname  = "queue:#{@qname}"
    @config  = Wurk::Configuration.new
    @capsule = Wurk::Capsule.new('test', @config)
    @capsule.queues = [@qname]
    @fetcher = Wurk::Fetcher::Reliable.new(@capsule)
    @pool    = @capsule.redis_pool
    @handler = Wurk::Middleware::InterruptHandler.new
    @handler.config = @capsule
  end

  def teardown
    @pool.with { |c| c.call('DEL', @rqname, private_queue) }
  ensure
    super
  end

  def test_repushed_job_is_fetched_before_older_backlog
    seed_backlog('older-1', 'older-2')
    interrupted_job = { 'class' => 'X', 'jid' => 'irqh-jid-1', 'args' => [] }

    assert_raises(Wurk::JobRetry::Skip) do
      @handler.call(nil, interrupted_job, @qname) { raise Wurk::Job::Interrupted }
    end

    uow = @fetcher.retrieve_work

    refute_nil uow
    assert_equal interrupted_job, ::JSON.parse(uow.job)
  end

  def test_older_backlog_is_still_fetched_after_the_repushed_job
    seed_backlog('older-1')
    interrupted_job = { 'class' => 'X', 'jid' => 'irqh-jid-2', 'args' => [] }

    assert_raises(Wurk::JobRetry::Skip) do
      @handler.call(nil, interrupted_job, @qname) { raise Wurk::Job::Interrupted }
    end

    first  = @fetcher.retrieve_work
    second = @fetcher.retrieve_work

    assert_equal interrupted_job, ::JSON.parse(first.job)
    assert_equal 'older-1', ::JSON.parse(second.job)['args'].first
  end

  # A cooperatively-cancelled job raised while a fresh (non-interrupted)
  # backlog job was LPUSH'd after it must still resume ahead of that fresh
  # enqueue too, not just ahead of pre-existing backlog.
  def test_repushed_job_is_fetched_before_a_fresh_enqueue_made_afterward
    interrupted_job = { 'class' => 'X', 'jid' => 'irqh-jid-3', 'args' => [] }

    assert_raises(Wurk::JobRetry::Skip) do
      @handler.call(nil, interrupted_job, @qname) { raise Wurk::Job::Interrupted }
    end
    seed_backlog('fresh-after-repush')

    uow = @fetcher.retrieve_work

    refute_nil uow
    assert_equal interrupted_job, ::JSON.parse(uow.job)
  end

  def test_a_job_past_its_runtime_limit_waits_behind_the_backlog
    seed_backlog('older-1', 'older-2')
    limited_job = { 'class' => 'X', 'jid' => 'irqh-jid-4', 'args' => [] }

    assert_raises(Wurk::JobRetry::Skip) do
      @handler.call(nil, limited_job, @qname) { raise Wurk::IterableJob::Paused }
    end

    fetched = Array.new(3) { ::JSON.parse(@fetcher.retrieve_work.job) }

    assert_equal([['older-1'], ['older-2'], []], fetched.map { |job| job['args'] })
    assert_equal limited_job, fetched.last
  end

  def test_a_job_resumes_with_the_arguments_it_was_pushed_with
    job = push_interrupted_job(true, 'args' => [{ 'ids' => [1, 2] }], 'class' => ArgumentEditingJob.name)
    @config.logger = ::Logger.new(IO::NULL)
    @capsule.fetcher = @fetcher
    @capsule.server_middleware.prepend(Wurk::Middleware::InterruptHandler)

    Wurk::Processor.new(@capsule).process_one

    assert_equal([job], @pool.with { |c| c.call('LRANGE', @rqname, 0, -1) })
  end

  # The job is not over, so its retry policy has no say: under `retry: false` a push
  # that Redis did not answer used to end it, and the ACK removed the only copy.
  [false, 0, 5].each do |retries|
    define_method("test_a_job_redis_would_not_take_back_is_requeued_with_retry_#{retries}") do
      deaths = []
      @config.death_handlers << ->(job, _ex) { deaths << job['jid'] }
      job = push_interrupted_job(retries)

      processor_whose_repush_fails.tap(&:terminate).process_one
      @fetcher.flush_pending_acks

      assert_equal([job], @pool.with { |c| c.call('LRANGE', @rqname, 0, -1) })
      assert_equal(0, @pool.with { |c| c.call('LLEN', private_queue) })
      assert_equal([0, 0], @pool.with { |c| [c.call('ZCARD', 'retry'), c.call('ZCARD', 'dead')] })
      assert_empty deaths
      assert_equal [Wurk::JobRetry::RepushFailed], @reported.map(&:class)
      assert_match(/could not go back on its queue: RedisClient::ReadTimeoutError: stalled/, @reported.first.message)
    end
  end

  # Neither registering the handler nor an ordinary interruption may load the
  # iterable tier, which most processes never use.
  def test_an_ordinary_interruption_leaves_iterable_job_unloaded
    code = <<~RUBY
      require 'wurk'
      Wurk.configuration.redis = { url: #{Wurk::Test.redis_url.inspect} }
      handler = Wurk::Middleware::InterruptHandler.new
      handler.config = Wurk.configuration
      begin
        handler.call(nil, { 'class' => 'X', 'jid' => 'j', 'args' => [] }, #{@qname.inspect}) { raise Wurk::Job::Interrupted }
      rescue Wurk::JobRetry::Skip
        print Wurk.autoload?(:IterableJob) ? 'unloaded' : 'loaded'
      end
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, *Wurk::Test::SUBPROCESS_COVERAGE,
                                      '-I', File.expand_path('../../lib', __dir__), '-e', code)

    assert_predicate status, :success?, err
    assert_equal 'unloaded', out
    refute_nil @fetcher.retrieve_work, 'the interrupted job is back on its queue'
  end

  class InterruptedJob
    include Wurk::Worker

    def perform = raise(Wurk::Job::Interrupted)
  end

  class ArgumentEditingJob
    include Wurk::Worker

    def perform(options)
      options['ids'].shift
      raise Wurk::Job::Interrupted
    end
  end

  private

  def push_interrupted_job(retries, fields = {})
    job = ::Wurk.dump_json({ 'class' => InterruptedJob.name, 'jid' => "irqh-#{retries}", 'args' => [],
                             'retry' => retries }.merge(fields))
    @pool.with { |c| c.call('LPUSH', @rqname, job) }
    job
  end

  def processor_whose_repush_fails
    @reported = []
    @config.logger = ::Logger.new(IO::NULL)
    @config.error_handlers.replace([->(ex, _ctx, _cfg) { @reported << ex }])
    @capsule.fetcher = @fetcher
    @capsule.server_middleware.prepend(Wurk::Middleware::InterruptHandler)
    stalled = Object.new
    def stalled.with(**) = raise(RedisClient::ReadTimeoutError, 'stalled')
    @capsule.server_middleware.entries.first.instance.define_singleton_method(:redis_pool) { stalled }
    Wurk::Processor.new(@capsule)
  end

  def seed_backlog(*payloads)
    @pool.with do |c|
      payloads.each do |p|
        c.call('LPUSH', @rqname, ::Wurk.dump_json({ 'class' => 'Old', 'args' => [p] }))
      end
    end
  end

  def private_queue
    Wurk::Fetcher::Reliable.private_queue_name(@rqname)
  end
end
