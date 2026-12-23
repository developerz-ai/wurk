# frozen_string_literal: true

# Starts SimpleCov under COVERAGE=1. It sees only what is loaded after it, so a helper
# that loads the app or lib/ requires this file first.
require_relative 'coverage_part'

if ENV['COVERAGE'] && !defined?(SimpleCov)
  require_relative 'coverage_profile'
  SimpleCov.coverage_dir Wurk::Test::CoveragePart.dir
  SimpleCov.start { Wurk::Test::CoverageProfile.apply(self, gate: Wurk::Test::CoveragePart.name.nil?) }
end
