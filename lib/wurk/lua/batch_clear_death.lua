-- A terminal acknowledgement sets the death flag before populating died.
-- Check both in the same command boundary as clearing the flag.
-- KEYS = [batch, died, dead-batches]; ARGV = [bid]
if redis.call('HEXISTS', KEYS[1], '_wurk_death_ack') == 1 or redis.call('SCARD', KEYS[2]) > 0 then
  return 0
end
redis.call('HDEL', KEYS[1], 'death')
redis.call('ZREM', KEYS[3], ARGV[1])
return 1
