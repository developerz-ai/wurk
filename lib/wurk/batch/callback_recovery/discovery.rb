# frozen_string_literal: true

require_relative '../callback_recovery'
require_relative 'planner'

module Wurk
  class Batch
    class CallbackRecovery
      # A caller-selected durable checkpoint. SCAN COUNT is advisory; inventory processing is bounded.
      class Discovery
        Result = Data.define(:visited, :recovered)
        State = Data.define(:raw, :page)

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
          return Result.new(visited: 0, recovered: 0) if state.nil?

          visit_page(state, limit)
        end

        private

        def load_page(limit)
          raw = @pool.with { |conn| conn.call('GET', @checkpoint) } || ''
          page = raw.empty? ? { 'cursor' => '0', 'keys' => [], 'offset' => 0 } : JSON.parse(raw)
          return State.new(raw: raw, page: page) unless exhausted?(page)

          fresh = scan_page(page.fetch('cursor'), limit)
          encoded = JSON.generate(fresh)
          State.new(raw: encoded, page: fresh) if checkpoint(raw, encoded)
        end

        def scan_page(cursor, limit)
          reply = @pool.with { |conn| conn.call('SCAN', cursor, 'MATCH', 'b-*', 'TYPE', 'hash', 'COUNT', limit) }
          { 'cursor' => reply[0], 'keys' => reply[1], 'offset' => 0 }
        end

        def visit_page(state, limit)
          visited = 0
          recovered = 0
          while visited < limit && !exhausted?(state.page)
            recovered += recover_key(current_key(state.page))
            following = advance(state)
            break if following.nil?

            visited += 1
            state = following
          end
          Result.new(visited: visited, recovered: recovered)
        end

        def current_key(page)
          page.fetch('keys').fetch(page.fetch('offset'))
        end

        def exhausted?(page)
          page.fetch('offset') == page.fetch('keys').size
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

        def advance(state)
          page = state.page.merge('offset' => state.page.fetch('offset') + 1)
          encoded = JSON.generate(page)
          State.new(raw: encoded, page: page) if checkpoint(state.raw, encoded)
        end

        def checkpoint(expected, replacement)
          @pool.with do |conn|
            Lua::Loader.eval_cached(conn, :callback_scan_checkpoint, keys: [@checkpoint],
                                                                     argv: [expected, replacement]) == 1
          end
        end
      end
    end
  end
end
