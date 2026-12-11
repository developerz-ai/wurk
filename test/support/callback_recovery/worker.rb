# frozen_string_literal: true

require 'wurk'
require 'json'
require 'uri'
require 'logger'
require_relative 'workers'
url, queue, count = ARGV
raise 'nonzero test Redis DB required' unless URI.parse(url).path.match?(%r{\A/(?:[1-9]|1[0-5])\z})

Wurk.configuration.redis = { url: url }
Wurk.configuration.logger = Logger.new(IO::NULL)
config = Wurk.configuration
capsule = Wurk::Capsule.new("callback-replay-#{Process.pid}", config)
capsule.queues = [queue]
capsule.fetcher = Wurk::Fetcher::Reliable.new(capsule)
if ENV['CRASH_CALLBACK_ACK'] == '1'
  Wurk::Lua::Loader.singleton_class.prepend(Module.new do
    def eval_cached(conn, name, keys:, argv:)
      if name == :batch_ack_success && !conn.call('HGET', keys.first, "_wurk_cb_registered:#{argv.first}").nil?
        injection = "error('injected callback ACK commit crash')\n"
        injection += '    -- wurk-success-ack-committed:'
        script = Wurk::Lua::SCRIPTS.fetch(name).sub('-- wurk-success-ack-committed:', injection)
        begin
          conn.call('EVAL', script, keys.size, *keys, *argv)
        rescue RedisClient::CommandError => e
          raise unless e.message.include?('injected callback ACK commit crash')

          Process.exit!(74)
        end
      end
      super
    end
  end)
end
processor = Wurk::Processor.new(capsule)
count.to_i.times { processor.process_one }
capsule.fetcher.flush_pending_acks
puts JSON.generate(pid: Process.pid, processed: count.to_i)
