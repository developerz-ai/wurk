-- One window of the search on_conflict: :replace makes through the schedule or the
-- retry set when the lists are too long for unique_jobs_delete_job_by_digest.lua:
-- remove the first entry carrying the digest and return it, or say where to go on.
--
-- The cursor is the last entry read, looked up by rank, so entries that come or go
-- before it neither repeat nor skip any. When that entry itself is gone (the
-- scheduler pops due ones), the search goes on from the first entry of its score.
--
-- KEYS[1] = schedule or retry
-- ARGV = [digest, window, score to start from, last entry read or '']
-- Returns {payload} when it removed one, {false, score, last entry read} when there
-- may be more, {} at the end of the set.
local set, digest, window = KEYS[1], ARGV[1], tonumber(ARGV[2])
local rank = ARGV[4] ~= '' and redis.call('ZRANK', set, ARGV[4])
local from = rank and rank + 1 or redis.call('ZCOUNT', set, '-inf', '(' .. ARGV[3])
local items = redis.call('ZRANGE', set, from, from + window - 1, 'WITHSCORES')
for i = 1, #items, 2 do
  if string.find(items[i], digest, 1, true) then
    redis.call('ZREM', set, items[i])
    return { items[i] }
  end
end
if #items < window * 2 then return {} end
return { false, items[#items], items[#items - 1] }
