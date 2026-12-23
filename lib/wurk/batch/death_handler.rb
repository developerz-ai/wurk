# frozen_string_literal: true

require_relative '../lua'
require_relative 'callbacks'

module Wurk
  class Batch
    # Registered as a config death_handler. Fires for every job that
    # exhausts retries or carries `dead: false` and discards. If the job
    # carries a `bid`, we BATCH_ACK_COMPLETE → record the death → fire
    # `:death` callback exactly once per batch (first death only).
    #
    # The retry layer normally reports handler errors and continues toward
    # delivery acknowledgement. Without an explicitly required registration,
    # no durable discovery owns another attempt. So the whole pass is
    # re-driven in-process (`Callbacks.retrying`): the ack script is
    # SREM/SADD-guarded and the fires are marker-guarded, so a replay is safe.
    # A replay can't trust `first_death` (the lost attempt may already have
    # moved the jid into the died set), so it falls back to the `:death`
    # claim marker to decide whether `:death` still has to fire.
    #
    # Spec: docs/target/sidekiq-pro.md §2.4 (`:death`).
    class DeathHandler
      def self.call(job, _exception)
        bid = job['bid']
        return unless bid

        Callbacks.retrying(outage_budget: Callbacks::STORE_OUTAGE_BUDGET) do |attempt|
          record(bid, job['jid'], replay: attempt.positive?)
        end
      end

      # What BATCH_ACK_COMPLETE answers in `first_death` for a jid that had left
      # the batch, or a batch that is gone.
      NOT_A_MEMBER = -1

      def self.record(bid, jid, replay:, fence: nil)
        response = acknowledge(bid, jid, fence)
        return false if fence && !response

        live, died, first_death, kids, pending, recoverable = response.map(&:to_i)
        unless first_death == NOT_A_MEMBER
          restamp_ttls(bid)
          fire_death(bid, first: first_death == 1, lost: replay || (recoverable == 1 && died.positive?))
        end

        # Through the gated maybe_fire, not a direct fire_complete: this batch
        # may still have running child batches, and spec §2.4 ordering says
        # its `:complete` must wait for theirs (#209). `:success` stays
        # suppressed regardless — the death above set the durable death flag.
        result = Callbacks.maybe_fire(bid, pending: pending, live: live, kids: kids)
        fence ? true : result
      end

      # `lost`: an earlier pass may have recorded the first death and gone before
      # it fired, which only the claim marker can tell.
      def self.fire_death(bid, first:, lost:)
        Callbacks.fire_death(bid) if first || (lost && !Callbacks.dedup_marked?(bid, 'death'))
      end
      private_class_method :fire_death

      def self.acknowledge(bid, jid, fence)
        Wurk.redis do |conn|
          next fence.acknowledge(conn, bid: bid, jid: jid, expiry: Batch::DEFAULT_EXPIRY_SECONDS) if fence

          Wurk::Lua::Loader.eval_cached(
            conn,
            :batch_ack_complete,
            keys: ["b-#{bid}", "b-#{bid}-jids", "b-#{bid}-died", "b-#{bid}-failed", "b-#{bid}-pkids"],
            argv: [jid, Batch::DEFAULT_EXPIRY_SECONDS]
          )
        end
      end
      private_class_method :acknowledge

      # BATCH_ACK_COMPLETE stamps the two keys it can itself resurrect; this
      # sweeps the rest of the batch (`-jids`, `-failed`, `-kids`, `-pkids`,
      # callback markers). A death is the one moment we know the batch is
      # winding down, so it is worth a round trip to leave nothing without a
      # clock. EXPIRE NX touches only keys that have none, so a live batch's
      # clock and a post-success `linger` window both survive.
      def self.restamp_ttls(bid)
        Wurk.redis do |conn|
          conn.pipelined do |pipe|
            Batch.keys_for(bid).each { |key| pipe.call('EXPIRE', key, Batch::DEFAULT_EXPIRY_SECONDS, 'NX') }
          end
        end
      end
    end
  end
end

Wurk.configuration.death_handlers << Wurk::Batch::DeathHandler
