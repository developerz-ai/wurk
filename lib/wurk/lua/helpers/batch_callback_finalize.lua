-- One bounded outstanding operation per parent. Payload bytes are never cjson re-encoded.
local function wurk_finish_callback_admission(batch, live, queue_key, queues, expected)
  local raw = redis.call('HGET', batch, '_wurk_callback_admission')
  if not raw then return 1 end
  if raw ~= expected then return 0 end
  if redis.call('HGET', batch, '_wurk_callback_protocol') ~= 'v1' then
    error('unsupported callback admission protocol')
  end
  local receipt = cjson.decode(raw)
  if #receipt ~= 5 or receipt[1] ~= 1 or type(receipt[2]) ~= 'string' or
     type(receipt[3]) ~= 'string' or type(receipt[4]) ~= 'string' or type(receipt[5]) ~= 'string' then
    error('invalid callback admission witness')
  end
  local jid, queue, payload, expiry = receipt[2], receipt[3], receipt[4], receipt[5]
  if live ~= batch .. '-jids' or queue_key ~= 'queue:' .. queue or queues ~= 'queues' then
    error('callback admission declared keys disagree with witness')
  end
  redis.call('SADD', live, jid)
  redis.call('EXPIRE', live, expiry, 'NX')
  -- callback-member-installed: the charged operation still owns publication.
  local done = redis.call('HGET', batch, '_wurk_cb_done:' .. jid) == '1'
  local published = redis.call('HGET', batch, '_wurk_cb_published:' .. jid) == '1'
  if not done and not published then
    redis.call('SADD', queues, queue)
    redis.call('LPUSH', queue_key, payload)
    -- callback-queue-published: a missing reply may leave a duplicate delivery.
  end
  redis.call('HSET', batch, '_wurk_cb_published:' .. jid, '1')
  -- callback-publication-recorded: cleanup may now be replayed without pushing.
  redis.call('HDEL', batch, '_wurk_callback_admission')
  return 1
end
