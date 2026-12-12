-- No production path creates this protocol marker. Its activation requires a
-- separately proved all-mutator protocol and exclusion of legacy writers.
local function wurk_assert_no_ack_witness(batch, allow_failure, allow_death)
  wurk_assert_no_callback_admission(batch)
  local witnesses = redis.call('HMGET', batch, '_wurk_success_ack', '_wurk_failure_ack', '_wurk_death_ack')
  if witnesses[3] and not allow_death then
    error('unreconciled death acknowledgement; retry terminal acknowledgement before mutation')
  end
  if witnesses[1] then
    error('unreconciled success acknowledgement; retry Batch.ack_success before mutation')
  end
  if witnesses[2] and not allow_failure then
    error('unreconciled failure acknowledgement; retry batch acknowledgement before mutation')
  end
end
