# frozen_string_literal: true

# The soak's worker app: `wurkswarm -r bench/soak/app.rb`, and required by the
# producer for the job classes. SOAK_APP=dummy boots test/dummy first so the
# children carry a real Rails app's heap, not just Wurk's.
require File.expand_path('../../test/dummy/config/environment', __dir__) if ENV['SOAK_APP'] == 'dummy'
require 'wurk'
require 'wurk/unique_jobs'
require 'wurk/swarm'
require_relative 'ledger'
require_relative 'cron_slots'
require_relative 'cron_ledger'
require_relative 'leadership/worker'

Wurk::Swarm.prepend(WurkSoak::Leadership::Parent)
Wurk::Swarm::ChildBoot.prepend(WurkSoak::Leadership::Child)
Wurk::Lua::Loader.singleton_class.prepend(WurkSoak::Leadership::LuaReceipt)
at_exit { WurkSoak::Leadership::Evidence.finish_process if WurkSoak::Leadership::Evidence.enabled? }

module WurkSoak
  QUEUE = 'soak'

  def self.ledger? = ENV.key?('SOAK_LEDGER')

  def self.limiter
    @limiter ||= Wurk::Limiter.concurrent('soak', Integer(ENV.fetch('SOAK_LIMIT', '3')),
                                          wait_timeout: 1, lock_timeout: 30, backoff: ->(*) { 1 })
  end

  module WorkerExitLedger
    private

    def on_child_exit(pid, status)
      # The parent's wait result predates reclaiming this child's private queues.
      if status.is_a?(::Process::Status) && status.pid == pid && WurkSoak.ledger?
        Ledger.record('child_reaped', pid, 'worker')
      end
      super
    end
  end

  module CallbackEnqueueLedger
    def push(item)
      return super unless item['class'] == 'Wurk::Batch::CallbackJob' && WurkSoak.ledger?

      producer_jid = Wurk::Context.current[:jid]
      return super unless producer_jid

      bid, _target, event = item.fetch('args')
      jid = item['jid'] || SecureRandom.hex(12)
      # The callback body will confirm acceptance even if this process dies
      # before the client returns.
      Ledger.record('cb_enqueue_attempt', jid, event, "#{bid}|#{producer_jid}")
      super(item.merge('jid' => jid))
    end
  end

  # Innermost server middleware: `run` before perform, `done` once perform
  # returned. A raise (retry, limiter reschedule, iterable interruption) writes
  # no `done`. SOAK_LOSSY=N swallows about 1 in N jobs without running them, so
  # they are ACKed and gone: the ledger must call those lost (the harness
  # self-test, plan 102/09 T1).
  class LedgerMiddleware
    def initialize
      @lossy = Integer(ENV.fetch('SOAK_LOSSY', '0'))
    end

    def call(_worker, job, _queue)
      kind = KINDS[job['class']]
      return yield unless kind && WurkSoak.ledger?

      jid = job['jid']
      return Ledger.record('drop', jid, kind) if @lossy.positive? && rand(@lossy).zero?

      attempt = SecureRandom.hex(12) if %w[native_until native_runtime].include?(kind)
      Ledger.record('body_start', attempt, kind, "#{job.fetch('lock_digest')}|#{jid}") if attempt
      Ledger.record('run', jid, kind)
      Ledger.record('cron_run', jid, 'cron', job.fetch('args').fetch(1)) if kind == 'cron'
      yield
      Ledger.record('done', jid, kind)
    ensure
      Ledger.record('body_finish', attempt, kind, "#{job.fetch('lock_digest')}|#{jid}") if attempt
    end
  end

  # Batch :success bodies. A child records its parent so the verdict can check
  # child-before-parent ordering.
  class Callbacks
    def on_success(status, _options)
      return unless WurkSoak.ledger?

      Ledger.record('cb', status.bid, 'success', "#{status.parent_bid || '-'}|#{Wurk::Context.current.fetch(:jid)}")
    end
  end

  module Work
    def perform(millis, *)
      sleep(millis / 1000.0) if millis.positive?
    end
  end

  class PlainJob
    include Sidekiq::Job
    include Work

    sidekiq_options queue: QUEUE
  end

  class ScheduledJob
    include Sidekiq::Job
    include Work

    sidekiq_options queue: QUEUE
  end

  class TrackedJob
    include Sidekiq::Job
    include Work

    sidekiq_options queue: QUEUE, track: true
  end

  class BatchJob
    include Sidekiq::Job
    include Work

    sidekiq_options queue: QUEUE
  end

  class CronJob
    include Sidekiq::Job
    include Work

    sidekiq_options queue: QUEUE
  end

  # args: [millis, key] — the key is what the lock dedupes on.
  class UniqueJob
    include Sidekiq::Job
    include Work

    sidekiq_options queue: QUEUE, unique_for: 600
  end

  # Only the native runtime workload uses this supported client override.
  # A reschedule returns a fresh jid: record its acceptance before retiring its predecessor.
  class RescheduleClient < Wurk::Client
    def push(item)
      predecessor = Wurk::Context.current.fetch(:jid) if item['rescheduled']
      jid = super
      if predecessor && jid && WurkSoak.ledger?
        Ledger.record('push', jid, 'native_runtime')
        Ledger.record('handoff', predecessor, 'native_runtime', jid)
      end
      jid
    end
  end

  class NativeUntilJob
    include Sidekiq::Job
    include Work

    sidekiq_options queue: QUEUE, lock: :until_executed, on_conflict: :reject,
                    lock_ttl: 60, lock_args_method: ->(args) { [args.last] }
  end

  class NativeRuntimeJob
    include Sidekiq::Job
    include Work

    sidekiq_options queue: QUEUE, lock: :while_executing, on_conflict: :reschedule,
                    lock_ttl: 60, lock_timeout: 0, schedule_in: 1,
                    lock_args_method: ->(args) { [args.last] }, client_class: RescheduleClient
  end

  class NoRetryJob
    include Sidekiq::Job
    include Work

    sidekiq_options queue: QUEUE, retry: false

    def perform(*)
      super
      Ledger.record('commit', jid, 'no_retry') if WurkSoak.ledger?
    end
  end

  # Fails its first attempt, then succeeds from the retry set.
  class RetryJob
    include Sidekiq::Job

    sidekiq_options queue: QUEUE, retry: 5
    sidekiq_retry_in { 1 }

    class Flake < StandardError; end

    def perform(millis)
      first = Wurk.redis { |c| c.call('SET', "soak-retry:#{jid}", '1', 'NX', 'EX', 3600) }
      raise Flake, 'first attempt fails on purpose' if first

      sleep(millis / 1000.0) if millis.positive?
    end
  end

  class LimitedJob
    include Sidekiq::Job

    sidekiq_options queue: QUEUE

    def perform(millis)
      WurkSoak.limiter.within_limit { sleep(millis / 1000.0) }
    end
  end

  # args: [items, millis per item]
  class IterableJob
    include Sidekiq::Job
    include Wurk::IterableJob

    sidekiq_options queue: QUEUE

    def build_enumerator(items, _millis, cursor:) = array_enumerator(Array.new(items) { |i| i }, cursor: cursor)

    def each_iteration(_item, _items, millis)
      sleep(millis / 1000.0)
    end
  end

  KINDS = {
    PlainJob => 'plain', ScheduledJob => 'scheduled', RetryJob => 'retry', UniqueJob => 'unique',
    LimitedJob => 'limited', IterableJob => 'iterable', BatchJob => 'batch', CronJob => 'cron',
    TrackedJob => 'tracked', NativeUntilJob => 'native_until', NativeRuntimeJob => 'native_runtime',
    NoRetryJob => 'no_retry'
  }.transform_keys(&:name).freeze
end

Wurk::Swarm.prepend(WurkSoak::WorkerExitLedger)
Wurk::Client.prepend(WurkSoak::CallbackEnqueueLedger)
Wurk::Cron::Poller.prepend(WurkSoak::CronPollerLedger)
Wurk::Cron::Loop.prepend(WurkSoak::CronJobSlot)
Sidekiq::Enterprise.unique!

Wurk.configure_client do |config|
  config.client_middleware { |chain| chain.add Wurk::UniqueJobs::Middleware::Client }
end

Wurk.configure_server do |config|
  config.client_middleware { |chain| chain.add Wurk::UniqueJobs::Middleware::Client }
  config.server_middleware { |chain| chain.add Wurk::UniqueJobs::Middleware::Server }
  config.server_middleware { |chain| chain.add WurkSoak::LedgerMiddleware }
  if ENV['SOAK_CRON'] == '1'
    config.periodic do |mgr|
      mgr.grace = ENV.fetch('SOAK_CRON_GRACE', Wurk::Cron::MISSED_TICK_THRESHOLD)
      mgr.register('* * * * *', 'WurkSoak::CronJob', queue: WurkSoak::QUEUE, args: [0])
    end
  end
end
