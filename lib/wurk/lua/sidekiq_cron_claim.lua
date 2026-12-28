-- Claims one occurrence of a native sidekiq-cron entry (SidekiqCron::Job#claim_slot?).
-- The ZADD is the gem's own, member, score and answer: a gem pod polling the same entry
-- sees nothing else. The receipt is this one attempt's, for asking again (Cron::Claim).
-- It is written first, so that a Redis out of memory refuses it with nothing claimed.
-- KEYS = [cron_job:<namespace>:<name>:enqueued, receipt]
-- ARGV = [receipt ttl, score, member]
-- Returns 1 when this attempt added the occurrence, 0 when another poller had.
if redis.call("exists", KEYS[2]) == 1 then return 1 end
if not redis.call("zscore", KEYS[1], ARGV[3]) then
  redis.call("set", KEYS[2], "1", "ex", ARGV[1])
end
return redis.call("zadd", KEYS[1], ARGV[2], ARGV[3])
