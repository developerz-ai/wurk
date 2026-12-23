# frozen_string_literal: true

module Wurk
  class Web
    # What one request may read of a job set or queue that has no index for the
    # question asked: a number of entries, and a number of bytes, since entries
    # are as large as the jobs' arguments. Counted in what was read, not in time,
    # so that the same request always stops at the same entry.
    class ScanBudget
      ENTRIES = 20_000
      BYTES = 32 * 1024 * 1024
      # The most entries a round trip asks for, and the bytes it aims at: the
      # Redis client takes a large reply apart ever more slowly.
      PAGE = 1_000
      PAGE_BYTES = 256 * 1024
      # How large the entries are shows only once they are here, so pages start
      # small and grow by no more than this at a time.
      FIRST_PAGE = 25
      GROWTH = 4

      attr_reader :entries

      def initialize(entries: ENTRIES, bytes: BYTES)
        @max_entries = entries
        @max_bytes = bytes
        @entries = @page_entries = 0
        @bytes = @page_bytes = 0
        @size = nil
      end

      def spend(payload)
        @entries += 1
        @bytes += payload.bytesize
      end

      def spent? = @entries >= @max_entries || @bytes >= @max_bytes

      # How many entries the next round trip may ask for, at most `wanted`.
      def page(wanted = PAGE)
        @size = @size ? next_size : FIRST_PAGE
        @page_entries = @entries
        @page_bytes = @bytes
        [wanted, @size, @max_entries - @entries].min.clamp(1..)
      end

      private

      # As many entries as would fill a page if they were as large as the last
      # page's.
      def next_size
        read = @entries - @page_entries
        return @size if read.zero?

        fit = [PAGE_BYTES, @max_bytes - @bytes].min * read / (@bytes - @page_bytes).clamp(1..)
        [@size * GROWTH, PAGE, fit].min.clamp(1..)
      end
    end
  end
end
