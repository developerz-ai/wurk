# frozen_string_literal: true

require_relative 'job_record'

module Wurk
  # One entry inside a sorted-set view (Retry/Scheduled/Dead). Carries the
  # member's `score` alongside the JobRecord so callers can re-target the
  # exact (score, value) pair when mutating Redis — sorted-set membership is
  # by value, but ZREM-by-value is faster than ZRANGEBYSCORE+filter.
  #
  # The `id` field ("<score>|<jid>") is the Sidekiq wire-compat identifier
  # used by dashboards and third-party tooling. Don't reformat it.
  #
  # Spec: docs/target/sidekiq-free.md §19.4.
  class SortedEntry < JobRecord
    attr_reader :score, :parent

    # @param parent [JobSet, nil] the owning set; nil when constructed bare.
    # @param score [Numeric] ZSET score (Float seconds since epoch).
    # @param item [String, Hash] raw JSON or parsed payload.
    def initialize(parent, score, item)
      super(item)
      @score = score.to_f
      @parent = parent
      # Parsed now, unlike JobRecord: sidekiq-failures reopens this method and
      # reads @item straight after it. Measured on a 20k-member walk that reads
      # no field: 2.5us per entry at 250B, 5us at 2KB, 10us at 8KB, and nothing
      # at all for the walks that do read one, which is all of them in practice.
      self.item if @value
    end

    # JobRecord resolves the queue eagerly and only from a pre-parsed Hash;
    # a sorted-set entry is almost always built from the raw JSON string, so
    # read it off the payload instead.
    def queue = @queue ||= item['queue']

    def id = "#{score}|#{jid}"

    def at = ::Time.at(score).utc

    # Removes this entry from the parent set. Prefers exact-value match
    # (idempotent across duplicates with the same jid), falls back to
    # (score, jid) when constructed without a cached `value`.
    def delete
      if @value
        @parent.delete_by_value(@parent.name, @value)
      else
        @parent.delete_by_jid(@score, jid)
      end
    end

    # Shifts the score by the delta to `at`, returning the new score like
    # Sidekiq's ZINCRBY does. `ZADD XX INCR` is that ZINCRBY minus its one
    # surprise: on a member already promoted or deleted it returns nil instead
    # of re-creating it, so a stale dashboard row can't resurrect a job that
    # has since run. #score follows the move, since the next delta starts there.
    def reschedule(at)
      moved = Wurk.redis { |conn| conn.call('ZADD', @parent.name, 'XX', 'INCR', at.to_f - @score, value) }
      @score = at.to_f if moved
      moved
    end

    # Removes this entry and re-enqueues it via the client with the payload
    # untouched. Backs the scheduled/dead "add to queue" actions — Sidekiq's
    # add_to_queue does not touch `retry_count`.
    def add_to_queue
      remove_job do |message|
        push_to_redis(Wurk.load_json(message))
      end
    end

    # Same flow but decrements `retry_count` first: the count was already
    # incremented when the job entered the retry set, and the next failure
    # bumps it again — without the decrement a manual "Retry now" would
    # consume an attempt. Wire-compat with Sidekiq's SortedEntry#retry.
    def retry
      remove_job do |message|
        job = Wurk.load_json(message)
        job['retry_count'] = job['retry_count'].to_i - 1 if job['retry_count']
        push_to_redis(job)
      end
    end

    # Removes this entry from its parent set and writes it to the dead set.
    # Death handlers fire with the synthesized "Job killed by API" exception
    # (Sidekiq's default) so error trackers and the batch death path observe
    # API/UI kills.
    def kill
      remove_job do |message|
        DeadSet.new.kill(message)
      end
    end

    def error? = !item['error_class'].nil?

    # Puts the original bytes back at the original score, after this entry was
    # removed and its push failed, or after a removal that Redis never answered.
    # Internal: #remove_job, JobSet's removals, and its batched retry_all, which
    # removes a page before pushing it.
    #
    # NX, because after such a removal the entry can still be there, at a score the
    # scheduler has since leased it with.
    #
    # Past maxmemory the push is refused, and so is a plain ZADD putting the
    # entry back. Dragonfly refuses both forms: all that is left is the log.
    def restore_after_failed_push
      Wurk.redis do |conn|
        conn.call('ZADD', @parent.name, 'NX', @score, value)
      rescue RedisClient::OutOfMemoryError => e
        Fetcher::OomDrain.zadd(conn, e, @parent.name, @score, value)
      end
    rescue StandardError => e
      Wurk.logger.error("#{@parent.name} entry lost unless the set still has it, ZADD refused (#{e.class}): " \
                        "#{loggable_payload}")
    end

    # For an entry already out of its set whose push client middleware halted (a
    # lock gem dropping a duplicate). It stays out, as in Sidekiq: put back, a
    # duplicate dropped on purpose would come round on every retry_all. Nothing
    # else tells anyone the job is gone, so the log does, and its batch stops
    # waiting for it. A dead job is no longer one its batch waits for, so there
    # the batch keeps the death it recorded. Internal: #push_to_redis, and JobSet's
    # batched pushes.
    #
    # The batch first: when it cannot be told, this raises for the caller to put
    # the entry back, and the job is not gone after all.
    def release_after_halted_push
      Batch.release_dropped(item)
      Wurk.logger.warn do
        "Client middleware halted the push of #{display_class} jid=#{jid} from #{@parent.name}; " \
          'this push did not enqueue it'
      end
    end

    private

    # Unbuffered, because the entry is already out of its set: with
    # `reliable_push!` an open outage circuit would otherwise take the push into
    # memory and return, and a crash would lose the only copy. Raising instead
    # lets #remove_job put the entry back.
    #
    # Repush answers for a batched job that middleware halted only to push it
    # again for later: that one is still on its way, so it is not released.
    def push_to_redis(job)
      pushed = Client::Buffered.unbuffered { Batch::Repush.push(job) { Client.new.push(job) } }
      release_after_halted_push unless pushed
    end

    # Pulls the message out of Redis, yields its raw JSON for the caller's
    # re-enqueue work, and returns the parsed hash. A String because that is the
    # contract gems wrapping this method parse against; the bytes are also what
    # the ZREM matched, so a kill stores them unchanged.
    # Returns nil without yielding when the parent removal fails — prevents
    # duplicate side effects (e.g. retry pushing twice) if another caller
    # already removed the entry.
    #
    # Remove-then-push: a push that raises (client validation, a middleware,
    # Redis) would otherwise leave the job in neither place. The original
    # bytes go back at the original score before the error propagates. An `ensure`,
    # because a request timeout or a Ctrl-C passes by every `rescue StandardError`.
    def remove_job
      return nil unless @parent.remove_job(self)

      begin
        yield value
        handled = true
      ensure
        restore_after_failed_push unless handled
      end
      item
    end

    # The last copy of the job, so it is logged whole, short of what the host's
    # redact_args hides.
    def loggable_payload
      return value unless Redact.hook

      Wurk.dump_json(item.merge('args' => display_args))
    end
  end
end
