# frozen_string_literal: true

module Wurk
  module Test
    # Ends what a test process started when that process dies without running its
    # teardowns: kill -9, a timeout, the OOM killer. A swarm spawned in its own group
    # otherwise outlives the run, under init, for days.
    #
    # Each test process gets one /bin/sh watcher, started by its first spawn or fork
    # and reparented to init, so it is nobody's `waitpid(-1)` business. It reads pids
    # from a pipe only that process writes to; end of file means the process is gone,
    # however it went, and every pid it named is killed with its group.
    module OrphanReaper
      # A pid found alive under another start time was reused: leave it alone. A dead
      # leader's group can still have members, and its id is not reused while it does.
      WATCH = <<~SH
        start_of() { s=$(cat "/proc/$1/stat" 2>/dev/null) || return 0; set -- ${s##*) }; echo "${20}"; }
        while read -r pid start; do seen="$seen $pid:$start"; done
        for entry in $seen; do
          pid=${entry%:*}; start=${entry#*:}; now=$(start_of "$pid")
          [ -n "$now" ] && [ "$now" != "$start" ] && continue
          kill -s KILL -- "-$pid" 2>/dev/null
          kill -s KILL "$pid" 2>/dev/null
        done
      SH

      # Its own group, so a Ctrl-C or a group kill aimed at the run leaves it to work.
      LAUNCH = 'exec 3<&0; sh -c "$0" <&3 >/dev/null 2>&1 &'

      @lock = Mutex.new

      class << self
        def watch(pid)
          line = "#{pid} #{start_of(pid)}\n"
          @lock.synchronize { writer.syswrite(line) }
        end

        # In a forked child: the pipe is the parent's. A child holding it open would
        # keep the parent's watcher waiting after the parent is gone.
        def forget!
          @writer&.close
          @writer = nil
          @lock = Mutex.new
        end

        private

        def writer
          @writer ||= begin
            reader, pipe = IO.pipe
            launcher = ::Process.method(:spawn).super_method.call(
              '/bin/sh', '-c', LAUNCH, WATCH, in: reader, pgroup: true
            )
            reader.close
            ::Process.wait(launcher)
            pipe
          end
        end

        # Empty where there is no /proc; the watcher then has nothing to compare.
        def start_of(pid)
          File.read("/proc/#{pid}/stat").rpartition(') ').last.split[19]
        rescue SystemCallError
          nil
        end
      end

      # Every Process.spawn and fork in the process, so no test has to remember to.
      module Hooks
        def spawn(...)
          super.tap { |pid| OrphanReaper.watch(pid) }
        end

        def _fork
          super.tap { |pid| pid.zero? ? OrphanReaper.forget! : OrphanReaper.watch(pid) }
        end
      end

      ::Process.singleton_class.prepend(Hooks)
    end
  end
end
