if redis.call('HGET', KEYS[1], '_wurk_callback_revision') ~= ARGV[1] then return 0 end
if redis.call('SCARD', KEYS[2]) ~= 0 or redis.call('SCARD', KEYS[3]) ~= 0 then return 0 end
for _, event in ipairs({'complete', 'success'}) do
  local plan = redis.call('HGET', KEYS[1], '_wurk_cb_plan:' .. event)
  if plan then
    local count = cjson.decode(plan)[5]
    local cursor = redis.call('HGET', KEYS[1], '_wurk_cb_cursor:' .. event)
    -- Dragonfly 1.34 cjson numbers stringify as 1.0; this is a bounded registry position, not payload data.
    if not cursor or tonumber(cursor) ~= count then return 0 end
  elseif event == 'complete' then
    return 0
  elseif tonumber(redis.call('HGET', KEYS[1], 'pending')) == 0 and redis.call('HGET', KEYS[1], 'death') ~= '1' then
    return 0
  end
end
redis.call('HSET', KEYS[1], '_wurk_callback_dirty', '0')
return 1
