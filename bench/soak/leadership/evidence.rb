# frozen_string_literal: true

require 'json'
require 'securerandom'
require_relative '../sampler'

module WurkSoak
  module Leadership
    # Separate from Redis and its rewindable ledger. One complete O_APPEND write
    # per event; sequences and terminal checkpoints expose failed/truncated writes.
    module Evidence
      class << self
        def enabled? = ENV.key?('SOAK_LEADERSHIP')
        def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        def clock
          "#{File.read('/proc/sys/kernel/random/boot_id').strip}:monotonic"
        rescue IOError, SystemCallError
          nil
        end

        def lifetime(pid = Process.pid)
          actual, parent, birth = Sampler.parse_stat(File.read("/proc/#{pid}/stat"))
          raise ArgumentError, 'process lifetime differs from PID' unless actual == pid

          { 'pid' => actual, 'birth' => birth, 'parent' => parent }
        rescue IOError, SystemCallError, IndexError, ArgumentError
          { 'pid' => pid, 'birth' => nil, 'parent' => nil }
        end

        def reset_writer
          @state = nil
        end

        def role=(value)
          state[:role] = value
        end

        def actor? = enabled? && state[:role] == 'actor' && !state[:closed]

        def record(kind, extra = {})
          return unless enabled?

          current = state
          current[:lock].synchronize do
            append(current, kind, extra) unless current[:closed]
          end
        end

        def checkpoint = record('writer_checkpoint')

        def close
          return unless enabled?

          current = state
          current[:lock].synchronize do
            return if current[:closed]

            append(current, 'writer_end', {})
            current[:closed] = true
          end
        end

        def failed? = state[:failed]

        def finish_process
          close
          Process.exit!(70) if failed?
        end

        def store_state
          value = JSON.parse(File.read(ENV.fetch('SOAK_LEADERSHIP_EPOCH')))
          return value if value.is_a?(Hash)

          state[:failed] = true
          { 'state' => 'unknown' }
        rescue IOError, SystemCallError, JSON::ParserError
          state[:failed] = true
          { 'state' => 'unknown' }
        end

        def publish_store(value)
          path = ENV.fetch('SOAK_LEADERSHIP_EPOCH')
          temporary = "#{path}.#{Process.pid}.#{SecureRandom.hex(6)}"
          File.write(temporary, JSON.generate(value))
          File.rename(temporary, path)
        ensure
          File.unlink(temporary) if temporary && File.exist?(temporary)
        end

        def read
          rows = File.readlines(ENV.fetch('SOAK_LEADERSHIP')).map { |line| JSON.parse(line) }
          rows.all?(Hash) ? rows : [{ 'kind' => 'collector_error' }]
        rescue IOError, SystemCallError, JSON::ParserError
          [{ 'kind' => 'collector_error' }]
        end

        private

        # Called only with this process's writer lock held. Both short writes
        # and raised writes become sticky before a terminal seal can acquire it.
        def append(current, kind, extra)
          current[:seq] += 1
          row = { 'kind' => kind, 'pid' => Process.pid, 'birth' => current[:birth],
                  'writer' => "#{Process.pid}:#{current[:birth]}", 'seq' => current[:seq],
                  'role' => current[:role], 'clock' => current[:clock], 't' => monotonic,
                  'failed' => current[:failed] }.merge(extra)
          line = "#{JSON.generate(row)}\n"
          File.open(ENV.fetch('SOAK_LEADERSHIP'), File::WRONLY | File::CREAT | File::APPEND, 0o600) do |io|
            current[:failed] = true unless io.syswrite(line) == line.bytesize
          end
        rescue IOError, SystemCallError, JSON::GeneratorError
          current[:failed] = true
          nil # Original Lua return/exception must survive telemetry failure.
        end

        def state
          if !@state || @state[:pid] != Process.pid
            birth = lifetime.fetch('birth')
            domain = clock
            @state = { pid: Process.pid, birth: birth, clock: domain,
                       role: 'process', seq: 0, failed: !birth || !domain, closed: false, lock: Mutex.new }
          end
          @state
        end
      end
    end
  end
end
