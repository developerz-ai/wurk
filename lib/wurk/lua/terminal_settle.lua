if redis.call('GET', KEYS[1]) ~= ARGV[1] then return 0 end
local removed = redis.call('ZREM', KEYS[2], ARGV[2])
redis.call('DEL', KEYS[1])
return removed
