# frozen_string_literal: true

# First: simplecov-cobertura brings upstream's simplecov, which Bundler puts ahead of fast_rspec's.
require 'fast_rspec'
require 'simplecov'
require 'simplecov-cobertura'

module Wurk
  module Test
    # The one SimpleCov setup, for the run that measures and for the merge that judges
    # several runs together (coverage_gate.rb), so both count the same files against the
    # same floors.
    module CoverageProfile
      # Both are blocking. Branch was ratcheted from ~78% to 90% in #67; keep new code at parity.
      FLOOR = { line: 90, branch: 90 }.freeze
      # The gate is on lib/. The suite also loads the demo app, which is not in the gem.
      LEFT_OUT = %w[/test/ /bench/ /demo/].freeze

      # `gate: false` for a part of the suite: its share of lib/ is no verdict on lib/.
      def self.apply(simplecov, gate: true)
        simplecov.enable_coverage :branch
        simplecov.primary_coverage :line
        LEFT_OUT.each { |dir| simplecov.skip dir }
        # Count lib files no test ever requires, so an untested file reads as 0%
        # instead of silently dropping out of the denominator. The pattern keeps
        # whatever was loaded from elsewhere (app/) in the report.
        simplecov.cover 'lib/**/*.rb', //
        simplecov.formatter SimpleCov::Formatter::CoberturaFormatter
        # SimpleCov drops a resultset entry older than merge_timeout (600s by default)
        # when it merges, and the first worker to finish may be older than that by the
        # time the last one does. coverage_merge.rb already tells an entry of this run
        # from a leftover, so the window only has to outlast a whole run.
        simplecov.merge_timeout 24 * 3600
        simplecov.minimum_coverage(FLOOR) if gate
      end
    end
  end
end
