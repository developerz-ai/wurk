# frozen_string_literal: true

require_relative '../test_helper'
require 'json'

# What push_bulk may repeat per job. Counted, not timed: a loaded machine moves
# a clock, never these numbers.
class ClientBulkCostTest < Wurk::Test::UnitCase
  JID = /\A[0-9a-f]{24}\z/
  CLIENT_BUILTINS = [Wurk::Batch::ClientMiddleware, Wurk::Collapse::ClientMiddleware].freeze

  class BulkJob
    include Sidekiq::Job

    def perform(*); end
  end

  class CountingClient < Wurk::Client
    attr_reader :normalized

    def normalize_item(item)
      @normalized = normalized.to_i + 1
      super
    end
  end

  def setup
    super
    @queue = "cost-#{Process.pid}-#{object_id}"
    @pool = Wurk.configuration.redis_pool
  end

  # A draw is a system call, and one per job was about a tenth of what a bulk
  # push costs. So the count must follow the slices, never the jobs in them.
  def test_random_draws_follow_the_slices_and_not_the_jobs
    small = count_random_draws { bulk(Array.new(10) { |i| [i] }) }
    large = count_random_draws { bulk(Array.new(200) { |i| [i] }) }
    sliced = count_random_draws { bulk(Array.new(200) { |i| [i] }, { 'batch_size' => 100 }) }

    assert_operator small, :>, 0, 'the count sees no draw at all'
    assert_equal small, large
    assert_equal large * 2, sliced
  end

  def test_bulk_jids_stay_distinct_24_digit_lowercase_hex_across_slices
    jids = bulk(Array.new(250) { |i| [i] }, { 'batch_size' => 100 })
    stored = @pool.with { |conn| conn.call('LRANGE', "queue:#{@queue}", 0, -1) }.map { |row| JSON.parse(row)['jid'] }

    assert_equal 250, jids.uniq.size
    assert(jids.all?(JID))
    assert_equal jids, stored.reverse
  end

  # Host suites stub SecureRandom.hex to know their jids, some with the argument
  # Sidekiq calls it with. They get what Sidekiq gives: their value, for every job.
  def test_a_stubbed_random_source_still_names_every_job
    with_hex_stub(->(_size = nil) { 'abc123' }) do
      assert_equal %w[abc123 abc123 abc123], bulk([[1], [2], [3]])
      assert_equal %w[abc123], bulk([[1]])
    end
    # The first goes to the template all jobs are copied from, as in Sidekiq.
    answers = %w[template first second third]

    with_hex_stub(->(size) { size == 12 ? answers.shift : raise(ArgumentError, "asked for #{size} bytes") }) do
      assert_equal %w[first second third], bulk([[1], [2], [3]])
    end
  end

  # Working out which jobs of a refused batch were not written holds the connection.
  # Looking every job up in every refused command costs the square of the batch.
  def test_a_refused_batch_costs_its_size_and_not_the_square_of_it
    @pool.with { |conn| conn.call('SET', "queue:#{@queue}", 'not a list') }
    small, large = [40, 160].map { |size| count_lookups { refused_batch(size) } }

    assert_operator small, :>, 0, 'the count sees no lookup at all'
    assert_operator large, :<=, small * 6, "#{small} lookups for 40 jobs, #{large} for 160"
  end

  # Only `at`, `args` and `jid` differ between the jobs of a scheduled bulk.
  def test_a_scheduled_bulk_normalizes_once_per_slice
    client = CountingClient.new
    bulk(Array.new(20) { |i| [i] }, { 'at' => Time.now.to_f + 600, 'batch_size' => 10 }, client: client)

    assert_equal 2, client.normalized
  end

  # Both stamps count from each job's own `at`, so sharing one template must not
  # hand every job the first one's.
  def test_a_scheduled_bulk_measures_expiry_and_deadline_from_each_jobs_own_time
    first = (Time.now.to_f + 600).floor
    times = [first, first + 1000, first + 2000]
    bulk([[1], [2], [3]], { 'at' => times, 'expires_in' => 10, 'deadline' => 20 })
    rows = @pool.with { |conn| conn.call('ZRANGE', 'schedule', 0, -1) }.map { |row| JSON.parse(row) }

    assert_equal(times.map { |at| at + 10.0 }, rows.map { |row| row['expiry'] })
    assert_equal(times.map { |at| at + 20.0 }, rows.map { |row| row['deadline_at'] })
  end

  # Stateless, so they qualify for the one instance per chain entry the server
  # built-ins already use (Middleware::Chain::Entry).
  def test_the_built_in_client_middleware_run_every_push_on_one_instance
    chain = Wurk::Middleware::Chain.new(Wurk.configuration)
    CLIENT_BUILTINS.each { |klass| chain.add(klass) }
    entries = chain.entries
    before = entries.map(&:instance)
    2.times { chain.invoke('Job', { 'class' => 'Job', 'args' => [] }, @queue, @pool) { :ok } }

    entries.each_with_index do |entry, i|
      assert_same before[i], entry.instance, entry.klass.name
      assert_equal [:@config], entry.instance.instance_variables, entry.klass.name
    end
  end

  private

  def bulk(args, extra = {}, client: Wurk::Client.new)
    client.push_bulk({ 'class' => BulkJob, 'queue' => @queue, 'args' => args }.merge(extra))
  end

  def with_hex_stub(answer)
    SecureRandom.define_singleton_method(:hex, &answer)
    yield
  ensure
    SecureRandom.singleton_class.remove_method(:hex)
  end

  def refused_batch(size)
    assert_raises(RedisClient::CommandError) { Wurk::Batch.new.jobs { bulk(Array.new(size) { |i| [i] }) } }
  end

  def count_lookups(&)
    lookups = 0
    trace = TracePoint.new(:c_call) { |tp| lookups += 1 if tp.method_id == :include? }
    trace.enable(target_thread: Thread.current, &)
    lookups
  end

  # Every SecureRandom generator reads the system through its `gen_random_*`.
  def count_random_draws(&)
    draws = 0
    trace = TracePoint.new(:call) do |tp|
      draws += 1 if tp.self.equal?(SecureRandom) && tp.method_id.start_with?('gen_random')
    end
    trace.enable(target_thread: Thread.current, &)
    draws
  end
end
