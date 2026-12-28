# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/reply_dropping_proxy'
require 'sidekiq/cron'

class LostReplyOwnershipJob
  include Wurk::Worker

  def perform(*) = nil
end

# A command whose answer says who owns the work: the cron claims, and the ZREM ahead
# of a retry or a kill. When the reply is lost, redis-client's own re-send is told
# "someone else has it", and the work would be done by nobody. Real Redis behind a
# TCP relay that drops the reply.
class LostReplyOwnershipTest < Wurk::Test::UnitCase
  parallelize_me!

  QUEUE = 'queue:default'

  def setup
    super
    @observer = RedisClient.config(url: Wurk::Test.redis_url).new_client
    @proxy = Wurk::Test::ReplyDroppingProxy.new(Wurk::Test.redis_url)
    @config = Wurk::Configuration.new
    @config.logger = ::Logger.new(IO::NULL)
    @config.redis = { url: @proxy.url }
    @outer_capsule = Thread.current[:wurk_capsule]
    Thread.current[:wurk_capsule] = @config.default_capsule
    Wurk::Lua::Loader.script_load_all(@observer)
  end

  def teardown
    Thread.current[:wurk_capsule] = @outer_capsule
    @config.reset_redis_pools!
    @proxy.stop!
    @observer.close
  ensure
    super
  end

  def test_a_periodic_claim_whose_reply_was_lost_still_fires_once
    loop_obj = due_loop
    @proxy.drop_reply_to(/EVALSHA/)

    2.times { periodic_poller.enqueue_if_due(loop_obj) }

    assert_equal [1, 1], [@proxy.dropped, enqueued]
  end

  def test_a_periodic_claim_on_a_dead_connection_fires_once
    connect_directly
    loop_obj = due_loop
    poller = periodic_poller
    marks = @observer.call('HMGET', "loops:#{loop_obj.lid}", 'lf', 'nf')
    kill_connection

    poller.enqueue_if_due(loop_obj, marks)

    assert_equal 1, enqueued
  end

  def test_a_periodic_claim_another_process_won_stays_lost
    loop_obj = due_loop
    marks = @observer.call('HMGET', "loops:#{loop_obj.lid}", 'lf', 'nf')
    @observer.call('HSET', "loops:#{loop_obj.lid}", 'lf', '1', 'nf', (Time.now.to_i + 3600).to_s)
    @proxy.drop_reply_to(/EVALSHA/)

    periodic_poller.enqueue_if_due(loop_obj, marks)

    assert_equal [1, 0], [@proxy.dropped, enqueued]
  end

  def test_a_sidekiq_cron_claim_whose_reply_was_lost_still_fires_once
    create_entry
    @proxy.drop_reply_to(/ZADD/i)

    2.times { cron_poller.enqueue(next_poll) }

    assert_equal [1, 1], [@proxy.dropped, enqueued]
  end

  def test_a_sidekiq_cron_claim_on_a_dead_connection_fires_once
    connect_directly
    job = create_entry
    kill_connection

    assert job.should_enqueue?(next_poll)
    refute job.should_enqueue?(next_poll)
  end

  def test_a_sidekiq_cron_claim_another_poller_won_stays_lost
    job = create_entry
    slot = job.last_time(next_poll)
    @observer.call('ZADD', job.job_enqueued_key, slot.to_f.to_s, slot.iso8601)
    @observer.call('HSET', job.redis_key, 'last_enqueue_time', (slot + 1).strftime('%Y-%m-%d %H:%M:%S %z'))
    @proxy.drop_reply_to(/ZADD/i)

    refute job.should_enqueue?(next_poll)
    assert_equal 1, @proxy.dropped
  end

  %i[retry add_to_queue].each do |action|
    define_method("test_#{action}_pushes_the_job_when_the_reply_to_its_removal_was_lost") do
      fail_jobs(1)
      entry = Wurk::RetrySet.new.first
      @proxy.drop_reply_to(/ZREM/)

      assert entry.public_send(action)
      assert_equal [1, 1, 0], [@proxy.dropped, enqueued, retries]
    end
  end

  def test_kill_keeps_the_job_when_the_reply_to_its_removal_was_lost
    fail_jobs(1)
    entry = Wurk::RetrySet.new.first
    @proxy.drop_reply_to(/ZREM/)

    assert entry.kill
    assert_equal [1, 1, 0], [@proxy.dropped, @observer.call('ZCARD', 'dead'), retries]
  end

  def test_retry_all_pushes_every_job_when_the_reply_to_a_page_was_lost
    fail_jobs(60)
    @proxy.drop_reply_to(/ZREM/)

    assert_equal 60, Wurk::RetrySet.new.retry_all
    assert_equal [1, 60, 0], [@proxy.dropped, enqueued, retries]
  end

  def test_a_removal_on_a_dead_connection_is_made_again
    connect_directly
    fail_jobs(1)
    entry = Wurk::RetrySet.new.first
    kill_connection

    assert entry.retry
    assert_equal [1, 0], [enqueued, retries]
  end

  private

  def due_loop
    loop_obj = Wurk::Cron.persist(Wurk::Cron::Loop.new(schedule: '* * * * *', klass: 'LostReplyOwnershipJob'))
    @observer.call('HSET', "loops:#{loop_obj.lid}", 'nf', (Time.now.to_i / 60 * 60).to_s)
    loop_obj
  end

  def periodic_poller = Wurk::Cron::Poller.new(@config)
  def cron_poller = Wurk::SidekiqCron::Poller.new(@config)

  def create_entry
    Wurk::SidekiqCron::Job.create(name: 'every-minute', cron: '* * * * *', class: 'LostReplyOwnershipJob')
    Wurk::SidekiqCron::Job.all('*').first
  end

  # Saving the entry marked the current minute as fired.
  def next_poll = @next_poll ||= Time.at((Time.now.to_i / 60 * 60) + 65).utc

  def fail_jobs(count)
    count.times do |i|
      job = { 'class' => 'LostReplyOwnershipJob', 'jid' => format('%024d', i), 'args' => [], 'queue' => 'default',
              'retry' => true, 'created_at' => 1 }
      @observer.call('ZADD', 'retry', (100 + i).to_s, Wurk.dump_json(job))
    end
  end

  # The relay would hold a connection open that the server has closed.
  def connect_directly = @config.redis = { url: Wurk::Test.redis_url }

  # What a Redis restart does to a pool: the socket is dead and nothing says so until
  # the next command. By id, since other test workers share the server.
  def kill_connection = @observer.call('CLIENT', 'KILL', 'ID', @config.redis { |conn| conn.call('CLIENT', 'ID') })

  def enqueued = @observer.call('LLEN', QUEUE)
  def retries = @observer.call('ZCARD', 'retry')
end
