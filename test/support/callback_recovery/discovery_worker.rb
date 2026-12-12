# frozen_string_literal: true

require 'wurk'
require 'wurk/batch/callback_recovery/discovery'
require 'json'
require 'uri'
require 'logger'
url, key, limit = ARGV
raise 'nonzero test Redis DB required' unless URI.parse(url).path.match?(%r{\A/(?:[1-9]|1[0-5])\z})

Wurk.configuration.redis = { url: url }
Wurk.configuration.logger = Logger.new(IO::NULL)
if ENV['CRASH_AFTER_RECOVER'] == '1'
  Wurk::Batch::CallbackRecovery.prepend(Module.new do
    def recover(key)
      super
      Process.exit!(73)
    end
  end)
end
pool = Wurk.configuration.redis_pool
scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: pool, checkpoint: key)
result = scanner.call(limit: Integer(limit))
puts JSON.generate(pid: Process.pid, visited: result.visited, recovered: result.recovered, malformed: result.malformed)
