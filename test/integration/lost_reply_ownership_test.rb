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

  # Their marks are the same, so only the claim itself can say whose it was.
  def test_a_periodic_claim_lost_to_a_leader_in_the_same_second_stays_lost
    loop_obj = due_loop
    marks = @observer.call('HMGET', "loops:#{loop_obj.lid}", 'lf', 'nf')

    Time.stub(:now, Time.now) do
      periodic_poller.enqueue_if_due(loop_obj, marks)
      @proxy.drop_reply_to(/EVALSHA/)
      periodic_poller.enqueue_if_due(loop_obj, marks)
    end

    assert_equal [1, 1], [@proxy.dropped, enqueued]
  end

  # Twice is better than nowhere.
  def test_a_periodic_claim_nobody_can_answer_for_fires
    loop_obj = due_loop

    without_an_answer_to_the_claim { periodic_poller.enqueue_if_due(loop_obj) }

    assert_equal [7, 1], [@proxy.dropped, enqueued]
  end

  def test_the_receipts_of_claims_expire
    periodic_poller.enqueue_if_due(due_loop)
    create_entry
    cron_poller.enqueue(next_poll)

    ttls = @observer.call('KEYS', '*:claim:*').map { |key| @observer.call('TTL', key) }

    assert_equal 2, ttls.size
    assert_empty ttls.grep_v(1..Wurk::Cron::Claim::RECEIPT_TTL)
  end

  def test_a_sidekiq_cron_claim_whose_reply_was_lost_still_fires_once
    create_entry
    @proxy.drop_reply_to(/EVALSHA/)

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

  # The gem's own ZADD, from a pod that still runs it.
  def test_a_sidekiq_cron_claim_the_gem_won_stays_lost
    job = create_entry
    slot = job.last_time(next_poll)
    @observer.call('ZADD', job.job_enqueued_key, slot.to_f.to_s, slot.iso8601)
    @proxy.drop_reply_to(/EVALSHA/)

    refute job.should_enqueue?(next_poll)
    assert_equal 1, @proxy.dropped
  end

  # The loser asks while the winner is between its claim and its push, when nothing but
  # the claim says that the occurrence is taken.
  def test_a_sidekiq_cron_claim_stays_lost_while_the_winner_is_still_pushing
    winner = create_entry
    loser = Wurk::SidekiqCron::Job.all('*').first
    poll = next_poll
    drop = -> { @proxy.drop_reply_to(/EVALSHA/) }
    winner.define_singleton_method(:enqueue!) do |*args|
      drop.call
      loser.test_and_enqueue_for_time!(poll)
      super(*args)
    end

    winner.test_and_enqueue_for_time!(poll)

    assert_equal [1, 1], [@proxy.dropped, enqueued]
  end

  def test_a_sidekiq_cron_claim_nobody_can_answer_for_fires
    create_entry

    without_an_answer_to_the_claim { cron_poller.enqueue(next_poll) }

    assert_equal [7, 1], [@proxy.dropped, enqueued]
  end

  # What a gem pod reads: the member and the score its own ZADD would have written.
  def test_a_sidekiq_cron_claim_writes_what_the_gem_writes
    job = create_entry
    slot = job.last_time(next_poll)

    assert job.should_enqueue?(next_poll)
    assert_equal slot.to_f, @observer.call('ZSCORE', job.job_enqueued_key, slot.iso8601)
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

  # Gone or still there, nobody can tell. The first removal did take them.
  %i[retry add_to_queue kill].each do |action|
    define_method("test_#{action}_leaves_the_job_in_its_set_when_no_reply_to_its_removal_comes") do
      fail_jobs(1)
      before = retry_set
      entry = Wurk::RetrySet.new.first
      @proxy.drop_reply_to(/ZREM/, times: 2)

      assert_raises(RedisClient::ConnectionError) { entry.public_send(action) }
      assert_equal [2, 0, 0, before], [@proxy.dropped, enqueued, @observer.call('ZCARD', 'dead'), retry_set]
    end
  end

  def test_retry_all_leaves_the_page_in_the_set_when_no_reply_to_its_removal_comes
    fail_jobs(60)
    @proxy.drop_reply_to(/ZREM/, times: 2)

    assert_raises(RedisClient::ConnectionError) { Wurk::RetrySet.new.retry_all }
    assert_equal [2, 0], [@proxy.dropped, enqueued]
    assert_equal (100...160).to_a, retry_set.map(&:last)
  end

  # Where a retry goes when the entry's bytes are not the ones in the set.
  def test_a_removal_by_jid_with_no_reply_leaves_the_stored_job_in_the_set
    fail_jobs(1)
    before = retry_set
    @proxy.drop_reply_to(/ZREM/, times: 2)

    assert_raises(RedisClient::ConnectionError) { Wurk::RetrySet.new.delete_by_jid(100, '0' * 24) }
    assert_equal [2, before], [@proxy.dropped, retry_set]
  end

  # Ctrl-C, or a request's timeout, once Redis has the ZREM and before it answered.
  def test_an_interrupt_while_a_removal_is_unanswered_puts_the_jobs_back
    fail_jobs(3)
    set = Wurk::RetrySet.new
    def set.send_zrem(...) = super && raise(Interrupt)

    assert_raises(Interrupt) { set.retry_all }
    assert_raises(Interrupt) { set.first.retry }
    assert_equal [0, 3], [enqueued, retries]
  end

  def test_an_interrupt_after_part_of_a_page_was_removed_puts_that_part_back
    fail_jobs(3)
    set = Wurk::RetrySet.new
    def set.zrem(name, values) = super.tap { |gone| gone[-1] = false }
    def set.delete_by_jid(*) = raise(Interrupt)

    assert_raises(Interrupt) { set.retry_all }
    assert_operator retries, :>=, 2
    assert_equal 0, enqueued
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

  # The first ask, then three by the pool that redis-client sends twice each.
  def without_an_answer_to_the_claim(&)
    @proxy.drop_reply_to(/EVALSHA/, times: 7)
    Wurk::Test.with_constants(Wurk::RedisPool, CONN_BACKOFF_BASE: 0.0, CONN_BACKOFF_JITTER: 0.0, &)
  end

  def enqueued = @observer.call('LLEN', QUEUE)
  def retries = @observer.call('ZCARD', 'retry')
  def retry_set = @observer.call('ZRANGE', 'retry', 0, -1, 'WITHSCORES')
end
