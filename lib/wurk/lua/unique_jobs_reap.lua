-- Wurk only: delete a digest the reaper found no job for, unless it was locked again
-- since. Taking a lock scores its digest anew, so a score past the cutoff the reaper
-- judged by is a later lock, whose job the reaper has not looked for.
-- KEYS = [digest, queued, primed, locked, info,
--         run_digest, run_queued, run_primed, run_locked, run_info, digests, expiring_digests]
-- ARGV = [cutoff]
-- Returns 1 when it deleted the digest, 0 when it left it.
local digest, cutoff = KEYS[1], tonumber(ARGV[1])
for i = 11, 12 do
  local score = redis.call("ZSCORE", KEYS[i], digest)
  if score and tonumber(score) > cutoff then return 0 end
end

redis.call("UNLINK", unpack(KEYS, 1, 10))
redis.call("ZREM", KEYS[11], digest)
redis.call("ZREM", KEYS[12], digest)
return 1
