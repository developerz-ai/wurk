# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require 'zlib'

# Job options come out of Redis, so any of them can hold anything JSON can: a slip in
# `sidekiq_options`, a payload another program wrote. The retry layer raising on one
# costs the job every retry it had. A value that makes no sense counts as not given.
#
# Each case is the whole way round: the job fails, waits in `retry`, is promoted, and
# runs again. Booking the retry is not enough, since the promotion checks the payload
# again and a queue nobody polls loses the job just as well.
class JobRetryStrangeOptionsTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker

  class << self
    attr_accessor :runs, :failing
  end

  class FailsOnDemand
    include Wurk::Job

    def perform
      JobRetryStrangeOptionsTest.runs += 1
      raise IOError, 'the job itself' if JobRetryStrangeOptionsTest.failing
    end
  end

  # Option => values that mean nothing for it.
  STRANGE = {
    'backtrace' => [[], [1], {}, { 'a' => 1 }, 10**30],
    'retry' => ['', '5', 'abc', [], {}, 2.5],
    'retry_queue' => ['', true, 2.5, [], ['low'], {}, { 'a' => 1 }],
    'retry_for' => ['', 'soon', 'false', true, [], [60], {}, { 'a' => 1 }, 10**10],
    'dead' => ['', 'false', 0, [], {}]
  }.freeze

  def setup
    super
    @queue = "strange-#{Process.pid}-#{object_id}"
    self.class.runs = 0
    self.class.failing = true
    start_worker(@queue)
  end

  STRANGE.each do |option, values|
    values.each do |value|
      define_method("test_#{option}_#{value.inspect}_still_gets_its_retry") do
        fail_once(option => value)
        waiting = members('retry')

        assert_equal 1, waiting.size, "in dead: #{members('dead').inspect}"
        assert_equal ['IOError', 'the job itself'], waiting.first.values_at('error_class', 'error_message')
        self.class.failing = false
        promote('retry')
        drain

        assert_equal 2, self.class.runs, "in dead: #{members('dead').inspect}"
        assert_empty members('dead')
      end
    end
  end

  # As a class option, the way it was found.
  def test_an_empty_array_as_the_backtrace_option_of_a_class
    FailsOnDemand.set(queue: @queue, backtrace: []).perform_async
    drain

    assert_equal 1, members('retry').size
    refute members('retry').first.key?('error_backtrace'), 'an option that means nothing is not given'
  end

  def test_a_line_count_beyond_the_backtrace_keeps_all_of_it
    fail_once('backtrace' => true)
    whole = backtrace_of(members('retry').first)
    redis('DEL', 'retry')
    fail_once('backtrace' => 10**30)

    assert_equal whole.size, backtrace_of(members('retry').first).size
  end

  # Digits in a String are what Client accepts at push, so they count here as well.
  def test_retry_for_in_digits_is_still_a_limit
    fail_once('retry_for' => '3600')

    assert_equal 3600, members('retry').first['retry_for']
    redis('DEL', 'retry')
    fail_once('retry_for' => '60', 'retry_count' => 0, 'failed_at' => (Time.now.to_i - 120) * 1000)

    assert_empty members('retry')
    assert_equal 1, members('dead').size
  end

  # Without a usable `retry_for`, the number of retries decides, as if none was given.
  def test_a_strange_retry_for_leaves_the_count_in_charge
    fail_once('retry_for' => [], 'retry' => 2, 'retry_count' => 1, 'failed_at' => Time.now.to_i * 1000)

    assert_empty members('retry')
    assert_equal 1, members('dead').size
  end

  # Values that do mean something, however odd, keep the meaning Sidekiq gives them.
  { 'retry' => 0, 'retry_for' => 0 }.each do |option, value|
    define_method("test_#{option}_#{value}_still_means_no_retry") do
      fail_once(option => value, 'failed_at' => (Time.now.to_i - 5) * 1000, 'retry_count' => 0)

      assert_empty members('retry')
      assert_equal 1, members('dead').size
    end
  end

  def test_a_retry_queue_written_as_a_number_is_a_name
    fail_once('retry_queue' => 7)

    assert_equal '7', members('retry').first['queue'].to_s
  end

  private

  # Straight onto the queue: Client refuses some of these at push, and another program
  # writing the payload does not ask it.
  def fail_once(options)
    job = { 'class' => FailsOnDemand.name, 'args' => [], 'queue' => @queue, 'jid' => SecureRandom.hex(12),
            'retry' => true, 'created_at' => Time.now.to_i * 1000 }
    redis('LPUSH', "queue:#{@queue}", JSON.generate(job.merge(options)))
    drain
  end

  def members(set) = redis('ZRANGE', set, 0, -1).map { |member| JSON.parse(member) }
  def backtrace_of(job) = JSON.parse(Zlib::Inflate.inflate(job['error_backtrace'].unpack1('m0')))
end
