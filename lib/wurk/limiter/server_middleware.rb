# frozen_string_literal: true

require_relative '../job_retry'

module Wurk
  module Limiter
    # Control signal raised after a job has been rescheduled: the limiter has
    # already re-enqueued it (via `Client.push` at `Time.now + backoff`), so
    # the run is *neither* a success nor a failure. Subclassing
    # `JobRetry::Skip` routes it through the existing "middleware re-pushed the
    # job — ack cleanly, book no retry" contract: the retrier re-raises it
    # untouched, the outer Batch middleware skips both acks (its `rescue
    # Handled` re-raises), and the Processor acks the UnitOfWork. Returning
    # normally instead would let the outer Batch onion ack success for a job
    # that never ran. Internal only — not part of the Sidekiq drop-in surface.
    class Rescheduled < Wurk::JobRetry::Skip; end

    # Catches OverLimit (and any class registered in `Limiter.config.errors`),
    # bumps `job['overrated']`, and decides what to do next:
    #
    #   * reschedule disabled (`reschedule: 0`) → re-raise so the normal
    #     retry/dead pipeline handles it (spec §1.2/§1.4 behaviour).
    #   * still under the cap → reschedule onto the same queue at
    #     `Time.now + backoff` via `Client.push`, then raise `Rescheduled` so
    #     the outcome is neither success nor failure (batch onion skips acks).
    #   * cap reached (`overrated >= reschedule`, default 20) → **poison
    #     brake** (#16): a job that's still rate-limited after N reschedules
    #     is saturating the limiter, so instead of dumping it into another
    #     25× retry loop we route it straight to the dead set tagged
    #     `rate_limited`, bumping `jobs.rate_limited` and firing death
    #     handlers. Bounded: termination at exactly `reschedule` attempts.
    class ServerMiddleware
      include Wurk::Middleware::ServerMiddleware

      # One instance per chain entry, shared by every job (Middleware::Chain::Entry):
      # #call keeps its state in locals and writes no ivar.
      def self.shared_instance? = true

      DEAD_REASON = 'rate_limited'

      def call(_worker, job, _queue)
        yield
      rescue StandardError => e
        raise unless over_limit?(e)

        handle_over_limit(job, e)
      end

      private

      def over_limit?(exc)
        Wurk::Limiter.config.errors.any? { |k| exc.is_a?(k) }
      end

      def handle_over_limit(job, exc)
        job['overrated'] = job.fetch('overrated', 0).to_i + 1
        limiter = exc.respond_to?(:limiter) ? exc.limiter : nil
        exc.job = job if exc.respond_to?(:job=)
        cap = reschedule_cap(limiter)

        raise exc if cap.zero? # rescheduling disabled → normal retry/dead pipeline
        return route_to_dead(job, exc) if job['overrated'] >= cap

        reschedule(job, exc, limiter)
      end

      # nil (a limiter built from its class, without the option) → the default 20.
      def reschedule_cap(limiter)
        return DEFAULT_RESCHEDULE unless limiter

        cap = limiter.options[:reschedule]
        cap.nil? ? DEFAULT_RESCHEDULE : cap
      end

      def reschedule(job, exc, limiter)
        backoff_proc = (limiter && limiter.options[:backoff]) || Wurk::Limiter.config.backoff
        delay = backoff_proc.call(limiter, job, exc).to_f
        later = as_fetched(job).merge('at' => ::Time.now.to_f + delay)
        let_go(job) unless put_back(job, later)
        raise Rescheduled
      end

      # Unbuffered, because this run is acked next and that removes the only other copy.
      # A push Redis refused is no failure of the job either: {JobRetry::RepushFailed}.
      def put_back(job, later)
        Wurk::Batch::Repush.push(job) { Wurk::Client::Buffered.unbuffered { Wurk::Client.new.push(later) } }
      rescue RedisClient::Error, ConnectionPool::TimeoutError => e
        raise Wurk::JobRetry::RepushFailed, "rate-limited #{job['class']} could not be rescheduled: " \
                                            "#{e.class}: #{e.message}"
      end

      # `perform` was given the job hash's own arguments and may have changed them before
      # the limiter refused it. They go back as they were fetched, like those of a retry.
      # A job no Processor runs (`perform_inline`) has only its hash.
      def as_fetched(job)
        payload = Wurk::Processor::WORK_STATE.dup.dig(Wurk::Component.tid, :payload)
        fetched = payload && Wurk.load_json(payload)
        return job unless fetched && fetched['jid'] == job['jid']

        job.merge('args' => fetched['args'])
      end

      # Client middleware halted the reschedule, and this run is about to be acked:
      # the job is gone. No set is left to try again from, so its batch gets what an
      # ack gets: the wait for a store that is down, then a report.
      def let_go(job)
        Wurk.logger.warn do
          "Client middleware halted the reschedule of #{job['class']} jid=#{job['jid']}; this push did not enqueue it"
        end
        Wurk::Batch.release_dropped(job, outage_budget: Wurk::Batch::Callbacks::STORE_OUTAGE_BUDGET)
      rescue StandardError => e
        Wurk.configuration.handle_exception(e, { context: "batch #{job['bid']}: releasing a dropped job",
                                                 jid: job['jid'] })
      end

      # Poison brake: stamp a clear reason, drop the job in the dead set, and end
      # the run as Dead: acked and not retried, but a failure in the counters and
      # the log, since the job never ran.
      def route_to_dead(job, exc)
        record = as_fetched(job).merge(
          'error_class' => exc.class.name,
          'error_message' => "#{DEAD_REASON}: #{exc.message} (overrated=#{job['overrated']})",
          'failed_at' => ::Process.clock_gettime(::Process::CLOCK_REALTIME, :millisecond)
        )
        Wurk::Metrics::Statsd.increment('jobs.rate_limited', tags: ["worker:#{job['class']}"])
        Wurk::DeadSet.new.kill(Wurk.dump_json(Wurk::Encryption.seal(record)), ex: exc)
        raise Wurk::JobRetry::Dead
      end
    end
  end
end
