# frozen_string_literal: true

require 'minitest/autorun'
require 'fileutils'
require 'open3'
require 'tmpdir'
require_relative '../../tasks/changed_checks'

# What `bin/check changed` picks for a set of changed files.
class ChangedChecksTest < Minitest::Test
  TESTS = %w[test/engine/health_test.rb test/unit/bin_redis_test.rb test/unit/health_probe_test.rb
             test/unit/health_test.rb test/unit/unhealthy_test.rb].freeze

  def plan(*files) = ChangedChecks.plan(files, TESTS)

  def test_a_changed_test_runs_itself
    assert_equal({ 'rubocop' => ['test/unit/health_test.rb'], 'tests' => ['test/unit/health_test.rb'] },
                 plan('test/unit/health_test.rb'))
  end

  def test_a_lib_file_runs_the_tests_named_after_it_and_the_oracles
    stages = plan('lib/wurk/health.rb')

    assert_equal %w[test/engine/health_test.rb test/unit/health_probe_test.rb test/unit/health_test.rb], stages['tests']
    assert_includes stages.keys, 'parity'
    refute_includes stages.keys, 'unit'
  end

  # Never silence: what no name matches costs the unit layer.
  def test_a_file_without_a_test_of_its_name_runs_the_unit_layer
    ['lib/wurk/nothing_like_it.rb', 'test/support/anything.rb', 'Dockerfile', 'some/new/place'].each do |file|
      assert_includes plan(file).keys, 'unit', file
    end
  end

  # The unit layer already holds the unit tests and the guards; engine tests it does not.
  def test_nothing_runs_twice
    stages = plan('test/support/anything.rb', 'test/unit/health_test.rb', 'test/engine/health_test.rb', 'README.md')

    assert_equal ['test/engine/health_test.rb'], stages['tests']
    refute_includes stages.keys, 'guards'
  end

  def test_docs_and_workflows_run_the_guards_alone
    assert_equal({ 'guards' => [] }, plan('README.md', 'docs/running.md', '.github/workflows/test.yml'))
  end

  def test_the_other_languages_run_their_own_suites
    assert_equal %w[frontend], plan('frontend/src/App.tsx').keys
    assert_equal %w[guards python], plan('clients/python/src/wurk_client/client.py').keys.sort
    assert_equal %w[guards typescript], plan('clients/typescript/src/index.ts').keys.sort
    assert_equal %w[guards python typescript], plan('docs/api/openapi.yaml').keys.sort
  end

  def test_scripts_match_the_tests_named_after_them
    assert_equal ['test/unit/bin_redis_test.rb'], plan('bin/redis')['tests']
  end

  def test_a_clean_tree_has_no_plan
    assert_empty plan
  end

  # Commits since main, edits and new files count; what main did meanwhile does not.
  def test_changed_files_are_what_this_branch_did
    Dir.mktmpdir do |dir|
      git(dir, 'init', '-q', '-b', 'main')
      commit(dir, 'kept.rb', 'removed.rb', 'edited.rb')
      git(dir, 'switch', '-q', '-c', 'work')
      commit(dir, 'committed.rb')
      git(dir, 'switch', '-q', 'main')
      commit(dir, 'on_main.rb')
      git(dir, 'switch', '-q', 'work')
      File.write(File.join(dir, 'edited.rb'), 'changed')
      File.write(File.join(dir, 'new file.rb'), '')
      FileUtils.rm(File.join(dir, 'removed.rb'))

      assert_equal ['committed.rb', 'edited.rb', 'new file.rb'], ChangedChecks.changed_files(dir)
    end
  end

  def test_without_a_main_to_compare_with_it_refuses
    Dir.mktmpdir { |dir| assert_raises(RuntimeError) { ChangedChecks.changed_files(dir) } }
  end

  private

  def git(dir, *)
    out, status = Open3.capture2e({ 'GIT_CONFIG_GLOBAL' => File::NULL }, 'git', '-c', 'user.name=t', '-c',
                                  'user.email=t@example.invalid', *, chdir: dir)
    raise out unless status.success?
  end

  def commit(dir, *files)
    files.each { |file| File.write(File.join(dir, file), file) }
    git(dir, 'add', *files)
    git(dir, 'commit', '-q', '-m', files.first)
  end
end
