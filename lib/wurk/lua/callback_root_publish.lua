-- Root callbacks have no manufactured parent membership. Ambiguous accepted pushes remain at least once.
if redis.call('HGET', KEYS[1], ARGV[1]) ~= ARGV[2] then error('root callback prepared payload changed') end
if redis.call('HGET', KEYS[1], ARGV[3]) == '1' then return 1 end
local payload = cjson.decode(ARGV[2])
if payload['bid'] then error('root callback unexpectedly has a parent') end
if KEYS[2] ~= 'queue:' .. payload['queue'] then error('root callback declared queue disagrees') end
redis.call('SADD', KEYS[3], payload['queue'])
redis.call('LPUSH', KEYS[2], ARGV[2])
-- root-callback-enqueued: a lost result must retain the prepared payload.
redis.call('HSET', KEYS[1], ARGV[3], '1')
return 1
