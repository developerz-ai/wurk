# frozen_string_literal: true

require 'bundler/gem_tasks'
require 'rake/testtask'
require_relative 'lib/wurk/version'
require_relative 'tasks/release_helpers'
require_relative 'test/support/test_shards'

GEM_ROOT = File.expand_path(__dir__)
DEMO_DIR = File.join(GEM_ROOT, 'demo')

# bundler/gem_tasks is kept for `build` / `install`, but its publishing tasks
# would tag and push from a workstation — the exact bypass of the CI-only lane
# that RELEASE.md exists to forbid (the tag is an output of release.yml, never
# an input). Redefine them to refuse instead of deleting them, so muscle memory
# gets a pointer rather than "Don't know how to build task".
%w[release release:source_control_push release:rubygem_push].each do |name|
  Rake::Task[name].clear
  desc 'Refuses: releases are cut by CI when a lib/wurk/version.rb bump merges to main (see RELEASE.md)'
  task(name) { abort ReleaseHelpers::CI_ONLY_MESSAGE }
end
FRONTEND_DIR = File.join(GEM_ROOT, 'frontend')
VENDOR_ASSETS_DIR = File.join(GEM_ROOT, 'vendor', 'assets')
DASHBOARD_BUNDLE_DIR = File.join(VENDOR_ASSETS_DIR, 'dashboard')

# --- release:check helpers ---------------------------------------------
# The raising assertions live in tasks/release_helpers.rb (testable, not
# shipped in the gem). Only the clean-tree check stays here — it shells out to
# git and is meaningful only from a working tree. The dashboard bundle is built,
# not committed, so the clean-tree check ignores vendor/. We match "vendor/"
# (not "vendor/assets/") on purpose: if the tracked vendor/assets/dashboard/.keep
# placeholder ever goes missing, vendor/ holds no tracked file and git collapses
# the whole built bundle to a single "?? vendor/" line — which "vendor/assets/"
# wouldn't catch, failing the release on its own build output (see #272 fallout).
def release_tree_clean!
  dirty = `git status --porcelain`.lines.reject { |line| line.include?('vendor/') }
  return if dirty.empty?

  abort "release:check ✗ working tree has uncommitted changes:\n#{dirty.join}"
end

Rake::TestTask.new(:test) do |t|
  t.libs << 'test'
  t.libs << 'lib'
  # Everything, or one CI runner's share of it: WURK_TEST_SHARD=2/3.
  t.test_files = Wurk::Test::TestShards.pick(Wurk::Test::TestShards.all)
  t.verbose = false
  t.warning = false
end

namespace :test do
  Rake::TestTask.new(:unit) do |t|
    t.libs << 'test' << 'lib'
    t.test_files = FileList['test/unit/**/*_test.rb']
    t.warning = false
  end

  Rake::TestTask.new(:integration) do |t|
    t.libs << 'test' << 'lib'
    t.test_files = FileList['test/integration/**/*_test.rb']
    t.warning = false
  end

  Rake::TestTask.new(:engine) do |t|
    t.libs << 'test' << 'lib'
    t.test_files = FileList['test/engine/**/*_test.rb']
    t.warning = false
  end

  # The tests a docs-only change can break, and the fast answer on any change.
  Rake::TestTask.new(:guards) do |t|
    t.libs << 'test' << 'lib'
    t.test_files = ReleaseHelpers.guard_manifest(File.join(GEM_ROOT, 'test', 'guards.txt'))
    t.warning = false
    t.description = 'Run the tests in test/guards.txt: everything that reads docs, policy or workflow files'
  end

  Rake::TestTask.new(:parity) do |t|
    t.libs << 'test' << 'lib'
    t.test_files = FileList['test/parity/**/*_test.rb', 'test/conformance/**/*_test.rb']
    t.warning = false
    t.description = 'Run Sidekiq parity tests ' \
                    '(independently written oracles ' \
                    'for the documented Sidekiq behaviour, ' \
                    'pinned to the upstream revision in test/parity/.sidekiq_sha)'
  end

  desc 'Run ecosystem gem suites against Wurk (sidekiq-cron, sidekiq-unique-jobs, ...)'
  task ecosystem: 'frontend:ensure_build' do # a sidekiq-scheduler example opens the dashboard
    sh 'bin/test-ecosystem'
  end

  desc 'Coverage gate: SimpleCov line and branch coverage on lib/ must both stay >= 90% (both blocking)'
  task :coverage do
    ENV['COVERAGE'] = '1'
    Rake::Task['test'].invoke
  end

  desc 'The same gate over a suite that ran in parts (WURK_COVERAGE_PART): merges coverage/parts/*'
  task :coverage_gate do
    ruby 'test/support/coverage_gate.rb'
  end
end

# YARD API docs. Generates into docs/site/api (gitignored) so the pages
# workflow can publish them alongside the static landing page. The whole config
# lives in .yardopts; this task just shells out so `bin/rake yard` works without
# requiring yard/rake/yardoctask at load time (yard is a dev-only dep).
desc 'Generate YARD API docs into docs/site/api (config in .yardopts)'
task :yard do
  sh 'yard', 'doc'
end

namespace :yard do
  desc 'Report public-API doc coverage (undocumented objects)'
  task :stats do
    sh 'yard', 'stats', '--list-undoc'
  end
end

namespace :docs do
  desc 'Generate docs/site/llms-full.txt (single-fetch full docs for AI agents)'
  task :llms_full do
    require_relative 'tasks/llms_full'
    out = WurkDocs::LlmsFull.write(GEM_ROOT)
    puts "wrote #{out}"
  end
end

# `rake bench` is the REGRESSION gate — its output is fed to bin/bench-compare
# to diff head against main, so it may only contain benchmark/ips-shaped, wurk-
# only scripts. Every other bench/*.rb is picked up by the glob automatically,
# so anything that reports in a different shape has to opt out here or it joins
# the gate and bin/bench-compare reads it as a vanished benchmark:
#
#   vs_sidekiq.rb    — comparison against another engine, minutes not seconds,
#                      prints a Markdown table. `rake bench:vs_sidekiq`.
#   command_count.rb — INFO commandstats tables plus per-job and per-heartbeat
#                      budget assertions, no i/s at all. `rake bench:command_count`, which
#                      bench.yml's `commands per job` job runs on its own.
#   fetch_capped.rb  — prototype fetch-under-a-cap probe for slice 10
#                      (docs/plans/2026/08/07/101-beyond-sidekiq/10-global-
#                      concurrency.md, step 1: "measure first"). It gates
#                      nothing today — there is no real cap to regress against,
#                      only a stand-in Lua slot script — so it stays out of the
#                      regression gate until slice 10 lands a real gate and
#                      decides ship-vs-defer on these numbers. `rake
#                      bench:fetch_capped`.
#   debounce_enqueue.rb — reports what a debounce policy itself costs (a Lua
#                      round trip in place of the plain LPUSH pipeline); the
#                      "no policy" side of that same comparison is already
#                      bench/enqueue.rb, which stays in the gate. There is no
#                      plain-push baseline for the debounce number to regress
#                      against — a whole extra round trip is the policy's
#                      point, not a regression — so it is read, not diffed.
#                      `rake bench:debounce_enqueue`.
#   rss_soak.rb      — boots a 4-child swarm on its own redis-server and pushes
#                      100k jobs: per-child Rss/Pss/Private_Dirty + slopes, no
#                      i/s. `rake bench:rss_soak`; the chaos soak with its jid
#                      ledger is `rake bench:soak` (bench/soak/run.rb).
#   require_profile.rb — per-file require time and allocations for three entry
#                      points plus stock Sidekiq; Markdown + JSON, no i/s.
#                      `rake bench:require_profile`.
#   dashboard_paging.rb, feature_commands.rb, cron_tick.rb, metrics_query.rb,
#   fast_delete.rb, reaper_sweep.rb, sorted_set_bulk.rb — the algorithmic
#                      costs of plan 101 slices 07/21: deterministic round-trip
#                      budgets (exit 1 over budget) plus advisory rates, with
#                      minutes of seeding. `rake bench:algo`;
#                      `rake bench:algo_counts` runs the counts only.
BENCH_SCRIPTS = Dir.glob(File.join(GEM_ROOT, 'bench', '*.rb'))
                   .grep_v(%r{/support\.rb\z})
                   .freeze
ALGO_SCRIPTS = %w[
  dashboard_paging.rb feature_commands.rb cron_tick.rb metrics_query.rb
  fast_delete.rb reaper_sweep.rb sorted_set_bulk.rb algo/scaling.rb
].freeze
UNGATED_SCRIPTS = (%w[
  vs_sidekiq.rb command_count.rb fetch_capped.rb debounce_enqueue.rb require_profile.rb rss_soak.rb
] + ALGO_SCRIPTS).freeze
GATE_SCRIPTS = BENCH_SCRIPTS.reject { |s| UNGATED_SCRIPTS.include?(File.basename(s)) }.freeze

desc 'Run the benchmark gate (enqueue, fetch+execute, bulk enqueue, swarm boot, memory, ' \
     'scheduled polling, command building, fetch+execute on 100 queues)'
task :bench do
  GATE_SCRIPTS.each do |script|
    puts "\n=== #{File.basename(script)} ==="
    sh 'ruby', '-Ilib', script
  end
end

namespace :bench do
  BENCH_SCRIPTS.each do |script|
    name = File.basename(script, '.rb')
    desc "Run bench/#{name}.rb"
    task name do
      sh 'ruby', '-Ilib', script
    end
  end

  desc 'Chaos soak with jid ledger (bench/soak/run.rb); SOAK_MODE=long, SOAK_DURATION=<seconds>'
  task :soak do
    sh 'ruby', '-Ilib', File.join(GEM_ROOT, 'bench', 'soak', 'run.rb')
  end

  desc 'Run the algorithmic-cost benches (plan 101 slices 07/21): round-trip budgets + rates'
  task :algo do
    ALGO_SCRIPTS.each { |script| sh 'ruby', '-Ilib', File.join(GEM_ROOT, 'bench', script) }
  end

  desc 'Run the algorithmic-cost benches, round-trip budgets only (deterministic)'
  task :algo_counts do
    ALGO_SCRIPTS.each do |script|
      sh({ 'WURK_BENCH_COUNTS_ONLY' => '1' }, 'ruby', '-Ilib', File.join(GEM_ROOT, 'bench', script))
    end
  end

  # Named "feature disabled" gates for docs/plans/2026/08/07/101-beyond-
  # sidekiq/overview.md slices 06, 09, 10 — see bench/command_count.rb for why
  # these are separate names running the same script today. Each slice's PR
  # narrows its own task to the real off-state once the feature exists; until
  # then this IS that off-state, because there is nothing yet to turn on.
  {
    command_count_tracked_off: '06-job-status-results: untracked worker',
    command_count_policy_off: '09-debounce-throttle: no unique policy set',
    command_count_cap_off: '10-global-concurrency: no cap configured'
  }.each do |name, off_state|
    desc "Command-count gate (#{off_state}) — bench/command_count.rb"
    task name do
      sh 'ruby', '-Ilib', File.join(GEM_ROOT, 'bench', 'command_count.rb')
    end
  end
end

namespace :frontend do
  desc 'Install JS deps for the dashboard'
  task install: :require_bun do
    sh 'bun', 'install', '--frozen-lockfile', chdir: FRONTEND_DIR
  end

  desc 'Build the SolidJS SPA into vendor/assets/'
  task build: :require_bun do
    sh 'bun', 'install', '--frozen-lockfile', chdir: FRONTEND_DIR
    sh 'bun', 'run', 'build', chdir: FRONTEND_DIR
    # Vite's --emptyOutDir wipes the tracked .keep; restore it so the dir stays
    # in git and release:check's clean-tree check sees a clean tree.
    touch File.join(VENDOR_ASSETS_DIR, 'dashboard', '.keep')
  end

  desc 'Vite dev server (set WURK_VITE_DEV=1 in the dummy to use it)'
  task :dev do
    sh 'bun', 'run', 'dev', chdir: FRONTEND_DIR
  end

  # Build the SPA only when it isn't there yet.
  #
  # The dashboard controller raises when the precompiled index.html is missing,
  # so the engine tests need a bundle on disk. The bundle is built, not
  # committed (.gitignore), which means a *fresh clone* has none and `rake test`
  # died with two errors before running a single engine test. CI never saw it:
  # the workflow runs `rake frontend:build` first. The contributor following
  # CONTRIBUTING step 3 is exactly who hit it.
  #
  # Conditional on purpose. An unconditional prerequisite would re-run the ~4s
  # install+vite build on every `rake test`, including in CI where the workflow
  # has already built it in a separate `bundle exec rake` invocation (so Rake's
  # once-per-run memo doesn't help). Someone changing frontend code still
  # rebuilds explicitly with `rake frontend:build`; this only rescues the
  # "there is nothing at all" case.
  task :ensure_build do # rubocop:disable Rake/Desc
    if File.exist?(File.join(DASHBOARD_BUNDLE_DIR, 'index.html'))
      # Minutes of suite are not the place to learn this: a version bump leaves the
      # built bundle stamped with the old version until it is rebuilt.
      stale = ReleaseHelpers.dashboard_bundle_stale(DASHBOARD_BUNDLE_DIR, Wurk::VERSION)
      abort stale if stale
      next
    end

    puts 'frontend: precompiled SPA missing — building it once (rake frontend:build)'
    Rake::Task['frontend:build'].invoke
  end

  task :require_bun do # rubocop:disable Rake/Desc
    next if system('command -v bun >/dev/null 2>&1')

    abort 'frontend: bun is not on PATH, and the dashboard is built with it. ' \
          'Install it with `curl -fsSL https://bun.sh/install | bash`; `bin/setup` covers the rest.'
  end
end

# Engine tests render the dashboard shell, so they need the built SPA present.
# Attached here rather than inside the TestTask blocks so the dependency reads
# next to the task that satisfies it.
task test: 'frontend:ensure_build' # rubocop:disable Rake/Desc
task 'test:engine' => 'frontend:ensure_build' # rubocop:disable Rake/Desc

namespace :release do
  desc 'Pre-release gate: on main (in CI), tag matches version, bundle present, ' \
       'version matches its changelog notes + demo lock, clean tree, tests green'
  task :check do
    version = Wurk::VERSION
    puts "release:check — Wurk #{version}"
    ReleaseHelpers.ref_is_main!
    ReleaseHelpers.tag_matches_version!(version)
    ReleaseHelpers.dashboard_bundle_present!(DASHBOARD_BUNDLE_DIR)
    ReleaseHelpers.changelog_has_version!(GEM_ROOT, version)
    ReleaseHelpers.changelog_unreleased_link_current!(File.read(File.join(GEM_ROOT, 'CHANGELOG.md')), version)
    ReleaseHelpers.demo_lock_matches_version!(File.read(File.join(DEMO_DIR, 'Gemfile.lock')), version)
    release_tree_clean!
    puts 'release:check — static checks passed; running tests…'
    Rake::Task['test'].invoke
    puts "release:check ✓ ready to release v#{version}"
  end

  desc 'Build the gem into pkg/ and assert the precompiled dashboard ships inside it'
  task :package do
    version = Wurk::VERSION
    ReleaseHelpers.dashboard_bundle_present!(DASHBOARD_BUNDLE_DIR)
    mkdir_p File.join(GEM_ROOT, 'pkg')
    gem_path = File.join(GEM_ROOT, 'pkg', "wurk-#{version}.gem")
    sh 'gem', 'build', 'wurk.gemspec', '--output', gem_path
    ReleaseHelpers.gem_contains_dashboard!(gem_path)
    puts "release:package ✓ #{File.basename(gem_path)} ships the dashboard bundle"
  end

  # The demo image installs with a frozen bundle, and demo/Gemfile.lock pins the
  # path-sourced wurk at Wurk::VERSION — so a version bump that skips this leaves
  # the lock stale and the image build (deploy-demo, called by release.yml AFTER
  # the gem is already published) fails. release:check refuses the stale lock.
  # Plain `bundle lock` is enough: a path gem's version is re-read from its
  # gemspec on every resolve, and no other gem is unlocked.
  # Also stamps the release's tag into every `sidekiq` shim recipe in the docs:
  # the same bump-time chore, and test/unit/shim_pin_test.rb refuses a stale one.
  desc 'Re-lock demo/Gemfile.lock and re-tag the shim recipes after a lib/wurk/version.rb bump'
  task :relock_demo do
    ReleaseHelpers.stamp_shim_recipes!(GEM_ROOT, Wurk::VERSION)
    Bundler.with_unbundled_env { sh 'bundle', 'lock', chdir: DEMO_DIR }
    ReleaseHelpers.demo_lock_matches_version!(File.read(File.join(DEMO_DIR, 'Gemfile.lock')), Wurk::VERSION)
    puts "release:relock_demo ✓ demo/Gemfile.lock pins wurk #{Wurk::VERSION}"
  end
end

desc 'Lint the gem'
task :rubocop do
  sh 'bundle', 'exec', 'rubocop'
end

task default: :test
