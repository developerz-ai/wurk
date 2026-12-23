-- Concurrent limiter: read-only probe — slots still held plus the soonest of
-- their expiries, in one atomic round trip.
-- A slot whose holder was killed stays in the ZSET until the next acquire evicts
-- it, so ZCARD reports a limiter as full that would admit the next caller. This
-- counts what limiter_concurrent_acquire.lua would keep: it evicts
-- [-inf, now), so a score of exactly now is still held. Like
-- limiter_window_status.lua it never trims, and reads the Redis clock.
-- KEYS[1] = lmtr-cs:<name>
-- Returns {held, soonest_expiry_or_-1}.
local now = redis.call('TIME')[1]
local held = redis.call('ZCOUNT', KEYS[1], now, '+inf')
local soonest = redis.call('ZRANGEBYSCORE', KEYS[1], now, '+inf', 'WITHSCORES', 'LIMIT', 0, 1)
return {held, soonest[2] or '-1'}
