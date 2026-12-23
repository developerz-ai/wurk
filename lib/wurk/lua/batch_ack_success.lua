-- Every batch script that removes a member from `b-<bid>-jids` or
-- `b-<bid>-pkids` hands back the post-removal state — `pending`, live jids,
-- pending child batches — read inside the same atomic call. That is the
-- batch fire gate: a batch is drained when both sets are empty, and the
-- one script call that empties the second of them is the only one that can
-- observe the drain as a transition. Any other caller that sees both sets
-- empty removed nothing (a reclaimed re-run, a replay after a lost reply),
-- and is exactly the caller that has to re-drive the fire; the callback
-- markers absorb the repeat. A missing `b-<bid>` reports live = -1 so a
-- straggler acking into a deleted or expired batch can never fire it.
--
-- Pro Batch: ACK a job that completed successfully. SREM from the live
-- jids set and decrement pending iff the jid was a member (idempotent
-- against double-success on a flaky retry). A success also clears any
-- outstanding "currently failing" record for the jid (a retry that finally
-- passed), decrementing `failures` so it converges to the count of jobs
-- *still* failing — Sidekiq Pro semantics, spec §2.5. Also releases the
-- `#jobs` block hold (Batch#jobs), which is a member of the live set too.
-- A job's own hold on this batch goes with it (`hold:<jid>`, see
-- Batch#take_hold): the block has closed by the time the job acks, so a hold
-- still there was left by an earlier run killed inside it, and nothing else
-- would ever release it.
-- KEYS = [b-<bid>, b-<bid>-jids, b-<bid>-failed, b-<bid>-pkids]
-- ARGV = [jid]
-- Returns [removed (1/0), pending, live_jids, pending_kids].
if ARGV[2] then
  if KEYS[5] ~= KEYS[1] .. '-delivery-tokens' or
     redis.call('HGET', KEYS[1], '_wurk_ack_protocol') ~= 'success-v1' or
     redis.call('HGET', KEYS[5], ARGV[1]) ~= ARGV[2] then
    return redis.error_reply('WURK success delivery generation changed')
  end
end
if redis.call("exists", KEYS[1]) == 0 then
  return { redis.call("srem", KEYS[2], ARGV[1]), 0, -1, -1 }
end
local recovery = wurk_success_ack(KEYS[1], KEYS[2], KEYS[3], KEYS[4], ARGV[1], ARGV[2], KEYS[5])
if recovery then return recovery end
if redis.call("srem", KEYS[3], ARGV[1]) == 1 then
  redis.call("hincrby", KEYS[1], "failures", -1)
end
local removed = redis.call("srem", KEYS[2], ARGV[1])
local left = removed + redis.call("srem", KEYS[2], "hold:" .. ARGV[1])
local pending
if left > 0 then
  pending = redis.call("hincrby", KEYS[1], "pending", -left)
else
  pending = tonumber(redis.call("hget", KEYS[1], "pending")) or 0
end
return { removed, pending, redis.call("scard", KEYS[2]), redis.call("scard", KEYS[4]) }
