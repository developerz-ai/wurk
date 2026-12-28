# frozen_string_literal: true

module Wurk
  module UniqueJobs
    # A job deleted through the API (dashboard, `Sidekiq::Queue#clear`,
    # `ScheduledSet#delete`, ...) gives its lock back, as the gem's
    # `sidekiq_unique_ext` makes it. Prepended once, when this module loads.
    # The gem recomputes a digest for every deleted job and deletes that lock whoever
    # holds it; here a job gives back only its own, and a payload that carries no
    # `lock_digest` never took a lock, so it costs nothing.
    module APIExtension
      def self.release(item)
        Unlockable.release(item) if item.is_a?(::Hash) && item[LOCK_DIGEST]
      end

      # A member that is not a job holds no lock; the set's own handling of it
      # (wurk moves it to the dead set) goes on undisturbed.
      def self.release_raw(payload)
        release(Wurk.load_json(payload))
      rescue ::JSON::ParserError, ::EncodingError
        nil
      end

      # Each delete returns what the set's own delete returned, so a caller is
      # told when a concurrent delete got there first. The gem returns the entry.
      module SortedEntry
        def delete
          deleted = super
          APIExtension.release(item) if deleted
          deleted
        end

        private

        def remove_job
          super do |message|
            APIExtension.release_raw(message)
            yield message
          end
        end
      end

      module ScheduledSet
        def delete(score, job_id)
          entry = find_job(job_id)
          deleted = super
          APIExtension.release(entry.item) if deleted && entry
          deleted
        end
      end

      module JobRecord
        def delete
          APIExtension.release(item)
          super
        end
      end

      # The gem deletes entry by entry before clearing, an LREM per job; the
      # locks are what it was after, so only those are released, then the clear.
      module ClearEach
        def clear
          each { |record| APIExtension.release(record.item) }
          super
        end
      end

      # The dashboard's delete of one queued job goes through it.
      module DeleteJob
        def delete_job(jid)
          deleted = super
          APIExtension.release_raw(deleted) if deleted
          deleted
        end
      end

      module JobSet
        def delete_by_value(name, value)
          removed = super
          APIExtension.release_raw(value) if removed
          removed
        end
      end

      def self.install
        Wurk::SortedEntry.prepend(SortedEntry)
        Wurk::ScheduledSet.prepend(ScheduledSet)
        Wurk::JobRecord.prepend(JobRecord)
        Wurk::Queue.prepend(ClearEach, DeleteJob)
        Wurk::JobSet.prepend(ClearEach, JobSet)
      end
    end
  end
end
