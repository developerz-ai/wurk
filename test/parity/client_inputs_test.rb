# frozen_string_literal: true

require_relative '../test_helper'
require 'json'

# Parity oracle for what the enqueue API accepts and where it sends it: optional
# fields set to nil, the shapes `push_bulk` takes, client middleware arguments
# and answers, and which Redis a push reaches.
#
# Spec: docs/target/sidekiq-free.md §7 (Client, `via`), §7.2 (push_bulk options),
# §9 (JobUtil validate), §10.2 (client middleware contract), §6.3 (Setter), §19.4
# (SortedEntry#retry). Upstream's own docs for push_bulk pass `batch_size:` as a
# Symbol key, and its changelog documents lazy `args` (#5827) and a reentrant
# `via` (#3715).
class ClientInputsParityTest < Wurk::Test::UnitCase
  JID = /\A[0-9a-f]{24}\z/

  class PlainJob
    include Sidekiq::Job

    def perform(*); end
  end

  class NilTagsJob
    include Sidekiq::Job

    sidekiq_options tags: nil

    def perform(*); end
  end

  class NilRetryForJob
    include Sidekiq::Job

    sidekiq_options retry_for: nil

    def perform(*); end
  end

  # Answers false, not nil, for the rows it drops.
  class RefuseEvenArgs
    def call(_job_class, job, _queue, _pool)
      return false if job['args'].first.even?

      yield
    end
  end

  class RecordJobClass
    def initialize(seen) = @seen = seen

    def call(job_class, _job, _queue, _pool)
      @seen << job_class
      yield
    end
  end

  def setup
    super
    @queue = "cin-#{Process.pid}-#{object_id}"
  end

  # --- optional fields set to nil (§9: only a present value is checked) ------

  { 'tags' => NilTagsJob, 'retry_for' => NilRetryForJob }.each do |option, job_class|
    define_method("test_a_nil_#{option}_is_accepted") do
      assert_match JID, PlainJob.set(option => nil, 'queue' => @queue).perform_async(1)
      assert_match JID, Sidekiq::Client.push('class' => 'PlainJob', 'args' => [1], 'queue' => @queue, option => nil)
      assert_equal([nil, nil], queued.map { |job| job[option] })
    end

    define_method("test_a_scheduled_job_whose_class_sets_a_nil_#{option}_is_enqueued_when_due") do
      jid = job_class.set(queue: @queue).perform_in(600, 1)
      make_due('schedule')
      Sidekiq::Scheduled::Enq.new(Sidekiq.default_configuration).enqueue_jobs

      assert_equal([jid], queued.map { |job| job['jid'] })
      assert_equal 0, redis('ZCARD', 'dead'), 'a job that never ran must not be buried'
    end
  end

  # What stock Sidekiq leaves in Redis for a class that sets `tags: nil`.
  def test_a_retry_written_with_null_tags_can_be_retried
    add_retry('0' * 24, 'tags' => nil)
    Sidekiq::RetrySet.new.first.retry

    assert_equal 0, Sidekiq::RetrySet.new.size
    assert_equal(['0' * 24], queued.map { |job| job['jid'] })
  end

  def test_retry_all_takes_a_retry_written_with_null_tags
    add_retry('0' * 24, 'tags' => nil)

    assert_equal 1, Sidekiq::RetrySet.new.retry_all
    assert_equal(['0' * 24], queued.map { |job| job['jid'] })
  end

  # --- push_bulk input shapes (§7.2) -----------------------------------------

  def test_push_bulk_takes_batch_size_as_a_symbol
    assert_equal 3, bulk([[1], [2], [3]], batch_size: 2).size
    assert_equal [[1], [2], [3]], queued_args
    assert(queued.none? { |job| job.key?('batch_size') }, 'a bulk option is not a job field')
  end

  { 'one_at' => -> { { at: Time.now.to_f + 600 } },
    'an_at_per_job' => -> { { at: [Time.now.to_f + 600, Time.now.to_f + 700] } },
    'spread_interval' => -> { { spread_interval: 60 } } }.each do |name, option|
    define_method("test_push_bulk_takes_#{name}_as_a_symbol") do
      assert_equal 2, bulk([[1], [2]], option.call).size
      assert_equal 2, scheduled.size
      assert(scheduled.none? { |job| job.keys.intersect?(%w[at spread_interval]) }, 'a bulk option is not a job field')
      assert_empty queued
    end
  end

  # The three above are read by push_bulk itself. Any other Symbol key would be
  # a job field, and those are Strings (§31.1).
  def test_push_bulk_still_refuses_any_other_symbol_key
    [{ queue: @queue }, { retry: 3 }, { batch_size: 2, tags: ['a'] }].each do |extra|
      assert_raises(ArgumentError, extra.inspect) { bulk([[1]], extra) }
    end
    assert_empty queued
  end

  ['at', 'spread_interval', 'jid', 'batch_size', :at, :spread_interval, :batch_size].each do |option|
    [nil, false].each do |value|
      define_method("test_push_bulk_reads_a_#{value.inspect}_#{option.class}_#{option}_as_absent") do
        jids = bulk([[1], [2]], option => value)

        assert_equal(2, jids.grep(JID).uniq.size)
        assert_equal [[1], [2]], queued_args
        assert_empty scheduled
      end
    end
  end

  def test_a_nil_spread_interval_may_sit_beside_an_at
    bulk([[1]], 'at' => Time.now.to_f + 600, 'spread_interval' => nil)

    assert_equal 1, scheduled.size
  end

  def test_a_nil_at_may_sit_beside_a_spread_interval
    bulk([[1]], 'at' => nil, 'spread_interval' => 60)

    assert_equal 1, scheduled.size
  end

  %i[at spread_interval].each do |option|
    define_method("test_perform_bulk_reads_a_nil_#{option}_as_absent") do
      assert_equal 1, PlainJob.set(queue: @queue).perform_bulk([[1]], option => nil).size
      assert_equal [[1]], queued_args
    end
  end

  def test_push_bulk_takes_lazy_args
    jids = bulk((1..5).lazy.map { |i| [i] }, 'batch_size' => 2)

    assert_instance_of Array, jids
    assert_equal 5, jids.grep(JID).uniq.size
    assert_equal((1..5).map { |i| [i] }, queued_args)
  end

  def test_perform_bulk_takes_lazy_args
    assert_equal 2, PlainJob.set(queue: @queue).perform_bulk((1..2).lazy.map { |i| [i] }).size
    assert_equal [[1], [2]], queued_args
  end

  # The point of a lazy source: rows are read one slice at a time, so a source
  # of millions is never held in memory.
  def test_lazy_args_are_read_one_slice_at_a_time
    written = []
    rows = (1..6).lazy.map do |i|
      written << redis('LLEN', "queue:#{@queue}")
      [i]
    end
    bulk(rows, 'batch_size' => 2)

    assert_equal [0, 0, 2, 2, 4, 4], written
  end

  def test_an_empty_lazy_source_pushes_nothing
    assert_equal [], bulk([].lazy)
    assert_empty queued
  end

  def test_a_lazy_row_that_is_not_an_array_is_refused
    assert_raises(ArgumentError) { bulk([[1], 2].lazy) }
    assert_empty queued
  end

  # --- client middleware (§10.2) ---------------------------------------------

  def test_middleware_answering_false_halts_only_its_own_job
    client = Sidekiq::Client.new(chain: chain(RefuseEvenArgs))
    jids = client.push_bulk('class' => PlainJob, 'queue' => @queue, 'args' => [[1], [2], [3], [4], [5]],
                            'batch_size' => 2)

    assert_equal([true, false, true, false, true], jids.map { |jid| JID.match?(jid.to_s) })
    assert_equal [nil, nil], jids.values_at(1, 3)
    assert_equal [[1], [3], [5]], queued_args
    assert_nil client.push('class' => PlainJob, 'queue' => @queue, 'args' => [2])
  end

  def test_a_collapsed_job_halted_with_false_is_not_enqueued
    client = Sidekiq::Client.new(chain: chain(Wurk::Collapse::ClientMiddleware).tap { |c| c.add(RefuseEvenArgs) })
    item = { 'class' => PlainJob, 'queue' => @queue, 'args' => [2], 'collapse' => { policy: :throttle, slot: 60 } }

    assert_nil client.push(item)
    assert_empty queued
  end

  # The class the job was pushed with, in the form it was pushed in: middleware
  # reads `job_class.get_sidekiq_options` off it.
  def test_middleware_receives_the_job_class_as_it_was_pushed
    seen = []
    client = Sidekiq::Client.new(chain: chain(RecordJobClass, seen))
    [PlainJob, 'PlainJob'].each do |job_class|
      client.push('class' => job_class, 'queue' => @queue, 'args' => [1])
      client.push_bulk('class' => job_class, 'queue' => @queue, 'args' => [[1]])
      client.push_bulk('class' => job_class, 'queue' => @queue, 'args' => [[1]], 'at' => Time.now.to_f + 600)
    end

    assert_equal ([PlainJob] * 3) + (['PlainJob'] * 3), seen
    assert_equal [PlainJob.name, 'PlainJob'], queued.map { |job| job['class'] }.uniq
  end

  # --- which Redis a push reaches (§7) ----------------------------------------

  def test_via_outranks_the_pool_a_job_class_declares
    sharded = job_with_pool(:own)
    push = -> { sharded.perform_async(1) }

    assert_equal(%i[own], pools_used { push.call })
    assert_equal(%i[via], pools_used { Sidekiq::Client.via(pool(:via), &push) })
  end

  def test_via_outranks_the_pool_a_job_class_declares_for_a_bulk
    sharded = job_with_pool(:own)

    assert_equal(%i[via], pools_used { Sidekiq::Client.via(pool(:via)) { sharded.perform_bulk([[1]]) } })
  end

  def test_a_per_call_pool_outranks_via
    sharded = job_with_pool(:own)
    used = pools_used do
      Sidekiq::Client.via(pool(:via)) do
        sharded.set(pool: pool(:call)).perform_async(1)
        sharded.set(pool: pool(:call)).perform_bulk([[1]])
      end
    end

    assert_equal %i[call call], used
  end

  def test_via_nests
    used = pools_used do
      Sidekiq::Client.via(pool(:outer)) do
        Sidekiq::Client.via(pool(:inner)) { PlainJob.set(queue: @queue).perform_async(1) }
        PlainJob.set(queue: @queue).perform_async(2)
      end
    end

    assert_equal %i[inner outer], used
  end

  # --- cancel! (§7) ------------------------------------------------------------

  # The job was cancelled once, so asking again answers when that was.
  def test_cancelling_twice_keeps_the_first_timestamp
    jid = 'c' * 24
    earlier = Time.now.to_i - 100
    redis('HSET', "it-#{jid}", 'cancelled', earlier)

    assert_equal earlier, Sidekiq::Client.new.cancel!(jid)
    assert_equal earlier.to_s, redis('HGET', "it-#{jid}", 'cancelled')
    assert_operator redis('TTL', "it-#{jid}"), :>, 0
  end

  private

  def bulk(args, extra = {})
    Sidekiq::Client.push_bulk({ 'class' => PlainJob, 'queue' => @queue, 'args' => args }.merge(extra))
  end

  def chain(middleware, *) = Sidekiq::Middleware::Chain.new.tap { |built| built.add(middleware, *) }

  # A named route to this worker's real Redis: what goes through it lands, and
  # the name is recorded once per write.
  def pool(name)
    (@pools ||= {})[name] ||= NamedPool.new(name, Wurk.configuration.redis_pool, @used ||= [])
  end

  def pools_used
    (@used ||= []).clear
    yield
    @used.dup
  end

  class NamedPool < SimpleDelegator
    def initialize(name, pool, used)
      super(pool)
      @name = name
      @used = used
    end

    def with(...)
      @used << @name
      __getobj__.with(...)
    end
  end

  def job_with_pool(name)
    declared = pool(name)
    queue = @queue
    job_class = Class.new do
      include Sidekiq::Job

      sidekiq_options pool: declared, queue: queue
      def perform(*); end
    end
    job_class.define_singleton_method(:name) { 'ShardedJob' }
    job_class.define_singleton_method(:to_s) { 'ShardedJob' }
    job_class
  end

  def add_retry(jid, extra)
    job = { 'class' => 'PlainJob', 'args' => [], 'queue' => @queue, 'jid' => jid, 'retry' => true, 'retry_count' => 1,
            'created_at' => (Time.now.to_f * 1000).to_i, 'error_class' => 'IOError', 'error_message' => 'x' }
    redis('ZADD', 'retry', Time.now.to_f + 600, JSON.generate(job.merge(extra)))
  end

  def make_due(set)
    redis('ZRANGE', set, 0, -1).each { |member| redis('ZADD', set, 'XX', 1, member) }
  end

  # Oldest first.
  def queued = redis('LRANGE', "queue:#{@queue}", 0, -1).reverse.map { |row| JSON.parse(row) }
  def queued_args = queued.map { |job| job['args'] }
  def scheduled = redis('ZRANGE', 'schedule', 0, -1).map { |row| JSON.parse(row) }
  def redis(*command) = Wurk.redis { |conn| conn.call(*command) }
end
