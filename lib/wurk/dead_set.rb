# frozen_string_literal: true

require_relative 'job_set'
require_relative 'lua'
require_relative 'metrics/deaths'

module Wurk
  # Capped ZSET of jobs that exhausted retries (the "morgue"). Bounded by
  # `dead_max_jobs` and `dead_timeout_in_seconds` config knobs — every
  # `kill` trims both axes, and counts the job into Metrics::Deaths, which
  # the trim never touches. Death handlers fire by default — including on
  # API/UI kills, matching Sidekiq — unless `notify_failure: false`.
  #
  # Spec: docs/target/sidekiq-free.md §19.5, §17.2, §31.8.
  class DeadSet < JobSet
    # Synthesized as the death-handler exception for kills without a real
    # error. Byte-for-byte Sidekiq's message — Wurk::Unique::DEATH_HANDLER
    # matches on it to keep the lock on manual kills (Ent parity), and
    # ecosystem handlers may pattern-match it too.
    API_KILL_MESSAGE = 'Job killed by API'
    # Optional `name` allows tests to operate on a namespaced ZSET; production
    # callers always use the default `'dead'` key (wire-compat with Sidekiq).
    def initialize(name = 'dead')
      super
    end

    # Two-axis trim: `ZREMRANGEBYSCORE` evicts entries older than
    # `dead_timeout_in_seconds`, `ZREMRANGEBYRANK 0 -dead_max_jobs` keeps
    # the count bounded. One MULTI, as upstream — both axes apply together.
    #
    # `max_jobs:` / `timeout:` override the global config for this call.
    # Lets parallel tests run trim with isolated limits without mutating
    # `Wurk.configuration` (which is process-global and races across threads).
    def trim(max_jobs: nil, timeout: nil)
      config = Wurk.configuration
      max_jobs ||= config[:dead_max_jobs] || 10_000
      timeout ||= config[:dead_timeout_in_seconds] || (180 * 24 * 60 * 60)
      cutoff = ::Process.clock_gettime(::Process::CLOCK_REALTIME) - timeout

      Wurk.redis do |conn|
        conn.multi do |tx|
          tx.call('ZREMRANGEBYSCORE', @name, '-inf', "(#{cutoff}")
          tx.call('ZREMRANGEBYRANK', @name, 0, -max_jobs)
        end
      end
      true
    end

    # ZADD the raw JSON payload (score = now) then apply the two-axis #trim.
    # Shared primitive behind both morgue entry points so the trim runs on
    # EVERY kill (spec §31.8), including the malformed-JSON path:
    #   * JobRetry#send_to_morgue — exhausted retries
    #   * Processor#parse_or_kill — unparseable payloads
    # No death handlers: JobRetry fires its own via #run_death_handlers and the
    # malformed path has no parseable job to hand a handler. `max_jobs:` /
    # `timeout:` propagate to #trim (see there for the override rationale).
    def kill_raw(payload, max_jobs: nil, timeout: nil) # rubocop:disable Naming/PredicateMethod
      add(payload)
      trim(max_jobs: max_jobs, timeout: timeout)
      true
    end

    # ZADD the raw JSON payload, trim, fire death handlers. `notify_failure:
    # true` (default) routes the kill through the death-handler chain;
    # UI-initiated kills pass false. `ex` is the originating exception (or
    # synthesized RuntimeError when callers don't have one) — death handlers
    # receive `(job, ex)`. `max_jobs:` / `timeout:` propagate to the auto-trim;
    # see `#trim` for the rationale.
    def kill(message, opts = {})
      add(message)
      trim(max_jobs: opts[:max_jobs], timeout: opts[:timeout]) if opts.fetch(:trim, true)
      fire_death_handlers(message, opts[:ex] || api_kill_error) if opts.fetch(:notify_failure, true)
      true
    end

    # #kill for up to a page of a set's jobs, in four round trips rather than
    # four a job. A job is moved in one step (`lua/kill_page.lua`), so a crash
    # leaves it in one set or the other, and one that already left `source` is
    # skipped. The trim runs once, after the whole page: `max_jobs` holds even
    # when the page is larger. Wurk-only, behind JobSet#kill_all and
    # JobSet#bulk; Sidekiq::DeadSet has no such method.
    #
    # @api private
    # @param source [String] name of the set the jobs are in
    # @param messages [Array<String>] payloads, as read from it
    # @return [Integer] the jobs this call killed
    def kill_page(source, messages, opts = {})
      killed = move_from(source, messages)
      return 0 if killed.empty?

      count_deaths(killed)
      trim(max_jobs: opts[:max_jobs], timeout: opts[:timeout])
      if opts.fetch(:notify_failure, true)
        killed.each { |message| fire_death_handlers(message, opts[:ex] || api_kill_error) }
      end
      killed.size
    end

    private

    def move_from(source, messages)
      return [] if messages.empty?

      argv = messages.flat_map { |message| [::Process.clock_gettime(::Process::CLOCK_REALTIME).to_s, message] }
      Wurk.redis { |conn| Lua::Loader.eval_cached(conn, :kill_page, keys: [source, @name], argv: argv) }
    end

    # The first on its own, because only that can load the counting script into
    # a server that lost it; a pipeline would fail whole. Reported, not raised,
    # as Metrics::Deaths.record does and for its reason.
    def count_deaths(messages)
      first, *rest = messages
      Wurk.redis do |conn|
        Metrics::Deaths.record(conn, first)
        conn.pipelined { |pipe| rest.each { |message| Metrics::Deaths.record(pipe, message) } } unless rest.empty?
      end
    rescue RedisClient::Error => e
      Wurk.configuration.handle_exception(e, context: 'dead-set death counter')
    end

    def add(message)
      now = ::Process.clock_gettime(::Process::CLOCK_REALTIME)
      Wurk.redis do |conn|
        conn.call('ZADD', @name, now.to_s, message)
        Metrics::Deaths.record(conn, message)
      end
    end

    # Only the death handlers see it, so a kill that notifies none (a UI kill,
    # `kill_all` over a whole set) never pays for the caller's backtrace.
    def api_kill_error
      error = RuntimeError.new(API_KILL_MESSAGE)
      error.set_backtrace(caller(2))
      error
    end

    def fire_death_handlers(message, ex)
      job = parse_message(message)
      handlers = Wurk.configuration.death_handlers
      handlers.each do |handler|
        handler.call(job, ex)
      rescue StandardError => e
        Wurk.configuration.handle_exception(e, context: 'death handler')
      end
    end

    def parse_message(message)
      message.is_a?(String) ? Wurk.load_json(message) : message
    rescue ::JSON::ParserError
      { 'class' => 'Unknown', 'args' => [], '_raw' => message }
    end
  end
end
