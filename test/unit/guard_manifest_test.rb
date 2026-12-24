# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require 'yaml'
require_relative '../../tasks/release_helpers'

# A docs-only PR runs test/guards.txt instead of the suite, so a test that reads
# docs and is missing from the list is a test such a PR can break unnoticed.
class GuardManifestTest < Minitest::Test
  parallelize_me!

  ROOT = File.expand_path('../..', __dir__)
  MANIFEST = File.join(ROOT, 'test', 'guards.txt')
  TEST_YML = File.join(ROOT, '.github', 'workflows', 'test.yml')
  # A string naming a doc, policy or workflow path. Reading anything like this makes
  # a test a guard; test/parity and test/conformance run on docs-only PRs anyway.
  READS_DOCS = %r{
    ^[^\#\n]*(?:
      \b(?:README|CLAUDE|CHANGELOG|CONTRIBUTING|RELEASE|SECURITY)\.md
      | ['"/]docs/ | ['"]docs['"] | ['"/]\.dz['"/] | ['"/]\.github['"/]
    )
  }x

  def listed = ReleaseHelpers.guard_manifest(MANIFEST)

  def workflow = @workflow ||= YAML.load_file(TEST_YML)

  def filters
    step = workflow.dig('jobs', 'detect', 'steps').find { |candidate| candidate['id'] == 'filter' }
    YAML.safe_load(step.dig('with', 'filters'))
  end

  def test_every_test_that_reads_docs_is_a_guard
    tests = Dir[File.join(ROOT, 'test', '{unit,engine,integration}', '**', '*_test.rb')]
    readers = tests.select { |path| File.read(path).match?(READS_DOCS) }
                   .map { |path| path.delete_prefix("#{ROOT}/") }

    assert_empty readers - listed - EXEMPT.keys,
                 'these read docs: add them to test/guards.txt, or to EXEMPT here with the reason'
  end

  # `rake test` globs test/ alone, so a demo test that is not listed runs nowhere.
  def test_every_demo_test_is_a_guard
    demo = Dir.glob('demo/test/**/*_test.rb', base: ROOT)

    refute_empty demo
    assert_empty demo - listed, 'add these to test/guards.txt: no other lane runs them'
  end

  # Reads a doc but boots the dummy app, which the guards job does not build. The full
  # run on main still covers it, so a docs-only PR could only break it there.
  # release_helpers_test.rb builds its CHANGELOG.md and docs/changelog/ in a tmpdir and
  # reads no checked-in doc, so a docs-only PR cannot break it.
  EXEMPT = {
    'test/engine/api_mutations_test.rb' => 'needs the dummy app',
    'test/unit/release_helpers_test.rb' => 'writes its docs in a tmpdir',
    'test/unit/changed_checks_test.rb' => 'names paths and opens none of them'
  }.freeze

  def test_a_listed_file_that_does_not_exist_is_an_error_not_a_smaller_guard
    Dir.mktmpdir('guards') do |dir|
      FileUtils.mkdir_p(File.join(dir, 'test'))
      path = File.join(dir, 'test', 'guards.txt')
      File.write(path, "# comment\ntest/unit/gone_test.rb\n")

      error = assert_raises(RuntimeError) { ReleaseHelpers.guard_manifest(path) }

      assert_includes error.message, 'gone_test.rb'
    end
  end

  # The paths that only the guards read. A PR of nothing else runs them and not the suite.
  DOCS = %w[*.md .claude/** .devin/** .dz/** .editorconfig .github/*.md .github/ISSUE_TEMPLATE/** .github/dependabot.yml
            .yardopts LICENSE clients/** docs/** examples/**].freeze

  # Every tracked file is code or docs, one of the two, and never neither. PR #952 changed
  # only .mcp.json, which no filter named: it skipped the required checks and merged green
  # with a host the public-tree guard rejects on main.
  def test_every_tracked_file_is_code_or_docs
    out, status = Open3.capture2('git', 'ls-files', '-z', chdir: ROOT)

    assert_predicate status, :success?
    files = out.split("\0")
    code, docs = [filters.fetch('code'), DOCS].map do |globs|
      globs = globs.map { |glob| glob.sub(%r{/\*\*\z}, '/**/*') }
      files.select { |path| globs.any? { |glob| File.fnmatch?(glob, path, MATCH) } }
    end

    assert_empty files - code - docs,
                 'add these to the `code` filter in test.yml, or to DOCS here if only guards read them'
    assert_empty code & docs, 'these are both, and `code` wins: narrow one of the lists'
  end

  # What picomatch does in the paths-filter action: `**` crosses directories, `*` does not,
  # and both see dotfiles. Ruby's trailing `**` does not cross, hence the rewrite above.
  MATCH = File::FNM_PATHNAME | File::FNM_DOTMATCH

  # Not tracked today; listed so that adding one back cannot skip the suite.
  def test_untracked_agent_config_would_count_as_code
    assert_empty %w[.mcp.json .ui-debugger-mcp.json] - filters.fetch('code')
  end

  # The required check must carry a verdict on a docs-only PR, or a guard failure there
  # could merge. Together the two switches leave no PR with neither.
  def test_the_required_job_runs_the_guards_on_a_docs_only_change
    test_job = workflow.dig('jobs', 'test')
    step = test_job.fetch('steps').find { |candidate| candidate['name'].to_s.start_with?('guard manifest') }

    assert_equal "env.GUARDS_ONLY == 'true'", step.fetch('if')
    assert_includes step.fetch('run'), 'rake test:guards'
    refute_includes Array(test_job['needs']), 'guards', 'the required job must not depend on a job that can fail first'
    assert_includes test_job.dig('env', 'RUN'), "needs.detect.outputs.code == 'true'"
    assert_includes test_job.dig('env', 'GUARDS_ONLY'), "needs.detect.outputs.code != 'true'"
  end

  # A shared group replaces a queued run whatever cancel-in-progress says, which left
  # one main commit in six with no verdict.
  def test_each_main_commit_gets_its_own_run
    %w[test topology].each do |name|
      concurrency = YAML.load_file(File.join(ROOT, '.github', 'workflows', "#{name}.yml")).fetch('concurrency')

      assert_includes concurrency.fetch('group'), "github.event_name == 'push' && github.sha", name
      assert_equal "${{ github.event_name == 'pull_request' }}", concurrency.fetch('cancel-in-progress'), name
    end
  end

  # With a green PR run and the same tree, main used to skip, and a docs-only PR's green
  # run was only the guards. EXEMPT above relies on main running the suite for these.
  def test_main_skips_only_when_the_pr_really_ran_the_suite
    dup_step = workflow.dig('jobs', 'detect', 'steps').find { |step| step['id'] == 'dup' }
    suite_step = 'rake test (with coverage gate)'

    assert_includes dup_step.fetch('run'), suite_step
    assert(workflow.dig('jobs', 'test-shards', 'steps').any? { |step| step['name'] == suite_step })
  end

  # A skipped check satisfies the ruleset, so a failed `detect` must not skip anything.
  def test_a_failed_detect_runs_every_gated_job_rather_than_skipping_it
    %w[test topology ecosystem].each do |name|
      jobs = YAML.load_file(File.join(ROOT, '.github', 'workflows', "#{name}.yml")).fetch('jobs')
      gated = jobs.select { |_, job| Array(job['needs']).include?('detect') }

      refute_empty gated
      gated.each do |job_name, job|
        assert_includes ['${{ !cancelled() }}', '${{ always() }}'], job['if'], "#{name}/#{job_name}"
        assert_includes job.dig('env', 'RUN'), "needs.detect.result != 'success' ||", "#{name}/#{job_name}"
      end
    end
  end

  # What gives the verdict on sharded jobs, by the name the ruleset requires.
  VERDICTS = { 'test' => ['test-shards', 'test + coverage (latest ruby/rails)'],
               'compat-floor' => ['compat-floor-shards', 'compat (ruby 3.2.11, rails 8.1, redis)'] }.freeze

  # Green only if every shard is. The job runs whatever became of them, since a required
  # job that is itself skipped counts as passing, and its first step has no condition.
  def test_a_required_check_over_shards_fails_unless_every_shard_succeeded
    VERDICTS.each do |job_name, (shards, check)|
      job = workflow.dig('jobs', job_name)
      first = job.fetch('steps').first

      assert_equal [check, '${{ always() }}'], job.values_at('name', 'if')
      assert_includes Array(job.fetch('needs')), shards
      assert_equal "${{ needs.#{shards}.result }}", job.dig('env', 'SHARDS')
      refute first.key?('if'), job_name
      green = ['success', 'failure', 'cancelled', 'skipped', ''].select { |result| verdict(first, result) }

      assert_equal ['success'], green, "#{job_name}: an empty result is a job that never was"
    end
  end

  # Nothing may stand between a green PR and its verdict but the work itself.
  def test_nothing_waits_for_the_guards
    waiting = workflow.fetch('jobs').select { |_, job| Array(job['needs']).include?('guards') }

    assert_empty waiting.keys
  end

  private

  def verdict(step, result) = system({ 'SHARDS' => result }, 'bash', '-c', step.fetch('run'), out: File::NULL)
end
