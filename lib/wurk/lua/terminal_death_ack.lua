-- Both lease and delivery generation fence the real native terminal mutation.
if redis.call('GET', KEYS[7]) ~= ARGV[4] then return false end
if redis.call('HGET', KEYS[6], ARGV[1]) ~= ARGV[3] then return false end
if redis.call('HGET', KEYS[1], '_wurk_ack_protocol') ~= 'success-v1' then
  return redis.error_reply('WURK terminal protocol unavailable')
end
return wurk_death_ack(KEYS[1], KEYS[2], KEYS[3], KEYS[4], KEYS[5], ARGV[1], ARGV[2], ARGV[3], KEYS[6])
