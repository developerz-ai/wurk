# frozen_string_literal: true

require_relative '../test_helper'

# How long an exhausted limiter keeps its caller, which is a worker thread. Three
# rules: a wait that cannot succeed is not started (spec §1.3, bucket: `OverLimit`
# if `wait_timeout` < remaining), a wait is measured on a clock nobody steps, and
# the callers waiting for a `concurrent` slot do not ask Redis for it in step.
class LimiterWaitTest < Wurk::Test::UnitCase
  # Raised out of a limiter's `sleep` to end a wait the test already knows is wrong.
  class Waited < StandardError; end

  HOUR = 3600

  # --- a wait that cannot succeed -----------------------------------------------

  def test_a_bucket_whose_boundary_is_past_the_deadline_raises_at_once
    away_from_midnight
    limiter = Wurk::Limiter.bucket(limiter_name, 1, :day, wait_timeout: 5)
    limiter.within_limit {}
    refuse_to_wait(limiter)

    assert_raises(Wurk::Limiter::OverLimit) { limiter.within_limit {} }
  end

  # No boundary ever makes room for more than the bucket holds.
  def test_a_charge_larger_than_the_bucket_raises_at_once
    limiter = Wurk::Limiter.bucket(limiter_name, 2, :second, wait_timeout: 5)
    refuse_to_wait(limiter)

    assert_raises(Wurk::Limiter::OverLimit) { limiter.within_limit(used: 3) {} }
  end

  def test_a_bucket_whose_boundary_is_before_the_deadline_still_waits
    limiter = Wurk::Limiter.bucket(limiter_name, 1, :second, wait_timeout: 5)
    ran = 0
    3.times { limiter.within_limit { ran += 1 } }

    assert_equal 3, ran
  end

  # --- a wall clock that steps -----------------------------------------------------

  # NTP moving the clock ahead must not end a wait that has seconds left.
  def test_a_forward_clock_step_does_not_cut_a_wait_short
    gave_up = full_for_a_second.reject do |_type, limiter|
      step_clock(+HOUR) { limiter.within_limit { true } }
    rescue Wurk::Limiter::OverLimit
      false
    end

    assert_empty gave_up.keys
  end

  # Moving it back must not stretch one.
  def test_a_backward_clock_step_does_not_stretch_a_wait
    still_waiting = full_for_a_day.select do |_type, limiter|
      give_up_after(limiter, 2)
      step_clock(-HOUR) { limiter.within_limit {} }
    rescue Wurk::Limiter::OverLimit
      false
    rescue Waited
      true
    end

    assert_empty still_waiting.keys, 'still waiting 2s into a 0.2s wait'
  end

  # --- how often a waiter asks ------------------------------------------------------

  def test_a_long_wait_for_a_slot_asks_less_and_less_often
    pauses = pauses_of_a_full_wait(60)

    assert_operator pauses.size, :<, 60 / 0.05 / 3
    assert_operator pauses.first(5).sum, :<, 0.5, 'a slot that frees early is still found early'
  end

  # What a freed slot can wait before this caller asks again: a tenth or so of the
  # time already waited, never more than a fraction of a second.
  def test_a_freed_slot_is_never_left_waiting_long
    waited = 0.0
    pauses_of_a_full_wait(60).each do |pause|
      assert_operator pause, :<=, [0.075, waited * 0.15].max.clamp(0, 0.375) + 0.001
      waited += pause
    end
  end

  def test_two_waiters_do_not_ask_in_step
    first, second = Array.new(2) { pauses_of_a_full_wait(5) }

    refute_equal first.first(5), second.first(5)
  end

  def test_the_pauses_add_up_to_the_wait_timeout
    assert_in_delta 5, pauses_of_a_full_wait(5).sum, 0.001
  end

  private

  # The pauses one caller makes before it gives up on a slot somebody else keeps.
  # The clock moves only by what it sleeps, so the minute takes no time.
  def pauses_of_a_full_wait(seconds)
    limiter = Wurk::Limiter.concurrent("#{limiter_name}-c", 1, wait_timeout: seconds, lock_timeout: HOUR)
    clock = 0.0
    pauses = []
    limiter.define_singleton_method(:monotime) { clock }
    limiter.define_singleton_method(:sleep) do |pause|
      pauses << pause
      clock += pause
    end

    Wurk::Limiter.concurrent("#{limiter_name}-c", 1, lock_timeout: HOUR).within_limit do
      assert_raises(Wurk::Limiter::OverLimit) { limiter.within_limit {} }
    end
    pauses
  end

  def limiter_name = "wait-#{Process.pid}-#{object_id}"

  def full_for_a_second
    { bucket: Wurk::Limiter.bucket("#{limiter_name}-b", 1, :second, wait_timeout: 5),
      window: Wurk::Limiter.window("#{limiter_name}-w", 1, 1, wait_timeout: 5),
      leaky: Wurk::Limiter.leaky("#{limiter_name}-l", 1, 1, wait_timeout: 5) }.each_value do |limiter|
      limiter.within_limit {}
    end
  end

  def full_for_a_day
    { window: Wurk::Limiter.window("#{limiter_name}-w", 1, :day, wait_timeout: 0.2),
      leaky: Wurk::Limiter.leaky("#{limiter_name}-l", 1, :day, wait_timeout: 0.2) }.each_value do |limiter|
      limiter.within_limit {}
    end
  end

  def refuse_to_wait(limiter)
    limiter.define_singleton_method(:sleep) { |seconds| raise Waited, "parked the caller for #{seconds}s" }
  end

  def give_up_after(limiter, budget)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    limiter.define_singleton_method(:sleep) do |seconds|
      raise Waited if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > budget

      super(seconds)
    end
  end

  # The day bucket rolls over at midnight UTC on Redis's clock.
  def away_from_midnight
    seconds, = Wurk.redis { |conn| conn.call('TIME') }
    left = 86_400 - (seconds.to_i % 86_400)
    sleep left + 1 if left < 30
  end

  # The first reading of Time.now is right, every later one is off by `offset`.
  # Process-wide, which is safe here: a test class has its worker to itself.
  def step_clock(offset)
    singleton = ::Time.singleton_class
    original = ::Time.method(:now)
    readings = 0
    singleton.define_method(:now) do |*args, **options|
      readings += 1
      original.call(*args, **options) + (readings > 1 ? offset : 0)
    end
    yield
  ensure
    singleton.define_method(:now) { |*args, **options| original.call(*args, **options) }
  end
end
