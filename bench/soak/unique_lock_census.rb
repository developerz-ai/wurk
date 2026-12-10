# frozen_string_literal: true

module WurkSoak
  # A read-only census after the worker fleet has stopped. Changelog and
  # reaper state describe the lock machinery, not ownership of a job.
  class UniqueLockCensus
    TELEMETRY_KEYS = %w[uniquejobs:changelog uniquejobs:reaper].freeze
    SCAN_COUNT = 256
    MAX_SCANS = 1024
    MAX_RETAINED = 256
    MAX_SECONDS = 5
    SAMPLE_SIZE = 12
    WAKE_TOKEN_TTL_MS = 5000

    def initialize(control, max_scans: MAX_SCANS)
      raise ArgumentError, 'max_scans must be a positive Integer' unless max_scans.is_a?(Integer) && max_scans.positive?

      @control = control
      @max_scans = max_scans
    end

    def call
      matches = Set.new
      cursor = '0'
      deadline = monotonic + MAX_SECONDS
      @max_scans.times do
        cursor, keys = @control.call('SCAN', cursor, 'MATCH', 'uniquejobs:*', 'COUNT', SCAN_COUNT)
        matches.merge(keys - TELEMETRY_KEYS)
        break if cursor.to_s == '0' || matches.size >= MAX_RETAINED || monotonic >= deadline
      end
      result = report(cursor, matches)
      result[:wake_token_wait_ms] = wake_token_wait(matches) if result.fetch(:complete)
      result
    rescue RedisClient::Error => e
      { complete: false, count: matches.size, sample: matches.to_a.sort.first(SAMPLE_SIZE), error: e.class.name }
    end

    private

    def report(cursor, matches)
      { complete: cursor.to_s == '0', count: matches.size, sample: matches.to_a.sort.first(SAMPLE_SIZE) }
    end

    # Native unlock pushes '1' onto QUEUED for blocked clients and expires it
    # after five seconds. Wait only if every remaining key is such a list.
    def wake_token_wait(matches)
      return 0 if matches.empty? || matches.size > SAMPLE_SIZE

      waits = matches.filter_map do |key|
        next unless key.end_with?(':QUEUED')

        ttl = @control.call('PTTL', key)
        next unless ttl.between?(1, WAKE_TOKEN_TTL_MS)

        entries = @control.call('LRANGE', key, 0, SAMPLE_SIZE)
        ttl if entries.size.between?(1, SAMPLE_SIZE) && entries.all? { |entry| entry == '1' }
      end
      waits.size == matches.size ? waits.max : 0
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
