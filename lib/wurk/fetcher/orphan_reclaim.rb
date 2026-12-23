# frozen_string_literal: true

require_relative '../keys'
require_relative '../lua'
require_relative 'poison_pill'
require_relative '../metrics/process_counters'
require_relative 'oom_drain'

module Wurk
  class Fetcher
    # Puts one payload from a private list back where it belongs, for both ways
    # an orphan is found: the Reaper draining a dead owner's list, and
    # SelfReconcile returning a payload its own live process lost track of.
    #
    # The poison-pill verdict is taken in the same script that moves the job
    # (`lua/reclaim_orphan.lua`), so a job past the cap goes straight from the
    # private list to the dead set, or nowhere if it is `dead: false`, and is
    # never visible on its public queue. The notifications (death handlers, `super_fetch!`, `on_poison`) follow once
    # the script has returned, for a job no worker can be running.
    class OrphanReclaim
      THRESHOLD = Middleware::PoisonPill::RECOVERY_THRESHOLD
      TTL = Middleware::PoisonPill::RECOVERY_TTL
      # The last 12 hours of TTL, in ms: where a kill's counter expires, at random.
      KILL_EXPIRY_SPREAD = 12 * 3_600_000
      # How far from the drawn expiry a kill is still this call's. Redis keeps the
      # millisecond; Dragonfly is a few off when a script sets it.
      KILL_EXPIRY_TOLERANCE = 250
      private_constant :KILL_EXPIRY_SPREAD, :KILL_EXPIRY_TOLERANCE

      def initialize(config)
        @config = config
      end

      # Returns true when this call took the payload off the private list, false
      # when it had already left (another reaper, an ACK).
      #
      # Sent once, never re-sent on a fresh socket: a replay of a script that
      # already ran finds the payload gone and answers "someone else moved it",
      # which skipped the death handlers of a kill (#908), and a list holding two
      # identical copies would move the second. A reply lost after the script ran
      # is settled by reading back what it wrote instead (#settle_lost_reply).
      def call(private_list, public_q, payload)
        job = Middleware::PoisonPill.parse(payload)
        count = moved_count(move_keys(private_list, public_q, job), payload, kill_args(job))
        return false unless count

        Metrics::ProcessCounters.increment(:reaper_reclaimed)
        unless count == :uncounted
          Middleware::PoisonPill.recovered!(payload, job, count: count, queue: queue_name(public_q),
                                                          config: @config)
        end
        true
      end

      private

      def moved_count(keys, payload, kill)
        @config.redis { |conn| move(conn, keys, payload, kill) }
      rescue RedisClient::ConnectionError => e
        settle_lost_reply(keys, payload, kill, e)
      end

      def move_keys(private_list, public_q, job)
        keys = [private_list, public_q, Keys::DEAD]
        jid = job && job['jid']
        keys << Middleware::PoisonPill.counter_key(jid) if jid.is_a?(String) && !jid.empty?
        keys
      end

      # Past maxmemory the counter cannot be written, nor the job killed: it goes
      # back uncounted rather than waiting on the memory it would help free.
      def move(conn, keys, payload, kill)
        Wurk::Lua::Loader.eval_once(conn, :reclaim_orphan, keys: keys, argv: [payload, THRESHOLD, TTL, *kill])
      rescue RedisClient::OutOfMemoryError => e
        :uncounted if OomDrain.requeue(conn, e, keys[0], keys[1], payload) == 1
      end

      # The connection dropped around the script, so it ran or it did not. Only a
      # kill needs settling: the job is gone from the private list, so no later
      # sweep would find it, and the death handlers (a batch's `:death`, a unique
      # lock's release) would never fire. A kill leaves the recovery counter
      # expiring at the moment this call drew, dead-set entry or not, so that
      # expiry proves the kill was this call's. Returns the recovery
      # count for a kill this call made; nil for a requeue or a move someone else
      # made, which need nothing more; raises the original error when the payload
      # is still in the private list, which is the next pass's to move.
      def settle_lost_reply(keys, payload, kill, error)
        private_list, _public_q, _dead, counter = keys
        still_there, count, expires_at = @config.redis(idempotent: true) do |conn|
          conn.pipelined do |pipe|
            pipe.call('LPOS', private_list, payload, 'RANK', -1)
            next unless counter

            pipe.call('GET', counter)
            pipe.call('PEXPIRETIME', counter)
          end
        end
        return count.to_i if expires_at && (expires_at - kill[1]).abs <= KILL_EXPIRY_TOLERANCE
        raise error if still_there

        nil
      end

      # The script's ARGV for a kill: DeadSet#kill's score, so the entry sorts
      # with every other kill, the counter's expiry, and whether to discard. The
      # expiry is drawn, not just computed: two reapers after one orphan act within
      # the same millisecond often enough, and would each claim the other's kill.
      def kill_args(job)
        now = ::Process.clock_gettime(::Process::CLOCK_REALTIME)
        expires_at = ((now + TTL) * 1000).to_i - rand(KILL_EXPIRY_SPREAD)
        [now.to_s, expires_at, Middleware::PoisonPill.discard?(job) ? '1' : '0']
      end

      def queue_name(public_q)
        public_q.delete_prefix(Keys::QUEUE_PREFIX)
      end
    end
  end
end
