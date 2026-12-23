# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'open3'

# What the first push of a process costs, and what it must still do.
#
# It usually runs inside a web request, so it may not load the native unique-jobs
# code for an app that has no `lock:`. An app that does use `lock:` must have its
# lock from the very first push, whichever thread makes it.
#
# Every case is a fresh interpreter: this process loaded all of it long ago.
class ClientFirstPushTest < Wurk::Test::UnitCase
  parallelize_me!

  LIB = File.expand_path('../../lib', __dir__)

  SETUP = <<~RUBY.freeze
    require 'json'
    require 'sidekiq'
    Sidekiq.configure_client { |config| config.redis = { url: ENV.fetch('REDIS_URL') } }
    QUEUE = ENV.fetch('PUSH_QUEUE')

    class PlainJob
      include Sidekiq::Job
      sidekiq_options queue: QUEUE
    end

    class LockedJob
      include Sidekiq::Job
      sidekiq_options queue: QUEUE, lock: :until_executed, lock_ttl: 60
    end

    def wurk_files = $LOADED_FEATURES.count { |file| file.start_with?(#{LIB.dump}) }

    def use_locks
      Sidekiq.configure_client do |config|
        config.client_middleware { |chain| chain.add SidekiqUniqueJobs::Middleware::Client }
      end
    end

    def push_from_threads(count)
      gate = Queue.new
      threads = Array.new(count) { Thread.new { gate.pop; LockedJob.perform_async(1) } }
      count.times { gate << true }
      threads.map(&:value)
    end
  RUBY

  def setup
    super
    @queue = "first-push-#{Process.pid}-#{object_id}"
  end

  def teardown
    Wurk.redis do |conn|
      conn.call('DEL', "queue:#{@queue}")
      conn.call('SREM', 'queues', @queue)
    end
    super
  end

  def test_the_first_push_loads_no_wurk_file
    before, after, jid = ruby(<<~RUBY)
      before = wurk_files
      jid = PlainJob.perform_async(1)
      puts JSON.generate([before, wurk_files, jid])
    RUBY

    assert_equal 24, jid.length
    assert_equal before, after
  end

  def test_the_first_bulk_push_loads_no_wurk_file
    before, after, jids = ruby(<<~RUBY)
      before = wurk_files
      jids = PlainJob.perform_bulk([[1], [2]])
      puts JSON.generate([before, wurk_files, jids])
    RUBY

    assert_equal 2, jids.uniq.size
    assert_equal before, after
  end

  def test_the_first_push_takes_its_lock_when_threads_race_for_it
    jids = ruby(<<~RUBY)
      use_locks
      puts JSON.generate(push_from_threads(8))
    RUBY

    assert_equal 1, jids.compact.size, 'one push takes the lock, the other seven are duplicates'
    assert_equal(1, Wurk.redis { |conn| conn.call('LLEN', "queue:#{@queue}") })
  end

  def test_the_first_push_takes_its_lock_after_an_eager_load
    jids = ruby(<<~RUBY)
      Wurk.eager_load!
      use_locks
      puts JSON.generate(push_from_threads(8))
    RUBY

    assert_equal 1, jids.compact.size
  end

  # The client only gives a lock back if it was watching when the lock was taken,
  # which is what must not be skipped on a first push.
  def test_a_first_push_redis_refuses_gives_its_lock_back
    refused, retried = ruby(<<~RUBY)
      use_locks
      Sidekiq.redis { |conn| conn.call('SET', "queue:\#{QUEUE}", 'not a list') }
      refused = begin
        LockedJob.perform_async(1)
      rescue RedisClient::CommandError => e
        e.class.name
      end
      Sidekiq.redis { |conn| conn.call('DEL', "queue:\#{QUEUE}") }
      puts JSON.generate([refused, LockedJob.perform_async(1)])
    RUBY

    assert_equal 'RedisClient::WrongTypeError', refused
    refute_nil retried, 'the lock of the refused push must not drop the retry'
  end

  # Other threads push while one is still loading the lock code and adding it.
  def test_pushes_during_the_first_load_of_the_lock_code_all_land
    jids = ruby(<<~RUBY)
      pushers = Array.new(4) { Thread.new { Array.new(25) { |i| PlainJob.perform_async(i) } } }
      use_locks
      puts JSON.generate(pushers.flat_map(&:value))
    RUBY

    assert_equal 100, jids.compact.uniq.size
  end

  private

  def ruby(code)
    env = { 'REDIS_URL' => Wurk::Test.redis_url, 'PUSH_QUEUE' => @queue }
    command = [RbConfig.ruby, *Wurk::Test::SUBPROCESS_COVERAGE, '-I', LIB, '-e', SETUP + code]
    out, err, status = Open3.capture3(env, *command)

    assert_predicate status, :success?, "subprocess failed:\n#{err}"
    JSON.parse(out)
  end
end
