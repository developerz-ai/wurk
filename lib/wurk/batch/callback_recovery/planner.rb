# frozen_string_literal: true

require_relative '../callback_recovery'
require_relative '../../client'
require_relative 'planner/plan'
require_relative 'planner/preparation'
module Wurk
  class Batch
    class CallbackRecovery
      class Planner
        class UnsupportedPreparation < ArgumentError
        end

        def self.drain_state(bid)
          Wurk.redis do |conn|
            conn.pipelined do |pipe|
              pipe.call('HGET', "b-#{bid}", '_wurk_callback_planner')
              pipe.call('EXISTS', "b-#{bid}-complete")
            end
          end
        end

        def initialize(pool:, client: Wurk::Client.new(pool: pool))
          @pool = pool
          @client = client
          @publisher = CallbackRecovery.new(pool: pool)
        end

        def call(bid, limit: 32)
          unless limit.is_a?(Integer) && limit.positive?
            raise ArgumentError,
                  'positive callback planning budget required'
          end

          @bid = bid
          @key = "b-#{bid}"
          @remaining = limit
          @revision = @parent = nil
          finalize_success_ack
          %w[complete success].each do |event|
            outcome = plan_event(event)
            return outcome unless outcome == :ready
          end
          return :pending unless propagate_parent?

          finish
        end

        private

        def plan_event(event)
          state = reserve(event)
          return :idle if state[0] == 'idle'
          return :pending if state[0] == 'pending'

          if state[0] == 'ineligible'
            @revision = state[1]
            return :ready
          end
          raise ArgumentError, 'unknown callback reservation outcome' unless state[0] == 'ready'

          @revision = state[3]
          plan = Plan.new(bid: @bid, event: event, raw: state[1], cursor: state[2])
          @parent = plan.parent
          dispatch(plan)
        end

        def dispatch(plan)
          position = plan.cursor
          while position < plan.entries.size && @remaining.positive?
            deliver(plan, position)
            return :pending unless advance(plan, position)

            position += 1
            @remaining -= 1
          end
          return :pending if position < plan.entries.size

          @pool.with do |conn|
            conn.call('SET', "b-#{@bid}-#{plan.event}", '1', 'NX', 'EX', Batch::CALLBACK_NOTIFY_TTL)
          end
          :ready
        end

        def deliver(plan, position)
          raw = prepared(plan, position)
          payload = JSON.parse(raw)
          enqueue = lambda do |_items|
            publish(plan, position, payload, raw)
            nil
          end
          @client.push_prepared([payload], enqueue: enqueue)
        end

        def finish
          finished = @pool.with do |conn|
            Lua::Loader.eval_cached(conn, :callback_plan_finish,
                                    keys: [@key, "#{@key}-jids", "#{@key}-pkids"], argv: [@revision])
          end
          finished == 1 ? :settled : :pending
        end

        def finalize_success_ack
          @pool.with do |conn|
            witness = conn.call('HGET', @key, '_wurk_success_ack')
            Batch.ack_success(conn, @bid, witness) unless witness.nil?
          end
        end

        def reserve(event)
          @pool.with do |conn|
            Lua::Loader.eval_cached(conn, :callback_plan_reserve,
                                    keys: [@key, "#{@key}-jids", "#{@key}-pkids", "#{@key}-died"],
                                    argv: [event, ::Process.clock_gettime(::Process::CLOCK_REALTIME).to_s])
          end
        end

        def prepared(plan, position)
          Preparation.new(pool: @pool, client: @client, key: @key).call(plan, position)
        end

        def publish(plan, position, payload, raw)
          if plan.parent.empty?
            @pool.with do |conn|
              Lua::Loader.eval_cached(conn, :callback_root_publish,
                                      keys: [@key, "queue:#{payload.fetch('queue')}", 'queues'],
                                      argv: [plan.prepared_field(position), raw, plan.published_field(position)])
            end
          else
            @publisher.publish(parent_bid: plan.parent, job: payload, require_planner: true)
          end
        end

        def advance(plan, position)
          @pool.with do |conn|
            argv = [plan.field, plan.raw, plan.cursor_field, position, position + 1]
            Lua::Loader.eval_cached(conn, :callback_plan_progress, keys: [@key], argv: argv) == 1
          end
        end

        def propagate_parent?
          return true if @parent.nil? || @parent.empty?

          pending, live, kids, planner = release_parent_barrier
          return false if live.nil?

          if planner == 'v1'
            self.class.new(pool: @pool, client: @client).call(@parent) if live.zero? && kids.zero?
          else
            Callbacks.clear_death_on_recovery(@parent)
            Callbacks.maybe_fire(@parent, pending: pending.to_i, live: live.to_i, kids: kids.to_i)
          end
          true
        end

        def release_parent_barrier
          attempts = 0
          begin
            @pool.with do |conn|
              Lua::Loader.eval_cached(conn, :batch_kid_done, keys: parent_barrier_keys, argv: parent_barrier_args)
            end
          rescue RedisClient::CommandError => e
            attempts += 1
            raise unless CallbackRecovery.pending?(e) && attempts <= 3

            @publisher.recover("b-#{@parent}")
            retry
          end
        end

        def parent_barrier_keys
          parent = "b-#{@parent}"
          [parent, "#{parent}-jids", "#{parent}-pkids", @key, "#{@key}-jids", "#{@key}-pkids"]
        end

        def parent_barrier_args
          legacy = @pool.equal?(Wurk.redis_pool) ? 'legacy' : ''
          [@bid, @revision, legacy]
        end
      end
    end
  end
end
