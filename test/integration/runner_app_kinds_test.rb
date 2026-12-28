# frozen_string_literal: true

require_relative '../test_helper'
require 'fileutils'
require 'json'
require 'rbconfig'
require 'tmpdir'

# Which apps the runners treat as Rails, each booted from a bundle of its own.
# A Rack app often has config/application.rb and config/environment.rb too (the
# grape-on-rack layout), so the names prove nothing, and neither does Rails in
# the bundle: another process of the same repo may be the one using it.
class RunnerAppKindsTest < Wurk::Test::UnitCase
  ROOT = File.expand_path('../..', __dir__)
  BOOT_TIMEOUT = 60
  RAILS_GEMS = %w[railties activejob actionpack actionview activesupport].freeze
  RAILS_COMPONENTS = (RAILS_GEMS + %w[
    rails actioncable actionmailbox actionmailer actiontext activemodel activerecord activestorage
  ]).freeze

  RACK_APPLICATION = <<~RUBY
    # Not a Rails::Application: class API < Rails::Application would be one.
    module Acme; class API; end; end
  RUBY
  RAILS_APPLICATION = <<~RUBY
    require 'rails'
    require 'active_job/railtie'
    module Acme
      class Application < Rails::Application
        config.root = File.expand_path('..', __dir__)
        config.eager_load = false
        config.logger = Logger.new(File::NULL)
        config.active_job.queue_adapter = :wurk
        %s
      end
    end
  RUBY
  REPORT = <<~RUBY
    require 'json'
    Sidekiq.configure_server do |config|
      config.on(:startup) do
        specs = %s.filter_map do |name|
          spec = Gem.loaded_specs[name]
          [name, spec.version.to_s, File.realpath(spec.loaded_from)] if spec
        end
        warn "rails specs=\#{JSON.generate(specs)}"
        warn "startup rails=\#{defined?(Rails).inspect} active_support=\#{defined?(ActiveSupport).inspect}"
      end
    end
  RUBY
  WRAPPED_LINE = 'config.wurk.embed_in_web = true if config.respond_to?(:wurk)'
  WITH_RAILS = 'startup rails="constant"'
  WITHOUT_RAILS = 'startup rails=nil active_support=nil'

  def setup
    super
    @app = File.realpath(Dir.mktmpdir('wurk-app-kinds'))
    @log = File.join(@app, 'log')
  end

  def teardown
    ::Process.kill('KILL', -@pid) if @pid
  rescue Errno::ESRCH
    nil
  ensure
    FileUtils.remove_entry(@app)
    super
  end

  %w[wurk wurkswarm].each do |runner|
    define_method("test_#{runner}_boots_a_rack_app_without_rails") { assert_boots_a_rack_app(runner, []) }
    define_method("test_#{runner}_boots_a_rack_app_beside_unused_rails") { assert_boots_a_rack_app(runner, RAILS_GEMS) }
    define_method("test_#{runner}_prepares_rails_for_the_environment_file") { assert_prepares_rails(runner) }
    define_method("test_#{runner}_loads_the_file_it_was_given") { assert_loads_the_named_file(runner) }
    define_method("test_#{runner}_boots_a_wrapper_that_asks_first") { assert_boots_a_wrapper(runner) }
  end

  def test_the_line_for_a_wrapped_app_is_the_documented_one
    documented = File.readlines(File.join(ROOT, 'docs/running.md'), chomp: true)

    assert_includes documented.grep(/respond_to\?\(:wurk\)/), WRAPPED_LINE
  end

  private

  def assert_boots_a_rack_app(runner, gems)
    bundle(gems)
    write('config/application.rb', RACK_APPLICATION)
    write('config/environment.rb', "require_relative 'application'\n#{startup_report}")

    assert_includes boot(runner, './config/environment.rb'), WITHOUT_RAILS
  end

  def assert_prepares_rails(runner)
    bundle(RAILS_GEMS)
    write_rails_app('config.wurk.embed_in_web = true')

    assert_includes boot(runner, './config/environment.rb'), WITH_RAILS
  end

  # With a Rails app next door, whose names must not decide what is loaded.
  def assert_loads_the_named_file(runner)
    bundle(RAILS_GEMS)
    write_rails_app('')
    write('script/environment.rb', "warn 'script/environment.rb ran'\n#{startup_report}")
    output = boot(runner, './script/environment.rb')

    assert_includes output, 'script/environment.rb ran'
    assert_includes output, WITHOUT_RAILS
  end

  def assert_boots_a_wrapper(runner)
    bundle(RAILS_GEMS)
    write_rails_app(WRAPPED_LINE)
    write('worker.rb', "require_relative 'config/environment'\n")

    assert_includes boot(runner, './worker.rb'), WITH_RAILS
  end

  def write_rails_app(line)
    write('config/application.rb', format(RAILS_APPLICATION, line))
    write('config/environment.rb', "require_relative 'application'\nRails.application.initialize!\n#{startup_report}")
  end

  def startup_report
    format(REPORT, RAILS_COMPONENTS.inspect)
  end

  def write(path, body)
    FileUtils.mkdir_p(File.dirname(File.join(@app, path)))
    File.write(File.join(@app, path), body)
  end

  def bundle(gems)
    parent_specs = Bundler.load.specs.to_h { |spec| [spec.name, spec] }
    rails_specs = gems.map { |name| parent_specs.fetch(name) }
    @expected_rails_specs = rails_specs.map { |spec| [spec.name, spec.version.to_s, File.realpath(spec.loaded_from)] }
    rails_dependencies = rails_specs.map { |spec| rails_dependency(spec) }
    write('Gemfile', <<~RUBY)
      source 'https://rubygems.org'
      gem 'wurk', path: #{ROOT.inspect}, require: false
      #{rails_dependencies.join("\n")}
    RUBY
    output = IO.popen([env, 'bundle', 'install', '--local', '--quiet', { chdir: @app, err: %i[child out] }], &:read)

    assert_predicate ::Process.last_status, :success?, output
    assert_path_exists File.join(@app, 'Gemfile.lock')
  end

  def rails_dependency(spec)
    declaration = "gem '#{spec.name}', '= #{spec.version}', require: false"
    # Bundler's Git source is a Path source. Use the installed component's gemspec
    # directory so offline resolution never needs the parent's Git lock or cache.
    return declaration unless spec.source.is_a?(Bundler::Source::Path)

    "#{declaration}, path: #{File.dirname(File.realpath(spec.loaded_from)).inspect}"
  end

  # Everything the runner wrote, once it reached :startup and drained cleanly.
  def boot(runner, target)
    @pid = ::Process.spawn(env, RbConfig.ruby, '-rbundler/setup', File.join(ROOT, 'exe', runner), '-r', target,
                           chdir: @app, out: @log, err: %i[child out], pgroup: true)
    wait_until('the worker never started') { File.read(@log).include?('startup rails=') }
    ::Process.kill('TERM', @pid)
    wait_until('the worker never exited') { exited? }

    assert_predicate @status, :success?, File.read(@log)
    @pid = nil
    output = File.read(@log)
    specs = output.lines.find { |line| line.start_with?('rails specs=') }

    refute_nil specs, output
    assert_equal @expected_rails_specs, JSON.parse(specs.delete_prefix('rails specs='))
    output
  end

  # BUNDLE_LOCKFILE: Bundler 4 hands its own to every child process.
  def env
    path = Bundler.settings[:path]
    { 'BUNDLE_GEMFILE' => File.join(@app, 'Gemfile'), 'BUNDLE_LOCKFILE' => nil,
      'BUNDLE_PATH' => path && File.expand_path(path, ROOT), 'BUNDLE_APP_CONFIG' => File.join(@app, '.bundle'),
      'BUNDLER_SETUP' => nil, 'BUNDLE_FROZEN' => nil, 'BUNDLE_DEPLOYMENT' => nil,
      'RUBYOPT' => nil, 'RUBYLIB' => nil, 'COVERAGE' => nil, 'RAILS_ENV' => nil, 'RACK_ENV' => nil,
      'REDIS_URL' => Wurk::Test.redis_url, 'WURK_COUNT' => '1' }
  end

  def wait_until(message)
    deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + BOOT_TIMEOUT
    until yield
      expired = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) > deadline
      flunk("#{message}:\n#{File.read(@log)}") if expired || (exited? && !yield)

      sleep 0.05
    end
  end

  def exited?
    return true if @status

    @status = ::Process.wait2(@pid, ::Process::WNOHANG)&.last
    !@status.nil?
  end
end
