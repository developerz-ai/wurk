-- Points limiter: post-call adjust. `delta` is signed — positive refunds
-- unused estimate, negative records an under-estimate. Clamped to [0, cap].
-- What has refilled since the last write is added first: a charge taken from the
-- stored balance alone was clamped at 0, and the refill then handed it back.
-- KEYS[1] = lmtr-p:<name>
-- ARGV[1] = delta (float)
-- ARGV[2] = cap
-- ARGV[3] = ttl
-- ARGV[4] = refill_per_sec
-- Returns the new points balance.
local key = KEYS[1]
local t = redis.call('TIME')
local now = tonumber(t[1]) + tonumber(t[2]) / 1000000
local delta = tonumber(ARGV[1])
local cap = tonumber(ARGV[2])
local ttl = tonumber(ARGV[3])
local refill = tonumber(ARGV[4])
local data = redis.call('HMGET', key, 'points', 'last')
-- A missing key is a full bucket, as limiter_points_acquire.lua reads it: the
-- state was reset, or expired, while the caller's block was still running.
local points = tonumber(data[1] or cap)
local elapsed = now - tonumber(data[2] or now)
if elapsed < 0 then elapsed = 0 end
local refilled = math.min(points + (elapsed * refill), cap)
local new_val = math.max(math.min(refilled + delta, cap), 0)
redis.call('HSET', key, 'points', tostring(new_val), 'last', tostring(now))
redis.call('EXPIRE', key, ttl)
return tostring(new_val)
