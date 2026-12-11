-- Explicit terminal cohort: batch, generation ledger, journal.
-- No partial receipt object: the complete opaque member is accepted by one ZADD.
if redis.call('HGET', KEYS[1], '_wurk_ack_protocol') ~= 'success-v1' then
  return redis.error_reply('WURK terminal protocol unavailable')
end
local generation = redis.call('HGET', KEYS[2], ARGV[1])
if not generation then return redis.error_reply('WURK terminal generation unavailable') end
if generation ~= ARGV[2] then return 0 end
if redis.call('ZSCORE', KEYS[3], ARGV[3]) then return 1 end
if redis.call('SISMEMBER', KEYS[5], ARGV[1]) == 1 then return 1 end
if redis.call('SISMEMBER', KEYS[4], ARGV[1]) ~= 1 then
  return redis.error_reply('WURK terminal delivery is not admitted')
end
if redis.call('ZCARD', KEYS[3]) >= tonumber(ARGV[4]) then
  return redis.error_reply('WURK terminal journal capacity reached')
end
redis.call('ZADD', KEYS[3], 'NX', 0, ARGV[3])
return 1
