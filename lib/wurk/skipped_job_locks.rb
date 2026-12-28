# frozen_string_literal: true

module Wurk
  # Gives back the unique locks of a job that ends without the unique middleware
  # hearing of it: cancelled with its batch, or past its `expires_in` or `deadline`.
  # Such a job is acked and never runs again, so its lock would stay until the TTL and
  # drop the next push of the same work.
  module SkippedJobLocks
    class << self
      # Only the job's own locks, by jid. Reported, not raised: a job that is over must
      # not fail for its lock.
      def release(job, pool:, config:)
        release_unique(job, pool) if Unique.enabled? && Unique.coerce_ttl(job['unique_for'])
        release_gem(job) if job['lock_digest'] && job['lock'].to_s != FinishedJobCleanup::KEEPS_LOCK
      rescue StandardError => e
        # A Configuration or a Capsule; only the former reports.
        config = config.config unless config.respond_to?(:handle_exception)
        config.handle_exception(e, { context: 'releasing the locks of a skipped job', class: job['class'],
                                     jid: job['jid'] })
      end

      private

      def release_unique(job, pool)
        Unique.lock_keys_for(job).each { |key| Unique.release(pool, key, job['jid']) }
      end

      # The native copy gives back the runtime lock with the push lock.
      def release_gem(job)
        return UniqueJobs::Unlockable.release(job) unless UniqueJobsCompat.gem_present?

        UniqueJobsCompat.locksmith_class&.new(job)&.unlock
      end
    end
  end
end
