# frozen_string_literal: true

require_relative 'suite_weights'

module Wurk
  module Test
    # minitest-parallel_fork deals classes round-robin (`j % n == i`) with no work
    # stealing, so a worker that draws the slow classes runs long while the other
    # sits idle. It deals by position, so ordering the list decides the shares: the
    # known-slow classes go to whichever worker has the least so far, the rest are
    # dealt evenly.
    module SuiteBalance
      def self.order(suites, workers)
        shares = Array.new(workers) { [] }
        loads = Array.new(workers, 0)
        weights = weigh(suites)
        slow, rest = suites.partition { |suite| weights.key?(suite) }

        slow.sort_by { |suite| -weights.fetch(suite) }.each do |suite|
          lightest = loads.index(loads.min)
          shares[lightest] << suite
          loads[lightest] += weights.fetch(suite)
        end
        rest.each { |suite| shares.min_by(&:size) << suite }

        Array.new(shares.map(&:size).max) { |row| shares.map { |share| share[row] } }.flatten.compact
      end

      # suite => seconds, for the classes in a file SuiteWeights knows. A file with
      # several classes splits its weight between them.
      def self.weigh(suites)
        by_file = suites.group_by { |suite| SuiteWeights.file_of(suite) }
        by_file.slice(*SuiteWeights::SECONDS.keys).each_with_object({}) do |(file, classes), weights|
          classes.each { |suite| weights[suite] = SuiteWeights.of(file).fdiv(classes.size) }
        end
      end
    end
  end
end
