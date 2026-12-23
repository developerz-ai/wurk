# frozen_string_literal: true

require_relative 'suite_weights'

module Wurk
  module Test
    # A coverage run of part of the suite. WURK_COVERAGE_PART=<name> sends its data to
    # coverage/parts/<name>/ and turns the floors off for it; `rake test:coverage_gate`
    # merges every part and applies them. Next to the resultset a part leaves the list
    # of test files it loaded, which is how the gate knows that nothing is missing.
    module CoveragePart
      ENV_KEY = 'WURK_COVERAGE_PART'
      PARTS = 'coverage/parts'
      FILES = 'files.txt'

      def self.name = ENV.fetch(ENV_KEY, '').then { |part| part.empty? ? nil : part }

      # Where this process's SimpleCov keeps its data, relative to the repo.
      def self.dir = name ? File.join(PARTS, name) : 'coverage'

      def self.record!(dir, loaded: $LOADED_FEATURES)
        prefix = "#{SuiteWeights::ROOT}/"
        files = loaded.filter_map { |path| path.delete_prefix(prefix) if path.start_with?("#{prefix}test/") }
        File.write(File.join(dir, FILES), "#{files.grep(/_test\.rb\z/).sort.join("\n")}\n")
      end
    end
  end
end
