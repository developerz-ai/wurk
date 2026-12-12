local now = redis.call('TIME')
local milliseconds = tonumber(now[1]) * 1000 + math.floor(tonumber(now[2]) / 1000)
local score = redis.call('ZSCORE', KEYS[2], ARGV[2])
if not score or tonumber(score) > milliseconds then return 0 end
if not redis.call('SET', KEYS[1], ARGV[1], 'NX', 'PX', ARGV[3]) then return 0 end
redis.call('ZADD', KEYS[2], 'XX', milliseconds + tonumber(ARGV[3]), ARGV[2])
return 1
