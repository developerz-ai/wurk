-- Default scheduler: take the members a sweep is done with out of their set, but
-- only those it still holds the lease on.
-- KEYS[1]   = retry | schedule
-- ARGV[1]   = the score the sweep's claim gave them (SCHEDULED_CLAIM's lease_end)
-- ARGV[2..] = members
-- Returns the number of members removed.
--
-- A member with another score is somebody else's by now: another scheduler claimed
-- it after this one's lease ran out, or the job already ran and was scheduled again
-- with the same payload, which is the same member. Removing it would lose that job.
-- One script, because either can happen between a ZSCORE and a ZREM.
local lease_end = tonumber(ARGV[1])
local scores = redis.call('ZMSCORE', KEYS[1], unpack(ARGV, 2))
local held = {}
for i = 1, #ARGV - 1 do
  local score = scores[i] and tonumber(scores[i])
  if score and math.abs(score - lease_end) < 0.001 then held[#held + 1] = ARGV[i + 1] end
end
if #held == 0 then return 0 end
return redis.call('ZREM', KEYS[1], unpack(held))
