# frozen_string_literal: true

require_relative '../middleware'
require_relative '../job'
require_relative '../job_retry'

module Wurk
  module Middleware
    # Server middleware. Catches `Wurk::Job::Interrupted` raised by an
    # IterableJob mid-iteration (or any cooperatively-cancelled job),
    # re-pushes the job to its queue so it resumes from the persisted
    # cursor, and raises `Wurk::JobRetry::Skip` so the retry layer treats
    # this as a clean exit rather than an error.
    #
    # The reason for the interruption picks the end of the queue. The
    # fetcher's LMOVE pops from the RIGHT (tail). A job stopped by a
    # shutdown is RPUSHed there, so it is the next one fetched, ahead of
    # the backlog. One that paused itself (`max_iteration_runtime` used up,
    # `throw :abort, false`) is LPUSHed like a fresh enqueue: the backlog gets a turn.
    #
    # The job JSON is unchanged: cursor state lives in the `it-<jid>` HASH (see
    # IterableJob persistence), not in the payload. An `encrypt: true` job
    # is re-sealed before the push — Encryption::ServerMiddleware restores
    # the envelope on unwind, but a chain where it sits *outside* this
    # handler would otherwise hand us decrypted args (ent §4.3).
    #
    # Auto-registered at the top of the server chain when this file is
    # required. Top-of-chain is important: a downstream middleware must
    # not swallow the Interrupted before we see it.
    #
    # Spec: docs/target/sidekiq-free.md §10.3.
    class InterruptHandler
      include Wurk::Middleware::ServerMiddleware

      # One instance per chain entry, shared by every job (Middleware::Chain::Entry):
      # #call and its helpers keep their state in locals and write no ivar.
      def self.shared_instance? = true

      def call(_job_instance, job, queue)
        yield
      rescue Wurk::Job::Interrupted => e
        repush(job, queue, paused?(e) ? 'LPUSH' : 'RPUSH')
        raise Wurk::JobRetry::Skip
      end

      private

      # IterableJob is autoloaded, and the error that names it proves it is loaded.
      # Asked first, so that any other interruption leaves it unloaded.
      def paused?(error)
        Wurk.autoload?(:IterableJob).nil? && error.is_a?(Wurk::IterableJob::Paused)
      end

      def repush(job, queue, command)
        payload = Wurk.dump_json(Wurk::Encryption.seal(as_fetched(job)))
        redis_pool.with { |conn| conn.call(command, "queue:#{queue}", payload) }
      rescue RedisClient::Error, ConnectionPool::TimeoutError => e
        raise Wurk::JobRetry::RepushFailed, "interrupted #{job['class']} could not go back on its queue: " \
                                            "#{e.class}: #{e.message}"
      end

      # `perform` was given the hash's own arguments and may have changed them. The run
      # that resumes gets them as they were fetched, as a retry does. A job no Processor
      # runs (`perform_inline`) has only its hash.
      def as_fetched(job)
        payload = Wurk::Processor::WORK_STATE.dup.dig(Wurk::Component.tid, :payload)
        fetched = payload && Wurk.load_json(payload)
        return job unless fetched && fetched['jid'] == job['jid']

        job.merge('args' => fetched['args'])
      end
    end
  end
end

Wurk.configuration.server_middleware.prepend(Wurk::Middleware::InterruptHandler)

# Sidekiq exposes this middleware as `Sidekiq::Job::InterruptHandler`. Mirror
# that name onto `Wurk::Job` (aliased to `Sidekiq::Job` in compat) so the
# drop-in constant resolves. Spec: docs/target/sidekiq-free.md §10.3.
Wurk::Job::InterruptHandler = Wurk::Middleware::InterruptHandler
