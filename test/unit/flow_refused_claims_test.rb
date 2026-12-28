# frozen_string_literal: true

require_relative '../test_helper'
require 'wurk/unique_jobs'

# Every node's client middleware runs before the flow is written, so a unique lock or a
# throttle slot is taken for jobs that do not exist yet. When the graph is then refused,
# they go back. Left behind, they drop the next push of the same work as a duplicate
# until the TTL, the corrected flow's own nodes included.
class FlowRefusedClaimsTest < Wurk::Test::UnitCase
  HOUR = 3600

  class UniqueStep
    include Wurk::Job

    sidekiq_options unique_for: HOUR

    def perform(*); end
  end

  class ThrottledStep
    include Wurk::Job

    sidekiq_options collapse: { policy: :throttle, slot: HOUR }

    def perform(*); end
  end

  class LockedStep
    include Wurk::Job

    sidekiq_options lock: :until_executed, lock_ttl: HOUR, on_conflict: :log

    def perform(*); end
  end

  class PlainStep
    include Wurk::Job

    def perform(*); end
  end

  STEPS = [UniqueStep, ThrottledStep, LockedStep].freeze

  def setup
    super
    @queue = "refused-#{Process.pid}-#{object_id}"
    Wurk::Unique.enable!
    Wurk.configuration.client_middleware.add(Wurk::UniqueJobs::Middleware::Client)
  end

  def teardown
    Wurk.configuration.client_middleware.remove(Wurk::UniqueJobs::Middleware::Client)
    Wurk::Unique.disable!
  ensure
    super
  end

  STEPS.each do |step|
    name = step.name.split('::').last

    define_method("test_a_later_node_refused_as_a_duplicate_gives_back_#{name}") do
      push(UniqueStep, 'taken')
      error = assert_raises(Wurk::Flow::InvalidGraph) { flow_of([step, 1], [UniqueStep, 'taken']).run }

      assert_match(/halted/, error.message)
      assert push(step, 1), "#{name}(1) was dropped as a duplicate of a job that was never written"
    end

    define_method("test_a_later_node_with_bad_arguments_gives_back_#{name}") do
      assert_raises(ArgumentError) { flow_of([step, 1], [PlainStep, Object.new]).run }

      assert push(step, 1), "#{name}(1) was dropped as a duplicate of a job that was never written"
    end

    define_method("test_a_write_redis_refused_gives_back_#{name}") do
      flow = flow_of([step, 1])

      refusing_flow_writes { assert_raises(RedisClient::CommandError) { flow.run } }

      assert push(step, 1), "#{name}(1) was dropped as a duplicate of a job that was never written"
    end
  end

  # The script failed past the point where it had queued the root: that job exists.
  def test_an_error_after_the_root_was_queued_keeps_its_lock
    redis('SET', Wurk::Keys::FLOWS_SET, 'not a sorted set')
    assert_raises(RedisClient::CommandError) { flow_of([UniqueStep, 1]).run }

    assert_equal 1, redis('LLEN', "queue:#{@queue}")
    assert_nil push(UniqueStep, 1)
  end

  def test_a_created_flow_keeps_its_locks
    flow_of([UniqueStep, 1]).run

    assert_nil push(UniqueStep, 1)
  end

  private

  def flow_of(*nodes)
    Wurk::Flow.new { |f| nodes.each { |klass, *args| f.job(klass, *args, queue: @queue) } }
  end

  def push(klass, *) = klass.set(queue: @queue).perform_async(*)

  def redis(*command) = Wurk.redis { |conn| conn.call(*command) }

  # What a Redis at maxmemory answers to the script's first write.
  def refusing_flow_writes
    loader = Wurk::Lua::Loader
    real = loader.method(:eval_cached)
    loader.define_singleton_method(:eval_cached) do |conn, name, **options|
      raise RedisClient::OutOfMemoryError, 'OOM command not allowed' if name == :flow_create

      real.call(conn, name, **options)
    end
    yield
  ensure
    loader.define_singleton_method(:eval_cached, real)
  end
end
