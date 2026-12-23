# frozen_string_literal: true

require 'pathname'
require_relative 'suite_weights'

module Wurk
  module Test
    # The files `rake test` runs, and the share of them one CI runner takes.
    # `WURK_TEST_SHARD=2/3 rake test` runs the second of three shares. The split depends
    # only on the file list, so runners that never talk to each other agree on it, and
    # together they run every file exactly once (test/unit/test_shards_test.rb).
    module TestShards
      ENV_KEY = 'WURK_TEST_SHARD'
      # In load order: the engine tests load the dummy Rails app, the others must not find it loaded.
      LAYERS = %w[unit integration engine].freeze

      def self.all(root = SuiteWeights::ROOT)
        in_load_order(Dir.glob(LAYERS.map { |layer| "test/#{layer}/**/*_test.rb" }, base: root), root)
      end

      # Within a layer, the files that load test_helper come first. Minitest runs the suite
      # from an at_exit hook, and hooks run last to first: a plain `minitest/autorun` ahead
      # of lib/ means lib/'s own hooks fire before the suite, which then runs in a process
      # that Processor takes to be exiting.
      def self.in_load_order(files, root = SuiteWeights::ROOT)
        files.sort_by do |file|
          loads_helper = File.read(File.join(root, file)).include?('test_helper')
          [LAYERS.index(file.split('/')[1]), loads_helper ? 0 : 1, file]
        end
      end

      def self.pick(files, spec = ENV.fetch(ENV_KEY, nil))
        return files if spec.to_s.empty?

        index, total = parse(spec)
        split(files, total).fetch(index - 1)
      end

      def self.split(files, total)
        shares = Array.new(total) { [] }
        loads = Array.new(total, 0)
        groups = files.sort.group_by { |file| base_of(file) }.values
        groups.sort_by { |group| [-weight_of(group), group.first] }.each do |group|
          lightest = loads.index(loads.min)
          shares[lightest].concat(group)
          loads[lightest] += weight_of(group)
        end
        shares.map { |share| in_load_order(share) }
      end

      def self.weight_of(group) = group.sum { |file| SuiteWeights.of(file) }

      # A test file that loads another one runs that one's tests too, so both belong to
      # the same runner. This is the file at the end of the chain.
      def self.base_of(file)
        loaded = File.read(File.join(SuiteWeights::ROOT, file))[/^require_relative '(.*_test)'$/, 1]
        loaded ? base_of(Pathname(file).dirname.join("#{loaded}.rb").cleanpath.to_s) : file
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
