# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'
require 'wurk/unique'

# `invalidate_all` cancels an import; the import is then started again. The jobs of
# the cancelled batch are skipped before the unique middleware sees them, and their
# locks used to stay until the TTL: every push of the second import was dropped as a
# duplicate, and its batch succeeded with nothing done.
class BatchCancelledLockTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class Row
    include Wurk::Job

    class << self
      attr_accessor :runs
    end

    def perform(*) = self.class.runs += 1
  end

  class UniqueRow < Row
    sidekiq_options unique_for: 86_400
  end

  class LockedRow < Row
    sidekiq_options lock: :until_executed
  end

  class ExpiringRow < Row
    sidekiq_options lock: :until_expired, lock_ttl: 600
  end

  def setup
    super
    @queue = "cancelled-#{Process.pid}-#{object_id}"
    [UniqueRow, LockedRow, ExpiringRow].each { |klass| klass.runs = 0 }
    Wurk::Unique.enable!
    Wurk.configuration.client_middleware.add(Wurk::UniqueJobs::Middleware::Client)
    Wurk.configuration.server_middleware.add(Wurk::UniqueJobs::Middleware::Server)
    start_worker(@queue)
  end

  def teardown
    Wurk.configuration.client_middleware.remove(Wurk::UniqueJobs::Middleware::Client)
    Wurk.configuration.server_middleware.remove(Wurk::UniqueJobs::Middleware::Server)
    Wurk::Unique.disable!
  ensure
    super
  end

  [UniqueRow, LockedRow].each do |klass|
    define_method("test_a_cancelled_#{klass.name.split('::').last}_gives_its_lock_back") do
      batch = cancelled_import(klass)

      assert_equal 0, klass.runs
      assert_equal %i[complete success], events_of(batch).sort
      assert klass.set(queue: @queue).perform_async(1), 'the second import was dropped as a duplicate'
      drain

      assert_equal 1, klass.runs
    end
  end

  # The lock a later job took over the same work is not the cancelled job's to drop.
  def test_a_lock_that_is_another_jobs_by_now_is_left
    batch = recorded_batch(@queue) { UniqueRow.set(queue: @queue).perform_async(1) }
    batch.invalidate_all
    key = Wurk::Unique.lock_key_for('class' => UniqueRow.name, 'queue' => @queue, 'args' => [1])
    redis('SET', key, 'another-jid')
    drain

    assert_equal 'another-jid', redis('GET', key)
  end

  # `until_expired` outlives its job by design.
  def test_an_until_expired_lock_is_left
    cancelled_import(ExpiringRow)

    assert_nil ExpiringRow.set(queue: @queue).perform_async(1)
  end

  def test_a_lock_that_cannot_be_named_does_not_fail_the_cancelled_job
    broken = Class.new(UniqueRow) do
      class << self
        attr_accessor :cancelled

        def sidekiq_unique_context(job) = cancelled ? raise('no context') : job['args']
      end
    end
    self.class.const_set(:BrokenRow, broken)
    batch = recorded_batch(@queue) { broken.set(queue: @queue).perform_async(1) }
    batch.invalidate_all
    broken.cancelled = true
    errors = reported_errors { drain }

    assert_equal(['no context'], errors.map { |error, _| error.message })
    assert_equal %i[complete success], events_of(batch).sort
    assert_equal 0, redis('ZCARD', 'retry')
  ensure
    self.class.send(:remove_const, :BrokenRow) if self.class.const_defined?(:BrokenRow, false)
  end

  private

  def cancelled_import(klass)
    batch = recorded_batch(@queue) { klass.set(queue: @queue).perform_async(1) }
    batch.invalidate_all
    drain
    batch
  end
end
