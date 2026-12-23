-- Scratch ownership and waiter notification proof.
-- ARGV = [jid, token, limit]
local digest, locked, info = KEYS[1], KEYS[4], KEYS[5]
local queued, digests, expiring = KEYS[2], KEYS[7], KEYS[8]
local jid, token = ARGV[1], ARGV[2]
if not token or token == "" or redis.call("HGET", locked, jid) ~= token then return 0 end
redis.call("HDEL", locked, jid)
if redis.call("GET", digest) == jid then
  local next_holder = redis.call("HRANDFIELD", locked)
  if next_holder then
    redis.call("SET", digest, next_holder, "XX", "KEEPTTL")
  else
    redis.call("UNLINK", digest, info)
  end
end
if redis.call("HLEN", locked) == 0 then
  redis.call("ZREM", digests, digest)
  redis.call("ZREM", expiring, digest)
end
-- No more signals than the lock has slots, as in unique_jobs_unlock.lua.
local slots = math.max(tonumber(ARGV[3]) or 1, 1)
if #redis.call("LPOS", queued, "1", "COUNT", slots) < slots then
  local created = redis.call("EXISTS", queued) == 0
  redis.call("LPUSH", queued, "1")
  if created then redis.call("PEXPIRE", queued, 5000) end
end
return 1
