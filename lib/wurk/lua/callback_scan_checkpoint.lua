-- The retained page is written once. Progress compares only its generation and offset.
local key = KEYS[1]
local kind = redis.call('TYPE', key).ok
if kind ~= 'none' and kind ~= 'hash' then
  return redis.error_reply('WURK invalid callback discovery checkpoint')
end
if kind == 'hash' and redis.call('HGET', key, 'protocol') ~= 'wurk-callback-scan-v1' then
  return redis.error_reply('WURK invalid callback discovery checkpoint')
end
if ARGV[1] == 'read' then
  if kind == 'none' then return {} end
  return redis.call('HMGET', key, 'id', 'cursor', 'offset', 'size', 'keys')
end
local id = kind == 'none' and '' or redis.call('HGET', key, 'id')
local offset = kind == 'none' and '0' or redis.call('HGET', key, 'offset')
if id ~= ARGV[2] or offset ~= ARGV[3] then return 0 end
local size = kind == 'none' and '0' or redis.call('HGET', key, 'size')
if ARGV[1] == 'install' then
  if offset ~= size then return 0 end
  redis.call('HSET', key, 'protocol', 'wurk-callback-scan-v1', 'id', ARGV[4], 'cursor', ARGV[5],
             'offset', '0', 'keys', ARGV[6], 'size', ARGV[7])
  return 1
end
if ARGV[1] == 'advance' and kind == 'hash' then
  if not tonumber(offset) or not tonumber(size) or tonumber(offset) >= tonumber(size) then return 0 end
  redis.call('HINCRBY', key, 'offset', 1)
  return 1
end
return redis.error_reply('WURK invalid callback discovery checkpoint')
