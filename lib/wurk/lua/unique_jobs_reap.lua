-- Wurk only: delete a digest the reaper found no job for, unless it was locked again
-- since. Taking a lock scores its digest anew, so a score past the cutoff the reaper
-- judged by is a later lock, whose job the reaper has not looked for. That goes for the
-- runtime lock too, scored under its own digest. A digest with no score left was let go
-- since: by its owner, or by a later job that may be on its way to the runtime lock.
-- KEYS = [digest, queued, primed, locked, info,
--         run_digest, run_queued, run_primed, run_locked, run_info, digests, expiring_digests]
-- ARGV = [cutoff]
-- Returns 1 when it deleted the digest, 0 when it left it.
local digest, run_digest, digests, expiring, cutoff = KEYS[1], KEYS[6], KEYS[11], KEYS[12], tonumber(ARGV[1])

local function latest_score(member)
  return math.max(tonumber(redis.call("ZSCORE", digests, member) or -1),
                  tonumber(redis.call("ZSCORE", expiring, member) or -1))
end

local score = latest_score(digest)
if score < 0 or score > cutoff or latest_score(run_digest) > cutoff then return 0 end

redis.call("UNLINK", unpack(KEYS, 1, 10))
redis.call("ZREM", digests, digest)
redis.call("ZREM", expiring, digest)
return 1
