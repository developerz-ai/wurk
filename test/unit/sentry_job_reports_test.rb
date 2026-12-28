# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/real_sentry'
require 'securerandom'
require 'wurk/sentry'

# What Sentry receives for a job that fails, end to end: a real Processor, the
# real retry layer and the real SDK, with the built-in middleware that settle a
# job outside Wurk::Sentry::Middleware, as on a default boot.
class SentryJobReportsTest < Wurk::Test::UnitCase
  include RealSentry

  parallelize_me!

  class Boom < StandardError; end

  class UnreadableBoom < StandardError
    def message = raise('no message')
  end

  # Runs whatever the test put in BODY, after leaving its own mark on the scope.
  class Job
    include Wurk::Worker

    BODY = {} # rubocop:disable Style/MutableConstant

    def perform
      ::Sentry.set_user(id: 42)
      ::Sentry.set_tags(tenant: 'acme')
      ::Sentry.configure_scope { |scope| scope.set_level(:warning) }
      ::Sentry.add_breadcrumb(::Sentry::Breadcrumb.new(message: 'step 1'))
      BODY.fetch(:perform).call
    end
  end

  class KilledJob < Job
    sidekiq_retry_in { |_count, error| (BODY[:retry_in_saw] = error.class) && :kill }
  end

  class DiscardedJob < Job
    sidekiq_retry_in { :discard }
  end

  class InlineJob
    include Wurk::Worker

    def perform = nil
  end

  class FailingInlineJob
    include Wurk::Worker

    sidekiq_options retry: false

    def perform = raise(Boom)
  end

  class OverLimitInlineJob
    include Wurk::Worker

    def perform
      ::Sentry.set_user(id: 7)
      raise Wurk::Limiter::OverLimit, Wurk::Limiter.concurrent('sentry-inline', 1)
    end
  end

  def setup
    super
    init_sentry!
    @queue = "sentry-#{SecureRandom.hex(4)}"
    @config = Wurk::Configuration.new
    @config.logger = ::Logger.new(@log = StringIO.new)
    [Wurk::Middleware::InterruptHandler, Wurk::Middleware::Expiry, Wurk::Limiter::ServerMiddleware].each do |klass|
      @config.server_middleware.add(klass)
    end
    Job::BODY.clear
  end

  # =====================================================================
  # A frozen exception, or one the SDK cannot read, is still the job's
  # =====================================================================

  def test_a_frozen_exception_reaches_the_retry_layer_as_itself
    run_job(retry: 5, retry_count: 4) { raise Boom.new('shared').freeze }

    assert_equal ['SentryJobReportsTest::Boom', 'shared'], dead_job.values_at('error_class', 'error_message')
    assert_equal ['SentryJobReportsTest::Boom'], reported_classes
  end

  def test_an_early_report_of_a_frozen_exception_keeps_the_retry_decision
    run_job(KilledJob, retry: 5, report_after_attempts: 1) { raise Boom.new('shared').freeze }

    assert_equal Boom, Job::BODY[:retry_in_saw]
    assert_equal ['SentryJobReportsTest::Boom'], reported_classes
  end

  def test_a_frozen_exception_keeps_its_backtrace_and_cause
    run_job(retry: false) do
      raise 'root'
    rescue RuntimeError
      begin
        raise Boom, 'outer'
      rescue Boom => e
        raise e.freeze
      end
    end

    assert_equal ['RuntimeError', 'SentryJobReportsTest::Boom'], events.first.exception.values.map(&:type)
    refute_nil events.first.exception.values.last.stacktrace
  end

  def test_an_exception_the_sdk_cannot_read_reaches_the_retry_layer_as_itself
    told = []
    Wurk.configuration.stub(:handle_exception, ->(error, context) { told << [error.message, context[:context]] }) do
      run_job(retry: 0) { raise UnreadableBoom }
    end

    assert_equal 'SentryJobReportsTest::UnreadableBoom', dead_job['error_class']
    assert_equal [['no message', 'Error reporting a job failure to Sentry']], told
  end

  def test_a_retry_for_that_is_no_number_does_not_replace_the_error
    run_job(retry: 5, retry_count: 1, retry_for: '1 hour', failed_at: now_ms) { raise Boom }

    assert_equal 'SentryJobReportsTest::Boom', retried_job['error_class']
  end

  def test_a_retry_for_of_digits_counts_as_the_retry_layer_counts_it
    run_job(retry: 5, retry_count: 1, retry_for: '60', failed_at: now_ms - 120_000) { raise Boom }

    assert_equal 'SentryJobReportsTest::Boom', dead_job['error_class']
    assert_equal ['SentryJobReportsTest::Boom'], reported_classes
  end

  # =====================================================================
  # The scope the job left behind
  # =====================================================================

  def test_an_early_kill_is_reported_in_the_scope_of_the_job
    run_job(KilledJob, retry: 5) { raise Boom }

    assert_job_scope('KilledJob')
  end

  def test_an_early_discard_is_reported_in_the_scope_of_the_job
    run_job(DiscardedJob, retry: 5) { raise Boom }

    assert_job_scope('DiscardedJob')
  end

  # An app that wraps the handler to mark dead jobs its own way.
  class TaggingDeathHandler < Wurk::Sentry::DeathHandler
    def call(job, exception = nil)
      ::Sentry.with_scope do |scope|
        scope.set_tags('app.dead_job' => 'yes', tenant: 'from the wrapper')
        scope.set_context('app', { owner: 'ops' })
        scope.set_extras(runbook: 'dead-jobs')
        super
      end
    end
  end

  def test_what_a_wrapper_of_the_death_handler_sets_is_kept
    run_job(KilledJob, retry: 5, death_handler: TaggingDeathHandler.new) { raise Boom }

    event = assert_job_scope('KilledJob')

    assert_equal 'yes', event.tags['app.dead_job']
    assert_equal({ owner: 'ops' }, event.contexts['app'])
    assert_equal 'dead-jobs', event.extra[:runbook]
  end

  def test_an_early_attempt_is_reported_in_the_scope_of_the_job
    run_job(retry: 5, report_after_attempts: 1) { raise Boom }

    assert_job_scope('Job')
  end

  def test_a_job_run_inline_leaves_the_scope_of_the_outer_job_alone
    with_inline_chain { run_job(retry: false) { InlineJob.perform_inline && raise(Boom) } }

    assert_job_scope('Job')
  end

  # A web server's thread, whose hub holds what the request has set.
  def test_a_job_run_inline_leaves_the_scope_of_a_request_alone
    Wurk::Sentry.install!(@config)
    Thread.new do
      ::Sentry.clone_hub_to_current_thread
      ::Sentry.set_tags(request: 'r1')
      Wurk.configuration.stub(:server_middleware, @config.server_middleware) { InlineJob.perform_inline }
      ::Sentry.capture_message('later in the request')
    end.join

    assert_equal ['r1', nil], events.last.tags.values_at(:request, :jid)
  end

  def test_nothing_of_a_failed_job_stays_on_the_thread
    { Job => [5, nil], KilledJob => [5, nil], DiscardedJob => [5, 0] }.each do |klass, (budget, count)|
      run_job(klass, retry: budget, retry_count: count) { raise Boom }

      assert_nil Thread.current[Wurk::Sentry::ErrorHandler::SEEN_BY_MIDDLEWARE], klass
      assert_nil Thread.current[Wurk::Sentry::ErrorHandler::JOB_SCOPE], klass
    end
  end

  # =====================================================================
  # wurk_died: on every report of a job that will not run again
  # =====================================================================

  def test_the_last_attempt_is_tagged_died
    run_job(retry: 5, retry_count: 4) { raise Boom }

    assert_equal ['true'], died_tags
  end

  def test_jobs_that_never_enter_the_dead_set_are_tagged_died
    run_job(retry: false) { raise Boom }
    run_job(retry: 0, dead: false) { raise Boom }
    run_job(DiscardedJob, retry: 5) { raise Boom }

    assert_equal %w[true true true], died_tags
    assert_empty set(Wurk::Keys::DEAD)
  end

  def test_an_early_kill_on_the_attempt_asked_for_is_one_report_tagged_died
    run_job(KilledJob, retry: 5, report_after_attempts: 1) { raise Boom }

    assert_equal ['true'], died_tags
  end

  def test_a_class_that_does_not_load_is_tagged_died_once_its_retries_are_used_up
    run_job('No::Such::Job', retry: 5, retry_count: 4)

    assert_equal ['true'], died_tags
  end

  def test_an_attempt_that_will_be_retried_is_not_tagged_died
    run_job(retry: 5, report_after_attempts: 1) { raise Boom }

    assert_equal [nil], died_tags
  end

  # An inline run has no retries and no death: what it raises is its caller's.
  def test_an_inline_failure_the_job_rescues_is_not_reported
    with_inline_chain do
      run_job(retry: false) do
        FailingInlineJob.perform_inline
      rescue Boom
        nil
      end
    end

    assert_empty events
  end

  def test_an_inline_failure_that_ends_the_job_is_reported_as_the_death_of_that_job
    with_inline_chain { run_job(retry: false) { FailingInlineJob.perform_inline } }

    assert_job_scope('Job')
    assert_equal ['true'], died_tags
  end

  def test_an_inline_failure_in_a_job_that_will_be_retried_is_not_reported
    with_inline_chain { run_job(retry: 5) { FailingInlineJob.perform_inline } }

    assert_empty events
    assert_equal 'SentryJobReportsTest::Boom', retried_job['error_class']
  end

  def test_an_inline_failure_outside_a_job_is_not_tagged_died
    Wurk::Sentry.install!(@config)

    with_inline_chain { assert_raises(Boom) { FailingInlineJob.perform_inline } }

    assert_equal [nil], died_tags
  end

  # The limiter killed it: this one did die, and in its own scope.
  def test_an_inline_job_out_of_reschedules_is_reported_as_its_own_death
    with_inline_chain do
      with_global_death_handler do
        run_job(retry: false) do
          OverLimitInlineJob.set('overrated' => 19).perform_inline
        rescue Wurk::JobRetry::Dead
          nil
        end
      end
    end

    assert_equal ['true'], died_tags
    assert_equal [{ id: 7 }, 'Wurk/SentryJobReportsTest::OverLimitInlineJob'],
                 [events.first.user, events.first.transaction]
  end

  # =====================================================================
  # Settled by a middleware outside this one: not a failure
  # =====================================================================

  def test_an_over_limit_job_that_is_rescheduled_is_not_reported
    run_job(retry: false, report_after_attempts: 1) { raise Wurk::Limiter::OverLimit, limiter }

    assert_equal 1, set(Wurk::Keys::SCHEDULE).size
    assert_empty reported_classes
  end

  def test_an_over_limit_job_out_of_reschedules_is_reported_once
    with_global_death_handler do
      run_job(retry: false, overrated: 19) { raise Wurk::Limiter::OverLimit, limiter }
    end

    assert_equal ['Wurk::Limiter::OverLimit'], reported_classes
    assert_job_scope('Job')
  end

  def test_an_over_limit_job_whose_limiter_never_reschedules_is_reported_once
    run_job(retry: false) { raise Wurk::Limiter::OverLimit, limiter(reschedule: 0) }

    assert_equal ['true'], died_tags
  end

  def test_an_interrupted_job_is_not_reported
    run_job(retry: false, report_after_attempts: 1) { raise Wurk::Job::Interrupted }

    assert_empty reported_classes
  end

  def test_a_job_cut_by_its_deadline_is_not_reported
    run_job(retry: false, deadline_at: Time.now.to_f + 60) { raise Wurk::Job::DeadlineExceeded }

    assert_empty reported_classes
  end

  def test_a_job_killed_through_the_api_is_not_reported
    Wurk::Sentry.install!(@config)
    with_global_death_handler do
      Wurk::DeadSet.new.kill(Wurk.dump_json(payload(Job, retry: 5)))
    end

    assert_empty reported_classes
  end

  private

  def now_ms = (Time.now.to_f * 1000).to_i

  def limiter(**) = Wurk::Limiter.concurrent("sentry-#{SecureRandom.hex(4)}", 1, **)

  def payload(klass, **options)
    { 'class' => klass.to_s, 'args' => [], 'queue' => @queue, 'jid' => SecureRandom.hex(12), 'created_at' => now_ms }
      .merge(options.compact.transform_keys(&:to_s))
  end

  def run_job(klass = Job, report_after_attempts: nil, death_handler: nil, **options, &body)
    Wurk::Sentry.install!(@config, report_after_attempts: report_after_attempts)
    @config.death_handlers.map! { |handler| death_handler || handler }
    Job::BODY[:perform] = body
    capsule = Wurk::Capsule.new("sentry-#{SecureRandom.hex(4)}", @config)
    capsule.queues = [@queue]
    capsule.fetcher = Wurk::Fetcher::Reliable.new(capsule)
    Wurk.redis { |c| c.call('LPUSH', "queue:#{@queue}", Wurk.dump_json(payload(klass, **options))) }

    Wurk::Processor.new(capsule).process_one
    capsule.fetcher.flush_pending_acks
  end

  # `perform_inline` runs the chain of the default configuration.
  def with_inline_chain(&) = Wurk.configuration.stub(:server_middleware, @config.server_middleware, &)

  def with_global_death_handler
    handler = Wurk::Sentry::DeathHandler.new
    Wurk.configuration.death_handlers << handler
    yield
  ensure
    Wurk.configuration.death_handlers.delete(handler)
  end

  def set(name) = Wurk.redis { |c| c.call('ZRANGE', name, 0, -1) }.map { |entry| Wurk.load_json(entry) }
  def dead_job = set(Wurk::Keys::DEAD).fetch(0)
  def retried_job = set(Wurk::Keys::RETRY).fetch(0)
  def reported_classes = events.map { |event| event.exception.values.last.type }
  def died_tags = events.map { |event| event.tags[:wurk_died] }

  def assert_job_scope(klass)
    assert_equal 1, events.size
    event = events.first

    assert_equal [{ id: 42 }, :warning, ['step 1']],
                 [event.user, event.level, event.breadcrumbs.members.map(&:message)]
    assert_equal ['acme', @queue], event.tags.values_at(:tenant, :queue)
    assert_equal ["Wurk/SentryJobReportsTest::#{klass}", "SentryJobReportsTest::#{klass}"],
                 [event.transaction, event.contexts[:wurk]['class']]
    event
  end
end
