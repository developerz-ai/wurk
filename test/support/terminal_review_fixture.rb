# frozen_string_literal: true

require 'wurk'
require_relative '../../lib/wurk/batch/terminal_discovery'
module WurkTerminalReviewFixture
  class SuccessWorker
    include Wurk::Job

    sidekiq_options retry: false
    def perform(_generation, counter)
      Wurk.redis { |conn| conn.call('INCR', counter) }
    end
  end

  class ReadFailureWorker
    include Wurk::Job

    sidekiq_options retry: false
    def perform(_generation, counter)
      Wurk.redis { |conn| conn.call('INCR', counter) }
      raise RedisClient::ReadTimeoutError, 'synthetic body storage failure'
    end
  end
end
