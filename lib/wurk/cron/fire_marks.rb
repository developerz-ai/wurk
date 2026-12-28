# frozen_string_literal: true

module Wurk
  module Cron
    # The `lf` / `nf` marks of `loops:<lid>`: how {Poller} reads them, claims an
    # occurrence by moving them, and writes them for a manual fire.
    module FireMarks
      private

      def read_fire_marks(lid)
        parse_fire_marks(raw_fire_marks(lid))
      end

      def raw_fire_marks(lid)
        @config.redis(idempotent: true) { |c| c.call('HMGET', "#{LOOP_PREFIX}#{lid}", 'lf', 'nf') }
      end

      # Third element is the raw `nf` string — the CAS token for #claim_fire.
      # Comparing the bytes Redis holds, not the parsed integer, keeps the
      # token exact regardless of how the value was written. A missing or
      # empty `nf` is nil, not 0.
      def parse_fire_marks((prev_fire, next_fire))
        next_fire = nil if next_fire.nil? || next_fire.empty?
        [prev_fire&.to_i, next_fire&.to_i, next_fire]
      end

      # Compare-and-swap the fire marks: only the tick still looking at the
      # mark it read wins the slot. Manual `#fire` deliberately skips this —
      # an operator-requested run contends with no schedule slot.
      #
      # redis-client must not re-send it on a lost reply: the marks have moved by
      # then, so the second answer would be "another tick has it", and the
      # occurrence would run nowhere. Asked again here, a refusal is this call's own
      # first one when the marks read as it wrote them.
      def claim_fire?(loop_obj, mark, fired_at, future)
        marks = [fired_at.to_s, future.to_s]
        swap_marks(loop_obj.lid, mark, marks)
      rescue *RedisPool::PRE_APPLY_ERRORS
        raise
      rescue RedisClient::ConnectionError
        swap_marks(loop_obj.lid, mark, marks) || raw_fire_marks(loop_obj.lid).map(&:to_s) == marks
      end

      def swap_marks(lid, mark, marks) # rubocop:disable Naming/PredicateMethod
        @config.redis do |c|
          Wurk::Lua::Loader.eval_once(c, :cron_claim_fire, keys: ["#{LOOP_PREFIX}#{lid}"], argv: [mark, *marks])
        end == 1
      end

      # Unconditional mark write, for the manual `#fire` path only. The
      # scheduled path advances the marks through #claim_fire instead.
      def write_fire_marks(lid, fired_at, future)
        key = "#{LOOP_PREFIX}#{lid}"
        @config.redis do |c|
          if future.nil?
            c.call('HSET', key, 'lf', fired_at.to_s)
            c.call('HDEL', key, 'nf')
          else
            c.call('HSET', key, 'lf', fired_at.to_s, 'nf', future.to_s)
          end
        end
      end
    end
  end
end
