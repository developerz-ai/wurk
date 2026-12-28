# frozen_string_literal: true

require_relative 'sorted_entry'

module Wurk
  # Base class for the three Sidekiq-compatible sorted-set views over Redis
  # (`schedule`, `retry`, `dead`). Splits responsibilities: `SortedSet` owns
  # the generic ZSET reads/clear; `JobSet` owns the job-aware mutations
  # (schedule/retry_all/kill_all and the JobRecord-yielding iteration).
  #
  # Subclasses pick the key by passing it to `super` in `initialize`:
  #   class RetrySet < JobSet ; def initialize ; super('retry') ; end ; end
  #
  # Wire-compat: every Redis call below matches Sidekiq OSS exactly.
  # Spec: docs/target/sidekiq-free.md §19.5.
  class SortedSet
    include Enumerable

    # Page size for paged ZRANGE — matches upstream so dashboards observing
    # Redis traffic see the same query pattern.
    PAGE_SIZE = 50

    attr_reader :name

    def initialize(name)
      @name = name.to_s
    end

    # ZCARD. O(1) on Redis side.
    def size
      Wurk.redis { |conn| conn.call('ZCARD', @name) }
    end

    # ZSCAN, yielding a SortedEntry per match. `match` is wrapped in `*` glob
    # characters unless it already carries one — callers pass a jid or class
    # name fragment, or their own pattern.
    def scan(match, count = 100)
      return enum_for(:scan, match, count) unless block_given?

      match = match.to_s
      pattern = match.include?('*') ? match : "*#{match}*"
      cursor = '0'
      Wurk.redis do |conn|
        loop do
          cursor, pairs = conn.call('ZSCAN', @name, cursor, 'MATCH', pattern, 'COUNT', count)
          pairs.each_slice(2) { |value, score| yield SortedEntry.new(self, score, value) }
          break if cursor == '0'
        end
      end
    end

    # UNLINK over the whole set. Idempotent. Method name is Sidekiq
    # wire-compat — `clear?` would break the alias.
    def clear
      Wurk.redis { |conn| conn.call('UNLINK', @name) }
      true
    end
    alias 💣 clear # rubocop:disable Naming/AsciiIdentifiers, Naming/MethodName

    def as_json(_options = nil) = { name: @name }
  end

  # ZSET-of-jobs view. Reverse-paged iteration so callers see newest-first
  # (highest score, i.e. furthest-out retry/schedule). Mutations use
  # ZREM-by-value when the exact bytes are known and a (score, jid) scan
  # otherwise.
  #
  # Spec: docs/target/sidekiq-free.md §19.5.
  class JobSet < SortedSet # rubocop:disable Metrics/ClassLength
    FIND_SCAN_COUNT = 1_000
    # A jid JSON writes as it is, so a payload that lacks it is another job's.
    PLAIN_JID = /\A[\w.:-]+\z/
    private_constant :PLAIN_JID

    # Plain ZADD, no NX: re-scheduling an identical payload *moves* it to the
    # new timestamp rather than keeping the first one. Mirrors
    # Sidekiq::JobSet#schedule exactly — the last schedule call wins.
    def schedule(timestamp, message)
      Wurk.redis { |conn| conn.call('ZADD', @name, timestamp.to_f.to_s, Wurk.dump_json(message)) }
    end

    # Newest-first paged ZRANGE. Yields a SortedEntry per row.
    #
    # Removing a yielded entry shifts every later rank up by one, so a plain
    # `page * PAGE_SIZE` offset would skip a row per removal — `each(&:delete)`
    # over 120 entries used to leave 50 behind. Like upstream, the offset is
    # pulled back by the removals made through this set (#removed) since the
    # iteration started.
    def each
      return enum_for(:each) unless block_given?

      baseline = removed
      page = 0
      loop do
        slice = newest_page(page, baseline)
        slice.each { |value, score| yield SortedEntry.new(self, score, value) }
        return (page * PAGE_SIZE) + slice.size if slice.size < PAGE_SIZE

        page += 1
      end
    end

    # The set's size and the `count` entries from `offset` in #each's
    # newest-first order, in one round trip rather than #each's walk from the
    # top. Internal reader for the dashboard and the HTTP API.
    #
    # @return [Array(Integer, Array<SortedEntry>)]
    def snapshot(offset, count)
      size, rows = raw_page(offset, count)
      [size, rows.map { |value, score| SortedEntry.new(self, score, value) }]
    end

    # #snapshot without building an entry, and so parsing a payload, per row:
    # what a walk that keeps few of the rows it reads starts from. Internal.
    #
    # @return [Array(Integer, Array<Array(String, Float)>)] size, [payload, score] rows
    def raw_page(offset, count)
      size, rows = Wurk.redis do |conn|
        conn.pipelined do |pipe|
          pipe.call('ZCARD', @name)
          pipe.call('ZRANGE', @name, offset, offset + count - 1, 'REV', 'WITHSCORES')
        end
      end
      rows = rows.each_slice(2).to_a unless rows.first.is_a?(Array)
      [size, rows]
    end

    # ZPOPMIN loop. Each iteration pops the single oldest member (lowest
    # score, e.g. earliest scheduled-at) and yields the raw JSON + score.
    # Stops when the set is empty.
    def pop_each
      loop do
        result = Wurk.redis { |conn| conn.call('ZPOPMIN', @name, 1) }
        break if result.nil? || result.empty?

        # Newer redis-client returns nested `[[value, score]]` even with COUNT 1;
        # older `[value, score]`. Normalize both.
        value, score = result.first.is_a?(Array) ? result.first : result
        yield value, score.to_f
      end
    end

    # Re-enqueues every job in this set via the client. Returns how many were
    # re-enqueued; a job the push rejects stays in the set (see #sweep_once).
    def retry_all
      sweep_once { |page| apply_page(:retry, page) { |entries, error| report_sweep(entries, error) } }
    end

    # Moves every job in this set to the dead set. Death handlers stay quiet
    # unless `notify_failure: true` — Sidekiq 8's default (spec §19.5), so the
    # dashboard's "Kill All" doesn't page an error tracker once per job. The
    # dead set is trimmed once per page rather than per entry. Returns the
    # count of jobs moved; a job that could not be moved stays in this set
    # (see #sweep_once).
    def kill_all(notify_failure: false, ex: nil)
      kill = { notify_failure: notify_failure, ex: ex }
      sweep_once { |page| apply_page(:kill, page, kill) { |entries, error| report_sweep(entries, error) } }
    end

    # Applies `action` (:retry, :add_to_queue, :delete or :kill) to entries
    # already read from this set, with SortedEntry's own result for each at a
    # page's cost. Behind the dashboard's bulk and filtered actions.
    #
    # A lost connection raises. Any other failure yields the entries it struck,
    # by then back in the set, and the error; the rest are still done.
    #
    # @api private
    # @return [Integer] the jobs acted on, without any another process took first
    def bulk(action, entries, &block)
      entries.each_slice(PAGE_SIZE).sum { |page| apply_page(action, page, &block) }
    end

    # Moves jobs of this set to times spread evenly over `window`: one slot
    # each, at a random point of it, so neither end is crowded and no two calls
    # line up. One ZADD XX, as SortedEntry#reschedule's: a job that left since
    # its payload was read is not brought back.
    #
    # @api private
    # @param window [Range<Float>] epoch seconds
    # @return [Integer] the jobs moved
    def spread(payloads, window)
      return 0 if payloads.empty?

      slot = (window.end - window.begin) / payloads.size
      pairs = payloads.each_with_index.flat_map { |payload, i| [(window.begin + (slot * (i + rand))).to_s, payload] }
      Wurk.redis { |conn| conn.call('ZADD', @name, 'XX', 'CH', *pairs) }
    end

    # O(score) lookup. `score` accepts Time, Numeric, or a Range of either.
    # Returns the matching entries (possibly multiple at the same exact
    # score). When `jid` is set, narrows to the single (score, jid) pair.
    def fetch(score, jid = nil)
      rows = Wurk.redis { |conn| conn.call('ZRANGEBYSCORE', @name, *range_args(score), 'WITHSCORES') }
      return entries_with_jid(rows, jid) if jid

      rows.map { |value, sc| SortedEntry.new(self, sc, value) }
    end

    # #fetch(score, jid) for every `[score, jid]` pair, in one pipeline where
    # #fetch pays a round trip per pair. Internal reader for the dashboard's
    # bulk actions (up to 1000 keys a request).
    #
    # @return [Array<SortedEntry>]
    def fetch_pairs(pairs)
      return [] if pairs.empty?

      replies = Wurk.redis do |conn|
        conn.pipelined do |pipe|
          pairs.each { |pair| pipe.call('ZRANGEBYSCORE', @name, *range_args(pair[0]), 'WITHSCORES') }
        end
      end
      pairs.zip(replies).flat_map { |(_, jid), rows| entries_with_jid(rows, jid) }
    end

    # ZSCAN-based search by jid substring. Returns the first matching entry
    # or nil. O(n) on the ZSET — callers iterating many jids should switch
    # to per-jid hashes or the score-based fetch. Walks FIND_SCAN_COUNT per
    # call rather than #scan's upstream default of 100: a jid matches one
    # member, so the walk is the whole cost, and 1000 cuts a 1M-entry set from
    # ~10k round trips to ~1k.
    def find_job(jid)
      scan(jid, FIND_SCAN_COUNT) { |entry| return entry if entry.jid == jid }
      nil
    end

    # Removes the exact (score, jid)-matching member. Backs SortedEntry#delete
    # when no cached value bytes are present.
    #
    # Goes around the public #delete_by_value: sidekiq-unique-jobs prepends it
    # and answers whether a lock was released, so a member already removed read
    # as "not removed" and the caller dropped the job without pushing it.
    def remove_job(entry)
      zrem_member(@name, entry.value) { entry.restore_after_failed_push } || delete_by_jid(entry.score, entry.jid)
    end

    # ZREM by exact bytes. Returns true when ≥1 element was removed. Method
    # name is Sidekiq wire-compat — `delete_by_value?` would break the alias.
    def delete_by_value(name, value)
      zrem_member(name, value)
    end

    # Scan the score bracket for a jid match, ZREM the exact bytes once found.
    # Returns true on success. Aliased as `delete` for Sidekiq wire-compat.
    # Per-row JSON rescue so a single malformed entry can't shadow a valid
    # match at the same score. A ZREM nobody answers puts the job back and raises.
    def delete_by_jid(score, jid)
      rows = Wurk.redis { |conn| conn.call('ZRANGEBYSCORE', @name, score.to_f, score.to_f) }
      mentioning(rows, jid).each do |raw|
        parsed = begin
          Wurk.load_json(raw)
        rescue ::JSON::ParserError
          nil
        end
        next unless parsed && parsed['jid'] == jid

        return zrem_member(@name, raw) { SortedEntry.new(self, score, raw).restore_after_failed_push }
      end
      false
    end
    alias delete delete_by_jid

    private

    def entries_with_jid(rows, jid)
      mentioning(rows, jid).map { |value, score| SortedEntry.new(self, score, value) }.select { |e| e.jid == jid }
    end

    # The rows that could be job `jid`, told from the raw payload: one score
    # can hold thousands of jobs, and parsing each is most of what a lookup
    # costs. A hit is not a match yet, since another job's args can hold it.
    def mentioning(rows, jid)
      return rows unless jid.is_a?(::String) && jid.ascii_only? && jid.match?(PLAIN_JID)

      rows.select { |value, _score| value.include?(jid) }
    end

    # Page `page` of a newest-first walk, pulled back by the removals made
    # since `baseline` (see #each).
    def newest_page(page, baseline)
      start = [(page * PAGE_SIZE) - (removed - baseline), 0].max
      Wurk.redis { |conn| conn.call('ZRANGE', @name, start, start + PAGE_SIZE - 1, 'REV', 'WITHSCORES') }
    end

    def zrem_member(name, value, &)
      gone = zrem(name, [value], &).first
      note_removal if gone && name == @name
      gone
    end

    # For each of `values`, whether this call removed it. Whoever removes a job is the
    # one to push or kill it, so a lost reply must not read as "another process has it",
    # which is what redis-client's own re-send would answer. The members were just read
    # from the set, so the ones gone after a lost reply count as removed here: if another
    # process did take one, the job runs twice instead of never.
    #
    # Yields before it raises when nobody knows whether they were removed: the second try
    # failed as well, or an Interrupt or a timeout cut one short. The caller, who knows
    # their scores, puts them back.
    def zrem(name, values)
      unknown = true
      gone = send_zrem(name, values).map { |removed| removed.to_i.positive? }
      unknown = false
      gone
    rescue *RedisPool::PRE_APPLY_ERRORS
      unknown = false
      raise
    rescue RedisClient::ConnectionError
      send_zrem(name, values)
      unknown = false
      values.map { true }
    ensure
      yield if unknown && block_given?
    end

    def send_zrem(name, values)
      Wurk.redis { |conn| conn.pipelined { |pipe| values.each { |value| pipe.call_once('ZREM', name, value) } } }
    end

    # Members this instance has removed, the offset #each compensates by.
    def removed = @removed || 0

    def note_removal(count = 1)
      @removed = removed + count
    end

    # Yields the set's jobs a page at a time, each job at most once, and returns
    # the sum of what the block answers: the jobs it acted on. Upstream
    # loops `while size > 0`, re-paging because every removal shifts the ranks
    # `each` pages by — so a job that re-fails straight back into this set
    # (a retry_all of a job that raises at once) keeps the set non-empty and
    # pins the caller, a Puma thread for the dashboard's "Retry All", until the
    # job finally dies. Keyed on jid: a re-failed job comes back as different
    # bytes (retry_count, error fields) but the same jid. Passes repeat only
    # while they still find jobs not yet seen.
    #
    # One entry's failure is that entry's: it is already back in the set, so it
    # is reported and the sweep moves on rather than 500ing the dashboard with
    # the rest of the set untouched. A lost connection is everyone's — every
    # later entry would fail the same way — so it raises.
    def sweep_once(&block)
      seen = ::Set.new
      done = 0
      loop do
        known = seen.size
        fresh = lazy.select { |entry| seen.add?(entry.jid || entry.value) }
        done += fresh.each_slice(PAGE_SIZE).sum(&block)
        break if seen.size == known
      end
      done
    end

    def report_sweep(entries, error)
      Wurk.configuration.handle_exception(error, { context: "#{@name} sweep", jid: entries.first.jid })
    end

    SWEEP_FATAL = [::RedisClient::ConnectionError, ::ConnectionPool::TimeoutError].freeze
    # The per-entry methods a batched action goes around.
    BATCH_BYPASSES = { JobSet => %i[remove_job delete_by_value delete_by_jid],
                       SortedEntry => %i[retry add_to_queue kill remove_job delete] }.freeze
    private_constant :SWEEP_FATAL, :BATCH_BYPASSES

    def per_entry_hooked?
      BATCH_BYPASSES.any? do |klass, names|
        owner = klass == JobSet ? self.class : SortedEntry
        names.any? { |name| owner.instance_method(name).owner != klass }
      end
    end

    # One page of #bulk or a sweep. `kill` is DeadSet#kill's options.
    #
    # Same result as SortedEntry's method per entry, which is upstream's loop, at
    # a page's cost rather than an entry's: each page is removed in one pipeline
    # and pushed in one write per queue. A gem that hooks the per-entry path
    # (sidekiq-unique-jobs prepends #delete_by_value to release its lock) gets
    # that path, since a batch would skip its hook.
    def apply_page(action, page, kill = {}, &)
      return apply_each(action, page, kill, &) if per_entry_hooked?

      case action
      when :delete then remove_page(page).size
      when :kill then kill_page(page, kill, &)
      else push_page(action, page, &)
      end
    end

    # Nil from an entry's method means another process took it first.
    def apply_each(action, page, kill)
      dead = DeadSet.new if action == :kill
      done = page.count do |entry|
        next entry.public_send(action) unless dead

        entry.send(:remove_job) { |message| dead.kill(message, kill.merge(trim: false)) }
      rescue *SWEEP_FATAL
        raise
      rescue StandardError => e
        yield [entry], e
        false
      end
      dead&.trim
      done
    end

    def kill_page(page, kill)
      killed = DeadSet.new.kill_page(@name, page.map(&:value), kill)
      note_removal(killed)
      killed
    rescue *SWEEP_FATAL
      raise
    rescue StandardError => e
      yield page, e
      0
    end

    # Removes `page` in one pipeline, then pushes those this call removed
    # in one write per (queue, batch, schedule) group — one pipeline each, so
    # a group lands whole or not at all. What SortedEntry#retry does per
    # entry, with its failure rules: an entry the client rejects goes back and
    # is yielded, a group whose write fails goes back and is yielded, and a
    # lost connection puts back everything not yet written before it raises.
    # Returns the entries pushed.
    def push_page(action, page, &block)
      client = Client.new
      unwritten = remove_page(page).to_h { |entry| [entry, true] }.compare_by_identity
      groups, halted = prepare_pushes(client, action, unwritten, &block)
      # Unbuffered for the reason SortedEntry#push_to_redis is: the page is
      # already out of the set, so memory must not count as delivered.
      Client::Buffered.unbuffered do
        groups.each_value.sum(halted) { |pairs| write_group(client, pairs, unwritten, &block) }
      end
    ensure
      unwritten&.each_key(&:restore_after_failed_push)
    end

    # The payload of each removed entry, grouped for #write_group, and how
    # many middleware halted: those count as retried, as #retry counts them
    # (gone, nothing pushed).
    def prepare_pushes(client, action, unwritten, &block)
      groups = {}
      halted = 0
      unwritten.each_key do |entry|
        payload = prepare_push(client, action, entry)
        next (groups[[payload['queue'], payload['bid'], payload.key?('at')]] ||= []) << [entry, payload] if payload

        unwritten.delete(entry)
        halted += 1
      rescue *SWEEP_FATAL
        raise
      rescue StandardError => e
        put_back([entry], e, unwritten, &block)
      end
      [groups, halted]
    end

    # What to write for one entry, nil when middleware halted it. Its batch is
    # told of that here, while the entry can still be put back if that fails;
    # not when the middleware pushed the job again for later (Batch::Repush).
    def prepare_push(client, action, entry)
      job = Wurk.load_json(entry.value)
      # One lower, since the next failure bumps it again (SortedEntry#retry).
      job['retry_count'] = job['retry_count'].to_i - 1 if action == :retry && job['retry_count']
      payload = Batch::Repush.push(job) { client.prepare_push(job) }
      return payload if payload.is_a?(::Hash)

      entry.release_after_halted_push if payload.nil?
      nil
    end

    def put_back(entries, error, unwritten)
      entries.each { |entry| unwritten.delete(entry) }
      entries.each(&:restore_after_failed_push)
      yield entries, error
    end

    def write_group(client, pairs, unwritten, &)
      entries = pairs.map(&:first)
      client.push_prepared(pairs.map(&:last))
      entries.each { |entry| unwritten.delete(entry) }.size
    rescue *SWEEP_FATAL
      raise
    rescue StandardError => e
      put_back(entries, e, unwritten, &)
      0
    end

    # The entries this call removed. ZREM by the bytes each was read with, in
    # one pipeline; a miss falls back to #delete_by_jid as #remove_job does.
    # The pipeline has already removed the rest of the page when a fallback
    # runs, so a fallback that raises puts back everything removed so far, the
    # pipeline's hits and every earlier fallback, before it propagates:
    # #push_page's restore only covers what this returned. Not named `take`:
    # that is Enumerable's, which upstream's sets answer (`RetrySet.new.take(5)`).
    def remove_page(entries)
      taken, misses = split_by_zrem(entries)
      misses.each { |entry| taken << entry if delete_by_jid(entry.score, entry.jid) }
      taken
    rescue Exception # rubocop:disable Lint/RescueException -- an Interrupt leaves them removed too
      taken&.each(&:restore_after_failed_push)
      raise
    end

    # [entries the pipelined ZREM removed, entries it missed].
    def split_by_zrem(entries)
      gone = zrem(@name, entries.map(&:value)) { entries.each(&:restore_after_failed_push) }
      hits, misses = entries.zip(gone).partition { |_, removed| removed }
      note_removal(hits.size)
      [hits.map(&:first), misses.map(&:first)]
    end

    # Translates ZRANGEBYSCORE input shapes (Time, Numeric, Range) to the
    # `min max` pair Redis expects.
    def range_args(score)
      case score
      when Range then [score.begin.to_f, score.end.to_f]
      when ::Time, Numeric then [score.to_f, score.to_f]
      else
        raise ArgumentError, "score must be Numeric, Time, or Range: #{score.inspect}"
      end
    end
  end
end
