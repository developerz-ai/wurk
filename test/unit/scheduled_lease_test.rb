# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'

# A sweep leases a member, pushes its job, then takes the member out. In between the
# member can become someone else's: a scheduler that outlives its lease loses it to
# another one, and a job that runs at once can put itself back as the same member. A
# member is this sweep's only while it still has the score of this sweep's lease.
class ScheduledLeaseTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  class << self
    attr_accessor :during_push, :putting_off
  end

  # Runs `during_push` once, in the middle of a promotion; its value is the push's
  # answer, so nil halts it.
  class DuringPush
    include Wurk::Middleware::ClientMiddleware

    def call(_klass, job, _queue, _pool, &push)
      hook = ScheduledLeaseTest.during_push
      return yield if hook.nil? || job['at'] || job['class'] == 'Wurk::Batch::CallbackJob'

      ScheduledLeaseTest.during_push = nil
      hook.call(push)
    end
  end

  # A server middleware that is not ready for the job: later, unchanged.
  class NotYet
    include Wurk::Middleware::ServerMiddleware

    def call(_job_instance, job, _queue)
      return yield unless ScheduledLeaseTest.putting_off

      Wurk::Client.push(job.merge('at' => Time.now.to_f + 600))
      raise Wurk::JobRetry::Skip
    end
  end

  class Quiet
    include Wurk::Job

    def perform(*); end
  end

  def setup
    super
    @queue = "lease-#{Process.pid}-#{object_id}"
    self.class.during_push = nil
    self.class.putting_off = false
    Wurk.configuration.client_middleware.add(DuringPush)
    Wurk.configuration.server_middleware.add(NotYet)
    start_worker(@queue)
  end

  def teardown
    Wurk.configuration.client_middleware.remove(DuringPush)
    Wurk.configuration.server_middleware.remove(NotYet)
  ensure
    super
  end

  %w[retry schedule].each do |set|
    # The other scheduler has promoted the job: this one's halted push drops nothing.
    define_method("test_a_scheduler_past_its_lease_leaves_a_job_another_took_from_#{set}_alone") do
      batch = batch_waiting_in(set)
      self.class.during_push = lambda do |_push|
        promote(set)
        nil
      end
      promote(set)

      assert_equal 1, live(batch).size, 'the job is queued and still belongs to its batch'
      assert_equal 1, redis('LLEN', "queue:#{@queue}")
      drain

      assert_equal %i[complete success], events_of(batch).sort
      assert_equal [1, 0, 0], counters(batch)
    end

    define_method("test_a_member_of_#{set}_leased_by_another_scheduler_stays") do
      batch_waiting_in(set)
      self.class.during_push = lambda do |push|
        lease_to_another(set)
        push.call
      end
      promote(set)

      assert_equal 1, redis('ZCARD', set), 'only the scheduler that holds the lease may remove it'
    end
  end

  def test_a_push_that_raises_does_not_bury_a_retry_leased_by_another = assert_not_buried('retry')
  def test_a_push_that_raises_does_not_bury_a_scheduled_job_leased_by_another = assert_not_buried('schedule')

  # Two jobs are due. The first runs while the second is being pushed, and goes back
  # into `schedule` with the payload it came out with: the same member.
  def test_a_job_rescheduled_before_the_sweep_ends_is_not_lost
    2.times { Quiet.set(queue: @queue).perform_in(3600) }
    self.class.putting_off = true
    first = true
    after_first = lambda do |push|
      self.class.during_push = after_first if first
      first ? first = false : drain
      push.call
    end
    self.class.during_push = after_first
    promote('schedule')

    assert_equal 2, redis('ZCARD', 'schedule') + redis('LLEN', "queue:#{@queue}")
  end

  private

  def assert_not_buried(set)
    batch_waiting_in(set)
    self.class.during_push = lambda do |_push|
      lease_to_another(set)
      raise 'middleware'
    end
    reported_errors { promote(set) }

    assert_equal [1, 0], [redis('ZCARD', set), redis('ZCARD', 'dead')]
  end

  def lease_to_another(set) = redis('ZADD', set, 'XX', (Time.now.to_f + 90).to_s, member_of(set))
  def member_of(set) = redis('ZRANGE', set, 0, 0).first

  # One job in `set`, in a batch.
  def batch_waiting_in(set)
    recorded_batch(@queue) { Quiet.set(queue: @queue).perform_in(3600) }.tap do
      next if set == 'schedule'

      member = member_of('schedule')
      redis('ZREM', 'schedule', member)
      redis('ZADD', set, '1', member)
    end
  end
end
