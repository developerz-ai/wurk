-- Pro Batch: ACK a job that exhausted retries and died. Moves the jid from
-- "currently failing" to "died": SREMs from the failed set (decrementing
-- `failures` if it was recorded as failing), SADDs to died, and SREMs from
-- live jids so the batch can fire `:complete` even with terminally failed
-- jobs. `b-<bid>-failed` holds only currently-retrying jids; `b-<bid>-died`
-- holds terminally-dead ones (spec §2.8 — the two sets are distinct).
--
-- Only a member can die: a jid that is neither live nor already in `died` left
-- the batch before (it succeeded and was delivered again, or `remove_jobs` took
-- it out), and its death is not the batch's. The drain state is still reported,
-- so a fire lost with the earlier run is re-driven. A batch that no longer
-- exists reports live = -1 and is not written: every write below would create it.
--
-- A stale `hold:<jid>` goes with the job, as in BATCH_ACK_SUCCESS.
--
-- `b-<bid>-died` is born here, so it carries the same NX expiry stamp as
-- BATCH_PUSH.
-- KEYS = [b-<bid>, b-<bid>-jids, b-<bid>-died, b-<bid>-failed, b-<bid>-pkids]
-- ARGV = [jid, expiry_seconds]
-- Returns [live_jids, died_count, first_death, pending_kids, pending].
-- `first_death` is 1 the first time *any* jid is SADDed into the died set,
-- 0 thereafter — caller uses it to fire `:death` exactly once per batch. It is
-- -1 when the jid is not a member, or there is no batch: no `:death` is due.
local recovered = wurk_death_ack(KEYS[1], KEYS[2], KEYS[3], KEYS[4], KEYS[5], ARGV[1], ARGV[2], nil, KEYS[6])
if recovered then return recovered end
wurk_assert_no_ack_witness(KEYS[1])
if redis.call("exists", KEYS[1]) == 0 then
  redis.call("srem", KEYS[2], ARGV[1])
  return { -1, 0, -1, -1, 0 }
end
if redis.call("srem", KEYS[2], "hold:" .. ARGV[1]) == 1 then
  redis.call("hincrby", KEYS[1], "pending", -1)
end
local was_live = redis.call("srem", KEYS[2], ARGV[1])
if was_live == 0 and redis.call("sismember", KEYS[3], ARGV[1]) == 0 then
  return { redis.call("scard", KEYS[2]), redis.call("scard", KEYS[3]), -1,
           redis.call("scard", KEYS[5]), tonumber(redis.call("hget", KEYS[1], "pending")) or 0 }
end
local was_pre_existing_death = redis.call("scard", KEYS[3])
if redis.call("srem", KEYS[4], ARGV[1]) == 1 then
  redis.call("hincrby", KEYS[1], "failures", -1)
end
local died_added = redis.call("sadd", KEYS[3], ARGV[1])
redis.call("expire", KEYS[1], ARGV[2], "NX")
-- As long as the batch itself, see BATCH_PUSH.
redis.call("expire", KEYS[3], math.max(redis.call("ttl", KEYS[1]), tonumber(ARGV[2])), "NX")
local first_death = 0
if was_pre_existing_death == 0 and died_added == 1 then
  first_death = 1
end
return { redis.call("scard", KEYS[2]), redis.call("scard", KEYS[3]), first_death,
         redis.call("scard", KEYS[5]), tonumber(redis.call("hget", KEYS[1], "pending")) or 0 }
