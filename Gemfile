# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

group :development, :test do
  gem 'minitest', '>= 5.20'
  gem 'minitest-parallel_fork'
  gem 'rake', '>= 13.0'
  # Pinned to a patch line because `lint (rubocop)` is a required check and
  # Gemfile.lock is gitignored: a floating rubocop plus `NewCops: enable` let an
  # upstream release redden main with no PR at fault (1.90, #450, #471). Bump
  # these deliberately (dependabot opens the PR) and fix new offenses in it.
  gem 'rubocop', '~> 1.93.0', require: false
  gem 'rubocop-minitest', '~> 0.41.0', require: false
  gem 'rubocop-rake', '~> 0.7.1', require: false
  # Pin to the 0.x line. SimpleCov 1.0 rewrote subprocess handling: the default
  # `at_fork` proc now ignores the name argument and labels every child
  # `(subprocess: #{subprocess_serial})`. Our parallel_fork coverage merge
  # (test/test_helper.rb) passes a per-worker name so each worker writes a
  # distinct resultset; under 1.0 the serial stays 0 for all workers (its only
  # increment lives in the off-by-default Process._fork hook), so they collide
  # on one key, clobber each other, and the merged report collapses far below
  # the 90% gate. cobertura 4.0 requires simplecov ~> 1.0, so it pins with it.
  gem 'simplecov', '~> 0.22', require: false
  gem 'simplecov-cobertura', '~> 3.2', require: false

  gem 'benchmark-ips'
  gem 'memory_profiler'
  gem 'pry'
  # Development-only, and deliberately never a gemspec runtime dependency:
  # `lib/wurk/sentry.rb` guards every call site on `defined?(::Sentry)`, so the
  # integration is inert without it. Present here so SentrySdkSurfaceTest can
  # assert the real SDK objects still respond to the methods Wurk calls.
  gem 'sentry-ruby', require: false
  gem 'yard', require: false
end

group :test do
  # CI pins a Rails series via RAILS_VERSION ("8.1", or "main" for the canary);
  # locally it floats to the newest supported Rails.
  rails_version = ENV.fetch('RAILS_VERSION', nil)
  gem 'rack-test'
  if rails_version == 'main'
    gem 'rails', github: 'rails/rails', branch: 'main'
  else
    gem 'rails', rails_version ? "~> #{rails_version}.0" : '>= 7.1'
  end
  # ActiveSupport 7.1's JSON encoder passes `quirks_mode:` to JSON.generate,
  # and json 3 (the default gem on Ruby 4.0) removed that keyword, so the 7.1
  # compat leg died with "unknown keyword: quirks_mode" in every `render json:`
  # (#618). Cap json at 2.x for that leg only; json 2.x still runs on 4.0.
  gem 'json', '< 3' if rails_version.to_s.start_with?('7.1')
  gem 'sqlite3'
  # The matchers in lib/wurk/rspec.rb run on rspec-expectations and rspec-mocks;
  # an app that requires them already has both, and rspec-core runs one real
  # spec in RSpecMatchersTest. Never a gemspec dependency.
  gem 'rspec-core', require: false
  gem 'rspec-expectations', require: false
  gem 'rspec-mocks', require: false
  # Exercises Wurk::IterableJob::CsvEnumerator. Not a runtime dep — the gem
  # only touches CSV when the host has loaded it (`defined?(::CSV)` guard).
  gem 'csv'
end

group :development do
  # Drives `bin/profile`, which samples the real fetch+execute and enqueue paths
  # against a real Redis. Pillar 3 is "measured", and the benchmarks say *that*
  # something regressed while this says *where*. Not a gemspec dependency and
  # never required by lib/.
  gem 'stackprof', require: false
end
