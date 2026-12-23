# frozen_string_literal: true

require_relative '../test_helper'

# QueueConsumers::Subscriptions keeps each process's queue list between reads and
# asks Redis only for the ones that changed. What it keeps must never outlive the
# process it describes: every case here reads once, changes the fleet, and reads
# again through the same instance.
class QueueSubscriptionsTest < Wurk::Test::UnitCase
  ID = 'host-a:7:0123456789ab'

  def setup
    super
    @now = 0
    @subscriptions = Wurk::QueueConsumers::Subscriptions.new(clock: -> { @now })
  end

  def test_an_unchanged_process_is_answered_without_its_info
    beat(ID, %w[default mail])

    assert_equal [%w[default mail]], read(ID)
    replies = []

    assert_equal [%w[default mail]], read(ID, replies)
    assert_equal [info(ID).bytesize], replies, 'the info was sent again'
  end

  # A swarm child can be given the pid of an earlier one, and shares its nonce.
  def test_a_restart_under_a_reused_identity_is_seen_at_once
    beat(ID, %w[alpha])
    read(ID)
    beat(ID, %w[alpha mail])

    assert_equal [%w[alpha mail]], read(ID)
  end

  # The one change the length does not show. The process is live throughout.
  def test_a_reused_identity_with_an_info_of_the_same_length_is_seen_after_the_refresh
    beat(ID, %w[alpha])
    read(ID)
    length = info(ID).bytesize
    beat(ID, %w[bravo])

    assert_equal length, info(ID).bytesize
    @now = Wurk::QueueConsumers::Subscriptions::REFRESH - 1

    assert_equal [%w[alpha]], read(ID)
    @now += 1

    assert_equal [%w[bravo]], read(ID)
  end

  # The length is of bytes, not characters.
  def test_a_name_outside_ascii_is_not_read_again
    beat(ID, %w[größe])
    read(ID)
    replies = []

    assert_equal [%w[größe]], read(ID, replies)
    assert_kind_of Integer, replies.first
  end

  def test_a_process_that_vanishes_is_gone_and_is_read_afresh_when_it_returns
    beat(ID, %w[alpha])
    read(ID)
    redis('DEL', ID)

    assert_equal [nil], read(ID)
    assert_empty kept
    beat(ID, %w[bravo])

    assert_equal [%w[bravo]], read(ID)
  end

  # Gone and back between two reads, so no read ever saw it missing.
  def test_a_process_that_returns_unseen_is_still_read_afresh
    beat(ID, %w[alpha])
    read(ID)
    redis('DEL', ID)
    beat(ID, %w[alpha extra])

    assert_equal [%w[alpha extra]], read(ID)
  end

  def test_a_new_process_is_seen_on_the_next_read
    beat(ID, %w[default])
    read(ID)
    beat('host-b:9:ffffffffffff', %w[mail])

    assert_equal [%w[default], %w[mail]], read(ID, 'host-b:9:ffffffffffff')
  end

  # Known, changed, gone and new processes in one read: each answer stays with its own.
  def test_a_mixed_fleet_keeps_its_order
    ids = Array.new(20) { |i| "host-#{i}:1:n" }
    ids.first(15).each_with_index { |id, i| beat(id, ["q#{i}"]) }
    read(*ids)
    redis('DEL', ids[3])
    beat(ids[7], %w[changed list])
    ids.last(5).each { |id| beat(id, %w[new]) }
    expected = ids.each_index.map { |i| i < 15 ? ["q#{i}"] : %w[new] }
    expected[3] = nil
    expected[7] = %w[changed list]

    assert_equal expected, read(*ids)
    assert_equal expected, read(*ids)
  end

  def test_only_the_processes_of_the_latest_read_are_kept
    beat(ID, %w[default])
    beat('host-b:9:ffffffffffff', %w[mail])
    read(ID, 'host-b:9:ffffffffffff')
    read(ID)

    assert_equal [ID], kept.keys
  end

  def test_an_unreadable_info_is_a_live_process_without_queues
    redis('HSET', ID, 'info', '{nope')

    assert_equal [[]], read(ID)
    assert_equal [[]], read(ID)
  end

  # The three readers that share the process-wide instance, across a restart.
  def test_every_reader_follows_a_restart
    redis('SADD', Wurk::Keys::QUEUES_SET, 'alpha', 'bravo')
    redis('SADD', Wurk::Keys::PROCESSES, ID)
    beat(ID, %w[alpha])

    assert_equal [{ 'alpha' => 1 }] * 3, consumers
    beat(ID, %w[bravo alpha])

    assert_equal [{ 'alpha' => 1, 'bravo' => 1 }] * 3, consumers
    redis('DEL', ID)

    assert_equal [{}] * 3, consumers
  end

  # The landing page asks for the stats without the consumers, every few seconds.
  def test_a_read_of_no_process_forgets_nothing
    beat(ID, %w[default])
    read(ID)

    assert_empty read
    assert_equal [ID], kept.keys
  end

  # What a caller's own commands answered, apart from the lists.
  def test_the_callers_commands_ride_the_same_round_trip
    beat(ID, %w[default])
    redis('SET', 'mine', 'yes')

    Wurk.redis do |conn|
      before = conn.round_trips
      answer = @subscriptions.read(conn, [ID]) { |pipe| pipe.call('GET', 'mine') }

      assert_equal [['yes'], [%w[default]]], answer
      assert_equal 1, conn.round_trips - before
    end
  end

  private

  def consumers
    scrape = Wurk::Metrics::Prometheus.new(Wurk.configuration, ttl: 0).snapshot
    raise 'the scrape could not read Redis' unless scrape.ok

    [Wurk.redis { |c| Wurk::QueueConsumers.counts(c) },
     Wurk::Stats::Snapshot.new(consumers: true).consumers,
     scrape.queues.to_h { |row| [row.name, row.consumers] }.reject { |_, count| count.zero? }]
  end

  # Keeps the raw replies of every pipeline sent through it.
  RepliesTap = Struct.new(:conn, :sink) do
    def pipelined(&) = conn.pipelined(&).tap { |replies| sink.concat(replies.map(&:dup)) }
  end

  # Reads `ids`; an Array as the last argument collects the raw script replies.
  def read(*ids)
    sink = ids.last.is_a?(Array) ? ids.pop : nil
    Wurk.redis do |conn|
      tap = sink ? RepliesTap.new(conn, sink) : conn
      @subscriptions.read(tap, ids).last
    end
  end

  def kept = @subscriptions.instance_variable_get(:@known)

  def info(identity) = redis('HGET', identity, 'info')

  def beat(identity, queues)
    json = Wurk.dump_json('hostname' => identity.split(':').first, 'queues' => queues, 'identity' => identity)
    redis('HSET', identity, 'info', json, 'busy', '0', 'beat', Time.now.to_f.to_s)
  end

  def redis(*) = Wurk.redis { |c| c.call(*) }
end
