-- KEYS parent hash; ARGV jid, queue, original payload, expiry.
if redis.call('EXISTS', KEYS[1]) ~= 1 then error('callback parent unavailable') end
if redis.call('HGET', KEYS[1], '_wurk_callback_protocol') ~= 'v1' or
   redis.call('HGET', KEYS[1], '_wurk_ack_protocol') ~= 'success-v1' then
  error('callback parent protocol unavailable')
end
wurk_assert_no_ack_witness(KEYS[1])
local jid, queue, payload, expiry = ARGV[1], ARGV[2], ARGV[3], ARGV[4]
local fingerprint = redis.sha1hex(payload)
local registered = redis.call('HGET', KEYS[1], '_wurk_cb_registered:' .. jid)
if registered and registered ~= fingerprint then error('callback operation payload changed') end
if redis.call('HGET', KEYS[1], '_wurk_cb_done:' .. jid) == '1' then return 2 end
if redis.call('HGET', KEYS[1], '_wurk_cb_published:' .. jid) == '1' then return 1 end
if redis.call('HEXISTS', KEYS[1], '_wurk_cb_registered:' .. jid) == 1 then
  error('callback registration has neither publication nor admission witness')
end
-- An accepted admission remains replayable; only fresh planner admissions require current authority.
if ARGV[5] then
  if ARGV[5] ~= 'planner-v1' then error('unsupported callback admission requirement') end
  -- The child's notifications are existing work. The parent's death only
  -- suppresses that batch's own success plan at its drain boundary.
  if redis.call('HGET', KEYS[1], '_wurk_callback_planner') ~= 'v1' then
    error('callback parent planner authority unavailable')
  end
end
local item = cjson.decode(payload)
if item['jid'] ~= jid or item['queue'] ~= queue or item['bid'] ~= string.sub(KEYS[1], 3) or
   item['class'] ~= 'Wurk::Batch::CallbackJob' then error('callback payload authority mismatch') end
local total = wurk_increment_count(redis.call('HGET', KEYS[1], 'total'))
local pending = wurk_increment_count(redis.call('HGET', KEYS[1], 'pending'))
local witness = cjson.encode({1, jid, queue, payload, expiry})
redis.call('HSET', KEYS[1], 'total', total, 'pending', pending,
  '_wurk_cb_registered:' .. jid, fingerprint, '_wurk_callback_admission', witness)
-- callback-admission-committed: finalize without charging this operation again.
wurk_finish_callback_admission(KEYS[1], KEYS[2], KEYS[3], KEYS[4], witness)
return 1
