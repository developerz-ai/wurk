local function wurk_failure_ack(batch, failed, jid, expiry)
  wurk_assert_no_callback_admission(batch)
  local protocol = redis.call('HGET', batch, '_wurk_ack_protocol')
  wurk_assert_no_ack_witness(batch, protocol == 'success-v1')
  if not protocol then return nil end
  if protocol ~= 'success-v1' then error('unsupported batch acknowledgement protocol') end
  -- Reject values that could fail EXPIRE or delete the batch after committing the witness.
  if not expiry or not string.match(expiry, '^[1-9]%d*$') or tonumber(expiry) > 2147483647 then
    error('invalid failure acknowledgement expiry')
  end
  wurk_finish_failure_ack(batch, failed)
  if redis.call('SISMEMBER', failed, jid) == 0 then
    local failures = wurk_increment_count(redis.call('HGET', batch, 'failures'))
    redis.call('HSET', batch, 'failures', failures, '_wurk_failure_ack', jid, '_wurk_failure_ack_expiry', expiry)
    -- wurk-failure-ack-committed: keep the witness until failed membership is durable.
    wurk_finish_failure_ack(batch, failed)
  end
  return 1
end
