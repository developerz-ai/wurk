# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require 'active_job'
require 'wurk/active_job/wrapper'
require 'active_job/queue_adapters/wurk_adapter'

# `retry_queue:` moves a failed job to another queue, and the queue is part of what
# both kinds of unique lock are keyed by. The lock the job took when it was pushed is
# still the one it has to give back: computed from the retried payload the key is
# another one, and the first stayed until its TTL (`unique_for:`) or for good (`lock:`),
# refusing every push of work that was long done.
class UniqueRetryQueueTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker

  RETRY_QUEUE = 'unique-retries'

  class << self
    attr_accessor :failing
  end

  module Failing
    def perform(*)
      raise 'fails' if UniqueRetryQueueTest.failing
    end
  end

  class Native
    include Wurk::Job
    include Failing

    sidekiq_options lock: :until_executed, on_conflict: :log, retry_queue: RETRY_QUEUE
  end

  class Ent
    include Wurk::Job
    include Failing

    sidekiq_options unique_for: 600, retry_queue: RETRY_QUEUE
  end

  class EntDies < Ent
    sidekiq_options unique_for: 600, retry_queue: RETRY_QUEUE, retry: 0
  end

  class EntActiveJob < ActiveJob::Base
    include Failing

    self.queue_adapter = :wurk
    self.logger = nil
    sidekiq_options unique_for: 600, retry_queue: RETRY_QUEUE
  end

  def setup
    super
    self.class.failing = true
    @queue = "origin-#{Process.pid}-#{object_id}"
    Wurk::UniqueJobs.reset!
    Wurk::Unique.enable!
    Wurk.configuration.client_middleware.add(Wurk::UniqueJobs::Middleware::Client)
    Wurk.configuration.server_middleware.add(Wurk::UniqueJobs::Middleware::Server)
    start_worker(@queue, RETRY_QUEUE)
  end

  def teardown
    Wurk::Unique.disable!
    config = Wurk.configuration
    [Wurk::Unique::ClientMiddleware, Wurk::UniqueJobs::Middleware::Client].each { |k| config.client_middleware.remove(k) }
    [Wurk::Unique::ServerMiddleware, Wurk::UniqueJobs::Middleware::Server].each { |k| config.server_middleware.remove(k) }
    config.death_handlers.delete(Wurk::Unique::DEATH_HANDLER)
    Wurk::UniqueJobs.reset!
  ensure
    super
  end

  # The digest is in the payload, so the queue it was pushed to does not matter.
  def test_a_native_lock_is_given_back_after_a_retry_on_another_queue
    push = -> { Native.set(queue: @queue).perform_async(1) }
    fail_then_succeed(push)

    assert push.call, 'the lock outlived the job'
  end

  def test_a_unique_for_lock_is_given_back_after_a_retry_on_another_queue
    on_class_queue(Ent) do
      push = -> { Ent.perform_async(1) }
      fail_then_succeed(push)

      assert push.call, 'the lock outlived the job'
    end
  end

  def test_an_active_jobs_lock_is_given_back_after_a_retry_on_another_queue
    push = -> { EntActiveJob.set(queue: @queue).perform_later(1).provider_job_id }
    fail_then_succeed(push)

    assert push.call, 'the lock outlived the job'
  end

  # The death handler gets the payload with its queue already changed.
  def test_a_unique_for_lock_is_given_back_when_the_job_dies
    on_class_queue(EntDies) do
      assert EntDies.perform_async(1)
      drain

      assert_equal 1, redis('ZCARD', 'dead'), 'precondition: the job is dead'
      assert EntDies.perform_async(1), 'the lock outlived the job'
    end
  end

  private

  def on_class_queue(klass)
    options = klass.get_sidekiq_options
    klass.sidekiq_options(queue: @queue)
    yield
  ensure
    klass.sidekiq_options(queue: options['queue'] || 'default')
  end

  def fail_then_succeed(push)
    assert push.call
    drain

    refute push.call, 'the lock must hold while the job waits to retry'
    promote('retry')

    assert_equal 1, redis('LLEN', "queue:#{RETRY_QUEUE}"), 'precondition: the retry went to its own queue'
    self.class.failing = false
    drain

    assert_equal 0, redis('ZCARD', 'retry')
  end
end
