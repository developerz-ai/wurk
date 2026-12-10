-- 0 runnable, 1 terminally accepted/completed, 2 obsolete, -1 unknown authority.
if redis.call('HGET', KEYS[1], '_wurk_ack_protocol') ~= 'success-v1' then return -1 end
local generation = redis.call('HGET', KEYS[2], ARGV[1])
if not generation then return -1 end
if generation ~= ARGV[2] then return 2 end
if redis.call('HGET', KEYS[1], '_wurk_success_generation:' .. ARGV[1]) == ARGV[2] then
  if redis.call('HGET', KEYS[1], '_wurk_success_ack') == ARGV[1] and
     redis.call('HGET', KEYS[1], '_wurk_success_ack_generation') == ARGV[2] then
    wurk_finish_success_ack(KEYS[1], KEYS[5], KEYS[6], KEYS[2])
  end
  return 1
end
if redis.call('ZSCORE', KEYS[3], ARGV[3]) or redis.call('SISMEMBER', KEYS[4], ARGV[1]) == 1 then return 1 end
if redis.call('SISMEMBER', KEYS[5], ARGV[1]) ~= 1 then return -1 end
return 0
