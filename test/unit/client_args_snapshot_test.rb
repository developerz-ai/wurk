# frozen_string_literal: true

require_relative '../test_helper'
require 'json'

# A push captures its arguments when it is called. Two paths hold a payload in
# memory before it reaches Redis, a `Batch#jobs` block and the reliable_push
# outage buffer, and a caller that goes on to reuse the Array, Hash or String it
# passed must not rewrite jobs it has already enqueued.
class ClientArgsSnapshotTest < Wurk::Test::UnitCase
  class SnapshotJob
    include Sidekiq::Job

    def perform(*); end
  end

  # Fronts the real pool; every checkout fails like a dead server while down.
  class OutagePool
    def initialize(pool)
      @pool = pool
      @down = false
    end

    attr_writer :down

    def with(&)
      raise RedisClient::CannotConnectError, 'simulated outage' if @down

      @pool.with(&)
    end
  end

  def setup
    super
    @queue = "snap-#{Process.pid}-#{object_id}"
    @pool = Wurk.configuration.redis_pool
  end

  # --- Batch#jobs -----------------------------------------------------------

  { 'by_default' => nil, 'with_autoflush_true' => true, 'with_autoflush_every_two' => 2 }.each do |name, autoflush|
    define_method("test_a_batch_keeps_the_args_each_push_was_given_#{name}") do
      in_batch(autoflush) { push_reused_chunk }

      assert_equal [[[1, 2]], [[3, 4]], [[5, 6]]], drain_queue
    end
  end

  # The usual arguments, a flat list of ids and names, are copied without going
  # through JSON, which cost more than the rest of such a push.
  def test_flat_args_are_copied_without_a_trip_through_json
    name = +'first'
    args = [1, 2.5, nil, true, name, 'frozen']
    parsed = count_parses do
      in_batch(nil) do
        job.perform_async(*args)
        Wurk::Client.push_bulk('class' => SnapshotJob, 'queue' => @queue, 'args' => [args])
        name << '-edited'
        args.clear
      end
    end

    assert_equal [[1, 2.5, nil, true, 'first', 'frozen']] * 2, drain_queue
    assert_equal 0, parsed
  end

  # What JSON would change or refuse still goes that way, so that the push it belongs
  # to raises and not the end of the block.
  def test_args_json_cannot_hold_are_refused_at_their_own_push
    Wurk::Batch.new.jobs do
      assert_raises(JSON::JSONError, EncodingError) { job.perform_async("\xff") }
      job.perform_async('good')
    end

    assert_equal [['good']], drain_queue
  end

  def test_a_batch_keeps_nested_values_the_caller_edits_in_place
    in_batch(nil) do
      options = { 'page' => 1, 'filter' => { 'tags' => ['new'] } }
      name = +'first'
      job.perform_async(name, options)
      options['page'] = 2
      options['filter']['tags'] << 'old'
      name << '-edited'
      job.perform_async(name, options)
    end

    assert_equal [['first', { 'page' => 1, 'filter' => { 'tags' => ['new'] } }],
                  ['first-edited', { 'page' => 2, 'filter' => { 'tags' => %w[new old] } }]], drain_queue
  end

  def test_a_batch_keeps_the_rows_of_a_bulk_push
    in_batch(nil) do
      rows = [[1], [2]]
      job.perform_bulk(rows)
      rows.each(&:clear)
    end

    assert_equal [[1], [2]], drain_queue
  end

  # --- reliable_push outage buffer -------------------------------------------

  def test_the_outage_buffer_keeps_the_args_each_push_was_given
    with_outage do |client, recover|
      chunk = []
      (1..4).each do |i|
        chunk << i
        next unless chunk.size == 2

        client.push(item([chunk]))
        chunk.clear
      end
      recover.call

      assert_equal [[[1, 2]], [[3, 4]]], drain_queue
    end
  end

  def test_the_outage_buffer_keeps_the_rows_of_a_bulk_push
    with_outage do |client, recover|
      rows = [[1, { 'n' => 1 }], [2, { 'n' => 2 }]]
      client.push_bulk(item(rows))
      rows.each { |row| row.last['n'] = 'edited' }
      recover.call

      assert_equal [[1, { 'n' => 1 }], [2, { 'n' => 2 }]], drain_queue
    end
  end

  private

  def count_parses(&)
    parses = 0
    trace = TracePoint.new(:call) { |tp| parses += 1 if tp.method_id == :parse && tp.self.equal?(JSON) }
    trace.enable(target_thread: Thread.current, &)
    parses
  end

  def job = SnapshotJob.set(queue: @queue)
  def item(args) = { 'class' => SnapshotJob, 'args' => args, 'queue' => @queue }

  # One Array, refilled for every job: the usual way to push fixed-size chunks.
  def push_reused_chunk
    chunk = []
    (1..6).each do |i|
      chunk << i
      next unless chunk.size == 2

      job.perform_async(chunk)
      chunk.clear
    end
  end

  def in_batch(autoflush, &)
    batch = Sidekiq::Batch.new
    batch.autoflush = autoflush
    batch.jobs(&)
  end

  # Yields a client whose Redis is down, and a callable that brings Redis back
  # and replays what the outage buffered.
  def with_outage
    Wurk::Client.reliable_push!
    Wurk::Client::Buffered.reset!
    pool = OutagePool.new(@pool)
    pool.down = true
    client = Wurk::Client.new(pool: pool)
    yield client, lambda {
      Wurk::Client.reliable_push_drainer_stop!
      pool.down = false
      Wurk::Client::Buffered.drain!(client, probe: true)
    }
  ensure
    Wurk::Client::Buffered.reset!
  end

  # Oldest first.
  def drain_queue
    key = "queue:#{@queue}"
    rows = @pool.with { |conn| conn.call('LRANGE', key, 0, -1) }
    @pool.with { |conn| conn.call('DEL', key) }
    rows.reverse.map { |row| JSON.parse(row)['args'] }
  end
end
