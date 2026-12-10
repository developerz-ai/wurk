local function wurk_finish_success_ack(batch, live, failed)
  local jid = redis.call('HGET', batch, '_wurk_success_ack')
  if not jid then return end
  redis.call('SREM', live, jid)
  redis.call('SREM', failed, jid)
  redis.call('HDEL', batch, '_wurk_success_ack')
end

local function wurk_success_ack(batch, live, failed, children, jid)
  wurk_assert_no_callback_admission(batch)
  local protocol = redis.call('HGET', batch, '_wurk_ack_protocol')
  if not protocol then
    wurk_assert_no_ack_witness(batch)
    return nil
  end
  if protocol ~= 'success-v1' then error('unsupported success acknowledgement protocol') end
  if redis.call('HEXISTS', batch, '_wurk_death_ack') == 1 then
    error('unreconciled death acknowledgement; retry terminal acknowledgement before mutation')
  end
  wurk_finish_failure_ack(batch, failed)
  local pending = wurk_validate_count(redis.call('HGET', batch, 'pending'))
  local failures = wurk_validate_count(redis.call('HGET', batch, 'failures'))
  wurk_finish_success_ack(batch, live, failed)
  local removed = redis.call('SISMEMBER', live, jid)
  local failing = redis.call('SISMEMBER', failed, jid)
  if removed == 1 then pending = wurk_decrement_count(pending) end
  if failing == 1 then failures = wurk_decrement_count(failures) end
  if removed == 1 or failing == 1 then
    local fields = {'pending', pending, 'failures', failures, '_wurk_success_ack', jid}
    if redis.call('HGET', batch, '_wurk_callback_protocol') == 'v1' then
      fields[#fields + 1] = '_wurk_callback_dirty'
      fields[#fields + 1] = '1'
      if redis.call('HGET', batch, '_wurk_callback_planner') == 'v1' then
        local revision = wurk_increment_count(redis.call('HGET', batch, '_wurk_callback_revision'))
        fields[#fields + 1] = '_wurk_callback_revision'
        fields[#fields + 1] = revision
      end
      if redis.call('HEXISTS', batch, '_wurk_cb_registered:' .. jid) == 1 then
        fields[#fields + 1] = '_wurk_cb_done:' .. jid
        fields[#fields + 1] = '1'
      end
    end
    redis.call('HSET', batch, unpack(fields))
    -- wurk-success-ack-committed: deletion-only cleanup must remain after this write.
    wurk_finish_success_ack(batch, live, failed)
  end
  return { removed, tonumber(pending), redis.call('SCARD', live), redis.call('SCARD', children) }
end
