-- Moves a page of jobs from a sorted set into the dead set (DeadSet#kill_page).
-- One script, so a job is always in one of the two, and a job another process
-- took first is left alone. The dead set is written before the source is, for
-- the reason Lua::RELIABLE_REQUEUE gives.
-- redis-client sends this again when the reply is lost. A job already in the
-- dead set at the very score it was to get was moved by that first run, and is
-- answered like one moved now.
-- KEYS = [source set, dead set]
-- ARGV = [score, payload, ...]
-- Returns the payloads moved.
local source, dead = KEYS[1], KEYS[2]
local moved = {}
for i = 1, #ARGV, 2 do
  local at, job = ARGV[i], ARGV[i + 1]
  if redis.call("zscore", source, job) then
    redis.call("zadd", dead, at, job)
    if source ~= dead then redis.call("zrem", source, job) end
    moved[#moved + 1] = job
  elseif tonumber(redis.call("zscore", dead, job) or "") == tonumber(at) then
    moved[#moved + 1] = job
  end
end
return moved
