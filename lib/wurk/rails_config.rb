# frozen_string_literal: true

module Wurk
  # Defines the host-facing `config.wurk`, so `config.wurk.embed_in_web = true`
  # works in config/application.rb. Rails keeps railtie options in one store that
  # every configuration object reads, so this needs no Railtie of our own: the
  # railtie calls it at load, and the CLI, which never loads the railtie, before
  # the app's config/application.rb runs. The runners ignore the options; the
  # file that sets them is the one the web process shares.
  module RailsConfig
    def self.define
      require 'active_support/ordered_options'

      config = ::Rails::Railtie::Configuration.new
      config.wurk = ::ActiveSupport::OrderedOptions.new unless config.respond_to?(:wurk)
    end
  end
end
