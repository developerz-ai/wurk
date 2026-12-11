local function wurk_finish_failure_ack(batch, failed)
  local witness = redis.call('HMGET', batch, '_wurk_failure_ack', '_wurk_failure_ack_expiry')
  if not witness[1] then return end
  redis.call('SADD', failed, witness[1])
  redis.call('EXPIRE', batch, witness[2], 'NX')
  redis.call('EXPIRE', failed, witness[2], 'NX')
  redis.call('HDEL', batch, '_wurk_failure_ack', '_wurk_failure_ack_expiry')
end
