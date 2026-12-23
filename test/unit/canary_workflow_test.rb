# frozen_string_literal: true

require_relative '../test_helper'
require 'yaml'

# The schedule-only `canary` job is the only full-suite leg that runs on Ruby 3.4.
# It used to be the only one without the redis-server binary install: the suite's
# soak tests spawn a private server, so all 36 errors in both attempts of Actions
# run 49408663310 were `Errno::ENOENT ... redis-server`, and the 3.4 verdict was
# worthless. A PR run cannot catch this, because `canary` is schedule-only, so
# pin its install step here instead. It must match the `test-shards` job's block: a
# second way to install the binary would leave `release_workflow_test`'s
# one-way invariant broken. Reads files only; touches no Redis or shared state.
class CanaryWorkflowTest < Wurk::Test::UnitCase
  parallelize_me!

  ROOT = File.expand_path('../..', __dir__)
  WORKFLOW = File.join(ROOT, '.github', 'workflows', 'test.yml')
  INSTALL_STEP = 'install redis-server binary'

  def workflow = @workflow ||= YAML.safe_load_file(WORKFLOW, aliases: true)
  def jobs = workflow.fetch('jobs')
  def steps(job) = jobs.fetch(job).fetch('steps')

  def test_canary_installs_the_redis_server_binary_once_before_the_suite
    canary_steps = steps('canary')
    install_indexes = canary_steps.each_index.select { |index| canary_steps[index]['name'] == INSTALL_STEP }
    suite_index = canary_steps.index { |step| step['run'].to_s.include?('rake test') }

    assert_equal 1, install_indexes.size, 'canary must install the redis-server binary exactly once'
    refute_nil suite_index, 'canary must run the full suite'
    assert_operator install_indexes.first, :<, suite_index
    assert_includes canary_steps.fetch(install_indexes.first).fetch('run'), '/usr/local/bin/redis-server'
    refute canary_steps.fetch(install_indexes.first).key?('if'), 'canary install must not be conditional'
  end

  # A second spelling of the same step would defeat the single-source install
  # contract release_workflow_test.rb checks across this workflow.
  def test_canary_installs_the_binary_the_same_way_as_the_test_job
    canonical = steps('test-shards').find { |step| step['name'] == INSTALL_STEP }
    canary = steps('canary').find { |step| step['name'] == INSTALL_STEP }

    refute_nil canonical, 'the test shards must define the canonical install step'
    refute_nil canary, 'canary must define an install step'
    assert_equal canonical.fetch('run'), canary.fetch('run')
  end

  # With the variable set, a test that needs the binary fails without it instead of
  # skipping. Every job that runs the whole suite sets it.
  def test_every_full_suite_job_refuses_to_run_without_the_binary
    suites = jobs.select { |_, job| Array(job['steps']).any? { |step| step['run'] == 'bundle exec rake test' } }

    assert_equal %w[canary compat compat-floor-shards test-shards], suites.keys.sort
    suites.each do |name, job|
      assert_equal '1', job.dig('env', 'WURK_REQUIRE_REDIS_SERVER'), name
      assert_includes job.fetch('steps').map { |step| step['name'] }, INSTALL_STEP, name
    end
  end

  # Ruby 3.4 is what the release gate runs, so its leg may turn a run red. What looks
  # ahead may not, and a leg that may fail has to say that it did.
  def test_only_the_legs_that_look_ahead_may_fail_and_they_say_so
    canary = jobs.fetch('canary')
    legs = canary.dig('strategy', 'matrix', 'include')
    settled = legs.reject { |leg| leg.fetch('may_fail') }
    ahead = (legs - settled).map { |leg| leg.values_at('ruby', 'rails', 'backend') }

    assert_equal([%w[3.4 8.1 redis]], settled.map { |leg| leg.values_at('ruby', 'rails', 'backend') })
    assert_equal [%w[4.0 8.1 dragonfly-2], %w[4.0 main redis], %w[head 8.1 redis]], ahead.sort
    assert_equal "github.event_name == 'schedule'", canary.fetch('if')
    assert_equal '${{ matrix.may_fail }}', canary.fetch('continue-on-error')
    assert(canary.fetch('steps').any? do |step|
      step['if'] == 'failure() && matrix.may_fail' && step['run'].include?('::warning')
    end)
  end
end
