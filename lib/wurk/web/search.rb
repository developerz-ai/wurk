# frozen_string_literal: true

require_relative '../queue'
require_relative '../redact'
require_relative '../retry_set'
require_relative '../scheduled_set'
require_relative '../dead_set'
require_relative 'job_fields'
require_relative 'scan_budget'

module Wurk
  class Web
    # Pro feature parity: substring search across queues / retries /
    # scheduled / dead. Spec: docs/target/sidekiq-pro.md §10.1 ("Search box
    # on Retry/Scheduled/Dead pages, substring across job payload via ZSCAN").
    # Wurk ships it free, extended to also cover the queue LIST.
    #
    # ZSET stores are ZSCAN-paged and filtered client-side against the literal
    # substring, ignoring case — the same shape as the queue LIST's paged LRANGE filter —
    # rather than `ZSCAN MATCH`: MATCH returns only matches, never the count of
    # elements Redis walked, so a no-match keystroke couldn't be metered and
    # could round-trip an enormous ZSET. Both paths charge the shared scan
    # budget so a keystroke never full-walks a multi-million-entry store.
    #
    # Result shape mirrors `Wurk::Api::Serializers#sorted_entry` so the SPA
    # renders search hits with the same component as a sorted-set row.
    class Search
      DEFAULT_LIMIT = 100
      MAX_LIMIT = 500
      KINDS = %w[queues retry scheduled dead].freeze
      # A page is a round trip, and a miss reads the whole budget. Smaller than the
      # budget's own page: search reads every store in one request, and large jobs after
      # thousands of small ones overshoot its bytes by up to a page.
      QUEUE_PAGE = 200
      ZSCAN_PAGE = 200
      # A queue LIST has no SCAN, so a keystroke must never full-walk a
      # multi-million-entry queue. Bound each queue's scan and the whole
      # request's scan; `truncated?` flips when we stop early so the API can
      # tell the UI it's showing partial results.
      SCAN_LIMIT_PER_QUEUE = 5_000
      SCAN_BUDGET = ScanBudget::ENTRIES

      attr_reader :substring, :kinds, :limit

      def initialize(substring, kinds: KINDS, limit: DEFAULT_LIMIT)
        @substring = substring.to_s
        @needle = @substring.scrub.downcase
        @kinds = (Array(kinds).map(&:to_s) & KINDS)
        @kinds = KINDS.dup if @kinds.empty?
        @limit = limit.to_i.clamp(1, MAX_LIMIT)
        @truncated = false
      end

      # True when the hit list may be incomplete: a scan stopped at a bound (a
      # queue's per-queue cap, a sorted set's page loop, or the shared
      # per-request budget) with elements left unexamined, or a hit beyond
      # `limit` exists. Meaningful only after `each`/`to_a` has driven the scan.
      def truncated? = @truncated

      # Streams matching hits across every selected store. Stops at `limit`,
      # after peeking for one more hit so `truncated?` is exact there.
      # Yields Hashes shaped like sorted_entry payloads with an extra
      # `:kind` discriminator + `:name` (queue name or set name).
      def each(&)
        return enum_for(:each) unless block_given?
        return if @substring.empty?

        @budget = ScanBudget.new
        @truncated = false
        emitted = 0
        each_hit do |row|
          if emitted >= @limit
            @truncated = true
            break
          end
          yield row
          emitted += 1
        end
      end

      def to_a
        each.to_a
      end

      private

      def each_hit(&block)
        @kinds.each do |kind|
          case kind
          when 'queues' then search_queues(&block)
          else search_sorted_set(kind, &block)
          end
        end
      end

      def search_queues
        Queue.all.each do |queue|
          if @budget.spent?
            @truncated = true
            break
          end

          scan_queue_list(queue.name) do |payload|
            record = match(payload) { JobRecord.new(payload, queue.name) }
            yield queue_row(queue.name, record) if record
          end
        end
      end

      # LRANGE-pages one queue LIST, yielding each raw payload to the substring
      # filter. `LLEN` gives the exact size up front (see #queue_scan_stop), so
      # we scan a bounded prefix and never full-walk the LIST from a keystroke.
      def scan_queue_list(queue_name, &)
        key = Keys.queue(queue_name)
        stop_at = queue_scan_stop(Wurk.redis(idempotent: true) { |c| c.call('LLEN', key) })
        start = 0
        while start < stop_at
          return @truncated = true if @budget.spent?

          slice = queue_slice(key, start, @budget.page([stop_at - start, QUEUE_PAGE].min))
          break if slice.empty?

          slice.each(&)
          start += slice.size
        end
      end

      def queue_slice(key, start, count)
        slice = Wurk.redis(idempotent: true) { |c| c.call('LRANGE', key, start, start + count - 1) }
        slice.each { |payload| @budget.spend(payload) }
      end

      # Elements to examine in a queue of `size`: the smaller of the per-queue
      # cap and the request budget still unspent. Flags @truncated when the
      # queue holds more than we'll scan, so the flag is set only for a genuine
      # partial result.
      def queue_scan_stop(size)
        cap = [SCAN_LIMIT_PER_QUEUE, SCAN_BUDGET - @budget.entries].min
        @truncated = true if size > cap
        [size, cap].min
      end

      # ZSCAN-pages a sorted set, filtering client-side and metering the
      # elements Redis returns against the shared budget so a rare/no-match
      # keystroke can't round-trip an arbitrarily large ZSET. Flags @truncated
      # when the budget stops the scan with entries still unexamined (cursor not
      # yet wrapped back to 0).
      def search_sorted_set(kind, &block)
        set = sorted_set_for(kind)
        seen = {}
        cursor = '0'
        loop do
          count = @budget.page(ZSCAN_PAGE)
          cursor, page = Wurk.redis(idempotent: true) { |c| c.call('ZSCAN', set.name, cursor, 'COUNT', count) }
          emit_sorted_hits(kind, set, page, seen, &block)
          break if cursor == '0'
          next unless @budget.spent?

          @truncated = true
          break
        end
      end

      # Yields a sorted_row for each hit on this ZSCAN page (see #match).
      # ZSCAN may return an element more than once across pages (a rehash
      # mid-scan), so `seen` drops repeat hits.
      def emit_sorted_hits(kind, set, page, seen)
        page.each_slice(2) do |value, score|
          @budget.spend(value)
          entry = match(value) { SortedEntry.new(set, score.to_f, value) }
          next if entry.nil? || seen.key?(value)

          seen[value] = true

          yield sorted_row(kind, set.name, entry)
        end
      end

      # The job the block builds from `payload`, when it is a hit. Of a job
      # whose arguments the dashboard hides, only what it shows counts, the mask
      # included: finding one by a hidden value would confirm the guess, and a
      # payload has copies of its arguments in other fields (`lock_args`, a
      # digest, `cattr`).
      def match(payload)
        held = holds?(payload)
        return unless held || hides_args?(payload, payload.include?('"encrypt"'))

        record = yield
        record if hides_args?(payload, record['encrypt']) ? shown?(record) : held
      end

      def hides_args?(payload, encrypt)
        Redact.hook || encrypt || payload.include?(Encryption::ENVELOPE_MARKER)
      end

      def shown?(record)
        row = JobFields.job(record).slice(:klass, :jid, :queue, :args)
        [*row.values, record['error_class'], record['error_message']].any? do |value|
          holds?(value.is_a?(::String) ? value : JobFields.read { Wurk.dump_json(value) }.to_s)
        end
      end

      def holds?(text)
        text.downcase.include?(@needle)
      rescue ::ArgumentError # not UTF-8, so it has no lower case
        text.b.include?(@substring.b)
      end

      def sorted_set_for(kind)
        case kind
        when 'retry'     then RetrySet.new
        when 'scheduled' then ScheduledSet.new
        when 'dead'      then DeadSet.new
        end
      end

      def queue_row(name, record)
        JobFields.encodable(kind: 'queue', name: name, **JobFields.job(record))
      end

      def sorted_row(kind, name, entry)
        JobFields.encodable(
          kind: kind, name: name, **JobFields.job(entry),
          score: entry.score,
          at: JobFields.epoch { entry.at },
          error_class: JobFields.text { entry['error_class'] },
          error_message: JobFields.text { entry['error_message'] },
          retry_count: entry['retry_count']
        )
      end
    end
  end
end
