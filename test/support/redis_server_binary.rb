# frozen_string_literal: true

module Wurk
  module Test
    # For the tests that run a redis-server of their own, because they fill its memory
    # or stall it. WURK_REQUIRE_REDIS_SERVER, set by the CI jobs that install the
    # binary, turns the skip into a failure: there, a missing binary is a broken job.
    module RedisServerBinary
      def redis_server_binary
        ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).map { |dir| File.join(dir, 'redis-server') }
           .find { |path| File.executable?(path) }
      end

      def require_redis_server!
        return if redis_server_binary

        flunk 'redis-server is required in this job (WURK_REQUIRE_REDIS_SERVER)' if ENV['WURK_REQUIRE_REDIS_SERVER']

        skip 'needs a redis-server binary on PATH'
      end
    end
  end
end
