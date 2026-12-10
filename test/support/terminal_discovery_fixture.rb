# frozen_string_literal: true

require 'wurk'
require_relative '../../lib/wurk/batch/terminal_discovery'

module WurkTerminalDiscoveryFixture
  class Failure < StandardError; end

  class ProtocolWorker
    include Wurk::Worker

    sidekiq_options retry: false

    def perform(_generation, counter, refusal = nil)
      count = Wurk.redis { |connection| connection.call('INCR', counter) }
      if refusal && count == 1
        Wurk.redis do |connection|
          connection.call('SET', refusal, 'synthetic registration refusal')
        end
      end
      raise Failure, 'original protocol failure'
    end
  end

  class LegacyWorker
    include Wurk::Worker

    sidekiq_options retry: false

    def perform(counter)
      Wurk.redis { |connection| connection.call('INCR', counter) }
      raise Failure, 'original legacy failure'
    end
  end
end
