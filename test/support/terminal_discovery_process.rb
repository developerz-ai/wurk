# frozen_string_literal: true

require_relative 'terminal_discovery_fixture'
require 'json'

url, queue, journal, mode = ARGV
config = Wurk.configuration
config.redis = { url: url }
config.logger = Logger.new(IO::NULL)
capsule = config.default_capsule
capsule.queues = [queue]
capsule.fetcher = Wurk::Fetcher::Reliable.new(capsule)
discovery = Wurk::Batch::TerminalDiscovery
cohort = discovery::Cohort.new(job_class: WurkTerminalDiscoveryFixture::ProtocolWorker)
store = discovery::Store.new(capsule: capsule, journal: journal)
config.death_handlers.replace([
                                discovery::Producer.new(store: store, cohort: cohort),
                                ->(*) { Process.exit!(42) if mode == 'accepted' }
                              ])
config.server_middleware do |chain|
  chain.add Wurk::Batch::ServerMiddleware
  chain.prepend discovery::ReplayGuard, store, cohort
end

if mode == 'scan'
  puts JSON.generate(discovery::Scanner.new(store: store).call)
else
  processor = Wurk::Processor.new(capsule)
  processor.process_one
  capsule.fetcher.flush_pending_acks
  reconcile = Wurk::Fetcher::SelfReconcile.new(config, confirm: 0)
  puts JSON.generate('held' => !processor.instance_variable_get(:@terminal_registration).nil?,
                     'private_queue' => Wurk::Fetcher::Reliable.private_queue_name(Wurk::Keys.queue(queue)),
                     'reconcile' => [reconcile.sweep, reconcile.sweep])
  $stdout.flush
  $stdin.read
end
