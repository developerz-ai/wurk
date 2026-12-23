# frozen_string_literal: true

require 'json'
require_relative '../lua'
require_relative 'callbacks'

module Wurk
  class Batch
    # Snapshot of a batch's state — read-only view backed by HGETALL of
    # `b-<bid>` plus the supporting JIDs/failed/died sets. Mirrors the
    # Sidekiq::Batch::Status surface from docs/target/sidekiq-pro.md §2.5.
    #
    # `#data` returns the JSON-friendly hash served by the polling endpoint.
    # `#join` blocks the current thread until `complete?` — test/util only.
    # `#delete` removes the batch and every reference to it.
    class Status
      JOIN_POLL_INTERVAL = 0.5

      attr_reader :bid

      # `data:` is the `b-<bid>` hash already read, by a listing that fetched a
      # page of them in one pipeline (BatchSet#snapshot); without it the hash
      # is read here.
      def initialize(bid, data: nil)
        raise ArgumentError, 'bid required' if bid.nil? || bid.to_s.empty?

        @bid = bid.to_s
        data ? self.data_hash = data : reload!
      end

      # What #summary takes, as one pipeline's commands.
      def self.summary_commands(bid)
        %w[failed died kids].map { |set| ['SCARD', "b-#{bid}-#{set}"] } << running_command(bid)
      end

      # Positive while a job or a child batch still runs. Redis keeps no empty set,
      # so one command answers for both.
      def self.running_command(bid)
        ['EXISTS', "b-#{bid}-jids", "b-#{bid}-pkids"]
      end

      # False when no `b-<bid>` hash exists — a well-formed bid that was never
      # created (or has expired). Lets callers 404 instead of serving an
      # all-zero phantom batch.
      def exists? = !@data.empty?

      def total            = @data['total'].to_i
      def pending          = @data['pending'].to_i
      def failures         = @data['failures'].to_i
      def created_at       = numeric_or_nil(@data['created_at'])
      def complete_at      = numeric_or_nil(@data['complete_at'])
      def success_at       = numeric_or_nil(@data['success_at'])
      def death_at         = numeric_or_nil(@data['death_at'])
      def description      = @data['description']
      def parent_bid       = @data['parent_bid']
      def callback_queue   = @data['callback_queue']
      def invalidated?     = @data['invalidated'] == '1'

      # `:complete` fires when the live jids set is empty (every job has
      # either succeeded or died) and no child batch is still running. Hash
      # field is set by the server callback; falling back to a recompute keeps
      # Status accurate even if the callback dispatch is in flight.
      def complete?
        return true if @data['complete'] == '1'

        complete_with?(Wurk.redis { |conn| conn.call(*Status.running_command(@bid)) })
      end

      def failed_jids
        Wurk.redis { |conn| conn.call('SMEMBERS', "b-#{@bid}-failed") }
      end

      # Deprecated pre-Pro8 surface (spec §2.5): an array of per-failure error
      # detail. The Pro8 data model (§2.8) drops the `b-<bid>-failinfo` hash in
      # favour of the `failed_jids` set, which Wurk tracks — so the per-jid
      # error payload is intentionally not persisted and this returns []. Kept
      # so drop-in callers referencing `#failure_info` don't NameError.
      def failure_info
        []
      end

      def dead_jids
        Wurk.redis { |conn| conn.call('SMEMBERS', "b-#{@bid}-died") }
      end

      def child_count
        Wurk.redis { |conn| conn.call('SCARD', "b-#{@bid}-kids") }.to_i
      end

      def tags
        raw = @data['tags']
        return [] if raw.nil? || raw.empty?

        JSON.parse(raw)
      rescue JSON::ParserError
        []
      end

      # JSON-serializable snapshot used by the polling middleware / web UI.
      # Field names are wire-compat with Sidekiq Pro's BatchStatus. The set
      # reads it needs ride one pipeline.
      def data
        failed, dead, kids, running = set_snapshot
        header(running).merge('failed_jids' => failed, 'dead_jids' => dead, 'child_count' => kids.to_i)
      end

      # #data for a listing row: the failed and dead jid sets by size rather
      # than by member, so a page of batches with ten thousand failures each
      # is 25 rows and not 250,000 jids. `replies` are the replies to
      # .summary_commands when the caller pipelined them for a whole page.
      def summary(replies = nil)
        failed, dead, kids, running = replies || Wurk.redis do |conn|
          conn.pipelined { |pipe| Status.summary_commands(@bid).each { |cmd| pipe.call(*cmd) } }
        end
        header(running)
          .merge('failed_count' => failed.to_i, 'dead_count' => dead.to_i, 'child_count' => kids.to_i)
      end

      # Blocks the current thread until `complete?` is true. Test/util only —
      # polling Redis from a worker thread would defeat the whole point of
      # asynchronous batches.
      def join
        loop do
          reload!
          break if complete?

          sleep JOIN_POLL_INTERVAL
        end
      end

      # Nukes every key for this batch, its index entries and tag indexes,
      # and its membership in the parent's `-kids`/`-pkids` — one atomic
      # script (BATCH_DELETE). Dangerous if jobs are still in flight: they'll
      # succeed/fail without a batch to ack against and this batch's callbacks
      # won't fire. The *parent* is not left waiting on a child that no longer
      # exists: when this was the last thing it waited on, its callbacks fire
      # here. Nor is it left dead for one: a death this batch cascaded up goes
      # with it, unless the parent's own jobs or another child still hold one.
      def delete
        reload!
        parent = parent_bid.to_s
        own = Batch.keys_for(@bid)
        parent_state = Wurk.redis do |conn|
          Wurk::Lua::Loader.eval_cached(conn, :batch_delete, keys: delete_keys(own, parent),
                                                             argv: [@bid, own.size, parent.empty? ? '0' : '1'])
        end
        detach_from_parent(parent, parent_state) unless parent.empty?
        nil
      end

      def reload!
        self.data_hash = Wurk.redis { |conn| conn.call('HGETALL', "b-#{@bid}") }
        self
      end

      private

      # The snapshot #delete loaded still says whether this batch ever died, and so
      # whether the parent's mark can be on its account.
      def detach_from_parent(parent, state)
        pending, live, kids = state.map(&:to_i)
        Callbacks.clear_death_on_recovery(parent) if death_at
        Callbacks.maybe_fire(parent, pending: pending, live: live, kids: kids)
      end

      def header(running)
        {
          'bid' => @bid,
          'total' => total,
          'pending' => pending,
          'failures' => failures,
          'created_at' => created_at,
          'complete_at' => complete_at,
          'success_at' => success_at,
          'death_at' => death_at,
          'complete' => complete_with?(running),
          'invalidated' => invalidated?,
          'description' => description,
          'parent_bid' => parent_bid,
          'tags' => tags
        }
      end

      def data_hash=(raw)
        @data = raw.is_a?(Hash) ? raw : raw.each_slice(2).to_h
      end

      # [failed jids, dead jids, child count, .running_command's reply] in one
      # round trip.
      def set_snapshot
        Wurk.redis do |conn|
          conn.pipelined do |pipe|
            pipe.call('SMEMBERS', "b-#{@bid}-failed")
            pipe.call('SMEMBERS', "b-#{@bid}-died")
            pipe.call('SCARD', "b-#{@bid}-kids")
            pipe.call(*Status.running_command(@bid))
          end
        end
      end

      # KEYS layout BATCH_DELETE expects.
      def delete_keys(own, parent)
        keys = [*own, 'batches', 'dead-batches']
        keys.push("b-#{parent}", "b-#{parent}-jids", "b-#{parent}-pkids", "b-#{parent}-kids") unless parent.empty?
        keys.concat(tags.map { |t| "tags:#{t}" })
      end

      def complete_with?(running)
        @data['complete'] == '1' || (total.positive? && running.to_i.zero?)
      end

      def numeric_or_nil(val)
        return nil if val.nil? || val.to_s.empty?

        val.to_f
      end
    end
  end
end
