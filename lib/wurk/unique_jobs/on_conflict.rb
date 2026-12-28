# frozen_string_literal: true

module Wurk
  module UniqueJobs
    # What happens to a job that meets a lock held by another: `on_conflict:`,
    # one strategy, or `{ client: ..., server: ... }`.
    module OnConflict
      class Strategy
        include Logging
        include Reflectable

        attr_reader :item
        # The jid that has the lock, set before #call (Wurk only; see Locksmith#holder).
        attr_accessor :holder

        def initialize(item, _redis_pool = nil)
          @item = item
        end

        def call = raise(NotImplementedError, 'needs to be implemented in child class')
        def replace? = false
      end

      # No `on_conflict:`: the duplicate is dropped without a word.
      class NullStrategy < Strategy
        def call; end
      end

      class Log < Strategy
        def call
          log_info("Skipping job with id (#{item[JID]}) because lock_digest: (#{item[LOCK_DIGEST]}) already exists " \
                   "(#{job_details(item, holder)})")
        end
      end

      class Raise < Strategy
        def call = raise(Conflict.new(item, holder))
      end

      # The duplicate goes to the dead set, without death handlers: those would
      # release the digest, which is the holder's lock.
      class Reject < Strategy
        def call
          log_info { "Adding dead #{item[CLASS]} job #{item[JID]}" }
          Wurk::DeadSet.new.kill(Wurk.dump_json(item), notify_failure: false)
        end
      end

      # Pushes the job again `schedule_in` seconds out (option, default 5), with
      # `rescheduled` so the client middleware lets that push through unlocked.
      class Reschedule < Strategy
        include JobOptions

        def initialize(item, redis_pool = nil)
          super
          self.job_class = item[CLASS]
        end

        def call
          unless sidekiq_job_class?
            log_dropped('its class is not a job class loaded in this process')
            return reflect(:unknown_sidekiq_worker, item)
          end

          jid = job_class.set(queue: item[QUEUE].to_sym, RESCHEDULED => true).perform_in(schedule_in, *item[ARGS])
          log_dropped('client middleware halted the push') unless jid
          reflect(jid ? :rescheduled : :reschedule_failed, item)
        end

        def schedule_in = job_class.get_sidekiq_options['schedule_in'] || 5

        private

        # No retry, no death handler and no return value tells anyone.
        def log_dropped(reason)
          log_warn("Could not reschedule job with id (#{item[JID]}), so it is dropped: #{reason} " \
                   "(#{job_details(item, holder)})")
        end
      end

      # Deletes the queued, scheduled or retrying job that holds the digest and
      # its lock, then lets this push take the lock in its place.
      #
      # One atomic script does it, as in the gem, while the lists are short. It
      # reads every entry before the holder, about 1us each with small payloads
      # and 8us at 2 KB, and nothing else runs on the server meanwhile: 100k
      # queued jobs stopped it for a second per duplicate push. Past
      # ATOMIC_ENTRIES the same search goes a window per call. A job that moves
      # behind the search between two calls (a retry coming due after its queue was
      # read) is then missed, as a job already running is: it stays, and this
      # push is dropped.
      class Replace < Strategy
        ATOMIC_ENTRIES = 2_000
        # The atomic script's answer for "too many".
        DECLINED = 0

        def replace? = true

        def call(&block)
          return unless (deleted_job = delete_job_by_digest)

          log_info("Deleted job: #{deleted_job}")
          count = Digests.new.delete_by_digest(item[LOCK_DIGEST], runtime: false)
          log_info("Deleted `#{count}` keys for #{item[LOCK_DIGEST]}") if count
          block&.call
        end

        private

        def delete_job_by_digest
          keys = ["#{QUEUE}:#{item[QUEUE]}", SCHEDULE, RETRY, DIGESTS]
          UniqueJobs.redis do |conn|
            argv = [item[LOCK_DIGEST], ATOMIC_ENTRIES]
            deleted = Script.call(:unique_jobs_delete_job_by_digest, conn, keys: keys, argv: argv)
            deleted == DECLINED ? delete_job_by_window(conn, keys.first) : deleted
          end
        end

        def delete_job_by_window(conn, queue)
          job = Wurk::Lua::FastDelete.take_first(conn, queue, item[LOCK_DIGEST])
          return job if job

          # No entry of a set can hold the lock with a score below the lock's own.
          score = conn.call('ZSCORE', DIGESTS, item[LOCK_DIGEST]) || '-inf'
          delete_from_set(conn, SCHEDULE, score) || delete_from_set(conn, RETRY, score)
        end

        def delete_from_set(conn, set, score)
          last = ''
          loop do
            argv = [item[LOCK_DIGEST], Wurk::Lua::FastDelete::WINDOW, score, last]
            job, score, last = Script.call(:unique_jobs_delete_job_from_set, conn, keys: [set], argv: argv)
            return job unless last
          end
        end
      end

      STRATEGIES = { log: Log, raise: Raise, reject: Reject, replace: Replace, reschedule: Reschedule }.freeze

      def self.strategies = UniqueJobs.strategies

      def self.find_strategy(strategy)
        return NullStrategy unless strategy

        strategies.fetch(strategy.to_sym) do
          UniqueJobs.logger.warn(
            "No matching implementation for strategy: #{strategy}, returning OnConflict::NullStrategy. " \
            "Available strategies are (#{strategies.inspect})"
          )
          NullStrategy
        end
      end
    end
  end
end
