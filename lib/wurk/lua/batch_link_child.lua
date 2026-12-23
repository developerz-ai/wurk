-- Parent admission must check the held recovery state in the same atomic
-- operation as membership changes, rather than a read before a Ruby pipeline.
-- KEYS = [parent hash, parent kids, parent pending kids, child hash, batches, tag sets...]
-- ARGV = [child bid, parent set expiry, child expiry, timestamp, trim score, trim rank, hash fields...]
local function assert_type(key, expected)
  local actual = redis.call('TYPE', key).ok
  if actual ~= 'none' and actual ~= expected then
    error('invalid batch admission key type for ' .. key)
  end
end

wurk_assert_no_ack_witness(KEYS[1])
assert_type(KEYS[2], 'set')
assert_type(KEYS[3], 'set')
if KEYS[4] then
  assert_type(KEYS[4], 'hash')
  assert_type(KEYS[5], 'zset')
  for i = 6, #KEYS do
    assert_type(KEYS[i], 'set')
  end

  redis.call('HSET', KEYS[4], unpack(ARGV, 7))
  redis.call('EXPIRE', KEYS[4], ARGV[3])
  redis.call('ZADD', KEYS[5], ARGV[4], ARGV[1])
  redis.call('ZREMRANGEBYSCORE', KEYS[5], '-inf', ARGV[5])
  redis.call('ZREMRANGEBYRANK', KEYS[5], 0, ARGV[6])
  for i = 6, #KEYS do
    redis.call('SADD', KEYS[i], ARGV[1])
    redis.call('EXPIRE', KEYS[i], ARGV[3], 'NX')
    redis.call('EXPIRE', KEYS[i], ARGV[3], 'GT')
  end
end

redis.call('SADD', KEYS[2], ARGV[1])
redis.call('SADD', KEYS[3], ARGV[1])
-- As long as the batch itself, see BATCH_PUSH.
redis.call("expire", KEYS[2], math.max(redis.call("ttl", KEYS[1]), tonumber(ARGV[2])), "NX")
redis.call("expire", KEYS[3], math.max(redis.call("ttl", KEYS[1]), tonumber(ARGV[2])), "NX")
return 1
