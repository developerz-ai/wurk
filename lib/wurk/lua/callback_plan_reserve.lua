-- The dirty intent predates planning; reserve one event only at a current drain boundary.
if redis.call('HGET', KEYS[1], '_wurk_callback_planner') ~= 'v1' then return {'idle'} end
if redis.call('HGET', KEYS[1], '_wurk_callback_protocol') ~= 'v1' or
   redis.call('HGET', KEYS[1], '_wurk_ack_protocol') ~= 'success-v1' then error('callback planner protocol unavailable') end
if redis.call('HGET', KEYS[1], '_wurk_callback_dirty') ~= '1' then return {'idle'} end
wurk_assert_no_ack_witness(KEYS[1])
local revision = redis.call('HGET', KEYS[1], '_wurk_callback_revision')
if not revision then error('callback planner revision unavailable') end
local event = ARGV[1]
if event ~= 'complete' and event ~= 'success' then error('unsupported callback plan event') end
local field, cursor = '_wurk_cb_plan:' .. event, '_wurk_cb_cursor:' .. event
local existing = redis.call('HGET', KEYS[1], field)
if existing then return {'ready', existing, redis.call('HGET', KEYS[1], cursor), revision} end
if redis.call('SCARD', KEYS[2]) ~= 0 or redis.call('SCARD', KEYS[3]) ~= 0 then return {'pending', revision} end
if event == 'success' and (tonumber(redis.call('HGET', KEYS[1], 'pending')) ~= 0 or
   redis.call('HGET', KEYS[1], 'death') == '1' or redis.call('SCARD', KEYS[4]) ~= 0) then
  return {'ineligible', revision}
end
if redis.call('HGET', KEYS[1], event) == '1' then error('callback planner cannot adopt an unowned fired event') end
local callbacks = redis.call('HGET', KEYS[1], 'callbacks')
if not callbacks then error('callback planner source has no callback registry') end
local queue = redis.call('HGET', KEYS[1], 'callback_queue')
if not queue or queue == '' then queue = 'default' end
local parent = redis.call('HGET', KEYS[1], 'parent_bid') or ''
local entries, count = cjson.decode(callbacks), 0
for _, entry in ipairs(entries) do if entry[1] == event then count = count + 1 end end
local plan = cjson.encode({1, callbacks, queue, parent, count})
redis.call('HSET', KEYS[1], field, plan, cursor, '0', event, '1', event .. '_at', ARGV[2])
-- callback-plan-reserved: later preparation/publication cannot change this event snapshot.
return {'ready', plan, '0', revision}
