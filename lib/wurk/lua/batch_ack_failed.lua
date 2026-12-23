-- Pro Batch: record a job that failed and will retry (transient failure).
-- SADDs the jid to the `failed` set and bumps `failures` only on the first
-- add, so `failures` == SCARD(b-<bid>-failed) == the number of jobs
-- currently in a failing/retrying state. Re-failures of the same jid are
-- idempotent. Cleared by BATCH_ACK_SUCCESS (retry passed) or
-- BATCH_ACK_COMPLETE (job died). Spec §2.5, §2.8.
--
-- A jid that is not live is not the batch's to count (it succeeded and was
-- delivered again, or was removed), and a batch that no longer exists is not
-- rebuilt to hold one failure.
--
-- `b-<bid>-failed` is born here, so it carries the same NX expiry stamp as
-- BATCH_PUSH.
-- KEYS = [b-<bid>, b-<bid>-failed, b-<bid>-jids]
-- ARGV = [jid, expiry_seconds]
-- Returns 1 when the failure is on record, 0 when it was not the batch's.
local recovered = wurk_failure_ack(KEYS[1], KEYS[2], ARGV[1], ARGV[2])
if recovered then return recovered end
if redis.call("exists", KEYS[1]) == 0 or redis.call("sismember", KEYS[3], ARGV[1]) == 0 then
  return 0
end
if redis.call("sadd", KEYS[2], ARGV[1]) == 1 then
  redis.call("hincrby", KEYS[1], "failures", 1)
end
redis.call("expire", KEYS[1], ARGV[2], "NX")
-- As long as the batch itself, see BATCH_PUSH.
redis.call("expire", KEYS[2], math.max(redis.call("ttl", KEYS[1]), tonumber(ARGV[2])), "NX")
return 1
