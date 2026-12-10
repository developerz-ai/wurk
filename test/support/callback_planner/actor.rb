# frozen_string_literal: true

require 'wurk'
require 'wurk/batch/callback_recovery/discovery'
require 'json'
require 'logger'
require_relative 'workers'
require_relative 'faults'
url = ENV.fetch('REDIS_URL')
raise 'nonzero test Redis DB required' unless URI(url).path.match?(%r{\A/(?:[1-9]|1[0-5])\z})

Wurk.configuration.redis = { url: url }
Wurk.configuration.logger = Logger.new(IO::NULL)
Wurk.configuration.client_middleware.add(PlannerProofMiddleware)
Wurk::Client.reliable_push! if ENV['RELIABLE_PUSH'] == '1'
namespace = ENV.fetch('PROOF_NAMESPACE')
client = RedisClient.config(url: url).new_client
begin
  case ARGV.fetch(0)
  when 'seed'
    options = { 'sink' => namespace, 'probe' => "#{namespace}:prepared", 'amount_cents' => 12_345_678_901_234_567,
                'label' => 'λ😀' }
    client.call('SET', "#{namespace}:body", '0')
    client.call('SET', "#{namespace}:prepared", '0')
    enroll = lambda do |batch|
      client.call('HSET', "b-#{batch.bid}", '_wurk_ack_protocol', 'success-v1', '_wurk_callback_protocol', 'v1',
                  '_wurk_callback_planner', 'v1', '_wurk_callback_revision', '0')
    end
    build = lambda do |opts|
      value = Wurk::Batch.new
      value.callback_queue = "#{namespace}:callbacks"
      value.on(:complete, PlannerProofCallback, opts)
      value.on(:success, PlannerProofCallback, opts)
      value
    end
    parent = nil
    batch = nil
    if ENV['NESTED'] == '1'
      parent = build.call(options.merge('sink' => "#{namespace}:parent"))
      parent.jobs do
        enroll.call(parent)
        batch = build.call(options)
        batch.jobs do
          enroll.call(batch)
          PlannerProofBody.set(queue: "#{namespace}:body").perform_async("#{namespace}:body")
        end
      end
    else
      batch = build.call(options)
      batch.jobs do
        enroll.call(batch)
        PlannerProofBody.set(queue: "#{namespace}:body").perform_async("#{namespace}:body")
      end
    end
    client.call('ZREM', 'batches', batch.bid)
    client.call('ZREM', 'batches', parent.bid) unless parent.nil?
    puts JSON.generate(bid: batch.bid, parent: parent&.bid)
  when 'perform'
    source = ENV.fetch('SOURCE_BID')
    Wurk::Batch::Callbacks.singleton_class.prepend(Module.new do
      define_method(:maybe_fire) do |bid, **state|
        return if ENV['SKIP_CALLBACK_FIRE'] == '1' && bid == source

        if bid == source && state.fetch(:live).zero? && state.fetch(:kids).zero? && !@proof_paused
          @proof_paused = true
          $stdout.puts('ACK_READY')
          $stdout.flush
          raise 'missing controlled release' unless $stdin.gets == "CONTINUE\n"
        end
        super(bid, **state)
      end
    end)
    capsule = Wurk::Capsule.new("planner-body-#{Process.pid}", Wurk.configuration)
    capsule.queues = ["#{namespace}:body"]
    capsule.fetcher = Wurk::Fetcher::Reliable.new(capsule)
    Wurk::Processor.new(capsule).process_one
    capsule.fetcher.flush_pending_acks
    puts JSON.generate(done: true, pid: Process.pid)
    $stdout.flush
  when 'discover'
    scanner = Wurk::Batch::CallbackRecovery::Discovery.new(pool: Wurk.configuration.redis_pool,
                                                           checkpoint: "#{namespace}:checkpoint")
    32.times { scanner.call(limit: 4) }
    result = { callbacks: client.call('LLEN', "queue:#{namespace}:callbacks"),
               body: client.call('GET', "#{namespace}:body"),
               prepared: client.call('GET', "#{namespace}:prepared") }
    puts JSON.generate(result)
  when 'plan_once'
    planner = Wurk::Batch::CallbackRecovery::Planner.new(pool: Wurk.configuration.redis_pool)
    state = planner.call(ENV.fetch('SOURCE_BID'))
    puts JSON.generate(state: state.to_s)
  when 'reopen'
    batch = Wurk::Batch.new(ENV.fetch('SOURCE_BID'))
    batch.jobs { PlannerProofBody.set(queue: "#{namespace}:body").perform_async("#{namespace}:body") }
    puts JSON.generate(pending: client.call('HGET', "b-#{batch.bid}", 'pending'))
  when 'callbacks'
    capsule = Wurk::Capsule.new("planner-callback-#{Process.pid}", Wurk.configuration)
    capsule.queues = ["#{namespace}:callbacks"]
    capsule.fetcher = Wurk::Fetcher::Reliable.new(capsule)
    processor = Wurk::Processor.new(capsule)
    processed = 0
    while client.call('LLEN', "queue:#{namespace}:callbacks").positive? && processed < 64
      processor.process_one
      processed += 1
    end
    capsule.fetcher.flush_pending_acks
    if client.call('LLEN', "queue:#{namespace}:callbacks").positive?
      raise 'synthetic callback graph exceeded its bounded driver'
    end

    result = { complete: client.call('GET', "#{namespace}:complete"),
               success: client.call('GET', "#{namespace}:success"),
               body: client.call('GET', "#{namespace}:body"),
               prepared: client.call('GET', "#{namespace}:prepared") }
    if ENV['NESTED'] == '1'
      result[:parent_complete] = client.call('GET', "#{namespace}:parent:complete")
      result[:parent_success] = client.call('GET', "#{namespace}:parent:success")
    end
    puts JSON.generate(result)
  else
    raise 'unknown synthetic phase'
  end
ensure
  client.close
end
