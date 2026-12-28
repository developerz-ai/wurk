# frozen_string_literal: true

require 'securerandom'
require_relative '../lua'
require_relative '../redis_pool'

module Wurk
  module Cron
    # One attempt to take an occurrence, for the periodic loops and for the native
    # sidekiq-cron: whoever wins it is the only one to push the job.
    #
    # What a won claim leaves in Redis is the same whoever won, so after a lost reply it
    # cannot say whose it is. Taking it for ours runs the job twice when another leader
    # won, and taking it for theirs runs it nowhere when we did. So the claim script also
    # writes a receipt, under a key only this attempt knows, and asked again with that key
    # it answers for this attempt alone.
    module Claim
      # Longer than any re-send, backoff and read timeout between the two asks.
      RECEIPT_TTL = 300

      module_function

      # Sent once, so an error from dialing proves that nothing was claimed. It is raised,
      # and the next tick finds the occurrence still due.
      #
      # @param source [#redis] the Configuration or module whose pool to use
      # @param script [Symbol] KEYS = [key, receipt], ARGV = [receipt ttl, *argv]
      # @return [Boolean] whether the occurrence is this caller's to push
      def won?(source, script, key, argv)
        call = { keys: [key, "#{key}:claim:#{SecureRandom.hex(12)}"], argv: [RECEIPT_TTL, *argv] }
        source.redis { |conn| Lua::Loader.eval_once(conn, script, **call) } == 1
      rescue *RedisPool::PRE_APPLY_ERRORS
        raise
      rescue RedisClient::ConnectionError
        won_before?(source, script, call)
      end

      # No answer again: the first ask may have won, and then nobody else will push this
      # occurrence. Twice is better than nowhere.
      def won_before?(source, script, call)
        source.redis(idempotent: true) { |conn| Lua::Loader.eval_cached(conn, script, **call) } == 1
      rescue RedisClient::ConnectionError, ConnectionPool::TimeoutError
        true
      end
      private_class_method :won_before?
    end
  end
end
