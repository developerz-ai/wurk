# frozen_string_literal: true

require 'digest'

module Wurk
  # EVALSHA-cached Lua scripts. Loaded once per pool, never re-uploaded.
  # Multi-pop, atomic schedule promotion, batch ops.
  #
  # Source strings are intentionally bare — the SHA1 of each is computed
  # at load time and is the same value Redis reports from `SCRIPT LOAD`.
  # Whitespace edits change the SHA, which forces a re-upload at runtime.
  #
  # `:zpopbyscore` implements the pop-one-due-entry step in sidekiq-free.md
  # §1.8. It is the minimal expression of that step — range by score, take one,
  # remove it, return it — and there is no room to write it differently without
  # changing what it does.
  module Lua
    ZPOPBYSCORE = <<~LUA
      local key, now = KEYS[1], ARGV[1]
      local jobs = redis.call("zrange", key, "-inf", now, "byscore", "limit", 0, 1)
      if jobs[1] then
        redis.call("zrem", key, jobs[1])
        return jobs[1]
      end
    LUA

    # Pro reliable scheduler: atomically promote all due jobs in a sorted
    # set to their target queues. Pure-Ruby promotion does ZRANGE → ZREM →
    # LPUSH non-atomically and can lose jobs on a mid-step crash.
    #
    # Each promoted payload is restamped with a fresh `enqueued_at` (ARGV[3],
    # epoch ms): that field marks arrival on an *immediate* queue, so a job
    # leaving `schedule`/`retry` must get a new one at promotion rather than
    # keep its stale scheduled-origin value (or none). This matches the default
    # Ruby scheduler, whose push path restamps `enqueued_at` too
    # (Client#push_plain / #push_batched) — so both schedulers emit
    # wire-identical promoted payloads (spec §7.1).
    #
    # The restamp is a surgical string patch, NOT a cjson.decode -> cjson.encode
    # round-trip: cjson maps every JSON number to a Lua double, so re-encoding
    # would silently corrupt integer args past 2^53 (snowflake IDs, 64-bit
    # counters) and reformat 15+ digit numbers into scientific notation --
    # breaking wire-compat AND diverging from the loss-free Ruby scheduler,
    # whose Ruby-side JSON keeps big integers exact. So the stored member is
    # preserved byte-for-byte and only its top-level `enqueued_at` is rewritten:
    # replaced in place when present (retry members keep theirs), inserted after
    # the opening brace when absent (schedule members are stored stripped of it,
    # via Client#push_scheduled). cjson.decode is still called -- but only to
    # read the `queue` string and test for a top-level `enqueued_at`, never to
    # re-serialize, so a lossy decode never reaches the payload.
    #
    # An arg can hold a hash with its own `enqueued_at` key, ahead of the
    # top-level one, and key order is the producer's (a stock Sidekiq client
    # orders its own). `next_key` finds every `enqueued_at` *key* -- an
    # unescaped quote right after `{` or `,` can only open one, never sit inside
    # a string -- and when there is more than one, `depth` counts brackets
    # outside strings to take the one at depth 1. A job has one such key nearly
    # always, so the scan is the rare path.
    # A member that is not a JSON object naming a string `queue` (garbage bytes,
    # a bare scalar, a nil/numeric queue) can never be promoted. Raising on it
    # would abort the script at the same lowest-scored member on every sweep —
    # and since one Ruby call drains `retry` before `schedule`, a single poison
    # retry would starve the whole cluster's scheduled jobs. It is moved to the
    # dead set (scored `now`, like a kill) so it stays inspectable, and the
    # sweep continues. pcall keeps a failed decode from raising out of the script.
    # Each one moved is counted into the death counter the way
    # `lua/count_death.lua` counts (Metrics::Deaths), under queue `unknown`.
    # KEYS = [sorted_set, queues_set, dead_set, deaths_hash]
    # ARGV = [cutoff, queue_prefix, now_ms, batch, deaths_max_fields, deaths_overflow_field, dead_at, mode]
    # mode=snapshot returns [cutoff, count]; an empty cutoff captures server TIME.
    # Without snapshot mode the result is an integer; omitted dead_at uses cutoff.
    # Returns the number of members handled (promoted or moved to dead).
    # Order matters: decode + push BEFORE zrem. Redis Lua has no rollback,
    # so a failed cjson.decode after a zrem would lose the job. Decode first;
    # push first; only then remove from the sorted set — and zrem the ORIGINAL
    # member, not the restamped copy. Worst case is a crash between lpush and
    # zrem → at-least-once redelivery, never loss.
    # ARGV[4] caps members per call: Lua is atomic and single-threaded in
    # Redis, so an unbatched promote of a post-outage backlog (100k+ due
    # members) would block every client for the whole sweep. The Ruby caller
    # loops until a short batch comes back.
    # The first line is a Lua comment to Redis and Valkey. Dragonfly reads it as
    # a per-script grant, because this script alone derives its target key from
    # the payload (`ARGV[2] .. q`) and that server refuses undeclared keys by
    # default. It spares operators the server-wide allow-undeclared-keys flag,
    # which serializes every script and cost about 3x script throughput.
    RELIABLE_SCHEDULE_PROMOTE = <<~LUA
      --!df flags=allow-undeclared-keys
      local function is_space(b) return b == 32 or b == 9 or b == 10 or b == 13 end
      local function next_key(job, init)
        while true do
          local s, e = string.find(job, '"enqueued_at"', init, true)
          if not s then return nil end
          local j = s - 1
          while is_space(string.byte(job, j)) do j = j - 1 end
          local b = string.byte(job, j)
          if (b == 123 or b == 44) and string.find(job, '^%s*:', e + 1) then return j, e end
          init = e + 1
        end
      end
      -- Nesting depth just before `stop`. Resumes where the previous call
      -- stopped, so the candidates of one payload, asked in order, cost one
      -- pass over it rather than one each.
      local function depth_scanner(job)
        local d, i = 0, 1
        return function(stop)
          while true do
            local p = string.find(job, '[{}%[%]"]', i)
            if not p or p >= stop then return d end
            local c = string.byte(job, p)
            i = p + 1
            if c == 34 then
              repeat
                local e = string.find(job, '["\\\\]', i)
                i = e + (string.byte(job, e) == 92 and 2 or 1)
              until string.byte(job, e) == 34
            elseif c == 123 or c == 91 then d = d + 1 else d = d - 1 end
          end
        end
      end
      local function restamp(job, has)
        if not has then return (string.gsub(job, '^{', '{"enqueued_at":' .. ARGV[3] .. ',', 1)) end
        local p, e = next_key(job, 1)
        if p and next_key(job, e + 1) then
          local depth = depth_scanner(job)
          while p and depth(p + 1) ~= 1 do p, e = next_key(job, e + 1) end
        end
        if not p then return job end
        local _, last, colon = string.find(job, '^(%s*:%s*)%-?%d[%d.eE+-]*', e + 1)
        if not last then return job end
        return string.sub(job, 1, e) .. colon .. ARGV[3] .. string.sub(job, last + 1)
      end
      local function label(v) if type(v) == "string" and v ~= "" then return v end end
      -- Best effort, pcall only: a refused count (a wrong-typed key, maxmemory)
      -- must not stop the ZREM below, or the member is re-buried every sweep.
      local function count_death(decoded)
        local job = type(decoded) == "table" and decoded or {}
        local field = cjson.encode({"unknown", label(job["wrapped"]) or label(job["class"]) or "unknown"})
        local size = redis.pcall("hlen", KEYS[4])
        if redis.pcall("hexists", KEYS[4], field) == 0 and type(size) == "number" and size >= tonumber(ARGV[5]) then
          field = ARGV[6]
        end
        redis.pcall("hincrby", KEYS[4], field, 1)
      end
      local snapshot = ARGV[8] == "snapshot"
      local cutoff = ARGV[1]
      if snapshot and cutoff == "" then
        local t = redis.call("TIME")
        cutoff = string.format("%.6f", tonumber(t[1]) + (tonumber(t[2]) / 1000000))
      end
      local jobs = redis.call("zrangebyscore", KEYS[1], "-inf", cutoff, "LIMIT", 0, tonumber(ARGV[4]))
      for i = 1, #jobs do
        local job = jobs[i]
        local ok, decoded = pcall(cjson.decode, job)
        local q = ok and type(decoded) == "table" and decoded["queue"]
        if type(q) == "string" then
          redis.call("sadd", KEYS[2], q)
          redis.call("lpush", ARGV[2] .. q, restamp(job, decoded["enqueued_at"] ~= nil))
        else
          redis.call("zadd", KEYS[3], ARGV[7] or ARGV[1], job)
        end
        redis.call("zrem", KEYS[1], job)
        if type(q) ~= "string" then count_death(ok and decoded) end
      end
      if snapshot then return {cutoff, #jobs} end
      return #jobs
    LUA

    # Default scheduler claim: lease up to ARGV[3] due members instead of popping
    # them. Each stays in its set, rescored past any due window, so a lost reply, a
    # failed push or a crash costs a later re-promotion and never the job. The
    # caller ZREMs a member only once it has been pushed.
    #
    # Redis's clock decides both ends, so a host with a skewed clock can neither
    # cut a lease short nor see another host's lease as due: the window is the
    # earlier of the per-drain server snapshot and current server time, and the
    # expiry counts from current server time. tostring() would round a 10-digit epoch, hence the format.
    # KEYS = [sorted_set]
    # ARGV = [cutoff, lease_seconds, limit, mode]
    # Returns claimed members, lowest score first. Explicit mode=snapshot returns
    # [cutoff, members, lease_end]; an empty cutoff captures the server's current time.
    SCHEDULED_CLAIM = <<~LUA
      local t = redis.call("TIME")
      local server_now = tonumber(t[1]) + (tonumber(t[2]) / 1000000)
      local snapshot = ARGV[4] == "snapshot"
      local cutoff = ARGV[1]
      if snapshot and cutoff == "" then cutoff = string.format("%.6f", server_now) end
      local window = math.min(tonumber(cutoff), server_now)
      local jobs = redis.call("zrange", KEYS[1], "-inf", string.format("%.6f", window), "byscore", "limit", 0, tonumber(ARGV[3]))
      local expiry = string.format("%.6f", server_now + tonumber(ARGV[2]))
      for i = 1, #jobs do
        redis.call("zadd", KEYS[1], "XX", expiry, jobs[i])
      end
      if snapshot then return {cutoff, jobs, expiry} end
      return jobs
    LUA

    # Reliable fetch (Pro super_fetch §3) shutdown requeue: atomically move
    # one in-flight job from a per-process private list back to its public
    # queue. The LPOS guard is the whole point — RPUSH runs only when the job
    # is still in the private list. A job the Processor ACKed in the window
    # between hard_shutdown's cross-thread `job` read and this move is NOT
    # re-pushed, so the job lands in exactly one place and can't double-execute.
    # RPUSH (public tail) not LPUSH so the reclaimed job is fetched next — LMOVE
    # pops the tail — ahead of fresh LPUSH'd enqueues.
    #
    # Push before remove, in this script, the one below and
    # `lua/reclaim_orphan.lua`. Nothing rolls a script back, and a server can
    # refuse the write mid-script (Dragonfly at maxmemory refuses the RPUSH
    # after applying an LREM): the raise has to leave the job where it was,
    # never in neither place.
    # KEYS = [private_list, public_queue]
    # ARGV = [job_json]
    # Returns 1 when the job was moved, 0 when it was already acked.
    RELIABLE_REQUEUE = <<~LUA
      if redis.call("lpos", KEYS[1], ARGV[1]) then
        redis.call("rpush", KEYS[2], ARGV[1])
        redis.call("lrem", KEYS[1], 1, ARGV[1])
        return 1
      end
      return 0
    LUA

    # UnitOfWork#requeue: unguarded, as the caller owns the unit and a job whose
    # ACK already went out must still go back. Not replay-safe, so it is only
    # ever sent once (Loader.eval_once).
    # KEYS = [private_list, public_queue]
    # ARGV = [job_json]
    REQUEUE_UNIT = <<~LUA
      redis.call("rpush", KEYS[2], ARGV[1])
      return redis.call("lrem", KEYS[1], 1, ARGV[1])
    LUA

    # Ent Unique (§3): atomic compare-and-delete of a lock key. Replaces the
    # two-command GET-then-DEL — between those calls the key can expire and a
    # fresh owner can grab it, and the bare DEL would then drop the new
    # owner's lock. Shared by `Unique::ServerMiddleware#release` (normal
    # success/start release), `Unique::DEATH_HANDLER` (automatic-death
    # release) and `Leader#release` (stepping down from the cluster lock)
    # so those paths cannot drift.
    # KEYS = [the lock key — unique:<sha256> | dear-leader]
    # ARGV = [the owner that must still hold it — jid | <host>:<pid>:<nonce>]
    # Returns 1 when the key was deleted, 0 otherwise.
    RELEASE_IF_OWNER = <<~LUA
      if redis.call("get", KEYS[1]) == ARGV[1] then
        return redis.call("del", KEYS[1])
      end
      return 0
    LUA

    # Ent Periodic (§2): compare-and-swap the fire marks of `loops:<lid>`.
    # The cron poller's leader gate is a cached read (`Component#leader?`,
    # LEADER_CACHE_TTL_MS), so for a few seconds after a handover two
    # processes both believe they lead and both reach the same due loop —
    # HMGET → decide → enqueue → HSET then fires it twice. Claiming the slot
    # atomically is what makes a tick fire exactly once; the loser gets 0 and
    # enqueues nothing. Values written are the same decimal-epoch strings the
    # Ruby path wrote, byte for byte — the dashboard reads these fields.
    #
    # `nf` present: the caller must still be looking at the mark it read
    # (byte compare, so no parse can drift the token).
    # `nf` absent: the caller derived the slot from `lf`, so refuse once `lf`
    # has reached it — that is the exhausted-schedule case, where the winner
    # cleared `nf` and a loser would otherwise re-fire the very same slot.
    # The receipt is this one attempt's: found, the same attempt won before and is
    # asking again (Cron::Claim).
    # KEYS = [loops:<lid>, receipt]
    # ARGV = [receipt ttl, expected `nf` (or the derived slot), new `lf`, new `nf` ('' → HDEL)]
    # Returns 1 when this caller claimed the slot, 0 otherwise.
    CRON_CLAIM_FIRE = <<~LUA
      if redis.call("exists", KEYS[2]) == 1 then return 1 end
      local key = KEYS[1]
      local cur = redis.call("hget", key, "nf")
      if cur and cur ~= "" then
        if cur ~= ARGV[2] then return 0 end
      else
        local lf = tonumber(redis.call("hget", key, "lf") or "")
        if lf and lf >= tonumber(ARGV[2]) then return 0 end
      end
      redis.call("set", KEYS[2], "1", "ex", ARGV[1])
      redis.call("hset", key, "lf", ARGV[3])
      if ARGV[4] == "" then
        redis.call("hdel", key, "nf")
      else
        redis.call("hset", key, "nf", ARGV[4])
      end
      return 1
    LUA

    # The rest — batch (`batch_*`), limiter (`limiter_*`), flow and the
    # other per-feature scripts — live in `lib/wurk/lua/*.lua`, one script per
    # file. Loaded at boot, the file's basename (minus `.lua`) becomes the
    # SCRIPTS key as a symbol. Separate files keep each script diffable on its
    # own. Recovery consumers prepend the shared helper; use SCRIPTS for their executable source.
    LUA_DIR = File.expand_path('lua', __dir__)
    BATCH_ACK_GUARD = (File.read(File.join(LUA_DIR, 'helpers/batch_callback_admission.lua')) +
                       File.read(File.join(LUA_DIR, 'helpers/batch_ack_guard.lua'))).freeze
    BATCH_ACK_PRELUDE = %w[batch_ack_numbers batch_failure_finalize].reduce(BATCH_ACK_GUARD) do |source, helper|
      source + File.read(File.join(LUA_DIR, "helpers/#{helper}.lua"))
    end.freeze
    BATCH_SUCCESS_FINALIZE = File.read(File.join(LUA_DIR, 'helpers/batch_success_finalize.lua')).freeze
    BATCH_SUCCESS_ACK = (BATCH_ACK_PRELUDE + BATCH_SUCCESS_FINALIZE +
                         File.read(File.join(LUA_DIR, 'helpers/batch_success_ack.lua'))).freeze
    BATCH_FAILURE_ACK = (BATCH_ACK_PRELUDE + File.read(File.join(LUA_DIR, 'helpers/batch_failure_ack.lua'))).freeze
    BATCH_DEATH_ACK = (BATCH_ACK_PRELUDE + File.read(File.join(LUA_DIR, 'helpers/batch_death_ack.lua'))).freeze
    FILE_SCRIPTS = Dir.glob(File.join(LUA_DIR, '*.lua')).to_h do |path|
      source = File.read(path)
      if source.include?('wurk_finish_callback_admission(')
        source = BATCH_ACK_GUARD + File.read(File.join(LUA_DIR, 'helpers/batch_ack_numbers.lua')) +
                 File.read(File.join(LUA_DIR, 'helpers/batch_callback_finalize.lua')) + source
      elsif source.include?('wurk_success_ack(')
        source = BATCH_SUCCESS_ACK + source
      elsif source.include?('wurk_finish_success_ack(')
        source = BATCH_SUCCESS_FINALIZE + source
      elsif source.include?('wurk_failure_ack(')
        source = BATCH_FAILURE_ACK + source
      elsif source.include?('wurk_death_ack(')
        source = BATCH_DEATH_ACK + source
      elsif source.include?('wurk_increment_count(')
        source = BATCH_ACK_GUARD + File.read(File.join(LUA_DIR, 'helpers/batch_ack_numbers.lua')) + source
      elsif source.include?('wurk_assert_no_ack_witness(') || source.include?('wurk_finish_callback_admission(')
        source = BATCH_ACK_GUARD + source
      end
      [File.basename(path, '.lua').to_sym, source]
    end.freeze

    SCRIPTS = {
      zpopbyscore: ZPOPBYSCORE,
      reliable_schedule_promote: RELIABLE_SCHEDULE_PROMOTE,
      scheduled_claim: SCHEDULED_CLAIM,
      reliable_requeue: RELIABLE_REQUEUE,
      requeue_unit: REQUEUE_UNIT,
      release_if_owner: RELEASE_IF_OWNER,
      cron_claim_fire: CRON_CLAIM_FIRE
    }.merge(FILE_SCRIPTS).freeze

    # SHA1 of each script source — matches what `SCRIPT LOAD` returns.
    # Precomputing keeps `eval_cached` allocation-free in the hot path.
    SHAS = SCRIPTS.transform_values { |src| Digest::SHA1.hexdigest(src) }.freeze
  end
end

require_relative 'lua/loader'
require_relative 'lua/fast_delete'
