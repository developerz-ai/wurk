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
  local meta = redis.call('HMGET', key, 'id', 'cursor', 'offset', 'size')
  local offset, size, limit = tonumber(meta[3]), tonumber(meta[4]), tonumber(ARGV[2])
  if not offset or not size or not limit or offset < 0 or offset > size or limit < 1 then
    return redis.error_reply('WURK invalid callback discovery checkpoint')
  end
  local encoded = redis.call('HGET', key, 'keys')
  if encoded then
    local ok, keys = pcall(cjson.decode, encoded)
    if not ok or type(keys) ~= 'table' or #keys ~= size then
      return redis.error_reply('WURK invalid callback discovery checkpoint')
    end
    for i = 1, size do
      if type(keys[i]) ~= 'string' or string.sub(keys[i], 1, 2) ~= 'b-' then
        return redis.error_reply('WURK invalid callback discovery checkpoint')
      end
    end
    for i = 1, size do redis.call('HSET', key, 'key:' .. (i - 1), keys[i]) end
    redis.call('HDEL', key, 'keys')
  end
  for i = offset, math.min(size, offset + limit) - 1 do
    local value = redis.call('HGET', key, 'key:' .. i)
    if not value then return redis.error_reply('WURK invalid callback discovery checkpoint') end
    meta[#meta + 1] = value
  end
  return meta
end
local id = kind == 'none' and '' or redis.call('HGET', key, 'id')
local offset = kind == 'none' and '0' or redis.call('HGET', key, 'offset')
if id ~= ARGV[2] or offset ~= ARGV[3] then return 0 end
local size = kind == 'none' and '0' or redis.call('HGET', key, 'size')
if ARGV[1] == 'install' then
  if offset ~= size then return 0 end
  local ok, keys = pcall(cjson.decode, ARGV[6])
  if not ok or type(keys) ~= 'table' or #keys ~= tonumber(ARGV[7]) then
    return redis.error_reply('WURK invalid callback discovery checkpoint')
  end
  if kind == 'none' then
    redis.call('HSET', key, 'protocol', 'wurk-callback-scan-v1', 'id', '00000000000000000000000000000000',
               'cursor', '0', 'offset', '0', 'size', '0')
  end
  for i, value in ipairs(keys) do redis.call('HSET', key, 'key:' .. (i - 1), value) end
  redis.call('HSET', key, 'protocol', 'wurk-callback-scan-v1', 'id', ARGV[4], 'cursor', ARGV[5],
              'offset', '0', 'size', ARGV[7])
  redis.call('HDEL', key, 'keys')
  return 1
end
if ARGV[1] == 'advance' and kind == 'hash' then
  if not tonumber(offset) or not tonumber(size) or tonumber(offset) >= tonumber(size) then return 0 end
  redis.call('HINCRBY', key, 'offset', 1)
  redis.call('HDEL', key, 'key:' .. offset)
  return 1
end
return redis.error_reply('WURK invalid callback discovery checkpoint')
