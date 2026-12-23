# frozen_string_literal: true

require 'minitest'
require_relative 'suite_weights'

module Wurk
  module Test
    # What a run says besides pass or fail: why each skipped test skipped, and in CI
    # which files were slow. A skip is green, so a test nothing ever runs looks fine for
    # years; in CI a reason missing from ALLOWED fails the run.
    class SuiteReport < Minitest::StatisticsReporter
      # Reason => where that test does run.
      ALLOWED = {
        /\Amixed fleet needs / => 'the `mixed-fleet` job of test.yml',
        /\Aset WURK_TEST_(TLS_URL|ACL_URL|SENTINEL_HOSTS) / => 'topology.yml',
        /\Aopt-in native Docker lane: WURK_TEST_DRAGONFLY_NATIVE=1/ => 'the `dragonfly-native` job of test.yml',
        /\Aneeds SimpleCov and minitest-parallel_fork \(COVERAGE=1\)/ => 'the coverage shards of test.yml',
        /\ADragonfly keeps serving LMOVE at maxmemory/ => 'every leg on Redis or Valkey',
        /\Aflat ZPOPMIN shape not produced by supported redis-client/ => 'resp2_reply_shapes_test.rb',
        # Bad luck in one run, not a test nothing runs: the next run has the answer.
        /\Acould not read the published Node release index / => 'any run that reaches nodejs.org',
        /\Adear-leader populated by parallel sibling/ => 'any run without that overlap',
        /\Aa sibling suite flushed the server-wide script cache/ => 'any run without that flush',
        /\Aglobal configuration already frozen/ => 'any run in another order'
      }.freeze
      SLOWEST = 15

      class << self
        # File => seconds, gathered from the workers.
        def seconds = @seconds ||= Hash.new(0.0)

        def ci? = !ENV['CI'].to_s.empty?

        def timings? = ci? || !ENV['WURK_TEST_TIMINGS'].to_s.empty?
      end

      def report
        super
        print_skips
        print_slowest if self.class.timings?
      end

      def passed? = !self.class.ci? || unexpected.empty?

      def unexpected = reasons.keys.reject { |reason| ALLOWED.keys.any? { |allowed| allowed.match?(reason) } }

      private

      def reasons
        results.select(&:skipped?).group_by { |result| result.failures.first.message.lines.first.to_s.strip }
      end

      def print_skips
        return if reasons.empty?

        io.puts "\nSkipped, by reason:"
        reasons.sort.each do |reason, results|
          io.puts format('%5d  %s', results.size, reason)
          io.puts "       #{results.map { |result| "#{result.klass}##{result.name}" }.sort.join(', ')}" if loud?(reason)
        end
        return if passed?

        io.puts "\nThis run is red: CI allows only the skip reasons in test/support/suite_report.rb, each with the " \
                'job that does run the test.'
      end

      def loud?(reason) = unexpected.include?(reason)

      def print_slowest
        files = self.class.seconds.select { |file, _| file.end_with?('_test.rb') }
        return if files.empty?

        io.puts "\nSlowest files (seconds; test/support/suite_weights.rb ranks them):"
        files.max_by(SLOWEST) { |_, seconds| seconds }.each do |file, seconds|
          io.puts format('%7.1f  %s', seconds, file)
        end
      end

      # Prepended to Minitest's singleton. minitest-parallel_fork sends each worker's
      # [count, assertions, results] to the parent; the timings ride along as a fourth.
      module Workers
        def parallel_fork_run_test_suite(suite, reporter, options)
          started = Minitest.clock_time
          super
        ensure
          SuiteReport.seconds[SuiteWeights.file_of(suite) || suite.name.to_s] += Minitest.clock_time - started
        end

        def parallel_fork_data_to_marshal = super + [SuiteReport.seconds.to_a]

        def parallel_fork_data_from_marshal(data)
          super.tap { |worker| worker[3].each { |file, seconds| SuiteReport.seconds[file] += seconds } }
        end
      end
    end
  end
end

Minitest.extensions << 'wurk_suite_report'

def Minitest.plugin_wurk_suite_report_init(options)
  reporter << Wurk::Test::SuiteReport.new(options[:io], options)
end
