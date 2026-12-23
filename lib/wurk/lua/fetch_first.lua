-- Reliable fetch across many queues in one round trip: the first non-empty
-- public queue, in the order the caller passed them, has its tail moved onto
-- the head of its own private list.
--
-- Why a script: `Fetcher::Reliable#walk` used to send one LMOVE per queue, so a
-- capsule serving 100 mostly-empty queues paid 100 round trips per fetch before
-- it reached the job on the last one. The walk still leads with a bare LMOVE on
-- the first queue and hands this script the rest only after a miss
-- (Fetcher::ManyQueues has the measurement). The order is decided in Ruby
-- (strict declaration order, or the weighted shuffle, with paused queues
-- already removed), so the script only walks it; it never reorders or filters.
--
-- Every key is passed in KEYS — the private lists are written, the public
-- queues are read and written — so nothing here builds a key name.
--
-- KEYS[n]     = queue:<name>                           public queue n of N
-- KEYS[N + n] = queue:<name>|<host>|<pid>|<nonce>|<i>  its private list
--
-- Returns {n, payload} for the queue the job came from, nil when every queue
-- was empty.
--
-- Past PER queues, one EXISTS first asks whether a run of PER holds anything, and
-- an empty run is stepped over whole: a pass over 100 empty queues is 7 commands
-- instead of 100 (125us -> 35us of server time on Redis 8.12). Up to PER queues
-- the EXISTS would only be one command more.
local PER = 16
local count = #KEYS / 2
for from = 1, count, PER do
  local upto = math.min(from + PER - 1, count)
  if count <= PER or redis.call('EXISTS', unpack(KEYS, from, upto)) > 0 then
    for i = from, upto do
      local job = redis.call('LMOVE', KEYS[i], KEYS[count + i], 'RIGHT', 'LEFT')
      if job then
        return { i, job }
      end
    end
  end
end
return nil
