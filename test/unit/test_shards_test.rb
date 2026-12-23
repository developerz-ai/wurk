# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/test_shards'
require 'yaml'

# CI runs the suite as WURK_TEST_SHARD=1/3, 2/3 and 3/3 on runners that never talk to
# each other. A file no shard runs is a test that silently stopped existing.
class TestShardsTest < Wurk::Test::UnitCase
  SHARDS = Wurk::Test::TestShards
  WEIGHTS = Wurk::Test::SuiteWeights
  WORKFLOW = File.join(WEIGHTS::ROOT, '.github', 'workflows', 'test.yml')

  def jobs = @jobs ||= YAML.safe_load_file(WORKFLOW, aliases: true).fetch('jobs')

  # The list the suite would run unsharded, found without TestShards.
  def files_on_disk
    paths = %w[unit integration engine].flat_map { |layer| Dir["#{WEIGHTS::ROOT}/test/#{layer}/**/*_test.rb"] }
    paths.map { |path| path.delete_prefix("#{WEIGHTS::ROOT}/") }.sort
  end

  def test_the_shards_of_every_ci_job_cover_every_file_exactly_once
    sharded = jobs.select { |_, job| job.dig('env', SHARDS::ENV_KEY) }

    assert_equal %w[compat-floor-shards test-shards], sharded.keys.sort
    sharded.each do |name, job|
      shards = job.dig('strategy', 'matrix', 'shard')

      assert_equal '${{ matrix.shard }}/${{ strategy.job-total }}', job.dig('env', SHARDS::ENV_KEY), name
      assert_equal (1..shards.size).to_a, shards, name
      ran = shards.flat_map { |shard| SHARDS.pick(SHARDS.all, "#{shard}/#{shards.size}") }

      assert_equal files_on_disk, ran.sort, "#{name}: a file is missing or runs twice"
    end
  end

  def test_any_number_of_shards_covers_every_file_exactly_once
    (1..8).each { |total| assert_equal files_on_disk, SHARDS.split(SHARDS.all, total).flatten.sort }
  end

  # Loading a test file runs its tests, so a pair on two shards would run them twice.
  def test_a_file_that_loads_another_test_file_shares_its_shard
    pairs = SHARDS.all.filter_map do |file|
      loaded = File.read(File.join(WEIGHTS::ROOT, file))[/^require_relative '(.*_test)'$/, 1]
      [file, File.expand_path("#{loaded}.rb", File.join('/', File.dirname(file))).delete_prefix('/')] if loaded
    end

    refute_empty pairs
    (2..8).each do |total|
      shards = SHARDS.split(SHARDS.all, total)

      pairs.each { |pair| assert(shards.any? { |files| (pair - files).empty? }, "#{pair.inspect} split over #{total}") }
    end
  end

  # Every file is loaded before the first test runs, so what loads first decides whether
  # Rails is there when a unit test's file asks.
  def test_every_shard_loads_the_engine_tests_last
    [SHARDS.all, *SHARDS.split(SHARDS.all, 3)].each do |files|
      assert_equal %w[unit integration engine], files.map { |file| file.split('/')[1] }.uniq
    end
  end

  def test_every_shard_loads_the_library_before_a_plain_minitest_file
    (1..8).flat_map { |total| SHARDS.split(SHARDS.all, total) }.each do |files|
      assert_includes File.read(File.join(WEIGHTS::ROOT, files.first)), 'test_helper', files.first
    end
  end

  def test_the_split_does_not_depend_on_the_order_of_the_list
    assert_equal SHARDS.split(SHARDS.all, 3), SHARDS.split(SHARDS.all.shuffle, 3)
  end

  def test_the_shards_carry_about_the_same_weight
    loads = SHARDS.split(SHARDS.all, 3).map { |files| files.sum { |file| WEIGHTS.of(file) } }

    assert_operator loads.max - loads.min, :<=, WEIGHTS::DEFAULT, loads.inspect
  end

  def test_no_spec_means_the_whole_suite
    assert_equal SHARDS.all, SHARDS.pick(SHARDS.all, nil)
    assert_equal SHARDS.all, SHARDS.pick(SHARDS.all, '')
  end

  def test_a_spec_that_names_no_shard_is_an_error_not_an_empty_run
    ['0/3', '4/3', '3', '1/0', 'a/b', '1/3/5', "1/3\n2/3"].each do |spec|
      error = assert_raises(ArgumentError, spec) { SHARDS.pick(SHARDS.all, spec) }

      assert_includes error.message, SHARDS::ENV_KEY
    end
  end
end
