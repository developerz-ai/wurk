# frozen_string_literal: true

require 'minitest/autorun'
require 'pathname'
require 'yaml'

# bench.yml's `commands per job` job runs bench/command_count.rb, which fails
# above its BUDGET and below its BASELINE. Those two defaults are the recorded
# number; docs/benchmarks.md publishes it. Equal budget and baseline make any
# added per-job command red, and the docs must quote the number the gate holds.
class CommandCountBaselineTest < Minitest::Test
  parallelize_me!

  ROOT = File.expand_path('../..', __dir__)
  SCRIPT = File.join(ROOT, 'bench', 'command_count.rb')
  DOC = File.join(ROOT, 'docs', 'benchmarks.md')
  BENCH_YML = File.join(ROOT, '.github', 'workflows', 'bench.yml')
  BEAT_ROWS = { 'plain' => 'PLAIN_BEAT', 'statsd follower' => 'FOLLOWER_BEAT', 'statsd leader' => 'LEADER_BEAT' }.freeze

  def recorded(name)
    match = File.read(SCRIPT).match(/^#{name} = Float\(ENV\.fetch\('WURK_BENCH_CMD_#{name}', '([\d.]+)'\)\)$/)

    refute_nil match, "bench/command_count.rb no longer defines #{name} with an env-overridable default"
    Float(match[1])
  end

  def test_the_budget_allows_no_increase_over_the_baseline
    assert_equal recorded('BASELINE'), recorded('BUDGET'),
                 'a budget above the baseline lets a new per-job command through CI'
  end

  def test_docs_publish_the_recorded_baseline
    total = File.read(DOC)[/^\s+\d+\s+(\d+\.\d+)\s+total$/, 1]

    refute_nil total, 'docs/benchmarks.md lost the command_count table'
    assert_in_delta recorded('BASELINE'), Float(total), 0.005,
                    're-baseline bench/command_count.rb and docs/benchmarks.md together'
  end

  def test_docs_publish_the_recorded_heartbeat_counts
    rows = File.read(DOC).scan(/^\| (plain|statsd follower|statsd leader) \| (\d+) \|/).to_h

    BEAT_ROWS.each do |row, name|
      refute_nil rows[row], "docs/benchmarks.md lost the #{row} heartbeat row"
      assert_equal recorded(name), Float(rows[row]),
                   're-baseline bench/command_count.rb and docs/benchmarks.md together'
    end
  end

  def test_ci_runs_the_gate_on_bench_inputs
    job = YAML.load_file(BENCH_YML).dig('jobs', 'command-count')

    refute_nil job, 'bench.yml lost the commands-per-job job'
    assert_includes job['steps'].map { |step| step['run'] }, 'bundle exec rake bench:command_count'
  end

  # soak.yml and bench-vs-sidekiq.yml run these two; bench.yml never does.
  OTHER_LANES = %w[bench/rss_soak.rb bench/vs_sidekiq.rb].freeze

  # A pull request of nothing but soak programs spent seven minutes on benchmarks that
  # cannot load them. A file the benchmarks do load must keep starting them.
  def test_the_path_filter_is_the_bench_files_that_bench_yml_loads
    scripts = Dir.glob('bench/{*,algo/*}.rb', base: ROOT) - OTHER_LANES
    loaded = scripts.each_with_object([]) { |script, seen| follow(script, seen) }

    assert_includes loaded, 'bench/algo/support.rb'
    assert_empty loaded.reject { |file| starts_bench?(file) }, 'bench.yml runs these, and its filter leaves them out'
    %w[bench/soak/run.rb bench/crash_test/run.rb bench/vs_sidekiq/job.rb].each do |file|
      assert_path_exists File.join(ROOT, file)
      refute starts_bench?(file), "no job of bench.yml loads #{file}"
    end
  end

  private

  def follow(file, seen)
    return if seen.include?(file) || !file.start_with?('bench/')

    seen << file
    File.read(File.join(ROOT, file)).scan(/^\s*require_relative '([^']+)'/).flatten.each do |path|
      follow(Pathname(file).dirname.join("#{path}.rb").cleanpath.to_s, seen)
    end
  end

  def starts_bench?(file)
    globs = filter.select { |glob| glob.start_with?('bench/') }
    globs.any? { |glob| File.fnmatch?(glob.sub(%r{/\*\*\z}, '/**/*'), file, File::FNM_PATHNAME) }
  end

  def filter
    step = YAML.load_file(BENCH_YML).dig('jobs', 'detect', 'steps').find { |candidate| candidate['id'] == 'filter' }
    YAML.safe_load(step.dig('with', 'filters')).fetch('bench')
  end
end
