# frozen_string_literal: true

require_relative '../middleware'
require_relative '../lua'
require_relative '../job'
require_relative '../job_retry'
require_relative '../skipped_job_locks'
require_relative 'callbacks'

module Wurk
  class Batch
    # Server middleware. Runs around `perform` for any job carrying a `bid`.
    # On success → BATCH_ACK_SUCCESS → when that drains the batch, fire its
    # callbacks (Callbacks.maybe_fire).
    #
    # On a job raising (and thus heading to retry), records a transient
    # failure → BATCH_ACK_FAILED → the jid joins `b-<bid>-failed` and
    # `failures` reflects the count of currently-failing jobs. A later
    # successful retry clears it; a terminal death moves it to `b-<bid>-died`.
    # Clean handled exits (JobRetry::Skip — from the interrupt handler or a
    # Limiter::Rescheduled re-enqueue — and cooperative IterableJob
    # interruption) are re-raised as neither success nor failure, and so is the
    # JobRetry::RepushFailed of a limiter whose re-enqueue Redis refused.
    #
    # The success ack runs outside the job's rescue: once `perform` returned,
    # nothing the batch bookkeeping raises may be mistaken for the job failing,
    # or a job that already did its work is retried and runs twice. The ack
    # itself is retried in-process; when Redis stays unreachable it raises and
    # the Processor hands the ack to FinishedJobCleanup, which sends it once
    # Redis answers, without running the job again. The fire after it never raises: it is
    # re-driven in-process and then reported to the error handlers. Both wait
    # out a store that is not serving (Callbacks::STORE_OUTAGE_BUDGET): once
    # this job is ACKed nothing re-drives a fire that gave up.
    #
    # Invalidated batches short-circuit: the job is skipped without
    # raising — counts as a "success" for batch purposes per spec §12.
    # A callback job is never skipped: it rides in its *parent* batch (see
    # Callbacks), and a cancelled parent must not swallow a child's callback.
    #
    # Death handling lives in Wurk::Batch::DeathHandler (registered as a
    # config death_handler) because death is signalled from the retry layer,
    # not from this middleware's rescue path.
    class ServerMiddleware
      include Wurk::Middleware::ServerMiddleware

      # One instance per chain entry, shared by every job (Middleware::Chain::Entry):
      # #call keeps its state in locals and writes no ivar.
      def self.shared_instance? = true

      CALLBACK_JOB = 'Wurk::Batch::CallbackJob'

      # The middleware this one must stay OUTSIDE of — the ordering anchor
      # `Chain#add` consults before appending.
      #
      # Expiry SKIPS an expired job by returning without yielding: inside the
      # batch onion the batch's `ack_success` never runs, the batch's pending
      # never drops and the batch never completes. The Limiter turns an
      # over-limit job into a `Limiter::Rescheduled` (a JobRetry::Skip): inside
      # the batch onion the batch's generic `rescue StandardError` books a
      # spurious failure for a job that never ran.
      #
      # A plain `add` appends, so re-registering this middleware (a
      # `configure_server` block, a test helper) would move it inside both and
      # break the batch's accounting. The anchor keeps it outside.
      #
      # Resolved at call time, not at load time: Expiry is loaded after this
      # file (lib/wurk.rb), so naming the constant here would raise NameError.
      def self.outer_of
        anchors = []
        anchors << Wurk::Middleware::Expiry if defined?(Wurk::Middleware::Expiry)
        anchors << Wurk::Limiter::ServerMiddleware if defined?(Wurk::Limiter::ServerMiddleware)
        anchors
      end

      def call(_worker, job, _queue, &)
        bid = job['bid']
        return yield unless bid

        jid = job['jid']
        completed = job['class'] == CALLBACK_JOB &&
                    redis_pool.with { |conn| conn.call('HGET', "b-#{bid}", "_wurk_cb_done:#{jid}") } == '1'
        if cancelled?(job, bid)
          SkippedJobLocks.release(job, pool: redis_pool, config: config)
        elsif !completed
          run(bid, jid, &)
        end
        ack_success(bid, jid, **success_authority(job, bid, jid))
      end

      private

      # A handled/skip exit — including a Limiter::Rescheduled, where the
      # limiter already re-enqueued the job (Rescheduled < JobRetry::Skip <
      # Handled) — or a cooperative interruption is *neither* success nor
      # failure: re-raise it untouched, acking neither. So is a re-enqueue that
      # failed (RepushFailed): the Processor requeues that job. Any other
      # exception means the job failed and will retry (or eventually die):
      # record it before re-raising.
      def run(bid, jid)
        yield
      rescue Wurk::JobRetry::Handled, Wurk::JobRetry::RepushFailed, Wurk::Job::Interrupted
        raise
      rescue StandardError
        ack_failed(bid, jid)
        raise
      end

      def cancelled?(job, bid) = job['class'] != CALLBACK_JOB && invalidated?(bid)

      def invalidated?(bid)
        redis_pool.with { |conn| conn.call('HGET', "b-#{bid}", 'invalidated') } == '1'
      end

      # A jid that was no longer live (`removed == 0`) is a re-run — most
      # often a job reclaimed after a SIGKILL that landed between this ack and
      # the fire. It still goes through the gate with the batch's current
      # state: if the batch is drained, the dead run's fire may never have
      # happened, and the callback markers absorb it if it did.
      def success_authority(job, bid, jid)
        receipt = job.instance_variable_get(:@wurk_terminal_receipt)
        return {} unless receipt
        unless receipt.is_a?(TerminalDiscovery::Receipt) && receipt.bid == bid && receipt.jid == jid
          raise ArgumentError, 'terminal success receipt names another delivery'
        end

        { generation: receipt.generation }
      end

      def ack_success(bid, jid, **authority)
        _removed, pending, live, kids = Callbacks.retrying(outage_budget: Callbacks::STORE_OUTAGE_BUDGET) do
          redis_pool.with { |conn| Batch.ack_success(conn, bid, jid, **authority) }
        end
        fire(bid, pending, live, kids)
      end

      def fire(bid, pending, live, kids)
        Callbacks.retrying(outage_budget: Callbacks::STORE_OUTAGE_BUDGET) do
          Callbacks.maybe_fire(bid, pending: pending, live: live, kids: kids)
        end
      rescue StandardError => e
        error_config.handle_exception(e, { context: "batch #{bid}: firing callbacks after ack", bid: bid })
      end

      # `config` is a Configuration or a Capsule; only the former reports.
      def error_config
        config.respond_to?(:handle_exception) ? config : config.config
      end

      def ack_failed(bid, jid)
        redis_pool.with do |conn|
          Wurk::Lua::Loader.eval_cached(
            conn,
            :batch_ack_failed,
            keys: ["b-#{bid}", "b-#{bid}-failed", "b-#{bid}-jids"],
            argv: [jid, Batch::DEFAULT_EXPIRY_SECONDS]
          )
        end
      rescue ::RedisClient::Error, ::ConnectionPool::TimeoutError => e
        # JobRetry still needs the original exception for retry and death policy.
        error_config.handle_exception(e, { context: "batch #{bid}: recording failed job", bid: bid, jid: jid })
      end
    end
  end
end

# Auto-registered on the global server chain. The `outer_of` anchor above
# keeps this middleware outside Expiry and the Limiter wherever it is
# registered again later; this registration itself appends as usual, because
# neither anchor is registered in the chain yet.
Wurk.configuration.server_middleware.add(Wurk::Batch::ServerMiddleware)
