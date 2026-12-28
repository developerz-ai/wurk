# frozen_string_literal: true

require_relative '../pid_cache'
require_relative 'histogram'

module Wurk
  module Metrics
    # The in-memory half of Wurk::Metrics::History. Every execution folds into a
    # `{pool => {minute => {class => [processed, failed, ms, histogram]}}}` tree
    # under one mutex; Wurk::Metrics::Flusher drains it into Redis on a timer.
    # `HINCRBY` / `BITFIELD INCRBY` are additive, so N folded executions leave
    # Redis in the same state as N individual writes.
    #
    # Counting follows Sidekiq's ExecutionTracker: `processed` counts every
    # execution, `failed` the ones that raised, and `ms` plus the histogram
    # (an Array of Histogram::SIZE counters, nil until the first success) only
    # the ones that did not — a failed job's runtime is noise.
    #
    # Knows nothing about Redis — History owns the write, this owns the counts.
    #
    # The minute is the bucket the job *ran* in, decided by the caller at record
    # time. That is what keeps the batching a visibility lag instead of a
    # misattribution: a job that runs at 12:03:59 and flushes at 12:04:02 still
    # counts toward 12:03. Signed off in
    # docs/plans/2026/08/06/101-faster-than-sidekiq/00-semantics-signoff.md §2.
    #
    # Keyed by the pool the recording middleware handed us (nil = the process
    # default), so a multi-capsule process flushes each capsule's counts through
    # the pool that capsule's jobs ran on.
    class Accumulator
      # Ceiling on minute buckets retained per pool. A flush that keeps failing
      # puts its counts back every tick (#merge_back), and a process with no
      # flusher at all still records what it runs by `perform_inline`: either would
      # otherwise grow a structure fed by the job hot path without bound. The
      # newest buckets win — they are the ones the dashboard is still drawing —
      # and the oldest are dropped, which these counters have always been allowed
      # to do (a Redis failure during a metrics write has never changed a job's
      # outcome).
      MAX_RETAINED_MINUTES = 60

      # The process-lifetime per-class histograms behind `/metrics`
      # (`wurk_job_duration_seconds`) stop adding classes here; any further
      # class folds into OTHER, so dynamic class names cannot grow the table.
      MAX_LIFETIME_CLASSES = 500
      OTHER = 'other'

      def initialize
        @lock = ::Mutex.new
        start_empty
      end

      # Hot path. Four hash lookups under the mutex; allocates only the first
      # time a (pool, minute, class) triple is seen.
      def add(pool, klass, minute, ms, success)
        bucket = Histogram.index_for(ms) if success
        @lock.synchronize do
          forget_parent
          minutes = (@pools[pool] ||= {})
          fold((minutes[minute] || open_minute(minutes, minute))[klass] ||= [0, 0, 0, nil], ms, bucket)
          record_lifetime(klass, ms, bucket) if bucket
        end
      end

      # `{ class => [successes, total ms, Histogram::SIZE bucket counts] }` since
      # this process started, or since #reset_lifetime!; never drained, so it is a
      # Prometheus counter.
      def lifetime
        @lock.synchronize do
          forget_parent
          @lifetime.transform_values { |count, ms, hist| [count, ms, hist.dup] }
        end
      end

      # Its classes stay, at zero. A series that is absent from one scrape and back in
      # the next is compared with what it was before, which may have been lower.
      def reset_lifetime!
        @lock.synchronize do
          forget_parent
          @lifetime.transform_values! { empty_counts }
        end
      end

      # Hands the whole tree over and starts a fresh one, so recording never
      # blocks behind the flush's Redis round trip.
      def drain
        @lock.synchronize do
          forget_parent
          drained = @pools
          @pools = {}
          drained
        end
      end

      # Puts one pool's counts back after its write failed, so the next tick
      # retries them instead of dropping the window. Merged rather than
      # assigned: jobs kept recording into the fresh tree while the flush was in
      # flight, and those counts have not been written yet either.
      def merge_back(pool, minutes)
        @lock.synchronize do
          into = (@pools[pool] ||= {})
          minutes.each { |minute, classes| merge_minute(into, minute, classes) }
          trim(into)
        end
      end

      def empty?
        @lock.synchronize { @pools.empty? }
      end

      private

      # A fork inherits what its parent counted, and would report it as its own.
      # Only under @lock.
      def forget_parent
        start_empty unless @pid == PidCache.pid
      end

      def start_empty
        @pid = PidCache.pid
        @pools = {}
        @lifetime = {}
      end

      def open_minute(minutes, minute)
        opened = minutes[minute] = {}
        trim(minutes)
        opened
      end

      def record_lifetime(klass, ms, bucket)
        counts = @lifetime[klass] ||
                 (@lifetime[@lifetime.size < MAX_LIFETIME_CLASSES ? klass : OTHER] ||= empty_counts)
        counts[0] += 1
        counts[1] += ms
        counts[2][bucket] += 1
      end

      def empty_counts = [0, 0, Array.new(Histogram::SIZE, 0)]

      # `bucket` is the success's histogram slot, nil for a failure.
      def fold(counts, ms, bucket)
        counts[0] += 1
        return counts[1] += 1 unless bucket

        counts[2] += ms
        (counts[3] ||= Array.new(Histogram::SIZE, 0))[bucket] += 1
      end

      def merge_minute(into, minute, classes)
        target = (into[minute] ||= {})
        classes.each do |klass, counts|
          existing = target[klass]
          if existing
            merge_counts(existing, counts)
          else
            target[klass] = counts
          end
        end
      end

      def merge_counts(into, counts)
        3.times { |i| into[i] += counts[i] }
        return unless counts[3]

        hist = (into[3] ||= Array.new(Histogram::SIZE, 0))
        counts[3].each_with_index { |n, i| hist[i] += n }
      end

      def trim(minutes)
        excess = minutes.size - MAX_RETAINED_MINUTES
        return if excess <= 0

        minutes.keys.min(excess).each { |minute| minutes.delete(minute) }
      end
    end
  end
end
