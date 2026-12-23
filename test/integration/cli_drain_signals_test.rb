# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require 'fileutils'

# What a single `exe/wurk` answers while TERM is draining it: the moment an
# operator asks which job is stuck. Real process, real Redis, a job that runs
# until the test lets it go.
class CLIDrainSignalsTest < Wurk::Test::UnitCase
  BOOT_TIMEOUT = 60.0
  SIGNAL_TIMEOUT = 15.0
  POLL_INTERVAL = 0.05

  def setup
    super
    @ns = "drain-sig-#{::Process.pid}-#{object_id}"
    @queue = "#{@ns}-q"
    @dir = ::Dir.mktmpdir('wurk-drain-signals')
    @log = ::File.join(@dir, 'wurk.log')
    @redis = RedisClient.config(url: Wurk::Test.redis_url).new_client
    ::File.write(boot_file, <<~RUBY)
      Wurk.configuration.logger = Logger.new(#{@log.inspect})
      Wurk.configuration.on(:shutdown) { Wurk.logger.info("shutdown hook on main: \#{Thread.current == Thread.main}") }
      class DrainSignalsJob
        include Wurk::Worker
        def perform
          Wurk.redis { |c| c.call('SET', '#{@ns}:started', '1') }
          held_by_the_test
          Wurk.redis { |c| c.call('SET', '#{@ns}:finished', '1') }
        end

        def held_by_the_test
          sleep 0.05 until Wurk.redis { |c| c.call('GET', '#{@ns}:release') }
        end
      end
    RUBY
  end

  def teardown
    stop_worker
    @redis&.call('DEL', "#{@ns}:started", "#{@ns}:finished", "#{@ns}:release", "queue:#{@queue}")
    @redis&.call('SREM', 'queues', @queue)
    @redis&.close
    ::FileUtils.rm_rf(@dir) if @dir
  ensure
    super
  end

  def test_a_draining_process_still_dumps_its_threads_and_reopens_its_log
    start_draining(timeout: 60)

    signal('TTIN')
    wait_for('a thread dump naming the job that holds the drain') { log.include?('held_by_the_test') }
    rotated = "#{@log}.1"
    ::File.rename(@log, rotated)
    signal('USR2')
    wait_for('a reopened log') { ::File.exist?(@log) }

    refute @status, 'a signal ended the drain'
    @redis.call('SET', "#{@ns}:release", '1')

    assert_equal 0, exit_status.exitstatus
    assert_equal '1', @redis.call('GET', "#{@ns}:finished"), 'the drain did not wait for the job'
    assert_includes log, 'Bye!'
    assert_includes ::File.read(rotated), 'shutdown hook on main: true'
  end

  # Neither a second TERM nor a dump may shorten the drain or stretch it.
  def test_signals_during_the_drain_leave_its_timeout_and_exit_code_alone
    started = start_draining(timeout: 5)
    %w[TERM TTIN TSTP INT].each { |name| signal(name) }

    assert_equal 0, exit_status.exitstatus
    assert_operator monotonic - started, :>=, 4.5, 'a signal cut the drain short'
    assert_equal 1, log.scan('Shutting down').size
    assert_nil @redis.call('GET', "#{@ns}:finished")
    assert_equal 1, @redis.call('LLEN', "queue:#{@queue}"), 'the job the timeout cut off was not requeued'
  end

  private

  # Returns when TERM was sent, on the monotonic clock.
  def start_draining(timeout:)
    spawn_worker(timeout)
    push_job
    wait_for('the job to start', BOOT_TIMEOUT) { @redis.call('GET', "#{@ns}:started") }
    sent_at = monotonic
    signal('TERM')
    wait_for('the drain to start') { log.include?('Shutting down') }
    sent_at
  end

  def push_job
    config = Wurk::Configuration.new
    config.redis = { url: Wurk::Test.redis_url }
    Wurk::Client.new(config: config).push('class' => 'DrainSignalsJob', 'queue' => @queue, 'args' => [])
  ensure
    config&.default_capsule&.reset_redis_pools!
  end

  def spawn_worker(timeout)
    exe = ::File.expand_path('../../exe/wurk', __dir__)
    env = { 'REDIS_URL' => Wurk::Test.redis_url, 'RAILS_ENV' => 'production', 'RACK_ENV' => nil }
    @pid = ::Process.spawn(env, ::RbConfig.ruby, exe, '-r', boot_file, '-c', '1', '-q', @queue, '-t', timeout.to_s,
                           out: output_file, err: %i[child out])
  end

  def signal(name)
    ::Process.kill(name, @pid)
  end

  def wait_for(what, timeout = SIGNAL_TIMEOUT)
    deadline = monotonic + timeout
    until yield
      flunk("the worker exited while waiting for #{what}:\n#{output}") if reaped?
      flunk("timed out after #{timeout}s waiting for #{what}:\n#{output}") if monotonic > deadline
      sleep POLL_INTERVAL
    end
  end

  def exit_status
    deadline = monotonic + BOOT_TIMEOUT
    until reaped?
      flunk("the worker never exited:\n#{output}") if monotonic > deadline
      sleep POLL_INTERVAL
    end
    @status
  end

  def reaped?
    @status = ::Process.wait2(@pid, ::Process::WNOHANG)&.last if @status.nil?
    !@status.nil?
  end

  def stop_worker
    return if @pid.nil? || reaped?

    ::Process.kill('KILL', @pid)
    ::Process.wait(@pid)
  end

  def output = [output_file, @log].select { |path| ::File.exist?(path) }.map { |path| ::File.read(path) }.join
  def log = ::File.exist?(@log) ? ::File.read(@log) : ''
  def boot_file = ::File.join(@dir, 'boot.rb')
  def output_file = ::File.join(@dir, 'output.log')
  def monotonic = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
end
