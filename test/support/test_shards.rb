# frozen_string_literal: true

require_relative 'suite_weights'

module Wurk
  module Test
    # The files `rake test` runs, and the share of them one CI runner takes.
    # `WURK_TEST_SHARD=2/3 rake test` runs the second of three shares. The split depends
    # only on the file list, so runners that never talk to each other agree on it, and
    # together they run every file exactly once (test/unit/test_shards_test.rb).
    module TestShards
      ENV_KEY = 'WURK_TEST_SHARD'
      GLOBS = %w[test/unit/**/*_test.rb test/integration/**/*_test.rb test/engine/**/*_test.rb].freeze

      def self.all(root = SuiteWeights::ROOT) = Dir.glob(GLOBS, base: root).sort

      def self.pick(files, spec = ENV.fetch(ENV_KEY, nil))
        return files if spec.to_s.empty?

        index, total = parse(spec)
        split(files, total).fetch(index - 1)
      end

      def self.split(files, total)
        shares = Array.new(total) { [] }
        loads = Array.new(total, 0)
        files.sort_by { |file| [-SuiteWeights.of(file), file] }.each do |file|
          lightest = loads.index(loads.min)
          shares[lightest] << file
          loads[lightest] += SuiteWeights.of(file)
        end
        shares.map(&:sort)
      end

      # A shard that ran nothing, or the wrong share, would look like a green one.
      def self.parse(spec)
        index, total = spec[%r{\A(\d+/\d+)\z}, 1].to_s.split('/').map(&:to_i)
        return [index, total] if index&.between?(1, total)

        raise ArgumentError, "#{ENV_KEY}=#{spec.inspect}: want <shard>/<total>, such as 2/3"
      end
    end
  end
end
