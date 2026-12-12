local function wurk_finish_success_ack(batch, live, failed, tokens)
  local jid = redis.call('HGET', batch, '_wurk_success_ack')
  if not jid then return end
  local generation = redis.call('HGET', batch, '_wurk_success_ack_generation')
  if generation then
    if not tokens then error('generation-bound success recovery requires its declared token ledger') end
    local current = redis.call('HGET', tokens, jid)
    if not current then error('success generation authority unavailable') end
    if current ~= generation then
      redis.call('HDEL', batch, '_wurk_success_ack', '_wurk_success_ack_generation')
      return
    end
  end
  redis.call('SREM', live, jid)
  redis.call('SREM', failed, jid)
  redis.call('HDEL', batch, '_wurk_success_ack', '_wurk_success_ack_generation')
end
