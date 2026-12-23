# frozen_string_literal: true

module Wurk
  module Test
    # A wait that ends when the thing waited on stops moving, not when the clock runs out.
    # The including class sets POLL_TIMEOUT, how long it may stand still, and
    # POLL_INTERVAL.
    #
    # One total budget made every assertion behind it a bet on how fast this host forks
    # and boots a Ruby child: 83 red baselines in four days on boxes that also run agents,
    # while the same commit was green on a quiet one (the class in #522). With this, a
    # slow host makes the wait longer and never changes its verdict, and something that
    # has really stopped still fails within POLL_TIMEOUT of its last move.
    module ProgressWait
      # `progress` returns a snapshot, and the deadline moves on whenever it changes.
      # `limit` ends a wait on something that moves for ever without arriving.
      # `clock` and `nap` are the host; only the tests of this arithmetic pass their own.
      def wait_while_progressing(progress:, idle_timeout: self.class::POLL_TIMEOUT, limit: Float::INFINITY,
                                 interval: self.class::POLL_INTERVAL,
                                 clock: -> { ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) }, nap: method(:sleep))
        started = clock.call
        seen = progress.call
        deadline = started + idle_timeout
        loop do
          found = yield
          return found if found

          now = progress.call
          if now != seen
            seen = now
            deadline = clock.call + idle_timeout
          end
          return nil if clock.call >= [deadline, started + limit].min

          nap.call(interval)
        end
      end

      # CPU time used so far by a process group, in clock ticks: a child that is booting on
      # a crowded box writes nothing for a while, and this still moves.
      def cpu_ticks(process_group)
        Dir['/proc/[0-9]*/stat'].sum do |path|
          fields = File.read(path).rpartition(')').last.split
          fields[2].to_i == process_group ? fields[11].to_i + fields[12].to_i : 0
        rescue SystemCallError # that process ended while we were reading
          0
        end
      end
    end
  end
end
