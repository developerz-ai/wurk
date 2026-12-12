# frozen_string_literal: true

require 'wurk'

module WurkTerminalRegistrationFixture
  class Failure < StandardError; end

  class Worker
    include Wurk::Worker

    sidekiq_options retry: false

    def perform(counter)
      Wurk.redis { |connection| connection.call('INCR', counter) }
      raise Failure, 'original terminal failure'
    end
  end
end
