# frozen_string_literal: true

require_relative '../test_helper'
require 'fileutils'
require 'json'
require 'rbconfig'
require 'tmpdir'

# `config.wurk.embed_in_web = true` in config/application.rb, as docs/running.md
# gives it, configures the web process. The same file is loaded by every runner,
# which never loads the railtie that defines `config.wurk`, so the line itself
# used to stop the worker from booting. test/dummy cannot show this: it requires
# wurk/rails by name.
class RailsConfigRunnersTest < Wurk::Test::UnitCase
  ROOT = File.expand_path('../..', __dir__)
  DOCUMENTED_LINE = 'config.wurk.embed_in_web = true'
  BOOT_TIMEOUT = 60

  def setup
    super
    @app = Dir.mktmpdir('wurk-rails-config')
    @probe = File.join(@app, 'probe.json')
    @log = File.join(@app, 'log')
    write_app
  end

  def teardown
    ::Process.kill('KILL', -@pid) if @pid
  rescue Errno::ESRCH
    nil
  ensure
    FileUtils.remove_entry(@app)
    super
  end

  def test_the_documented_line_is_the_one_tested
    assert_includes File.read(File.join(ROOT, 'docs/running.md')), DOCUMENTED_LINE
  end

  { 'wurk' => %w[wurk -r .], 'wurk_with_the_environment_file' => %w[wurk -r ./config/environment.rb],
    'wurkswarm' => %w[wurkswarm -r .] }.each do |name, command|
    define_method("test_#{name}_boots_and_loads_no_engine") do
      spawn_runner(command)
      wait_until('the worker never booted') { File.read(@log).include?('startup ran') }
      ::Process.kill('TERM', @pid)

      assert_predicate wait_for_exit, :success?, File.read(@log)
      assert_booted_without_the_engine
    end
  end

  { 'boot_check' => [], 'boot_check_as_wurk' => %w[--runner wurk] }.each do |name, flags|
    define_method("test_#{name}_passes_and_loads_no_engine") do
      spawn_runner(['wurk', 'boot-check', '-r', '.', *flags])

      assert_predicate wait_for_exit, :success?, File.read(@log)
      assert_booted_without_the_engine
    end
  end

  private

  def assert_booted_without_the_engine
    expected = { 'embed_in_web' => true, 'engine' => false, 'railtie' => false, 'adapter' => 'WurkAdapter' }

    assert_equal expected, JSON.parse(File.read(@probe))
  end

  def write_app
    FileUtils.mkdir_p(File.join(@app, 'config'))
    File.write(File.join(@app, 'config/environment.rb'), <<~RUBY)
      require_relative 'application'
      Rails.application.initialize!
    RUBY
    File.write(File.join(@app, 'config/application.rb'), <<~RUBY)
      require 'rails'
      require 'active_job/railtie'
      Bundler.require(:default)

      class RailsConfigProbe < Rails::Application
        config.root = File.expand_path('..', __dir__)
        config.eager_load = false
        config.logger = Logger.new(File::NULL)
        config.active_job.queue_adapter = :wurk
        #{DOCUMENTED_LINE}

        config.after_initialize do |app|
          File.write(File.join(app.root, 'probe.json'), JSON.generate(
            embed_in_web: app.config.wurk.embed_in_web, engine: Wurk.const_defined?(:Engine, false),
            railtie: Wurk.const_defined?(:Railtie, false),
            adapter: ActiveJob::Base.queue_adapter.class.name.split('::').last
          ))
        end
        Wurk.configure_server { |config| config.on(:startup) { warn 'startup ran' } }
      end
    RUBY
  end

  def spawn_runner(command)
    binary, *args = command
    env = { 'REDIS_URL' => Wurk::Test.redis_url, 'BUNDLE_GEMFILE' => File.join(ROOT, 'Gemfile'), 'WURK_COUNT' => '1',
            'COVERAGE' => nil, 'RAILS_ENV' => nil, 'RACK_ENV' => nil }
    @pid = ::Process.spawn(env, RbConfig.ruby, '-rbundler/setup', File.join(ROOT, 'exe', binary), *args,
                           chdir: @app, out: @log, err: %i[child out], pgroup: true)
  end

  def wait_until(message)
    deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + BOOT_TIMEOUT
    until yield
      expired = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) > deadline
      flunk("#{message}:\n#{File.read(@log)}") if expired || exited?

      sleep 0.05
    end
  end

  def exited?
    _, status = ::Process.wait2(@pid, ::Process::WNOHANG)
    @status = status if status
    !@status.nil?
  end

  def wait_for_exit
    wait_until('the process never exited') { break if exited? }
    @pid = nil
    @status
  end
end
