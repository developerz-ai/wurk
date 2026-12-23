# frozen_string_literal: true

# Not scan_budget by itself: opening Wurk::Web there autoloads web.rb, whose
# Search needs the budget that is still being defined.
require_relative '../search'
require_relative '../../sorted_entry'

module Wurk
  class Web
    module Dashboard
      # One bounded read of a job set or queue in listing order: what a
      # ScanBudget allows from an offset, a page per round trip. What every
      # narrowed listing, sweep and error grouping walks on. A large set takes
      # several scans, each starting where the last one stopped (#next_offset).
      class JobScan
        LIMIT = ScanBudget::ENTRIES

        attr_reader :from

        # The block reads one page, `|offset, count|` to `[size, rows]`, each
        # row a payload and what `record` needs besides it to build the job.
        def initialize(from, record:, above: nil, budget: ScanBudget.new, &read)
          @from = from
          @record = record
          @above = above
          @budget = budget
          @read = read
          @total = nil
        end

        # `above` ends the scan at the first entry scored that or less, which in
        # this order is where the rest of the set is too.
        def self.over_set(set, from = 0, **)
          record = ->(raw, score) { ::Wurk::SortedEntry.new(set, score, raw) }
          new(from, record: record, **) { |offset, count| set.raw_page(offset, count) }
        end

        # The block reads a page of the queue in listing order, as a
        # Queue::Snapshot and its records.
        def self.over_queue(from = 0)
          new(from, record: ->(_raw, record) { record }) do |offset, count|
            snapshot, records = yield(offset, count)
            [snapshot.size, records.map { |record| [record.value, record] }]
          end
        end

        # Yields each job `filter` keeps, every job without one. A `break` stops
        # the scan there.
        def each_match(filter)
          each do |raw, extra|
            job = filter ? filter.pick(raw) { @record.call(raw, extra) } : @record.call(raw, extra)
            yield job if job
          end
        end

        # One page of the jobs `filter` keeps, `[total kept, jobs]`. Reads on
        # past a full page: the count is what an operator confirms a bulk
        # action by, so it has to cover everything this scan can reach.
        def page(filter, offset, count)
          kept = 0
          jobs = []
          each_match(filter) do |job|
            jobs << job if kept >= offset && jobs.size < count
            kept += 1
          end
          [kept, jobs]
        end

        # Yields each row. A `break` stops the scan after the row it was given.
        def each
          until @budget.spent?
            size = @budget.page
            @total, rows = @read.call(@from + scanned, size)
            rows.each do |row|
              return @past = true if @above && row.last.to_f <= @above

              @budget.spend(row.first)
              yield row
              return if @budget.spent? # rubocop:disable Lint/NonLocalExitFromIterator
            end
            break if rows.size < size
          end
        end

        # Entries read so far.
        def scanned = @budget.entries

        # Whether the scan reached the end of the set, or of what is `above`.
        def done? = @past || @from + scanned >= total

        def next_offset = done? ? nil : @from + scanned

        # The set's size when it was last read.
        def total = @total.to_i
      end
    end
  end
end
