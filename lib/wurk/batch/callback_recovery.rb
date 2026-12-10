# frozen_string_literal: true

require 'json'
require_relative '../lua'

module Wurk
  class Batch
    # Explicit held cohort adapter. No middleware, scanner, or protocol metadata is activated here.
    class CallbackRecovery
      Receipt = Data.define(:raw, :queue)
      class InvalidWitness < ArgumentError; end

      def self.pending?(error)
        error.message.include?('WURK callback admission pending ')
      end

      def self.recover_from(conn, parent_key)
        3.times do
          receipt = stored_receipt(conn, parent_key)
          return 1 if receipt.nil?

          keys = [parent_key, "#{parent_key}-jids", "queue:#{receipt.queue}", 'queues']
          result = Lua::Loader.eval_cached(conn, :callback_recover, keys: keys, argv: [receipt.raw])
          return 1 if result == 1
        end
        raise RedisClient::CommandError, 'WURK callback admission changed during bounded recovery'
      end

      def self.stored_receipt(conn, parent_key)
        raw = conn.call('HGET', parent_key, '_wurk_callback_admission')
        return if raw.nil?

        receipt = JSON.parse(raw)
        unless receipt.is_a?(Array) && receipt.size == 5 && receipt[0] == 1 && receipt.drop(1).all?(String)
          raise InvalidWitness, 'invalid durable callback admission witness'
        end

        Receipt.new(raw: raw.freeze, queue: receipt[2].freeze)
      rescue JSON::ParserError
        raise InvalidWitness, 'invalid durable callback admission witness', cause: nil
      end
      private_class_method :stored_receipt

      def initialize(pool:)
        @pool = pool
      end

      def publish(parent_bid:, job:, require_planner: false)
        validate_job!(parent_bid, job)
        parent_key = "b-#{parent_bid}"
        payload = JSON.generate(job)
        with_recovery(parent_key) { |conn| publish_once(conn, parent_key, job, payload, require_planner) }
      end

      def recover(parent_key)
        raise ArgumentError, 'batch hash key required' unless parent_key.is_a?(String) && parent_key.start_with?('b-')

        @pool.with { |conn| self.class.recover_from(conn, parent_key) }
      end

      private

      def validate_job!(parent_bid, job)
        valid_parent = parent_bid.is_a?(String) && !parent_bid.empty?
        valid_job = job.is_a?(Hash) && job['bid'] == parent_bid && job['class'] == 'Wurk::Batch::CallbackJob'
        valid_keys = valid_job && %w[jid queue].all? { |key| job[key].is_a?(String) && !job[key].empty? }
        return if valid_parent && valid_keys

        raise ArgumentError, 'callback publication requires its original parent and callback payload'
      end

      def publish_once(conn, parent_key, job, payload, require_planner)
        keys = [parent_key, "#{parent_key}-jids", "queue:#{job.fetch('queue')}", 'queues']
        argv = [job.fetch('jid'), job.fetch('queue'), payload, Batch::DEFAULT_EXPIRY_SECONDS]
        argv << 'planner-v1' if require_planner
        Lua::Loader.eval_cached(conn, :callback_publish, keys: keys, argv: argv)
      end

      def with_recovery(parent_key, &)
        attempts = 0
        begin
          @pool.with(&)
        rescue RedisClient::CommandError => e
          attempts += 1
          raise unless self.class.pending?(e) && attempts <= 3

          recover(parent_key)
          retry
        end
      end
    end
  end
end
