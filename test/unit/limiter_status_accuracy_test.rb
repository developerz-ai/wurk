# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'

# `size` and `status` answer for the next acquire. What is stored is only as fresh
# as the last acquire: a leaky level that has drained since, slots whose holder was
# killed. Each test compares the reading with what an acquire then does. Reading
# changes nothing: the dashboard renders these on every GET.
class LimiterStatusAccuracyTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker

  # --- leaky -------------------------------------------------------------------

  def test_a_leaky_bucket_drains_while_nobody_uses_it
    limiter = Wurk::Limiter.leaky(limiter_name, 5, :minute, wait_timeout: 0)
    fill(level: 5, seconds_ago: 24)

    assert_in_delta 3.0, limiter.size, 0.2, '5 per minute, 24s ago: 2 have leaked'
    assert_in_delta 3.0, limiter.status[:used], 0.2
    assert limiter.status[:available?]
    assert(limiter.within_limit { true })
  end

  def test_a_leaky_bucket_left_alone_reads_empty
    limiter = Wurk::Limiter.leaky(limiter_name, 5, :minute, wait_timeout: 0)
    fill(level: 5, seconds_ago: 3600)

    assert_in_delta 0.0, limiter.size
    assert_nil limiter.status[:reset_at]
  end

  # A drop needs a whole unit of room, so a bucket is full well before its level
  # reads as its size.
  def test_a_full_leaky_bucket_says_so_and_when_it_has_room
    limiter = Wurk::Limiter.leaky(limiter_name, 5, :minute, wait_timeout: 0)
    5.times { limiter.within_limit {} }
    status = limiter.status

    assert_raises(Wurk::Limiter::OverLimit) { limiter.within_limit {} }
    refute status[:available?]
    refute_nil status[:reset_at]
    assert_in_delta Time.now.to_f + 12, status[:reset_at], 3, 'one unit leaks every 12s'
  end

  def test_reading_a_leaky_bucket_writes_nothing
    limiter = Wurk::Limiter.leaky(limiter_name, 5, :minute)
    fill(level: 5, seconds_ago: 24)
    before = redis('HGETALL', "lmtr-l:#{limiter_name}")
    limiter.size
    limiter.status

    assert_equal before, redis('HGETALL', "lmtr-l:#{limiter_name}")
  end

  # --- concurrent --------------------------------------------------------------

  def test_the_expired_slot_of_a_dead_holder_is_not_in_use
    limiter = Wurk::Limiter.concurrent(limiter_name, 1, wait_timeout: 0)
    hold_slot('killed', expires_in: -2)
    status = limiter.status

    assert_equal 0, limiter.size
    assert_equal 0, status[:used]
    assert status[:available?]
    assert_nil status[:reset_at]
    assert(limiter.within_limit { true })
  end

  def test_live_slots_are_counted_and_the_soonest_of_them_is_the_reset
    limiter = Wurk::Limiter.concurrent(limiter_name, 2, wait_timeout: 0)
    hold_slot('killed', expires_in: -2)
    live = hold_slot('running', expires_in: 30)
    status = limiter.status

    assert_equal 1, status[:used]
    assert status[:available?]
    assert_in_delta live, status[:reset_at], 1
  end

  def test_reading_a_concurrent_limiter_reclaims_nothing
    limiter = Wurk::Limiter.concurrent(limiter_name, 1)
    hold_slot('killed', expires_in: -2)
    limiter.size
    limiter.status

    assert_equal 1, redis('ZCARD', "lmtr-cs:#{limiter_name}")
    assert_equal 0, limiter.status['reclaimed']
  end

  private

  def limiter_name = "status-#{Process.pid}-#{object_id}"

  # Redis's clock, the one the acquire scripts read.
  def redis_now
    seconds, micros = redis('TIME').map(&:to_i)
    seconds + (micros / 1_000_000.0)
  end

  def fill(level:, seconds_ago:)
    redis('HSET', "lmtr-l:#{limiter_name}", 'level', level.to_s, 'last', (redis_now - seconds_ago).to_s)
  end

  def hold_slot(slot, expires_in:)
    (redis_now.to_i + expires_in).tap { |expiry| redis('ZADD', "lmtr-cs:#{limiter_name}", expiry.to_s, slot) }
  end
end
