local function wurk_death_ack(batch, live, died, failed, children, jid, expiry)
  wurk_assert_no_callback_admission(batch)
  if redis.call('HGET', batch, '_wurk_ack_protocol') ~= 'success-v1' then return nil end
  wurk_assert_no_ack_witness(batch, true, true)
  if not expiry or not string.match(expiry, '^[1-9]%d*$') or tonumber(expiry) > 2147483647 then
    error('invalid death acknowledgement expiry')
  end
  wurk_finish_failure_ack(batch, failed)

  local function finish(witness)
    redis.call('SADD', died, witness[1])
    redis.call('EXPIRE', batch, witness[2], 'NX')
    redis.call('EXPIRE', died, witness[2], 'NX')
    redis.call('SREM', failed, witness[1])
    redis.call('SREM', live, witness[1])
    redis.call('HDEL', batch, '_wurk_death_ack', '_wurk_death_ack_expiry', '_wurk_death_ack_first')
  end

  local first_death = 0
  local witness = redis.call('HMGET', batch, '_wurk_death_ack', '_wurk_death_ack_expiry', '_wurk_death_ack_first')
  if witness[1] then
    first_death = tonumber(witness[3])
    finish(witness)
  end
  if redis.call('SISMEMBER', died, jid) == 0 then
    local failures = wurk_validate_count(redis.call('HGET', batch, 'failures'))
    if redis.call('SISMEMBER', failed, jid) == 1 then failures = wurk_decrement_count(failures) end
    if redis.call('SCARD', died) == 0 then first_death = 1 end
    redis.call('HSET', batch, 'death', '1', 'failures', failures,
      '_wurk_death_ack', jid, '_wurk_death_ack_expiry', expiry, '_wurk_death_ack_first', first_death)
    -- wurk-death-ack-committed: retain live membership until death is materialized.
    finish({jid, expiry, first_death})
  end
  return {redis.call('SCARD', live), redis.call('SCARD', died), first_death,
    redis.call('SCARD', children), tonumber(redis.call('HGET', batch, 'pending')) or 0, 1}
end
