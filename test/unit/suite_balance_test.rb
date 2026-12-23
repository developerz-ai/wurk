# frozen_string_literal: true

require_relative '../test_helper'

# parallel_fork deals by position (`j % n == i`), so the order decides the shares.
class SuiteBalanceTest < Wurk::Test::UnitCase
  parallelize_me!

  Suite = Struct.new(:name, :file)
  BALANCE = Wurk::Test::SuiteBalance
  WEIGHTS = Wurk::Test::SuiteWeights

  def setup
    super
    @real_file_of = WEIGHTS.method(:file_of)
    WEIGHTS.define_singleton_method(:file_of) { |suite| suite.is_a?(Suite) ? suite.file : nil }
  end

  def teardown
    WEIGHTS.define_singleton_method(:file_of, @real_file_of)
  ensure
    super
  end

  def suites
    WEIGHTS::SECONDS.keys.map { |file| Suite.new(file, file) } + Array.new(300) { |i| Suite.new("Small#{i}", "s#{i}") }
  end

  def share(ordered, worker, workers) = ordered.select.with_index { |_, position| position % workers == worker }

  def load_of(share) = share.sum { |suite| WEIGHTS::SECONDS.fetch(suite.file, 0) }

  def test_every_suite_runs_exactly_once
    [1, 2, 3, 4, 14].each do |workers|
      assert_equal suites.map(&:name).sort, BALANCE.order(suites.shuffle, workers).map(&:name).sort
    end
  end

  def test_the_slow_suites_are_spread_across_workers
    [2, 4].each do |workers|
      ordered = BALANCE.order(suites.shuffle, workers)
      loads = Array.new(workers) { |worker| load_of(share(ordered, worker, workers)) }
      total = WEIGHTS::SECONDS.values.sum
      biggest = WEIGHTS::SECONDS.values.max

      assert_operator loads.max, :<=, [biggest, (total / workers) + (biggest / 2)].max, loads.inspect
    end
  end

  def test_workers_get_even_counts_so_position_keeps_meaning_the_share
    ordered = BALANCE.order(suites.shuffle, 3)
    counts = Array.new(3) { |worker| share(ordered, worker, 3).size }

    assert_operator counts.max - counts.min, :<=, 1
  end

  def test_a_run_of_a_few_files_with_no_slow_suites_still_works
    small = [Suite.new('A', 'a'), Suite.new('B', 'b'), Suite.new('C', 'c')]

    assert_equal %w[A B C], BALANCE.order(small, 2).map(&:name).sort
  end

  def test_the_classes_of_one_slow_file_split_its_weight
    file, seconds = WEIGHTS::SECONDS.first
    pair = [Suite.new('A', file), Suite.new('B', file)]

    assert_equal [seconds / 2.0] * 2, BALANCE.weigh(pair).values
  end
end

# The weights only do their job if they name files that exist and classes find theirs.
class SuiteWeightsTest < Wurk::Test::UnitCase
  WEIGHTS = Wurk::Test::SuiteWeights

  def test_every_weighted_file_exists
    missing = WEIGHTS::SECONDS.keys.reject { |file| File.file?(File.join(WEIGHTS::ROOT, file)) }

    assert_empty missing, 'renamed or deleted: update SECONDS in test/support/suite_weights.rb'
  end

  def test_a_class_finds_the_file_it_is_written_in
    assert_equal 'test/unit/suite_balance_test.rb', WEIGHTS.file_of(self.class)
    assert_nil WEIGHTS.file_of(Class.new)
  end
end
