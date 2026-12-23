# frozen_string_literal: true

require_relative 'fetcher/reliable'
require_relative 'job_record'

module Wurk
  # Inspects / iterates one named queue against the canonical Sidekiq
  # schema: LIST at `queue:<name>`, membership in the `queues` SET.
  # Wire-compat is sacred — every Redis call below matches OSS exactly.
  #
  # Pause/unpause is a Pro feature upstream; Wurk ships it free. Membership
  # of the `paused` SET drives both `paused?` and the fetcher's queue filter
  # (see `Wurk::Fetcher::Reliable#queues_cmd`). In-flight jobs continue to
  # completion — pausing only stops new fetches.
  #
  # Fetchers answer from a `PAUSED_TTL` cache rather than re-reading the SET
  # every pass, so `pause!`/`unpause!` expire this process's copy inline and
  # other processes pick the change up within the TTL. `paused?` is a reporting
  # call and always reads Redis.
  #
  # Spec: docs/target/sidekiq-free.md §19.2, sidekiq-pro.md §6.
  class Queue
    include Enumerable

    # Page size for LRANGE traversal. Matches upstream so dashboards
    # observing Redis traffic see the same pattern.
    PAGE_SIZE = 50

    # A jid JSON writes as it is, so a payload that lacks it is another job's.
    PLAIN_JID = /\A[\w.:-]+\z/
    private_constant :PLAIN_JID

    # One read of #snapshot: `size`, `latency`, `paused` as their methods
    # answer them, and `records`, the page's JobRecords.
    Snapshot = Data.define(:size, :latency, :paused, :records) do
      alias_method :paused?, :paused
    end

    attr_reader :name
    alias id name

    # @return [Array<Queue>] one per known queue, sorted by name.
    def self.all
      names = Wurk.redis(idempotent: true) { |conn| conn.call('SMEMBERS', Keys::QUEUES_SET) }
      names.sort.map { |n| new(n) }
    end

    def initialize(name = 'default')
      @name = name.to_s
      @rname = Keys.queue(@name)
    end

    def size
      Wurk.redis(idempotent: true) { |conn| conn.call('LLEN', @rname) }
    end

    # Seconds since the oldest job (tail of LIST) was enqueued. 0.0 when empty.
    def latency
      latency_of(Wurk.redis(idempotent: true) { |conn| conn.call('LRANGE', @rname, -1, -1).first })
    end

    # The four gauges and the `count` jobs from `offset` (the order #each
    # walks), read in one round trip rather than #each's page-by-page walk
    # from the head. Internal reader for the dashboard and the HTTP API.
    #
    # @return [Snapshot]
    def snapshot(offset, count)
      size, tail, paused, rows = Wurk.redis(idempotent: true) do |conn|
        conn.pipelined do |pipe|
          pipe.call('LLEN', @rname)
          pipe.call('LRANGE', @rname, -1, -1)
          pipe.call('SISMEMBER', Keys::PAUSED_SET, @name)
          pipe.call('LRANGE', @rname, offset, offset + count - 1)
        end
      end
      Snapshot.new(size: size, latency: latency_of(tail.first), paused: paused == 1,
                   records: rows.map { |value| JobRecord.new(value, @name) })
    end

    # True iff this queue's name is a member of the `paused` SET. Wurk
    # implements the Pro contract for free; fetchers consult the same set.
    def paused?
      Wurk.redis(idempotent: true) { |conn| conn.call('SISMEMBER', Keys::PAUSED_SET, @name) } == 1
    end

    # Pause new fetches against this queue. Idempotent; like Pro, returns
    # true only when this call paused it (`SADD` added the name), false when
    # it was already paused. In-flight jobs are untouched.
    def pause!
      added = Wurk.redis(idempotent: true) { |conn| conn.call('SADD', Keys::PAUSED_SET, @name) }
      Fetcher::Reliable.invalidate_paused_cache!
      added == 1
    end

    # Resume fetches. Idempotent; true only when this call unpaused it.
    def unpause!
      removed = Wurk.redis(idempotent: true) { |conn| conn.call('SREM', Keys::PAUSED_SET, @name) }
      Fetcher::Reliable.invalidate_paused_cache!
      removed == 1
    end

    # Paged LRANGE traversal. Yields JobRecord per payload. Continues
    # paging until Redis returns < PAGE_SIZE rows.
    #
    # Deleting a yielded record shifts every later index down by one; like
    # upstream, each page start is pulled back by how much the list shrank
    # since iteration began, so `each(&:delete)` empties the queue instead of
    # skipping every other page.
    def each
      return enum_for(:each) unless block_given?

      initial_size = size
      shrunk = 0
      page = 0
      loop do
        slice = page_from([(page * PAGE_SIZE) - shrunk, 0].max)
        slice.each { |value| yield JobRecord.new(value, @name) }
        break if slice.size < PAGE_SIZE

        page += 1
        shrunk = initial_size - size
      end
    end

    # O(n) scan. Returns nil if no job matches, and for a nil jid. Only a payload
    # that holds the jid's text is parsed.
    def find_job(jid)
      return if jid.nil?

      plain = jid.is_a?(::String) && jid.match?(PLAIN_JID)
      each do |record|
        next if plain && !record.value.include?(jid)
        return record if record.jid == jid
      end
      nil
    end

    # UNLINK the list + drop the queue from the `queues` set in one MULTI, as
    # upstream does, so no reader sees the queue listed but gone.
    # Method name is Sidekiq wire-compat — `clear?` would break the alias.
    #
    # Unlike pause!/unpause!, this one can't claim apply-safety: a replay after
    # a lost reply would UNLINK whatever a producer enqueued in between.
    def clear
      Wurk.redis do |conn|
        conn.multi do |tx|
          tx.call('UNLINK', @rname)
          tx.call('SREM', Keys::QUEUES_SET, @name)
        end
      end
      true
    end
    alias 💣 clear # rubocop:disable Naming/AsciiIdentifiers, Naming/MethodName

    def as_json(_options = nil)
      { name: @name }
    end

    private

    def latency_of(payload)
      return 0.0 if payload.nil?

      job = Wurk.load_json(payload)
      JobRecord.latency_from(job['enqueued_at'] || job['created_at'])
    rescue ::JSON::ParserError, ::EncodingError, ::TypeError, ::ArgumentError, ::NoMethodError # a stamp that is no time
      0.0
    end

    def page_from(start)
      Wurk.redis(idempotent: true) { |conn| conn.call('LRANGE', @rname, start, start + PAGE_SIZE - 1) }
    end
  end
end
