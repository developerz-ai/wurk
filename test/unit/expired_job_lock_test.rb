# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require 'wurk/unique'

# A job past its `expires_in` or `deadline` is acked and never runs again, so nothing
# is left to give its lock back: the next push of the same work was dropped as a
# duplicate until the TTL.
class ExpiredJobLockTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker

  class Report
    include Wurk::Job

    class << self
      attr_accessor :runs, :body
    end

    def perform(*)
      self.class.runs += 1
      self.class.body&.call
    end
  end

  class UniqueReport < Report
    sidekiq_options unique_for: 86_400
  end

  class LockedReport < Report
    sidekiq_options lock: :until_executed
  end

  class RuntimeReport < Report
    sidekiq_options lock: :until_and_while_executing
  end

  class ExpiringReport < Report
    sidekiq_options lock: :until_expired, lock_ttl: 600
  end

  CLASSES = [UniqueReport, LockedReport, RuntimeReport, ExpiringReport].freeze

  def setup
    super
    @queue = "expired-#{Process.pid}-#{object_id}"
    CLASSES.each do |klass|
      klass.runs = 0
      klass.body = nil
    end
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

  [UniqueReport, LockedReport, RuntimeReport].each do |klass|
    name = klass.name.split('::').last

    define_method("test_an_expired_#{name}_gives_its_lock_back") do
      push_expired(klass)

      assert_equal 0, klass.runs
      assert_runs_again(klass)
    end

    # Cut off while it ran: finished all the same, with no retry to release the lock.
    define_method("test_a_#{name}_cut_off_at_its_deadline_gives_its_lock_back") do
      klass.body = -> { raise Wurk::Job::DeadlineExceeded }
      klass.set(queue: @queue, deadline: 60).perform_async(1)
      drain
      klass.body = nil

      assert_equal 1, klass.runs
      assert_runs_again(klass)
    end
  end

  def test_an_until_expired_lock_is_left
    push_expired(ExpiringReport)

    assert_nil ExpiringReport.set(queue: @queue).perform_async(1)
  end

  def test_a_lock_that_is_another_jobs_by_now_is_left
    UniqueReport.set(queue: @queue, expires_in: 0.01).perform_async(1)
    key = Wurk::Unique.lock_key_for('class' => UniqueReport.name, 'queue' => @queue, 'args' => [1])
    redis('SET', key, 'another-jid')
    sleep 0.02
    drain

    assert_equal 'another-jid', redis('GET', key)
  end

  private

  def push_expired(klass)
    klass.set(queue: @queue, expires_in: 0.01).perform_async(1)
    sleep 0.02
    drain
  end

  def assert_runs_again(klass)
    before = klass.runs

    assert klass.set(queue: @queue).perform_async(1), 'the next push was dropped as a duplicate'
    drain

    assert_equal before + 1, klass.runs
    assert_empty redis('ZRANGE', 'uniquejobs:digests', 0, -1)
  end
end
