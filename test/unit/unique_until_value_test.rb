# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require 'wurk/unique'

# Enterprise documents two values for `unique_until`, `:success` (the default) and
# `:start`, and says nothing about others. A value that is neither is a typo in the
# job's options: it takes the default and is said once, and never keeps the job from
# running.
class UniqueUntilValueTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker

  def self.ran = @ran ||= []

  [5, false, %w[start], 'finish', { 'start' => true }].each_with_index do |value, index|
    const_set(:"Job#{index}", Class.new do
      include Sidekiq::Job

      sidekiq_options unique_for: 600, unique_until: value, retry: 3

      def perform(*) = UniqueUntilValueTest.ran << [self.class, held_locks]

      def held_locks = Wurk.redis { |conn| conn.call('KEYS', 'unique:*') }.size
    end)

    define_method("test_#{value.inspect}_takes_the_default_and_the_job_runs") do
      job = self.class.const_get(:"Job#{index}")
      reported = reported_errors { run_one(job) }

      assert_empty reported
      assert_equal [[job, 1]], self.class.ran, 'the default holds the lock while the job runs'
      assert_empty redis('KEYS', 'unique:*'), 'and releases it afterwards'
      assert_equal 0, redis('ZCARD', 'retry')
    end
  end

  class Twice
    include Sidekiq::Job

    sidekiq_options unique_for: 600, unique_until: 5

    def perform(*); end
  end

  class Documented
    include Sidekiq::Job

    sidekiq_options unique_for: 600, unique_until: :start

    def perform(*); end
  end

  def setup
    super
    Wurk::Unique.enable!
    self.class.ran.clear
    @queue = "until-#{Process.pid}-#{object_id}"
    start_worker(@queue)
  end

  def teardown
    Wurk::Unique.disable!
  ensure
    super
  end

  def test_an_unknown_value_is_said_once_per_class
    log = captured_log { 3.times { run_one(Twice) } }
    lines = log.lines.grep(/unique_until/)

    assert_equal 1, lines.size, log
    assert_match(/WARN.*#{Twice.name}.*5.*:success/, lines.first)
  end

  def test_a_documented_value_says_nothing
    assert_empty(captured_log { run_one(Documented) }.lines.grep(/unique_until/))
  end

  private

  def run_one(job)
    job.set(queue: @queue).perform_async
    drain
  end
end
