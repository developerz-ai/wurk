# frozen_string_literal: true

module Wurk
  class Heartbeat
    # Names the jobs that were running when this process's RSS jumped. The beat
    # publishes RSS per process, which says that a worker went from 800 MB to 5 GB
    # and not what it was running.
    #
    # The jump is measured from the most this process has held, a mark that every
    # beat moves up:
    #   * memory that stays is reported once, and a level the process drops from and
    #     climbs back to is not reported again;
    #   * slow growth takes the mark along, so a leak is not pinned on whatever ran
    #     as it crossed a line;
    #   * the first beat runs before any job does (Launcher#boot), so the mark starts
    #     at what the app takes to boot.
    #
    # A job that ended just before the beat is as likely the cause as one still
    # running, so the previous beat's jobs are named too. One that both started and
    # ended between the beats was in neither, and is only counted.
    class MemoryStep
      # Above what a booted app's first jobs add (connections, malloc arenas, late
      # autoloads) in the seconds between two beats.
      MIN_KB = 256 * 1024
      # A process of several GB moves by more than that in ordinary work.
      RATIO = 0.25

      def initialize(config)
        @config = config
        @peak_kb = nil
        @work = {}
        @started = 0
      end

      # `work` and `started` are a Processor::SharedWorkState#snapshot. An RSS of 0
      # is one that could not be read.
      def observe(rss_kb, work, started)
        return unless rss_kb.positive?

        peak_kb = @peak_kb || rss_kb
        report(peak_kb, rss_kb, work, started) if rss_kb - peak_kb >= [MIN_KB, peak_kb * RATIO].max
        @peak_kb = [peak_kb, rss_kb].max
        @work = work
        @started = started
      end

      private

      def report(peak_kb, rss_kb, work, started)
        ended = @work.reject { |tid, entry| entry.equal?(work[tid]) }
        unseen = started - @started - work.count { |tid, entry| !entry.equal?(@work[tid]) }
        @config.logger.warn do
          "RSS jumped to #{rss_kb / 1024} MB since the last heartbeat; this process had never held more than " \
            "#{peak_kb / 1024} MB. Running now: #{list(work)}. Running at the last heartbeat and ended since: " \
            "#{list(ended)}. Started and ended in between: #{unseen}. Any of these jobs may have allocated it, or none."
        end
      end

      def list(work)
        return 'none' if work.empty?

        work.each_value.map do |entry|
          job = Wurk.load_json(entry[:payload])
          "#{job['wrapped'] || job['class']} jid=#{job['jid']} (started #{age(entry)}s ago)"
        end.join(', ')
      end

      # `run_at` is wall clock, which can step back.
      def age(entry)
        [::Process.clock_gettime(::Process::CLOCK_REALTIME, :second) - entry[:run_at], 0].max
      end
    end
  end
end
