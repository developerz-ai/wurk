# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/reply_dropping_proxy'
require 'delegate'
require 'wurk/unique_jobs'

# A unique lock or a throttle slot stands for a job that exists. When the push
# that took one is refused outright, no job was written, so the claim has to go:
# left behind, it silently drops the caller's corrected retry until the TTL.
# When the outcome is unknown the claim stays, because the job may be there.
class ClientClaimReleaseTest < Wurk::Test::UnitCase
  # Long enough that no slot boundary or TTL falls inside a test.
  HOUR = 3600

  class ThrottledJob
    include Sidekiq::Job

    sidekiq_options collapse: { policy: :throttle, slot: HOUR }

    # Known by its first argument alone, so a bad second one surfaces only after
    # the claim is taken.
    def self.sidekiq_unique_context(job) = [job['class'], job['queue'], job['args'].first]

    def perform(*); end
  end

  class UniqueJob
    include Sidekiq::Job

    sidekiq_options unique_for: HOUR

    # Known by its first argument alone, so a bad second one surfaces only after
    # the claim is taken.
    def self.sidekiq_unique_context(job) = [job['class'], job['queue'], job['args'].first]

    def perform(*); end
  end

  class LockedJob
    include Sidekiq::Job

    sidekiq_options lock: :until_executed, lock_ttl: HOUR, on_conflict: :log

    def perform(*); end
  end

  class DebouncedJob
    include Sidekiq::Job

    sidekiq_options collapse: { policy: :debounce, wait: HOUR }

    # One pending job per first argument, whatever the second says.
    def self.sidekiq_unique_context(job) = [job['class'], job['queue'], job['args'].first]

    def perform(*); end
  end

  class PlainJob
    include Sidekiq::Job

    def perform(*); end
  end

  # Ends the push from inside the chain at the row whose first argument is `stop`,
  # the ways that pass by a `rescue => e`.
  class StopsAtRow
    class << self
      attr_accessor :how
    end

    def call(_job_class, job, _queue, _pool)
      StopsAtRow.how.call if job['args'].first == 'stop'
      yield
    end
  end

  # Puts the jobs whose first argument says so into a batch.
  class BatchesSome
    def call(_job_class, job, _queue, _pool)
      job['bid'] = 'some-batch' if job['args'].first == 'batched'
      yield
    end
  end

  # Host middleware that sends each job to the queue its first argument names.
  class RouteByFirstArg
    def call(_job_class, job, _queue, _pool)
      job['queue'] = job['args'].first
      yield
    end
  end

  # Host middleware that turns an argument Sidekiq would refuse into one it takes.
  class StringifyArgs
    def call(_job_class, job, _queue, _pool)
      job['args'] = job['args'].map { |arg| arg.is_a?(Symbol) ? arg.to_s : arg }
      yield
    end
  end

  # The real pool, except that a pipeline, which is what a plain push is, meets
  # `fault` when there is one.
  class FaultyQueueWrites
    attr_accessor :fault

    def initialize(real) = @real = real
    def with = @real.with { |conn| yield FaultyConn.new(conn, fault) }
  end

  class FaultyConn < SimpleDelegator
    def initialize(conn, fault)
      super(conn)
      @fault = fault
    end

    def pipelined(...) = @fault ? raise(@fault) : __getobj__.pipelined(...)
  end

  def setup
    super
    @queue = "claim-#{Process.pid}-#{object_id}"
    @pool = Wurk.configuration.redis_pool
  end

  def teardown
    Wurk::Unique.disable!
  ensure
    super
  end

  # --- arguments the client refuses ------------------------------------------

  def test_refused_args_leave_no_throttle_slot
    assert_raises(ArgumentError) { push(ThrottledJob, :weekly) }

    assert_empty keys('throttle:*')
    refute_nil push(ThrottledJob, 'weekly'), 'the corrected push must be admitted'
  end

  def test_refused_args_leave_no_unique_lock
    client = unique_client
    assert_raises(ArgumentError) { push(UniqueJob, :weekly, client: client) }

    assert_empty keys('unique:*')
    refute_nil push(UniqueJob, 'weekly', client: client), 'the corrected push must be admitted'
  end

  # One bad row refuses the whole slice, so the rows before it hold nothing.
  def test_a_bulk_refused_over_one_row_leaves_no_unique_lock
    client = unique_client
    items = { 'class' => UniqueJob, 'queue' => @queue, 'args' => [['a'], ['b'], [:c]] }
    assert_raises(ArgumentError) { client.push_bulk(items) }

    assert_empty keys('unique:*')
    assert_equal 0, queue_length
    assert_equal 3, client.push_bulk(items.merge('args' => [['a'], ['b'], ['c']])).compact.size
  end

  # Sidekiq checks args on what the middleware chain returns, so middleware may
  # turn a bad argument into a good one. A job that claims something is no
  # exception.
  { 'a_plain' => PlainJob, 'a_throttled' => ThrottledJob, 'a_unique' => UniqueJob }.each do |name, job_class|
    define_method("test_middleware_may_still_convert_the_args_of_#{name}_job") do
      Wurk::Unique.enable!(Wurk::Configuration.new)
      converting = chain(Wurk::Collapse::ClientMiddleware, Wurk::Unique::ClientMiddleware, StringifyArgs)

      refute_nil push(job_class, :weekly, client: Wurk::Client.new(chain: converting))
      assert_equal 1, queue_length
    end
  end

  # NaN and Infinity have no JSON form, however deep they sit.
  { 'a_throttle_slot' => ThrottledJob, 'a_unique_lock' => UniqueJob }.each do |claim, job_class|
    define_method("test_a_non_finite_float_leaves_no_trace_of_#{claim}") do
      client = claiming_client
      assert_raises(ArgumentError) { push(job_class, 'report', { 'ratio' => [Float::NAN] }, client: client) }

      assert_empty keys('throttle:*') + keys('unique:*')
      refute_nil push(job_class, 'report', { 'ratio' => [0.5] }, client: client), 'the corrected push must be admitted'
    end
  end

  def test_a_bulk_refused_over_a_non_finite_float_leaves_no_unique_lock
    assert_raises(ArgumentError) do
      claiming_client.push_bulk('class' => UniqueJob, 'queue' => @queue, 'args' => [['a'], ['b', Float::INFINITY]])
    end

    assert_empty keys('unique:*')
    assert_equal 0, queue_length
  end

  # A request timeout and a worker's hard shutdown can land between two rows. No
  # row has been written by then.
  { 'a_shutdown' => -> { raise Wurk::Shutdown }, 'a_timeout' => -> { throw :timed_out } }.each do |name, how|
    define_method("test_#{name}_in_the_middle_of_a_bulk_leaves_no_unique_lock") do
      StopsAtRow.how = how
      Wurk::Unique.enable!(Wurk::Configuration.new)
      client = Wurk::Client.new(chain: chain(Wurk::Unique::ClientMiddleware, StopsAtRow))
      catch(:timed_out) do
        client.push_bulk('class' => UniqueJob, 'queue' => @queue, 'args' => [['a'], ['b'], ['stop'], ['c']])
      rescue Wurk::Shutdown
        nil
      end

      assert_empty keys('unique:*')
      assert_equal 0, queue_length
    end
  end

  # Passes the strict check, which looks at types, and then will not serialize.
  { 'a_throttle_slot' => ThrottledJob, 'a_unique_lock' => UniqueJob }.each do |claim, job_class|
    define_method("test_args_that_do_not_serialize_leave_no_trace_of_#{claim}") do
      assert_raises(JSON::JSONError, EncodingError) { push(job_class, 'report', "\xff", client: claiming_client) }

      assert_empty keys('throttle:*') + keys('unique:*')
    end
  end

  def test_refused_args_do_not_replace_the_pending_debounced_job
    debounce = ->(*args) { Wurk::Client.push('class' => DebouncedJob, 'args' => args, 'queue' => @queue) }
    debounce.call('report', 'good')
    assert_raises(ArgumentError) { debounce.call('report', :bad) }
    assert_raises(JSON::JSONError, EncodingError) { debounce.call('report', "\xff") }

    assert_equal([%w[report good]], pending_args)

    debounce.call('report', 'newer')

    assert_equal([%w[report newer]], pending_args)
  end

  def test_a_batch_block_that_raises_leaves_no_throttle_slot
    assert_raises(IOError) do
      Wurk::Batch.new.jobs do
        push(ThrottledJob, 1)
        raise IOError, 'aborted'
      end
    end

    assert_empty keys('throttle:*')
    assert_equal 0, queue_length
  end

  # --- writes Redis refuses --------------------------------------------------

  def test_a_write_redis_refused_leaves_no_throttle_slot
    refuse_writes_to_the_queue
    assert_raises(RedisClient::WrongTypeError) { push(ThrottledJob, 1) }

    assert_empty keys('throttle:*')
    accept_writes_to_the_queue

    refute_nil push(ThrottledJob, 1), 'the retry must be admitted'
  end

  # Three queues in one push, and the second refuses. The first job is in Redis
  # and keeps its lock; the refused one and the one never sent give theirs back.
  def test_a_push_refused_partway_releases_only_the_jobs_that_were_not_written
    client = Wurk::Client.new(chain: chain(RouteByFirstArg, Wurk::UniqueJobs::Middleware::Client))
    queues = %w[first second third].map { |name| "#{@queue}-#{name}" }
    redis('SET', "queue:#{queues[1]}", 'not a list')
    items = { 'class' => LockedJob, 'args' => queues.map { |queue| [queue] } }

    assert_raises(RedisClient::WrongTypeError) { client.push_bulk(items) }
    redis('DEL', "queue:#{queues[1]}")
    jids = client.push_bulk(items)

    assert_nil jids[0], 'the job that landed still holds its lock'
    refute_nil jids[1]
    refute_nil jids[2]
    assert_equal([1, 1, 1], queues.map { |queue| redis('LLEN', "queue:#{queue}") })
  end

  # The queue's name could not be registered, but the job behind it went in. The
  # caller sees an error either way; the lock belongs to a job that will run.
  def test_an_error_beside_a_write_that_landed_keeps_the_lock
    redis('SET', 'queues', 'not a set')
    assert_raises(RedisClient::WrongTypeError) { push(UniqueJob, 1, client: unique_client) }
    redis('DEL', 'queues')

    assert_equal 1, queue_length
    assert_nil push(UniqueJob, 1, client: unique_client), 'a duplicate of a job that is queued'
  end

  # Each batched job is a script call of its own: one refused says nothing of another.
  def test_a_batch_write_refused_for_one_job_keeps_the_lock_of_the_other
    client = Wurk::Client.new(chain: batch_chain(RouteByFirstArg))
    good, bad = %w[good bad].map { |name| "#{@queue}-#{name}" }
    redis('SET', "queue:#{bad}", 'not a list')
    assert_raises(RedisClient::CommandError) do
      Wurk::Batch.new.jobs { [good, bad].each { |queue| push(UniqueJob, queue, client: client) } }
    end
    redis('DEL', "queue:#{bad}")

    assert_equal 1, redis('LLEN', "queue:#{good}")
    assert_nil push(UniqueJob, good, client: client), 'a duplicate of the job that landed'
    refute_nil push(UniqueJob, bad, client: client)
  end

  # Written in two groups, those without a batch first. When they are refused the
  # others are never sent.
  def test_a_refused_schedule_releases_the_batched_jobs_behind_it
    Wurk::Unique.enable!(Wurk::Configuration.new)
    client = Wurk::Client.new(chain: chain(BatchesSome, Wurk::Unique::ClientMiddleware))
    redis('SET', 'schedule', 'not a sorted set')
    items = { 'class' => UniqueJob, 'queue' => @queue, 'args' => [['plain'], ['batched']], 'at' => Time.now.to_f + 600 }
    assert_raises(RedisClient::WrongTypeError) { client.push_bulk(items) }

    assert_empty keys('unique:*')
  end

  # With `autoflush` a block writes as it goes. A bulk push cut short by a refused
  # write has rows that never got as far as the batch's buffer.
  def test_a_refused_autoflush_releases_the_rows_still_waiting
    client = Wurk::Client.new(chain: batch_chain)
    refuse_writes_to_the_queue
    batch = Wurk::Batch.new
    batch.autoflush = 1
    assert_raises(RedisClient::CommandError) do
      batch.jobs { client.push_bulk('class' => UniqueJob, 'queue' => @queue, 'args' => [[1], [2], [3]]) }
    end

    assert_empty keys('unique:*')
  end

  def test_a_schedule_redis_refused_leaves_no_throttle_slot
    redis('SET', 'schedule', 'not a sorted set')
    items = { 'class' => ThrottledJob, 'args' => [1], 'queue' => @queue, 'at' => Time.now.to_f + 600 }
    assert_raises(RedisClient::WrongTypeError) { Wurk::Client.push(items) }

    assert_empty keys('throttle:*')
  end

  # The sidekiq-unique-jobs `lock:` option, which the client already releases
  # when a connection was refused.
  def test_a_write_redis_refused_leaves_no_native_lock
    client = Wurk::Client.new(chain: chain(Wurk::UniqueJobs::Middleware::Client))
    refuse_writes_to_the_queue
    assert_raises(RedisClient::WrongTypeError) { push(LockedJob, 1, client: client) }
    accept_writes_to_the_queue

    refute_nil push(LockedJob, 1, client: client), 'the retry must be admitted'
    assert_nil push(LockedJob, 1, client: client), 'the job that landed holds the lock'
  end

  def test_a_dropped_push_does_not_free_the_slot_another_job_holds
    held = push(ThrottledJob, 1)

    refute_nil held
    assert_nil push(ThrottledJob, 1)
    assert_equal([held], keys('throttle:*').map { |key| redis('GET', key) })
  end

  # The reply was lost after Redis applied the write: the job is there, so its
  # slot has to go on blocking the caller's retry.
  def test_a_lost_reply_keeps_the_throttle_slot
    proxy = Wurk::Test::ReplyDroppingProxy.new(Wurk::Test.redis_url)
    pool = Wurk::RedisPool.new(size: 1, name: 'claim-proxy', url: proxy.url, reconnect_attempts: 0)
    proxy.drop_reply_to(/LPUSH/)

    Wurk::Client::Buffered.unbuffered do
      assert_raises(RedisClient::ConnectionError) { push(ThrottledJob, 1, client: Wurk::Client.new(pool: pool)) }
    end

    assert_equal 1, proxy.dropped
    assert_equal 1, queue_length
    assert_nil push(ThrottledJob, 1), 'the job landed, so its slot still holds'
    assert_equal 1, queue_length
  ensure
    pool&.disconnect!
    proxy&.stop!
  end

  # An outage put the job in the reliable_push buffer and its replay is refused
  # too. It goes back to the buffer, still accepted, so it still holds its slot.
  def test_a_refused_replay_keeps_the_slot_of_the_buffered_job
    pool = FaultyQueueWrites.new(@pool)
    held = with_reliable_push do |buffer|
      pool.fault = RedisClient::CannotConnectError.new('down')
      jid = push(ThrottledJob, 1, client: Wurk::Client.new(pool: pool))
      pool.fault = RedisClient::CommandError.new('LOADING Redis is loading the dataset in memory')
      assert_raises(RedisClient::CommandError) { buffer.drain_all! }

      assert_equal([jid], keys('throttle:*').map { |key| redis('GET', key) })
      pool.fault = nil
      buffer.drain_all!
      jid
    end

    assert_equal 1, queue_length
    assert_equal([held], keys('throttle:*').map { |key| redis('GET', key) })
  end

  # Dropped to make room while Redis is down. Giving its slot back would mean asking
  # that same Redis, with the caller waiting; the slot runs out by itself.
  def test_a_job_dropped_from_a_full_buffer_leaves_its_slot_to_expire
    pool = FaultyQueueWrites.new(@pool)
    client = Wurk::Client.new(pool: pool)
    with_reliable_push do |buffer|
      buffer.buffer_cap = 1
      pool.fault = RedisClient::CannotConnectError.new('down')
      jids = without_log { [push(ThrottledJob, 1, client: client), push(ThrottledJob, 2, client: client)] }

      assert_equal([jids.last], buffer.buffer.map { |entry| entry.payload['jid'] })
      assert_equal(jids.sort, keys('throttle:*').map { |key| redis('GET', key) }.sort)
    end
  end

  # Refused on its own data, the job is dropped from the buffer for good. Whatever it
  # had claimed goes with it.
  { 'a_throttle_slot' => ThrottledJob, 'a_native_lock' => LockedJob }.each do |claim, job_class|
    define_method("test_a_job_the_replay_drops_gives_back_#{claim}") do
      pool = FaultyQueueWrites.new(@pool)
      middleware = [Wurk::Collapse::ClientMiddleware, Wurk::UniqueJobs::Middleware::Client]
      client = Wurk::Client.new(pool: pool, chain: chain(*middleware))
      with_reliable_push do |buffer|
        pool.fault = RedisClient::CannotConnectError.new('down')
        push(job_class, 1, client: client)
        pool.fault = nil
        refuse_writes_to_the_queue
        without_log { buffer.drain_all! }

        assert_equal 0, buffer.buffer_size, 'precondition: the replay dropped the job'
      end
      accept_writes_to_the_queue

      refute_nil push(job_class, 1, client: client), 'the job is gone, so the next one must be admitted'
    end
  end

  private

  def without_log
    previous = Wurk.configuration.logger
    Wurk.configuration.logger = Logger.new(IO::NULL)
    yield
  ensure
    Wurk.configuration.logger = previous
  end

  def with_reliable_push
    Wurk::Client.reliable_push!
    Wurk::Client::Buffered.reset!
    yield Wurk::Client::Buffered
  ensure
    Wurk::Client.reliable_push_drainer_stop!
    Wurk::Client::Buffered.reset!
  end

  def push(job_class, *args, client: Wurk::Client.new)
    client.push('class' => job_class, 'args' => args, 'queue' => @queue)
  end

  def chain(*middleware)
    Wurk::Middleware::Chain.new(Wurk.configuration).tap { |built| middleware.each { |klass| built.add(klass) } }
  end

  def batch_chain(*middleware)
    Wurk::Unique.enable!(Wurk::Configuration.new)
    chain(Wurk::Batch::ClientMiddleware, *middleware, Wurk::Unique::ClientMiddleware)
  end

  # On a chain of its own: the process-wide one belongs to every other test.
  def unique_client
    Wurk::Unique.enable!(Wurk::Configuration.new)
    Wurk::Client.new(chain: chain(Wurk::Unique::ClientMiddleware))
  end

  # Both policies, in the order the default chain has them.
  def claiming_client
    Wurk::Unique.enable!(Wurk::Configuration.new)
    Wurk::Client.new(chain: chain(Wurk::Collapse::ClientMiddleware, Wurk::Unique::ClientMiddleware))
  end

  def refuse_writes_to_the_queue = redis('SET', "queue:#{@queue}", 'not a list')
  def accept_writes_to_the_queue = redis('DEL', "queue:#{@queue}")
  def queue_length = redis('LLEN', "queue:#{@queue}")
  def pending_args = redis('ZRANGE', 'schedule', 0, -1).map { |row| JSON.parse(row)['args'] }
  def keys(pattern) = redis('KEYS', pattern)
  def redis(*command) = @pool.with { |conn| conn.call(*command) }
end
