# frozen_string_literal: true

require 'securerandom'
require_relative '../callback_recovery'
require_relative 'planner'

module Wurk
  class Batch
    class CallbackRecovery
      # A page is immutable within its generation; only the scalar offset advances.
      class Discovery
        Result = Data.define(:visited, :recovered, :malformed)
        State = Data.define(:id, :cursor, :keys, :offset, :size)
        class InvalidCheckpoint < ArgumentError
        end
        PROTOCOL = 'wurk-callback-scan-v1'
        INVALID = 'WURK invalid callback discovery checkpoint'

        def initialize(pool:, checkpoint:)
          unless checkpoint.is_a?(String) && !checkpoint.empty?
            raise ArgumentError, 'explicit callback discovery checkpoint required'
          end

          @pool = pool
          @checkpoint = checkpoint
          @writer = CallbackRecovery.new(pool: pool)
        end

        def call(limit:)
          unless limit.is_a?(Integer) && limit.positive?
            raise ArgumentError, 'positive callback inventory limit required'
          end

          state = load_page(limit)
          return Result.new(visited: 0, recovered: 0, malformed: 0) if state.nil?

          visit_page(state, limit)
        end

        private

        def load_page(limit)
          state = read_page(limit)
          return state unless exhausted?(state)

          fresh = scan_page(state.cursor, limit)
          argv = ['install', state.id, state.offset, fresh.id, fresh.cursor, JSON.generate(fresh.keys), fresh.keys.size]
          fresh if checkpoint(argv) == 1
        end

        def scan_page(cursor, limit)
          reply = @pool.with do |conn|
            conn.call('SCAN', cursor, 'MATCH', 'b-*', 'TYPE', 'hash', 'COUNT', limit)
          end
          keys = reply.fetch(1).freeze
          State.new(id: SecureRandom.hex(16), cursor: reply.fetch(0), keys: keys, offset: 0, size: keys.size)
        end

        def read_page(limit)
          reply = checkpoint(['read', limit])
          return State.new(id: '', cursor: '0', keys: [].freeze, offset: 0, size: 0) if reply.empty?

          parse_page(reply)
        rescue JSON::ParserError, TypeError
          raise InvalidCheckpoint, 'invalid callback discovery checkpoint', cause: nil
        end

        def parse_page(reply)
          id, cursor, offset, size, *keys = reply
          unless valid_identity?(id, cursor) && valid_keys?(keys) && valid_offset?(offset, size)
            raise InvalidCheckpoint, 'invalid callback discovery checkpoint'
          end

          State.new(id: id, cursor: cursor, keys: keys.freeze, offset: offset.to_i, size: size.to_i)
        end

        def valid_identity?(page_id, cursor)
          page_id.is_a?(String) && page_id.match?(/\A[0-9a-f]{32}\z/) && cursor.is_a?(String) &&
            cursor.match?(/\A(?:0|[1-9][0-9]{0,19})\z/) && cursor.to_i < 2**64
        end

        def valid_keys?(keys)
          keys.all? { |key| key.is_a?(String) && key.start_with?('b-') }
        end

        def valid_offset?(offset, size)
          offset.is_a?(String) && offset.match?(/\A(?:0|[1-9][0-9]*)\z/) &&
            size.is_a?(String) && size.match?(/\A(?:0|[1-9][0-9]*)\z/) && offset.to_i <= size.to_i
        end

        def visit_page(state, limit)
          visited = recovered = malformed = 0
          while visited < limit && !exhausted?(state)
            begin
              recovered += recover_key(state.keys.fetch(visited))
            rescue CallbackRecovery::InvalidWitness
              malformed += 1
            end
            break unless checkpoint(['advance', state.id, state.offset]) == 1

            visited += 1
            state = state.with(offset: state.offset + 1)
          end
          Result.new(visited: visited, recovered: recovered, malformed: malformed)
        end

        def exhausted?(state)
          state.offset == state.size
        end

        def recover_key(key)
          values = @pool.with do |conn|
            conn.call('HMGET', key, '_wurk_callback_admission', '_wurk_callback_dirty', '_wurk_callback_planner')
          end
          recovered = 0
          unless values[0].nil?
            @writer.recover(key)
            recovered = 1
          end
          if values[1] == '1' && values[2] == 'v1'
            result = Planner.new(pool: @pool).call(key.delete_prefix('b-'))
            recovered = 1 if result == :settled
          end
          recovered
        end

        def checkpoint(argv)
          @pool.with do |conn|
            Lua::Loader.eval_cached(conn, :callback_scan_checkpoint, keys: [@checkpoint], argv: argv)
          end
        rescue RedisClient::CommandError => e
          raise unless e.message.include?(INVALID)

          raise InvalidCheckpoint, 'invalid callback discovery checkpoint', cause: nil
        end
      end
    end
  end
end
