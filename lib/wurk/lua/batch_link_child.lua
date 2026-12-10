-- Parent admission must check the held recovery state in the same atomic
-- operation as membership changes, rather than a read before a Ruby pipeline.
-- KEYS = [parent hash, parent kids, parent pending kids]
-- ARGV = [child bid, expiry_seconds]
wurk_assert_no_ack_witness(KEYS[1])
redis.call('SADD', KEYS[2], ARGV[1])
redis.call('SADD', KEYS[3], ARGV[1])
redis.call('EXPIRE', KEYS[2], ARGV[2], 'NX')
redis.call('EXPIRE', KEYS[3], ARGV[2], 'NX')
return 1
