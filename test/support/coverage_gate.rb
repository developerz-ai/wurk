# frozen_string_literal: true

require 'json'
require_relative 'coverage_part'
require_relative 'test_shards'

module Wurk
  module Test
    # `rake test:coverage_gate`: the coverage verdict over a suite that ran in parts.
    # It refuses to judge anything less than the whole suite. A part that never arrived,
    # stored no result, or ran the wrong files would otherwise show up as a percentage,
    # and with a margin wide enough, as a green one.
    class CoverageGate
      def initialize(root: SuiteWeights::ROOT, expected: TestShards.all(root))
        @parts = Dir[File.join(root, CoveragePart::PARTS, '*')].select { |path| File.directory?(path) }
        @expected = expected
      end

      def resultsets = @parts.map { |dir| File.join(dir, '.resultset.json') }

      def problems
        return ["no coverage parts under #{CoveragePart::PARTS}/"] if @parts.empty?

        unreadable + incomplete
      end

      def judge!
        abort "coverage gate: #{problems.join("\ncoverage gate: ")}" if problems.any?

        require_relative 'coverage_profile'
        SimpleCov.collate(resultsets) { CoverageProfile.apply(self) }
      end

      private

      def unreadable
        resultsets.filter_map do |path|
          "#{part(path)} stored no result" if !File.file?(path) || JSON.parse(File.read(path)).empty?
        rescue JSON::ParserError
          "#{part(path)} stored an unreadable result"
        end
      end

      def incomplete
        ran = @parts.flat_map { |dir| files_of(dir) }.tally
        missing = @expected - ran.keys
        twice = ran.select { |_, times| times > 1 }.keys
        [("no part ran #{missing.join(', ')}" if missing.any?),
         ("more than one part ran #{twice.join(', ')}" if twice.any?)].compact
      end

      def files_of(dir)
        list = File.join(dir, CoveragePart::FILES)
        File.file?(list) ? File.readlines(list, chomp: true).reject(&:empty?) : []
      end

      def part(resultset) = File.basename(File.dirname(resultset))
    end
  end
end

Wurk::Test::CoverageGate.new.judge! if $PROGRAM_NAME == __FILE__
