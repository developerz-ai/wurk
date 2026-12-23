# frozen_string_literal: true

require_relative '../test_helper'
require 'fileutils'
require 'rbconfig'
require 'timeout'
require 'tmpdir'

# Workers started inside a Rails process log to that process's stdout, which Ruby
# buffers when it is a file or a pipe: their lines came out at exit, and never
# after a SIGKILL. A container's stdout is a pipe. Real processes, real pipe.
#
# An app of its own, not test/dummy: that one requires the development gems, and
# one of them syncs $stdout, which hides the whole subject.
class RailsWorkerLogPipeTest < Wurk::Test::UnitCase
  LIB = File.expand_path('../../lib', __dir__)
  WAIT = 60
  # PIPE_MODE: `embed` for a threads-only worker, `own_logger` for a host's logger.
  APP = <<~'RUBY'
    require 'rails'
    require 'action_controller/railtie'
    require 'wurk'

    MODE = ENV.fetch('PIPE_MODE').split
    module PhusionPassenger; end if MODE.include?('embed')

    class PipeJob
      include Wurk::Job
      def perform; end
    end

    class PipeApp < Rails::Application
      config.root = __dir__
      config.eager_load = false
      config.logger = Logger.new(File::NULL)
      config.secret_key_base = 'x' * 64
      config.wurk.embed_in_web = MODE.include?('embed')
    end
    Wurk.configuration.default_capsule.queues = [ENV.fetch('PIPE_QUEUE')]
    Wurk.configuration.logger = Logger.new($stdout) if MODE.include?('own_logger')
    abort 'something else synced $stdout first' if $stdout.sync

    PipeApp.initialize!
    warn "booted sync=#{$stdout.sync}"
    sleep
  RUBY

  def setup
    super
    @queue = "rails-log-#{::Process.pid}-#{object_id}"
    @dir = Dir.mktmpdir('wurk-log-pipe')
  end

  def teardown
    Wurk.redis { |c| c.call('DEL', "queue:#{@queue}") }
    FileUtils.remove_entry(@dir)
  ensure
    super
  end

  # The job line is a forked child's, the role line its parent's.
  def test_a_swarm_forked_by_the_railtie_logs_as_it_runs
    assert_logs_while_running('', /swarm parent in/, /PipeJob.*done/)
  end

  def test_a_worker_embedded_in_the_host_logs_as_it_runs
    assert_logs_while_running('embed', /embedded in/, /PipeJob.*done/)
  end

  # A host with a logger of its own decided this for itself.
  def test_a_host_that_replaced_the_logger_keeps_its_stdout_buffered
    with_host('embed own_logger') { |_out, err| assert_empty read_until(err, [/booted sync=false/]) }
  end

  private

  def assert_logs_while_running(mode, *expected)
    push_job
    with_host(mode) do |out, _err, pid|
      missing = read_until(out, expected)

      assert_empty missing, "not on the pipe after #{WAIT}s"
      assert_nil ::Process.wait(pid, ::Process::WNOHANG), 'the host must still be running'
    end
  end

  def push_job
    payload = { 'class' => 'PipeJob', 'args' => [], 'queue' => @queue, 'retry' => false,
                'jid' => SecureRandom.hex(12), 'created_at' => 1, 'enqueued_at' => 1 }
    Wurk.redis { |c| c.call('LPUSH', "queue:#{@queue}", Wurk.dump_json(payload)) }
  end

  def with_host(mode)
    app = File.join(@dir, 'app.rb')
    File.write(app, APP)
    env = { 'REDIS_URL' => Wurk::Test.redis_url, 'PIPE_QUEUE' => @queue, 'PIPE_MODE' => mode, 'COVERAGE' => nil,
            'RAILS_ENV' => 'development', 'WURK_EMBED' => '1', 'WURK_DISABLED' => nil, 'WURK_COUNT' => '1' }
    out, out_write = IO.pipe
    err, err_write = IO.pipe
    pid = ::Process.spawn(env, RbConfig.ruby, '-I', LIB, app, out: out_write, err: err_write, pgroup: true)
    [out_write, err_write].each(&:close)
    yield out, err, pid
  ensure
    stop(pid) if pid
    [out, err].each { |io| io&.close }
  end

  # The patterns that never arrived.
  def read_until(pipe, patterns)
    seen = +''
    deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + WAIT
    until (missing = patterns.reject { |pattern| seen[pattern] }).empty?
      left = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      break if left <= 0 || pipe.wait_readable(left).nil?

      seen << pipe.readpartial(4096)
    end
    missing
  rescue EOFError
    missing
  end

  def stop(pid)
    ::Process.kill('TERM', pid)
    ::Timeout.timeout(WAIT) { ::Process.wait(pid) }
  rescue Errno::ECHILD, Errno::ESRCH
    nil
  rescue ::Timeout::Error
    ::Process.kill('KILL', -pid)
    ::Process.wait(pid)
  end
end
