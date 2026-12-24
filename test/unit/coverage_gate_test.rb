# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/coverage_gate'
require 'open3'
require 'rbconfig'
require 'tmpdir'

# The merge of a sharded suite's coverage. Every case here is a way to reach a percentage
# that describes less than the suite.
class CoverageGateTest < Wurk::Test::UnitCase
  PART = Wurk::Test::CoveragePart
  FILES = %w[test/unit/a_test.rb test/unit/b_test.rb].freeze

  def setup
    super
    @root = Dir.mktmpdir('coverage-gate')
  end

  def teardown
    FileUtils.remove_entry(@root)
  ensure
    super
  end

  # SimpleCov does not see a file loaded before it starts, and the engine helper loads the
  # whole app. A run whose first file was an engine test measured 72% of a 98% suite.
  def test_the_engine_helper_measures_the_app_it_loads
    script = "require './test/engine_test_helper'\n" \
             "exit!(Coverage.peek_result.key?(File.expand_path('lib/wurk/client.rb')))"
    env = { 'COVERAGE' => '1', PART::ENV_KEY => "probe-#{Process.pid}" }
    output, status = Open3.capture2e(env, RbConfig.ruby, '-Ilib', '-Itest', '-e', script, chdir: Wurk::Test::SuiteWeights::ROOT)

    assert_predicate status, :success?, output
  end

  def test_parts_that_cover_the_suite_once_have_no_problem
    part('shard-1', files: FILES.first(1))
    part('shard-2', files: FILES.last(1))

    assert_empty problems
  end

  def test_no_parts_at_all
    assert_equal ['no coverage parts under coverage/parts/'], problems
  end

  def test_a_shard_that_never_arrived_is_named_by_its_files
    part('shard-1', files: FILES.first(1))

    assert_equal ['no part ran test/unit/b_test.rb'], problems
  end

  def test_a_part_without_a_resultset
    part('shard-1', files: FILES, resultset: nil)

    assert_equal ['shard-1 stored no result'], problems
  end

  def test_a_part_with_an_empty_or_truncated_resultset
    part('shard-1', files: FILES.first(1), resultset: '{}')
    part('shard-2', files: FILES.last(1), resultset: '{"RSpec":')

    assert_equal ['shard-1 stored no result', 'shard-2 stored an unreadable result'], problems.sort
  end

  def test_a_file_two_parts_ran
    part('shard-1', files: FILES)
    part('shard-2', files: FILES.last(1))

    assert_equal ['more than one part ran test/unit/b_test.rb'], problems
  end

  def test_a_part_that_lost_its_file_list_does_not_count_as_having_run
    part('shard-1', files: FILES)
    File.delete(File.join(@root, PART::PARTS, 'shard-1', PART::FILES))

    assert_equal ["no part ran #{FILES.join(', ')}"], problems
  end

  def test_a_part_records_the_test_files_it_loaded
    loaded = ["#{Wurk::Test::SuiteWeights::ROOT}/test/unit/z_test.rb", '/elsewhere/test/unit/x_test.rb',
              "#{Wurk::Test::SuiteWeights::ROOT}/test/test_helper.rb",
              "#{Wurk::Test::SuiteWeights::ROOT}/test/engine/a_test.rb"]
    PART.record!(@root, loaded: loaded)

    recorded = File.readlines(File.join(@root, PART::FILES), chomp: true)

    assert_equal %w[test/engine/a_test.rb test/unit/z_test.rb], recorded
  end

  # The floors, applied by the real merge: each part covers one side of the branch, so
  # either alone is below them and only the two together pass.
  def test_the_floors_apply_to_the_merge_and_not_to_a_part
    write_measured_project
    both = %w[1 2].map { |side| measure(side) }

    assert_equal [0, 0], both.map(&:exitstatus), 'a part must not judge itself'
    assert_predicate judge.last, :success?, judge.first

    FileUtils.rm_rf(File.join(@root, PART::PARTS, 'side-2'))
    output, status = judge(expected: %w[test/side_1_test.rb])

    refute_predicate status, :success?
    assert_match(/Branch coverage \(50\.00%\) is below the expected minimum coverage/, output)
  end

  private

  def part(name, files:, resultset: '{"Unit Tests":{"coverage":{}}}')
    dir = File.join(@root, PART::PARTS, name)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, PART::FILES), "#{files.join("\n")}\n")
    File.write(File.join(dir, '.resultset.json'), resultset) if resultset
  end

  def problems = Wurk::Test::CoverageGate.new(root: @root, expected: FILES).problems

  def write_measured_project
    FileUtils.mkdir_p(File.join(@root, 'lib'))
    File.write(File.join(@root, 'lib/sides.rb'), "def side(one)\n  if one\n    1\n  else\n    2\n  end\nend\n")
  end

  # What test_helper does under COVERAGE, on a project small enough to know its numbers.
  def measure(side)
    ruby(<<~RUBY, PART::ENV_KEY => "side-#{side}").last
      require #{support('coverage_part')}
      require #{support('coverage_profile')}
      SimpleCov.root #{@root.inspect}
      SimpleCov.coverage_dir Wurk::Test::CoveragePart.dir
      SimpleCov.start { Wurk::Test::CoverageProfile.apply(self, gate: Wurk::Test::CoveragePart.name.nil?) }
      require #{File.join(@root, 'lib/sides').inspect}
      side(#{side == '1'})
      FileUtils.mkdir_p(SimpleCov.coverage_path)
      File.write(File.join(SimpleCov.coverage_path, 'files.txt'), "test/side_#{side}_test.rb\\n")
    RUBY
  end

  def judge(expected: %w[test/side_1_test.rb test/side_2_test.rb])
    ruby(<<~RUBY)
      require #{support('coverage_gate')}
      require #{support('coverage_profile')}
      SimpleCov.root #{@root.inspect}
      Wurk::Test::CoverageGate.new(root: #{@root.inspect}, expected: #{expected.inspect}).judge!
    RUBY
  end

  def support(name) = File.expand_path("../support/#{name}", __dir__).inspect

  def ruby(script, env = {})
    env = { 'COVERAGE' => nil, PART::ENV_KEY => nil }.merge(env)
    Open3.capture2e(env, RbConfig.ruby, '-rbundler/setup', '-e', script, chdir: @root)
  end
end
