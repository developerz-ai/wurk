# frozen_string_literal: true

require_relative '../test_helper'
require 'fileutils'
require 'tmpdir'

# The two files that step aside for a gem which Wurk replaces, with that gem active.
# Not parallelize_me!: Gem.loaded_specs belongs to the process.
class GemShimsTest < Wurk::Test::UnitCase
  LIB = File.expand_path('../../lib', __dir__)
  Spec = Struct.new(:full_gem_path)

  def test_sidekiq_cron_loads_the_gem_if_it_is_bundled
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, 'lib'))
      File.write(File.join(dir, 'lib/sidekiq-cron.rb'), "GemShimsTest.const_set(:LOADED, true)\n")

      with_gem('sidekiq-cron', Spec.new(dir)) { load File.join(LIB, 'sidekiq-cron.rb') }
    end

    assert self.class.const_defined?(:LOADED), 'the file of the gem was not loaded'
  end

  def test_sidekiq_unique_jobs_activated_after_wurk_is_refused
    error = assert_raises(LoadError) do
      with_gem(Wurk::UniqueJobsCompat::GEM, Spec.new('/none')) { load File.join(LIB, 'wurk/unique_jobs/sidekiq_unique_jobs.rb') }
    end

    assert_match(/Put the gem in the Gemfile/, error.message)
  end

  private

  def with_gem(name, spec)
    before = Gem.loaded_specs[name]
    Gem.loaded_specs[name] = spec
    yield
  ensure
    before ? Gem.loaded_specs[name] = before : Gem.loaded_specs.delete(name)
  end
end
