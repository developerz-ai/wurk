-- Pro Batch: a child batch finished — drop it from the parent's pending
-- children and report the parent's drain state in the same call, so two
-- sibling children finishing at once cannot both read an empty `pkids`
-- (the SREM-then-SCARD round trips they used to make let both fire the
-- parent).
-- KEYS = [b-<parent>, b-<parent>-jids, b-<parent>-pkids]
-- ARGV = [child bid]
-- Returns [pending, live_jids, pending_kids] for the parent.
-- Planner callers additionally declare [child hash, child jids, child pkids]
-- and pass [revision, legacy-routing permission] after the child BID.
local planner
if KEYS[4] then
  if redis.call("hget", KEYS[4], "_wurk_callback_revision") ~= ARGV[2] or
     redis.call("hget", KEYS[4], "parent_bid") ~= string.sub(KEYS[1], 3) or
     redis.call("scard", KEYS[5]) ~= 0 or redis.call("scard", KEYS[6]) ~= 0 then
    return {}
  end
  if redis.call("exists", KEYS[1]) == 0 then return {} end
  planner = redis.call("hget", KEYS[1], "_wurk_callback_planner") or ""
  if planner ~= "v1" and ARGV[3] ~= "legacy" then return {} end
end
wurk_assert_no_ack_witness(KEYS[1])
if planner == "v1" and redis.call("sismember", KEYS[3], ARGV[1]) == 1 then
  redis.call("hset", KEYS[1], "_wurk_callback_dirty", "1")
end
redis.call("srem", KEYS[3], ARGV[1])
if redis.call("exists", KEYS[1]) == 0 then
  return { 0, -1, -1 }
end
return { tonumber(redis.call("hget", KEYS[1], "pending")) or 0,
         redis.call("scard", KEYS[2]), redis.call("scard", KEYS[3]), planner }
