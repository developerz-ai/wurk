# frozen_string_literal: true

require_relative '../test_helper'
require 'active_job'
require 'wurk/active_job/wrapper'
require 'active_job/queue_adapters/wurk_adapter'
require 'json'
require 'open3'
require 'rbconfig'
require 'tempfile'

# A migrating app keeps `config.active_job.queue_adapter = :sidekiq` after the
# one-line gem swap (pillar 1). In a wurk-only bundle Rails' built-in
# `:sidekiq` adapter would `require "sidekiq"` and crash boot; Wurk pre-empts
# that autoload with a Wurk-backed `SidekiqAdapter`. This asserts `:sidekiq`
# resolves to that adapter and that it writes the SAME canonical wrapper
# payload as the `:wurk` path — wire-compat is sacred. See issue #97.
#
# Parallel safety: each test routes to a unique queue derived from the pid +
# object_id; scheduled tests filter the global `schedule` zset by class+queue.
class ActiveJobSidekiqAdapterTest < Wurk::Test::UnitCase
  parallelize_me!

  JID_PATTERN = /\A[0-9a-f]{24}\z/
  WRAPPER_CLASS = 'Sidekiq::ActiveJob::Wrapper'

  def setup
    super
    @queue   = "ajsq-#{Process.pid}-#{object_id}"
    @pool    = Wurk.configuration.redis_pool
    @adapter = ActiveJob::QueueAdapters.lookup(:sidekiq).new
    @job_class = build_job_class(@queue)
  end

  def teardown
    @pool.with do |conn|
      conn.call('DEL', "queue:#{@queue}")
      conn.call('SREM', 'queues', @queue) if @queue
      cleanup_schedule(conn)
    end
  ensure
    super
  end

  # --- registration: :sidekiq must resolve without the real gem ----------

  def test_lookup_sidekiq_resolves_to_wurk_backed_adapter
    adapter = ActiveJob::QueueAdapters.lookup(:sidekiq)

    assert_equal 'ActiveJob::QueueAdapters::SidekiqAdapter', adapter.name
    assert_includes adapter.ancestors, ActiveJob::QueueAdapters::WurkAdapter
  end

  # The wurk-only bundle has no sidekiq gem; resolving `:sidekiq` must not have
  # triggered the built-in autoload's `require "sidekiq"`.
  def test_sidekiq_gem_is_not_loaded
    refute Gem.loaded_specs.key?('sidekiq'), 'real sidekiq gem unexpectedly in bundle'
  end

  def test_job_wrapper_constant_points_to_canonical_wrapper
    assert_same Sidekiq::ActiveJob::Wrapper, ActiveJob::QueueAdapters.lookup(:sidekiq)::JobWrapper
  end

  # --- the shim, the real gem, and Rails without a built-in adapter --------

  # Loads the adapter in a process where `gem "sidekiq"` activates the gemspec
  # SPEC names, as it does in a bundle that holds it.
  ADAPTER_PROBE = <<~'RUBY'
    require 'json'
    require 'wurk'
    require 'active_job'
    adapters = ActiveJob::QueueAdapters
    if (fallback = ENV['SIDEKIQ_ADAPTER_AUTOLOAD_FALLBACK'])
      pending = adapters.autoload?(:SidekiqAdapter, false)
      unless pending
        # Rails versions without a built-in adapter still exercise a pending autoload.
        adapters.autoload(:SidekiqAdapter, fallback)
        pending = fallback
      end
    elsif adapters.const_defined?(:SidekiqAdapter, false)
      adapters.send(:remove_const, :SidekiqAdapter)
    end
    module ActivateSidekiq
      def gem(name, *)
        return super unless name == 'sidekiq'

        Gem.loaded_specs['sidekiq'] = eval(ENV.fetch('SPEC'))
        true
      end
    end
    adapters.singleton_class.prepend(ActivateSidekiq)
    require 'active_job/queue_adapters/wurk_adapter'
    actual = adapters.autoload?(:SidekiqAdapter, false)
    unless actual == pending
      raise "expected SidekiqAdapter autoload target #{pending.inspect}, got #{actual.inspect}"
    end
    owner = if actual then 'autoload pending'
            elsif !adapters.const_defined?(:SidekiqAdapter, false) then 'none'
            elsif adapters::SidekiqAdapter < adapters::WurkAdapter then 'wurk'
            end
    legacy = Object.const_get('ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper').name if owner == 'wurk'
    print JSON.generate([owner, legacy])
  RUBY
  SHIM_SPEC = "Gem::Specification.load('#{File.expand_path('../../ecosystem/sidekiq-shim/sidekiq.gemspec',
                                                           __dir__)}')".freeze
  REAL_SPEC = "Gem::Specification.new('sidekiq', '8.1.8') { |s| s.add_dependency 'rack', '>= 3' }"

  # Keeping the autoload preserves the payload class such an app already has in Redis.
  def test_with_the_shim_the_adapter_autoload_stays_pending
    assert_equal ['autoload pending', nil], load_adapter(SHIM_SPEC, pending: true)
  end

  def test_with_the_shim_and_no_adapter_in_rails_wurk_defines_it
    assert_equal ['wurk', WRAPPER_CLASS], load_adapter(SHIM_SPEC)
  end

  def test_the_real_gem_keeps_its_own_adapter
    assert_equal ['autoload pending', nil], load_adapter(REAL_SPEC, pending: true)
  end

  def test_with_the_real_gem_and_no_adapter_in_rails_wurk_does_not_define_it
    assert_equal ['none', nil], load_adapter(REAL_SPEC)
  end

  # No Rails directory and no engine, so nothing but the CLI is left to define them.
  def test_a_worker_booted_from_one_file_knows_both_payload_classes
    script = <<~RUBY
      require 'wurk'
      require 'wurk/cli'
      cli = Wurk::CLI.instance
      cli.parse(['-r', ARGV.first])
      cli.send(:boot_application)
      names = %w[Sidekiq::ActiveJob::Wrapper ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper]
      print names.map { |name| Object.const_get(name).name }.inspect
    RUBY
    app = Tempfile.create(['app', '.rb'])
    app.write("require 'active_job'")
    app.close

    assert_equal [WRAPPER_CLASS, WRAPPER_CLASS], run_ruby(script, app.path)
  ensure
    File.delete(app.path)
  end

  # Rails 8.2 passes the job being checkpointed; 8.1 passes nothing.
  def test_stopping_takes_the_job_or_nothing
    refute_predicate @adapter, :stopping?
    refute @adapter.stopping?(make_job)
  end

  # --- enqueue: identical canonical wire shape as the :wurk path ----------

  # One test, one canonical shape — splitting the field assertions would
  # obscure the contract ("the LPUSH'd JSON has exactly these fields").
  def test_enqueue_lpushes_canonical_wrapper_payload
    job = @job_class.new(1, 'two')
    job.queue_name = @queue
    @adapter.enqueue(job)
    payload = first_queued

    assert_equal WRAPPER_CLASS, payload['class']
    assert_equal @job_class.name, payload['wrapped']
    assert_equal @queue, payload['queue']
    assert_match JID_PATTERN, payload['jid']
  end

  def test_enqueue_wraps_args_as_single_aj_data_hash
    job = @job_class.new('x')
    job.queue_name = @queue
    @adapter.enqueue(job)

    assert_equal 1, first_queued['args'].size
    aj_data = first_queued['args'].first

    assert_equal @job_class.name, aj_data['job_class']
    assert_equal ['x'], aj_data['arguments']
  end

  def test_enqueue_sets_provider_job_id_to_pushed_jid
    job = make_job
    @adapter.enqueue(job)

    assert_match JID_PATTERN, job.provider_job_id
    assert_equal first_queued['jid'], job.provider_job_id
  end

  # --- enqueue_at: scheduled ---------------------------------------------

  def test_enqueue_at_zadds_to_schedule_with_score
    at = future_seconds(600)
    @adapter.enqueue_at(make_job, at)
    pair = mine_in_schedule.first

    refute_nil pair, 'expected scheduled job in `schedule` zset'
    payload, score = pair

    assert_equal WRAPPER_CLASS, payload['class']
    assert_in_delta at, score.to_f, 0.01
  end

  # --- enqueue_all: immediate + scheduled split --------------------------

  def test_enqueue_all_returns_pushed_count
    assert_equal 2, @adapter.enqueue_all([make_job, make_job])
  end

  def test_enqueue_all_splits_immediate_and_scheduled
    immediate = make_job
    scheduled = make_job.tap { |j| j.scheduled_at = future_time(500) }
    @adapter.enqueue_all([immediate, scheduled])

    assert_equal 1, queued_payloads.size
    assert_equal 1, mine_in_schedule.size
  end

  # --- helpers -----------------------------------------------------------

  private

  def load_adapter(spec, pending: false)
    env = { 'SPEC' => spec, 'SIDEKIQ_ADAPTER_AUTOLOAD_FALLBACK' => nil }
    return run_ruby(ADAPTER_PROBE, env:) unless pending

    Tempfile.create(['sidekiq_adapter', '.rb']) do |file|
      file.write("raise 'SidekiqAdapter autoload must stay pending'\n")
      file.flush
      run_ruby(ADAPTER_PROBE, env: env.merge('SIDEKIQ_ADAPTER_AUTOLOAD_FALLBACK' => file.path))
    end
  end

  def run_ruby(script, *, env: {})
    env = { 'COVERAGE' => nil, 'REDIS_URL' => Wurk::Test.redis_url }.merge(env)
    lib = File.expand_path('../../lib', __dir__)
    out, err, status = Open3.capture3(env, RbConfig.ruby, '-I', lib, '-e', script, *)

    assert_predicate status, :success?, err
    JSON.parse(out)
  end

  def build_job_class(queue)
    klass = Class.new(::ActiveJob::Base) do
      def perform(*); end
    end
    klass.queue_as(queue)
    # Anonymous AJ classes are unusable for serialization. Assign a unique name.
    name = "SidekiqAdapterTestJob_#{Process.pid}_#{object_id}_#{rand(1 << 32)}"
    Object.const_set(name, klass)
    @aj_const_name = name
    klass
  end

  def make_job(args = [])
    job = @job_class.new(*args)
    job.queue_name = @queue
    job
  end

  def first_queued
    queued_payloads.first
  end

  def queued_payloads
    @pool.with { |c| c.call('LRANGE', "queue:#{@queue}", 0, -1) }.map { |s| JSON.parse(s) }
  end

  def mine_in_schedule
    @pool.with { |c| c.call('ZRANGE', 'schedule', 0, -1, 'WITHSCORES') }.filter_map do |member, score|
      payload = JSON.parse(member)
      [payload, score] if payload['class'] == WRAPPER_CLASS && payload['queue'] == @queue
    rescue JSON::ParserError
      next
    end
  end

  def cleanup_schedule(conn)
    Object.send(:remove_const, @aj_const_name) if @aj_const_name && Object.const_defined?(@aj_const_name)
    conn.call('ZRANGE', 'schedule', 0, -1).each do |member|
      payload = JSON.parse(member)
      conn.call('ZREM', 'schedule', member) if payload['queue'] == @queue
    rescue JSON::ParserError
      next
    end
  end

  def future_seconds(delta)
    Process.clock_gettime(Process::CLOCK_REALTIME) + delta
  end

  def future_time(delta)
    Time.at(future_seconds(delta))
  end
end
