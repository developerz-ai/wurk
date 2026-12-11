if redis.call('HGET', KEYS[1], ARGV[1]) ~= ARGV[2] then error('callback preparation plan changed') end
local prepared = redis.call('HGET', KEYS[1], ARGV[3])
if prepared then return prepared end
redis.call('HSET', KEYS[1], ARGV[3], ARGV[4])
-- callback-prepared-retained: publication has not happened yet.
return ARGV[4]
