# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/reply_dropping_proxy'

# `<digest>:PRIMED` is the hand-off list of the blocking lock path: BLMOVE moves
# a waiter's entry (or an unlock's "1") there from QUEUED, and the lock script
# takes it out. Nothing gave it a TTL, so an entry the lock script never took
# out stayed for good: a run killed or interrupted between the two, or a lock
# script that found the lock taken meanwhile. A production Dragonfly held 130
# `<digest>:RUN:PRIMED` lists that way. Each case runs the steps the Locksmith
# runs, in the order that strands the entry.
class UniqueJobsPrimedTest < Wurk::Test::UnitCase
  def setup
    super
    Wurk::UniqueJobs.reset!
    @digest = "uniquejobs:primed-#{SecureRandom.hex(6)}:RUN"
  end

  def teardown
    Wurk.redis { |c| c.call('DEL', *%w[QUEUED PRIMED LOCKED INFO].map { |s| "#{@digest}:#{s}" }, @digest) }
    Wurk::UniqueJobs.reset!
  ensure
    super
  end

  def smith(jid = SecureRandom.hex(12))
    item = { 'jid' => jid, 'class' => 'X', 'queue' => 'default', 'lock' => 'while_executing',
             'lock_digest' => @digest, 'lock_ttl' => 0, 'lock_timeout' => 1 }
    Wurk::UniqueJobs::Locksmith.new(item)
  end

  def primed = "#{@digest}:PRIMED"
  def ttl(key) = Wurk.redis { |c| c.call('PTTL', key) }
  def entries(key) = Wurk.redis { |c| c.call('LRANGE', key, 0, -1) }

  # The run dies after BLMOVE, before the lock script: its entry is left.
  def test_an_entry_a_run_left_after_the_hand_off_expires
    waiter = smith
    Wurk::UniqueJobs.redis do |conn|
      waiter.send(:run_script, :unique_jobs_queue, conn, waiter.send(:argv))
      waiter.send(:pop_queued, conn, 1)
    end

    assert_equal [waiter.job_id], entries(primed)
    assert_operator ttl(primed), :>, 0, 'a PRIMED list with no TTL outlives the run that made it'
  end

  # The digest still names that jid, so its re-run was taken for one already in the
  # line, waited for an entry nobody would push, and was refused a lock nobody held.
  def test_a_run_cut_off_after_the_hand_off_gets_the_lock_when_it_runs_again
    waiter = smith
    Wurk::UniqueJobs.redis do |conn|
      waiter.send(:run_script, :unique_jobs_queue, conn, waiter.send(:argv))
      waiter.send(:pop_queued, conn, 1)
      conn.call('DEL', primed) # its TTL ran out before the retry
    end

    assert_equal(:ran, smith(waiter.job_id).execute { :ran })
  end

  # redis-client sends the move again when its reply is lost, and that one waits on
  # the list the first has emptied.
  def test_a_move_whose_reply_was_lost_still_takes_the_lock
    proxy = Wurk::Test::ReplyDroppingProxy.new(Wurk::Test.redis_url)
    pool = Wurk::RedisPool.new(size: 1, url: proxy.url, timeout: 2, name: 'lost-reply')
    proxy.drop_reply_to(/BLMOVE/)
    waiter = smith
    acquired = pool.with { |conn| waiter.send(:acquired_blocking?, conn, nil) }

    assert_equal 1, proxy.dropped, 'precondition: the reply was lost'
    assert acquired, 'the job was refused a lock nobody held'
    assert_equal([waiter.job_id], Wurk.redis { |c| c.call('HKEYS', "#{@digest}:LOCKED") })
  ensure
    pool&.disconnect!
    proxy&.stop!
  end

  # The TTL rides the same pipeline as the move, so the server sets it right
  # after serving the move whether or not this process lives to read the reply.
  # A PEXPIRE sent after reading it would leave the window open.
  def test_the_move_and_its_ttl_go_in_one_pipeline
    conn = RecordingConn.new

    smith.send(:pop_queued, conn, 1)

    assert_equal [%w[BLMOVE PEXPIRE]], conn.pipelines, 'both in one pipeline'
    assert_empty conn.direct
  end

  # Another job took the lock between this run's BLMOVE and its lock script, so
  # the script answers "Limited". The wake token it moved must not stay behind.
  def test_a_limited_lock_script_takes_its_hand_off_back_out
    holder = smith
    waiter = smith
    Wurk.redis do |c|
      c.call('HSET', "#{@digest}:LOCKED", holder.job_id, Wurk::UniqueJobs.now_f)
      c.call('LPUSH', primed, '1')
    end

    jid = Wurk::UniqueJobs.redis { |conn| waiter.send(:run_script, :unique_jobs_lock, conn, waiter.send(:argv) + ['']) }

    assert_nil jid
    assert_empty entries(primed)
    assert_equal([holder.job_id], Wurk.redis { |c| c.call('HKEYS', "#{@digest}:LOCKED") })
  end

  # A pop that took another waiter's entry (a lock_limit above 1) does not run
  # the lock script; the entry it moved expires instead of staying for good.
  def test_a_pop_of_another_waiters_entry_expires
    waiter = smith
    other = smith
    Wurk.redis { |c| c.call('LPUSH', "#{@digest}:QUEUED", other.job_id) }

    refute(Wurk::UniqueJobs.redis { |conn| waiter.send(:primed?, conn, 1) })
    assert_operator ttl(primed), :>, 0
  end

  def test_the_whole_blocking_path_leaves_nothing
    waiter = smith
    ran = waiter.execute { :ran }

    assert_equal :ran, ran
    assert_empty entries(primed)
    waiter.unlock

    assert_empty(Wurk.redis { |c| c.call('KEYS', "#{@digest}*") }.reject { |k| k.end_with?(':QUEUED') })
  end

  # Records each pipeline a Locksmith sends as its own group of commands, and
  # every command sent outside one.
  class RecordingConn
    attr_reader :pipelines, :direct

    def initialize
      @pipelines = []
      @direct = []
    end

    def pipelined
      group = []
      @pipelines << group
      yield Pipe.new(group)
      [nil, 0]
    end

    def blocking_call(_timeout, *command) = @direct << command.first
    def call(*command) = @direct << command.first

    Pipe = ::Struct.new(:group) do
      def blocking_call(_timeout, *command) = group << command.first
      def call(*command) = group << command.first
    end
  end
end
