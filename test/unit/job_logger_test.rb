# frozen_string_literal: true

require_relative '../test_helper'

class JobLoggerTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    @io = StringIO.new
    @config = Wurk::Configuration.new
    @config.logger = ::Logger.new(@io)
    @config.logger.level = ::Logger::DEBUG
    @config.logger.formatter = ->(severity, _t, _p, msg) { "#{severity} #{msg}\n" }
    @logger = Wurk::JobLogger.new(@config)
  end

  def teardown
    Thread.current[Wurk::Context::KEY] = nil
  end

  # --- call: start / done / fail --------------------------------------

  def test_call_logs_start_then_done_on_success
    @logger.call({}, 'default') { :work }

    assert_match(/^INFO start$/, @io.string)
    assert_match(/^INFO done$/,  @io.string)
  end

  def test_call_returns_block_value
    refute_nil @logger.call({}, 'default') { :the_value }
  end

  def test_call_reraises_underlying_exception
    err = assert_raises(RuntimeError) do
      @logger.call({}, 'default') { raise 'boom' }
    end

    assert_equal 'boom', err.message
  end

  def test_call_logs_start_then_fail_on_exception
    assert_raises(RuntimeError) { @logger.call({}, 'default') { raise 'boom' } }

    assert_match(/^INFO start\nINFO fail$/, @io.string.strip)
  end

  def test_call_does_not_log_done_when_block_raises
    assert_raises(RuntimeError) { @logger.call({}, 'default') { raise 'x' } }

    refute_match(/^INFO done$/, @io.string)
  end

  def test_call_logs_fail_for_non_standard_errors
    assert_raises(SystemExit) do
      @logger.call({}, 'default') { raise SystemExit }
    end
    assert_match(/^INFO fail$/, @io.string)
  end

  # Whoever raised the Skip has settled the job, by putting it back on its
  # queue for one. Like Sidekiq 8.1.8, the run ends with no line of its own.
  def test_call_logs_no_fail_for_a_skipped_job
    Wurk::Context.with({}) do
      assert_raises(Wurk::JobRetry::Skip) { @logger.call({}, 'default') { raise Wurk::JobRetry::Skip } }

      assert_equal 'INFO start', @io.string.strip
      assert_kind_of Float, Wurk::Context.current[:elapsed]
    end
  end

  def test_call_logs_fail_for_an_over_limit_job_that_is_rescheduled
    assert_raises(Wurk::Limiter::Rescheduled) do
      @logger.call({}, 'default') { raise Wurk::Limiter::Rescheduled }
    end

    assert_match(/^INFO start\nINFO fail$/, @io.string.strip)
  end

  def test_call_logs_fail_for_a_job_sent_to_the_dead_set
    assert_raises(Wurk::JobRetry::Dead) { @logger.call({}, 'default') { raise Wurk::JobRetry::Dead } }

    assert_match(/^INFO start\nINFO fail$/, @io.string.strip)
  end

  # --- elapsed pushed into context -----------------------------------

  def test_call_adds_elapsed_seconds_to_context_on_success
    captured = nil
    observations = []
    @config.logger.formatter = lambda { |_severity, _time, _progname, message|
      observations << [message, Sidekiq::Context.current[:elapsed]]
      "#{message}\n"
    }
    times = [10.0, 11.234]
    clock = lambda { |clock_id|
      assert_equal Process::CLOCK_MONOTONIC, clock_id
      times.shift
    }

    Sidekiq::Context.with({}) do
      with_monotonic_clock(clock) do
        @logger.call({}, 'default') { captured = Sidekiq::Context.current.dup }
      end

      assert_kind_of Float, Sidekiq::Context.current[:elapsed]
      assert_in_delta 1.234, Sidekiq::Context.current[:elapsed], 0.001
    end
    refute captured.key?(:elapsed)
    assert_equal [['start', nil], ['done', 1.234]], observations
    assert_empty times
  end

  def test_call_adds_elapsed_seconds_to_context_on_failure
    observations = []
    @config.logger.formatter = lambda { |_severity, _time, _progname, message|
      observations << [message, Sidekiq::Context.current[:elapsed]]
      "#{message}\n"
    }
    times = [10.0, 11.234]
    clock = lambda { |clock_id|
      assert_equal Process::CLOCK_MONOTONIC, clock_id
      times.shift
    }
    error = RuntimeError.new('x')

    Sidekiq::Context.with({}) do
      raised = assert_raises(RuntimeError) do
        with_monotonic_clock(clock) do
          @logger.call({}, 'default') { raise error }
        end
      end

      assert_same error, raised
      assert_kind_of Float, Sidekiq::Context.current[:elapsed]
      assert_in_delta 1.234, Sidekiq::Context.current[:elapsed], 0.001
    end
    assert_equal [['start', nil], ['fail', 1.234]], observations
    assert_empty times
  end

  def with_monotonic_clock(clock)
    original = Process.method(:clock_gettime)
    Process.define_singleton_method(:clock_gettime) { |clock_id| clock.call(clock_id) }
    yield
  ensure
    Process.define_singleton_method(:clock_gettime, original)
  end

  # --- skip_default_job_logging --------------------------------------

  def test_call_skips_logging_when_configured
    @config[:skip_default_job_logging] = true
    logger = Wurk::JobLogger.new(@config)
    logger.call({}, 'default') { :work }

    assert_empty @io.string
  end

  def test_call_still_records_elapsed_when_skipped
    @config[:skip_default_job_logging] = true
    logger = Wurk::JobLogger.new(@config)
    Wurk::Context.with({}) do
      logger.call({}, 'default') { :ok }

      assert_kind_of Float, Wurk::Context.current[:elapsed]
    end
  end

  # --- prepare: context wiring ---------------------------------------

  def test_prepare_sets_jid_and_class_context
    seen = nil
    @logger.prepare('jid' => 'abc', 'class' => 'MyJob') { seen = Wurk::Context.current.dup }

    assert_equal 'abc',   seen[:jid]
    assert_equal 'MyJob', seen[:class]
  end

  def test_prepare_unwraps_activejob_wrapped_class
    seen = nil
    @logger.prepare('jid' => '1', 'class' => 'AdapterWrapper', 'wrapped' => 'RealJob') do
      seen = Wurk::Context.current.dup
    end

    assert_equal 'RealJob', seen[:class]
  end

  def test_prepare_pulls_in_logged_job_attributes
    @config[:logged_job_attributes] = %w[bid tags custom]
    logger = Wurk::JobLogger.new(@config)
    seen = nil
    logger.prepare(
      'jid' => 'a', 'class' => 'J', 'bid' => 'B-1', 'tags' => %w[x y], 'custom' => 'k'
    ) { seen = Wurk::Context.current.dup }

    assert_equal 'B-1',   seen[:bid]
    assert_equal %w[x y], seen[:tags]
    assert_equal 'k',     seen[:custom]
  end

  # The list is a host setting, so a job carrying only a configured extra —
  # neither `bid` nor `tags` — must still reach the context.
  def test_prepare_pulls_in_a_custom_attribute_without_the_defaults
    @config[:logged_job_attributes] = %w[bid tags tenant_id]
    logger = Wurk::JobLogger.new(@config)
    seen = nil
    logger.prepare('jid' => 'a', 'class' => 'J', 'tenant_id' => 'acme') do
      seen = Wurk::Context.current.dup
    end

    assert_equal 'acme', seen[:tenant_id]
  end

  def test_prepare_skips_logged_job_attributes_absent_from_hash
    seen = nil
    @logger.prepare('jid' => 'a', 'class' => 'J') { seen = Wurk::Context.current.dup }

    refute seen.key?(:bid)
    refute seen.key?(:tags)
  end

  def test_prepare_restores_context_after_block
    @logger.prepare('jid' => 'a', 'class' => 'J') { :noop }

    assert_empty Wurk::Context.current
  end

  def test_prepare_restores_context_when_block_raises
    assert_raises(RuntimeError) do
      @logger.prepare('jid' => 'a', 'class' => 'J') { raise 'kaboom' }
    end
    assert_empty Wurk::Context.current
  end

  # --- per-job log_level ----------------------------------------------

  def test_prepare_applies_per_job_log_level
    @config.logger.level = ::Logger::WARN
    inside = nil
    @logger.prepare('jid' => 'a', 'class' => 'J', 'log_level' => 'debug') do
      inside = @config.logger.level
    end

    assert_equal ::Logger::DEBUG, inside
    assert_equal ::Logger::WARN,  @config.logger.level
  end

  def test_prepare_without_log_level_leaves_logger_level_unchanged
    @config.logger.level = ::Logger::WARN
    inside = nil
    @logger.prepare('jid' => 'a', 'class' => 'J') { inside = @config.logger.level }

    assert_equal ::Logger::WARN, inside
  end

  # SemanticLogger and broadcast wrappers have no #with_level; a job carrying
  # `log_level` must still run rather than die on NoMethodError.
  class LevelLessLogger
    def info(*); end
    def debug?(*) = false
  end

  def test_prepare_runs_the_job_when_the_logger_has_no_with_level
    @config.logger = LevelLessLogger.new
    ran = false
    Wurk::JobLogger.new(@config).prepare('jid' => 'a', 'class' => 'J', 'log_level' => 'debug') { ran = true }

    assert ran
  end

  # --- sidekiq alias --------------------------------------------------

  # --- redact_args ------------------------------------------------------

  def test_logged_args_go_through_redact_args
    @config[:logged_job_attributes] = %w[args]
    @config[:redact_args] = lambda { |job|
      job['args'][1]['password'] = 'mutated' # must not reach the real job
      [job['args'].first, '[FILTERED]']
    }
    job = { 'jid' => 'a', 'class' => 'J', 'args' => ['u-1', { 'password' => 's3cret' }] }
    seen = nil
    Wurk::JobLogger.new(@config).prepare(job) { seen = Wurk::Context.current.dup }

    assert_equal ['u-1', '[FILTERED]'], seen[:args]
    assert_equal 's3cret', job['args'][1]['password'], 'the payload perform receives is untouched'
  end

  def test_logged_args_unchanged_without_a_hook
    @config[:logged_job_attributes] = %w[args]
    seen = nil
    Wurk::JobLogger.new(@config).prepare('jid' => 'a', 'class' => 'J', 'args' => [1, 2]) do
      seen = Wurk::Context.current.dup
    end

    assert_equal [1, 2], seen[:args]
  end

  def test_redact_args_ignored_when_args_are_not_logged
    @config[:redact_args] = ->(_job) { raise 'never called' }
    seen = nil
    Wurk::JobLogger.new(@config).prepare('jid' => 'a', 'class' => 'J', 'args' => [1]) do
      seen = Wurk::Context.current.dup
    end

    refute seen.key?(:args)
  end

  def test_raising_redact_hook_fails_closed
    @config[:logged_job_attributes] = %w[args]
    @config[:redact_args] = ->(_job) { raise 'boom' }
    seen = nil
    Wurk::JobLogger.new(@config).prepare('jid' => 'a', 'class' => 'J', 'args' => ['s3cret']) do
      seen = Wurk::Context.current.dup
    end

    assert_equal Wurk::Redact::FAILED, seen[:args]
  end

  def test_non_array_redact_result_is_wrapped
    @config[:logged_job_attributes] = %w[args]
    @config[:redact_args] = ->(_job) { '[ALL FILTERED]' }
    seen = nil
    Wurk::JobLogger.new(@config).prepare('jid' => 'a', 'class' => 'J', 'args' => ['x']) do
      seen = Wurk::Context.current.dup
    end

    assert_equal ['[ALL FILTERED]'], seen[:args]
  end

  def test_aliased_under_sidekiq_namespace
    assert_same Wurk::JobLogger, Sidekiq::JobLogger
  end
end
