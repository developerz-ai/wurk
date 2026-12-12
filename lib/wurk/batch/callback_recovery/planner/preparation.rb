# frozen_string_literal: true

module Wurk
  class Batch
    class CallbackRecovery
      class Planner
        class Preparation
          def initialize(pool:, client:, key:)
            @pool = pool
            @client = client
            @key = key
          end

          def call(plan, position)
            field = plan.prepared_field(position)
            existing = @pool.with { |conn| conn.call('HGET', @key, field) }
            return existing unless existing.nil?

            payload = build(plan, position)
            raw = JSON.generate(payload)
            @pool.with do |conn|
              Lua::Loader.eval_cached(conn, :callback_plan_prepare, keys: [@key],
                                                                    argv: [plan.field, plan.raw, field, raw])
            end
          end

          private

          def build(plan, position)
            item = plan.item(position)
            identity = delivery_identity(item)
            payload = Batch.with_thread_batch(nil, nil) { @client.prepare_push(item) }
            raise UnsupportedPreparation, 'client middleware halted callback preparation' if payload.nil?

            reject_claim(payload)
            validate_shape(payload)
            unless delivery_identity(payload) == identity
              raise UnsupportedPreparation, 'client middleware changed callback operation identity'
            end

            payload['enqueued_at'] = @client.now_in_millis
            payload
          end

          def delivery_identity(payload)
            JSON.generate([payload.fetch('jid'), payload['bid'], payload.fetch('args').first(3)])
          end

          def reject_claim(payload)
            return unless payload.instance_variable_get(:@wurk_enqueue_claim)

            Wurk::Client.abandon_rejected_enqueue(payload)
            raise UnsupportedPreparation, 'callback opaque enqueue claim is not portable'
          end

          def validate_shape(payload)
            args = payload['args']
            unless payload['class'] == 'Wurk::Batch::CallbackJob' && args.is_a?(Array) && args.size == 4
              raise UnsupportedPreparation, 'client middleware changed callback delivery shape'
            end
            return unless %w[at track lock_digest lock].any? { |key| payload[key] }

            raise UnsupportedPreparation, 'scheduled, tracked or locked callback preparation unsupported'
          end
        end
      end
    end
  end
end
