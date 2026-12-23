# frozen_string_literal: true

require_relative '../test_helper'
require 'json'
require 'stringio'
require 'timeout'

# A replay takes its entries out of the reliable_push buffer before it writes
# them. Whatever ends that thread midway (a request timeout, a worker's hard
# shutdown, Thread#kill) must hand back every entry not known to be in Redis:
# the push that buffered them already told its caller they were enqueued.
class ClientBufferedInterruptTest < Wurk::Test::UnitCase
  # Not a StandardError, like Wurk::Shutdown and Rack::Timeout's request
  # exception, so no `rescue => e` on the way up sees it.
  class RequestAborted < Exception; end # rubocop:disable Lint/InheritException

  # Fronts the real pool. Down, it refuses every checkout. Up, it can park one
  # checkout, just before or just after its block ran, until the test lets go.
  class ParkingPool
    def initialize(pool)
      @pool = pool
      @down = true
      @checkouts = 0
      @parked = Thread::Queue.new
      @gate = Thread::Queue.new
    end

    def up! = @down = false

    def park(checkout, stage)
      @park_at = checkout
      @park_stage = stage
    end

    def wait_until_parked = @parked.pop(timeout: 10) || raise('the replay never reached the parked checkout')
    def release! = @gate.close

    def with(&)
      raise RedisClient::CannotConnectError, 'simulated outage' if @down

      @checkouts += 1
      hold(:before)
      result = @pool.with(&)
      hold(:after)
      result
    end

    private

    def hold(stage)
      return unless @checkouts == @park_at && @park_stage == stage

      @parked << true
      @gate.pop
    end
  end

  # Runs `after_take` where a replay's entries are in neither the buffer nor the
  # replay's own hands yet. A no-op for every other test in the process.
  module AfterTake
    class << self
      attr_accessor :hook
    end

    private

    def take_all(target) = super.tap { AfterTake.hook&.call }
  end
  Wurk::Client::Buffered.singleton_class.prepend(AfterTake)

  def setup
    super
    @queue = "intr-#{Process.pid}-#{object_id}"
    @real = Wurk.configuration.redis_pool
    @pool = ParkingPool.new(@real)
    @client = Wurk::Client.new(pool: @pool)
    Wurk::Client.reliable_push!
    buffer.reset!
  end

  def teardown
    AfterTake.hook = nil
    @pool.release!
    Wurk::Client.reliable_push_drainer_stop!
    buffer.reset!
  ensure
    super
  end

  { 'a_request_abort' => RequestAborted, 'a_worker_shutdown' => Wurk::Shutdown }.each do |name, error|
    define_method("test_#{name}_in_the_replaying_thread_keeps_every_entry") do
      buffer_jobs(3)
      bytes = buffer.buffer_bytes
      interrupt_replay { |thread| thread.raise(error) }

      assert_equal [0, 1, 2], buffered
      assert_equal bytes, buffer.buffer_bytes, 'the byte total must follow the entries back'
    end
  end

  def test_killing_the_replaying_thread_keeps_every_entry
    buffer_jobs(3)
    interrupt_replay(&:kill)

    assert_equal [0, 1, 2], buffered
  end

  # What a web request sees: its push drains the backlog first, and the request
  # deadline lands inside that drain.
  def test_a_timeout_around_a_push_keeps_the_backlog
    buffer_jobs(3)
    buffer.circuit.close(@pool)
    @pool.park(1, :before)

    assert_raises(Timeout::Error) { Timeout.timeout(0.2) { @client.push(item('late')) } }
    assert_equal [0, 1, 2], buffered
  end

  # The first slice landed and the second was cut off. The rest comes back in
  # order, and the next replay finishes the job.
  def test_an_interrupt_between_slices_keeps_the_slices_not_yet_sent
    slice = buffer::REPLAY_SLICE
    buffer_jobs((slice * 2) + 50)
    interrupt_replay(2, :before) { |thread| thread.raise(RequestAborted) }

    assert_equal (0...slice).to_a, queued
    assert_equal (slice...((slice * 2) + 50)).to_a, buffered

    buffer.drain!(@client, probe: true)

    assert_equal (0...((slice * 2) + 50)).to_a, queued
  end

  # The slice was written but the thread died before anyone heard so. Sending it
  # again is allowed (at least once); dropping anything is not.
  def test_an_interrupt_after_a_slice_was_written_loses_nothing
    total = buffer::REPLAY_SLICE + 50
    buffer_jobs(total)
    interrupt_replay(1, :after) { |thread| thread.raise(RequestAborted) }
    buffer.drain!(@client, probe: true)

    assert_equal (0...total).to_a, queued.uniq.sort
    assert_equal 0, buffer.buffer_size
  end

  # One entry Redis refuses makes the replay go on one by one. What it had already
  # delivered that way must not go back with the rest of its slice.
  def test_an_interrupt_in_a_one_by_one_replay_sends_no_delivered_job_again
    buffer_jobs(9, refused_first: true)
    capture_log { interrupt_replay(7, :before) { |thread| thread.raise(RequestAborted) } }

    delivered = queued

    assert_operator delivered.size, :>, 1, 'precondition: some were delivered before the interrupt'
    assert_equal (0...9).to_a - delivered, buffered
    buffer.drain!(@client, probe: true)

    assert_equal (0...9).to_a, queued
  end

  # The refused entry is reported to host code, which may push, and so replay, and may
  # be where the thread is ended. The outer replay still knows what it had delivered.
  def test_a_replay_inside_the_error_report_keeps_the_outer_one_right
    buffer_jobs(4, refused_first: true)
    late = @client.send(:normalize_item, item('late'))
    on_error = lambda do |*|
      buffer.enbuffer([late], client: @client)
      buffer.drain!(@client, probe: true)
      raise RequestAborted
    end
    capture_log do
      with_error_handler(on_error) { assert_raises(RequestAborted) { buffer.drain!(@client, probe: true) } }
    end

    assert_equal ['late'], queued
    assert_equal [0, 1, 2, 3], buffered
    buffer.drain!(@client, probe: true)

    assert_equal ['late', 0, 1, 2, 3], queued
  end

  def test_an_error_handler_that_pushes_does_not_disturb_the_replay
    buffer_jobs(4, refused_first: true)
    late = @client.send(:normalize_item, item('late'))
    on_error = lambda do |*|
      buffer.enbuffer([late], client: @client)
      buffer.drain!(@client, probe: true)
    end
    capture_log { with_error_handler(on_error) { buffer.drain!(@client, probe: true) } }

    assert_equal ['late', 0, 1, 2, 3], queued
    assert_equal 0, buffer.buffer_size
  end

  # The narrowest place to be interrupted: taken from the buffer, not yet replayed.
  def test_an_interrupt_right_after_the_entries_were_taken_keeps_them
    buffer_jobs(3)
    taken = Thread::Queue.new
    gate = Thread::Queue.new
    AfterTake.hook = lambda do
      taken << true
      gate.pop
    end
    thread = Thread.new { buffer.drain!(@client, probe: true) }
    thread.report_on_exception = false
    taken.pop(timeout: 10) || raise('the replay never took its entries')
    AfterTake.hook = nil
    thread.raise(RequestAborted)
    gate.close
    assert_raises(RequestAborted) { thread.join(10) }

    assert_equal [0, 1, 2], buffered
  end

  def test_an_exit_flush_delivers_what_an_interrupted_replay_gave_back
    buffer_jobs(3)
    interrupt_replay { |thread| thread.raise(RequestAborted) }

    assert_equal 0, buffer.flush(timeout: 5)
    assert_equal [0, 1, 2], queued
  end

  def test_an_interrupted_replay_is_logged_with_how_many_jobs_it_gave_back
    buffer_jobs(3)
    log = capture_log { interrupt_replay { |thread| thread.raise(RequestAborted) } }

    assert_match(/reliable_push.*interrupted/, log)
    assert_match(/\b3 buffered job/, log)
  end

  private

  def buffer = Wurk::Client::Buffered
  def item(arg) = { 'class' => 'InterruptJob', 'args' => [arg], 'queue' => @queue }

  # The drainer thread the first failure starts would replay behind the test.
  def buffer_jobs(count, refused_first: false)
    @client.push(item('refused').merge('queue' => "#{@queue}-refused")) if refused_first
    count.times { |i| @client.push(item(i)) }
    Wurk::Client.reliable_push_drainer_stop!

    assert_equal count + (refused_first ? 1 : 0), buffer.buffer_size
    @real.with { |conn| conn.call('SET', "queue:#{@queue}-refused", 'not a list') }
    @pool.up!
  end

  def with_error_handler(handler)
    handlers = Wurk.configuration.error_handlers
    previous = handlers.dup
    handlers.replace([handler])
    yield
  ensure
    handlers.replace(previous)
  end

  # Runs a replay on its own thread, waits until it is inside `checkout`, then
  # hands the thread to the block to end it.
  def interrupt_replay(checkout = 1, stage = :before)
    @pool.park(checkout, stage)
    thread = Thread.new { buffer.drain!(@client, probe: true) }
    thread.report_on_exception = false
    @pool.wait_until_parked
    yield thread
    begin
      thread.join(10) || raise('the interrupted replay never ended')
    rescue RequestAborted, Wurk::Shutdown
      nil
    end
  end

  def buffered = buffer.buffer.map { |entry| entry.payload['args'].first }

  # Oldest first.
  def queued
    rows = @real.with { |conn| conn.call('LRANGE', "queue:#{@queue}", 0, -1) }
    rows.reverse.map { |row| JSON.parse(row)['args'].first }
  end

  def capture_log
    io = StringIO.new
    previous = Wurk.configuration.logger
    Wurk.configuration.logger = Logger.new(io)
    yield
    io.string
  ensure
    Wurk.configuration.logger = previous
  end
end
