-- Wurk only: a job that died or was deleted gives back what its own jid holds of a
-- digest, the push lock and the runtime lock, whatever the lock type. Another job's
-- lock on the same digest is left whole. The gem deletes every key of the digest,
-- which frees the lock of an until_executing job's successor, of the other holders
-- under a lock_limit, and of the holder a rejected duplicate in the dead set names.
-- KEYS = [digest, queued, primed, locked, info,
--         run_digest, run_queued, run_primed, run_locked, run_info, digests, expiring_digests]
-- ARGV = [jid]
-- Returns how many of the two locks the jid held.
local job_id, digests, expiring = ARGV[1], KEYS[11], KEYS[12]

-- Jobs on their way into the lock; a "1" is an unlock's wake signal, not a job.
local function jobs(list)
  return redis.call("LLEN", list) - #redis.call("LPOS", list, "1", "COUNT", 0)
end

local function release(digest, queued, primed, locked, info)
  redis.call("LREM", queued, 0, job_id)
  redis.call("LREM", primed, 0, job_id)
  local held = redis.call("HDEL", locked, job_id)
  if redis.call("HLEN", locked) + jobs(queued) + jobs(primed) == 0 then
    redis.call("UNLINK", digest, queued, primed, locked, info)
    redis.call("ZREM", digests, digest)
    redis.call("ZREM", expiring, digest)
  elseif redis.call("GET", digest) == job_id then
    redis.call("UNLINK", digest)
  end
  return held
end

return release(KEYS[1], KEYS[2], KEYS[3], KEYS[4], KEYS[5]) + release(KEYS[6], KEYS[7], KEYS[8], KEYS[9], KEYS[10])
