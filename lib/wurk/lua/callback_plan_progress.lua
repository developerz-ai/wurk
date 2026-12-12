if redis.call('HGET', KEYS[1], ARGV[1]) ~= ARGV[2] then error('callback publication plan changed') end
if redis.call('HGET', KEYS[1], ARGV[3]) ~= ARGV[4] then return 0 end
redis.call('HSET', KEYS[1], ARGV[3], ARGV[5])
return 1
