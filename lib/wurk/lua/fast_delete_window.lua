-- Pro Fast API (§11) delete, one window of a queue list at a time.
-- Lua::FastDelete walks the list from the head with a cursor and calls this per
-- window, so Redis is held for one window, never for a copy of the whole queue.
-- KEYS[1] = queue:<name>
-- ARGV[1] = needle: `"jid":"<jid>"` or `"class":"<klass>"`, a plain substring
-- ARGV[2] = cursor: index of the window's first element
-- ARGV[3] = window size
-- ARGV[4] = tombstone, a value no payload can equal
-- ARGV[5] = most matches one call rewrites
-- Returns {next cursor or -1 when the list is done, removed, first removed
-- payload or false, 1 when tombstones are left in the window}. The next cursor is
-- then the same window again, so a walk goes on only once they are gone.
--
-- Every match in the window is LSET to the tombstone at the index LRANGE just
-- read it from, in this same atomic call, then LREM removes exactly those: only a
-- payload that matched is ever removed, whatever runs between calls. The LREM
-- scans from the end nearer the window.
--
-- Each LSET walks the list to its index, so a window dense with matches deep
-- in a long list costs one such walk per match. The call therefore stops after
-- ARGV[5] matches and hands the rest of the window to the next call. The LREM
-- still scans to the window (no remove-by-index), which bounds a removing call
-- deep in a long list: measured on a 1M-entry queue, 1,000 matches halfway in
-- held Redis 17ms in one call uncapped, ~10ms per call capped at 100.
--
-- One LREM is enough except on Dragonfly 1.39 and 2.2, where a count other than 1
-- or -1 can remove fewer entries than it finds (1.34 is right). Its reply is true,
-- so it is repeated for the rest, LREMS times at most to bound the call.
--
-- A tombstone the window already held is removed with the rest and not counted: a
-- delete that ran there before this was known left some behind.
local LREMS = 5
local key, needle, tombstone = KEYS[1], ARGV[1], ARGV[4]
local start = tonumber(ARGV[2])
local window = tonumber(ARGV[3])
local max_removed = tonumber(ARGV[5])
local items = redis.call('lrange', key, start, start + window - 1)
local removed, first, scanned = 0, false, #items
local tombstones, first_at = 0, 0
for i = 1, #items do
  local stale = items[i] == tombstone
  if stale or string.find(items[i], needle, 1, true) then
    if not stale then
      redis.call('lset', key, start + i - 1, tombstone)
      removed = removed + 1
      if not first then first = items[i] end
    end
    if tombstones == 0 then first_at = start + i - 1 end
    tombstones = tombstones + 1
    if tombstones >= max_removed then
      scanned = i
      break
    end
  end
end
if tombstones > 0 then
  local from_tail = start * 2 > redis.call('llen', key)
  local left = tombstones
  for _ = 1, LREMS do
    local gone = redis.call('lrem', key, from_tail and -left or left, tombstone)
    if gone == 0 then
      return redis.error_reply('ERR LREM left ' .. left .. ' deleted entries of ' .. key .. ' in place')
    end
    left = left - gone
    if left == 0 then break end
  end
  -- From the tail, the LREM may have taken older tombstones past this window.
  if left > 0 or redis.call('lindex', key, first_at) == tombstone then
    return {start, removed, first, 1}
  end
end
if scanned == #items and #items < window then return {-1, removed, first, 0} end
return {start + scanned - tombstones, removed, first, 0}
