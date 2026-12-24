# frozen_string_literal: true

require_relative '../test_helper'
require 'stringio'

# A skipped test is green. In CI a reason nobody listed has to be red, or a test that no
# job ever runs looks fine for years (twelve did).
class SuiteReportTest < Wurk::Test::UnitCase
  REPORT = Wurk::Test::SuiteReport

  def setup
    super
    @env = ENV.to_h.slice('CI', 'WURK_TEST_TIMINGS')
    ENV.delete('WURK_TEST_TIMINGS')
    @io = StringIO.new
  end

  def teardown
    %w[CI WURK_TEST_TIMINGS].each { |key| ENV[key] = @env[key] }
  ensure
    super
  end

  def test_an_unlisted_reason_fails_the_run_in_ci_and_names_the_test
    report = report_of('no redis-server here', in_ci: true)

    refute_predicate report, :passed?
    assert_includes @io.string, 'no redis-server here'
    assert_includes @io.string, 'SkippedCase#test_skipped'
    assert_includes @io.string, 'This run is red'
  end

  def test_the_same_reason_is_only_printed_on_a_workstation
    report = report_of('no redis-server here', in_ci: false)

    assert_predicate report, :passed?
    assert_includes @io.string, 'no redis-server here'
    refute_includes @io.string, 'This run is red'
  end

  def test_a_listed_reason_passes_in_ci
    report = report_of('mixed fleet needs the stock Sidekiq bundle', in_ci: true)

    assert_predicate report, :passed?
    refute_includes @io.string, 'SkippedCase#test_skipped'
  end

  def test_a_run_without_skips_says_nothing
    ENV['CI'] = 'true'
    report = REPORT.new(@io)
    report.start
    report.report

    assert_predicate report, :passed?
    refute_includes @io.string, 'Skipped'
  end

  # What test/support/suite_weights.rb is refreshed from.
  def test_a_run_in_ci_prints_the_seconds_of_each_file
    ENV['CI'] = 'true'
    result = Minitest::Result.from(self)
    result.time = 12.5
    report = REPORT.new(@io)
    report.start
    2.times { report.record(result) }
    report.report

    assert_match(%r{^ +25\.0  test/unit/suite_report_test\.rb$}, @io.string)
  end

  # A list entry that matches nothing is a hole waiting for a reason to fall into it.
  def test_every_allowed_reason_is_one_a_test_still_gives
    sources = Dir[File.expand_path('../{unit,integration,engine}/**/*_test.rb', __dir__)] - [__FILE__]
    strings = sources.flat_map { |path| File.read(path).scan(/(["'])(.+?)\1/).map(&:last) }
    stale = REPORT::ALLOWED.keys.reject { |allowed| strings.any? { |string| allowed.match?(string) } }

    assert_empty stale, 'no test skips for these any more: drop them from SuiteReport::ALLOWED'
  end

  private

  def report_of(reason, in_ci:)
    ENV['CI'] = in_ci ? 'true' : nil
    klass = Class.new(Minitest::Test) do
      def self.name = 'SkippedCase'
      define_method(:test_skipped) { skip reason }
    end
    Minitest::Runnable.runnables.delete(klass)
    REPORT.new(@io).tap do |report|
      report.start
      report.record(klass.new(:test_skipped).run)
      report.report
    end
  end
end
