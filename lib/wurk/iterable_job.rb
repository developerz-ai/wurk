# frozen_string_literal: true

require 'json'
require_relative 'job'
require_relative 'iterable_job/csv_enumerator'
require_relative 'iterable_job/active_record_enumerator'

module Wurk
  # Iterable jobs split long-running work into small, idempotent chunks.
  # Override `#build_enumerator` (yielding `[item, cursor]` pairs, the cursor
  # being where a resume starts in order to run that item) and
  # `#each_iteration(item, *args)`; the framework drives the loop, persists
  # the cursor, and resumes after interruption.
  #
  # Defining `#perform` on the including class is refused at `method_added`
  # — IterableJob owns the run loop. User code overrides `#each_iteration`.
  #
  # State lives in the `it-<jid>` HASH (sidekiq-free.md §1.5):
  #
  #   ex        : execution count (int)
  #   c         : cursor (JSON string)
  #   rt        : runtime accumulated (float seconds)
  #   cancelled : timestamp (int) if cancelled
  #
  # Spec: docs/target/sidekiq-free.md §6.4.
  module IterableJob # rubocop:disable Metrics/ModuleLength
    # Alias to the canonical `Wurk::Job::Interrupted`. The exception lives on
    # `Wurk::Job` so non-iterable code paths (manual `interrupted?` checks)
    # can raise the same class; the interrupt-handler middleware rescues by
    # the `Wurk::Job::Interrupted` name.
    Interrupted = Wurk::Job::Interrupted

    # A run that gave its thread back by itself: `max_iteration_runtime` was used up, or
    # it threw `:abort, false`. An interruption like any other, except that the
    # interrupt-handler middleware puts the job behind the ones already waiting. In front
    # of them it would be fetched again at once, and they would never get a turn.
    class Paused < Interrupted; end

    # Default expiry for an iteration state HASH while the job is running or
    # awaiting resume. Refreshed on every checkpoint.
    STATE_TTL = 30 * 86_400

    # Cursor flush + cancellation poll cadence. Both share the timer so
    # a long-running iteration that hits the 5-second mark checkpoints
    # *and* checks for cross-process cancellation in the same tick.
    STATE_FLUSH_INTERVAL = 5

    # Shorter TTL applied once the state is marked cancelled. The HASH
    # outlives `cancel!` long enough for live workers to observe the flag
    # but is reaped well before the 30-day default would expire.
    CANCELLATION_PERIOD = 3 * 86_400

    # What the run loop answers for a cancelled run. An object of its own, so that no
    # value a job throws can be taken for it.
    CANCELLED = Object.new.freeze
    private_constant :CANCELLED

    # Class-level guard injected via singleton-class prepend so we can call
    # `super` cleanly and stay compatible with anything else hooking
    # `method_added`.
    module MethodAddedGuard
      def method_added(method_name)
        if method_name == :perform
          raise ArgumentError,
                "#{self} is an IterableJob; override #each_iteration instead of #perform"
        end
        super
      end
    end

    def self.included(base)
      base.include(Wurk::Job)
      base.singleton_class.prepend(MethodAddedGuard)
    end

    # User overrides — must return an Enumerator yielding `[item, cursor]`
    # pairs, `cursor` being the value that makes a rebuilt enumerator start at
    # `item`. The cursor must round-trip through JSON. nil means there is nothing
    # to do: the job ends there, without a hook being called.
    def build_enumerator(*, cursor:)
      _ = cursor
      raise NotImplementedError, "#{self.class} must override #build_enumerator"
    end

    def each_iteration(*)
      raise NotImplementedError, "#{self.class} must override #each_iteration"
    end

    # --- enumerator builders (§6.4) -------------------------------------
    # Helpers user code calls from `#build_enumerator` to get a resumable
    # enumerator of `[item, cursor]` pairs. Cursor parity with Sidekiq:
    # array/CSV use the integer index; ActiveRecord uses the record's
    # primary key.

    def array_enumerator(array, cursor:)
      raise ArgumentError, 'array must be an Array' unless array.is_a?(::Array)

      x = array.each_with_index.drop(cursor || 0)
      x.to_enum { x.size }
    end

    def csv_enumerator(csv, cursor:)
      CsvEnumerator.new(csv).rows(cursor: cursor)
    end

    def csv_batches_enumerator(csv, cursor:, **)
      CsvEnumerator.new(csv).batches(cursor: cursor, **)
    end

    def active_record_records_enumerator(relation, cursor:, **)
      ActiveRecordEnumerator.new(relation, cursor: cursor, **).records
    end

    def active_record_batches_enumerator(relation, cursor:, **)
      ActiveRecordEnumerator.new(relation, cursor: cursor, **).batches
    end

    def active_record_relations_enumerator(relation, cursor:, **)
      ActiveRecordEnumerator.new(relation, cursor: cursor, **).relations
    end

    # --- lifecycle hooks (no-op defaults; users override as needed) -----
    # `on_start` or `on_resume` once the enumerator is built, `on_stop` whenever
    # the run ends short of an error (done, cancelled or interrupted), then
    # `on_complete` unless it will be resumed. `throw :abort` from an iteration
    # ends the run as completed, `throw :abort, false` as interrupted.

    def on_start; end
    def on_resume; end
    def on_stop; end
    def on_cancel; end
    def on_complete; end

    def around_iteration
      yield
    end

    # --- iteration state accessors --------------------------------------

    attr_reader :current_object

    def arguments
      @arguments ||= []
    end

    def cursor
      @cursor
    end

    # Mark this iteration cancelled. Sets the in-process flag immediately
    # (so the next `cancelled?` check inside the run loop trips) and, when
    # a jid is bound, writes the timestamp to the `it-<jid>` HASH so other
    # processes observe it on their next 5-second poll.
    #
    # Returns the integer epoch-seconds timestamp written.
    def cancel!
      ts_ms = ::Process.clock_gettime(::Process::CLOCK_REALTIME, :millisecond)
      @cancelled_at ||= ts_ms
      ts = ts_ms / 1000
      persist_cancellation(ts)
      ts
    end

    # True once `cancel!` has been called locally, OR — for cross-process
    # cancellation — once the `cancelled` field appears in the `it-<jid>`
    # HASH. The remote check is rate-limited to once per `STATE_FLUSH_INTERVAL`
    # to keep the hot loop cheap.
    def cancelled?
      return true if @cancelled_at

      ts = poll_remote_cancellation
      return false unless ts

      @cancelled_at = ts * 1000
      true
    end

    # Redis HASH key holding iteration state for this job. Wire-compat
    # with Sidekiq's `it-<jid>` schema (sidekiq-free.md §1.5).
    def iteration_key
      "it-#{jid}"
    end

    # Foundation run loop. Loads any persisted state, drives the enumerator,
    # checkpoints every `STATE_FLUSH_INTERVAL`, and on interruption persists
    # the final cursor before re-raising so the interrupt-handler middleware
    # can re-push the job at the head of the queue.
    def perform(*args)
      reset_run_state(args)
      load_state
      @executions += 1
      enum = build_enumerator(*args, cursor: @cursor)
      return finish_without_work unless enum

      @executions == 1 ? on_start : on_resume
      finish(catch(:abort) { run_iterations(enum, args) })
    rescue Interrupted
      finalize_interrupted
      raise
    end

    private

    def reset_run_state(args)
      @cancelled_at = nil
      @arguments = args
      @last_cancel_poll_ms = nil
      @last_flush_ms = nil
      @run_started_at = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      limit = Wurk.configuration[:max_iteration_runtime]
      @max_runtime = limit && Float(limit) # it may come from ENV or a quoted YAML value
      @executions = 0
      @runtime_acc = 0.0
      @cursor = nil
    end

    # What #run_iterations returned, or what an iteration threw: nil and true mean
    # done, false means later, and anything else is a mistake that fails the job.
    def finish(outcome)
      case outcome
      when CANCELLED then finalize_cancelled
      when nil, true then finalize_complete
      when false then raise Paused
      else
        flush_state(final: true)
        on_stop
        raise "Unexpected value thrown to :abort: #{outcome.inspect}"
      end
    end

    def finish_without_work
      Wurk.logger.info { "#{self.class}#build_enumerator returned nil: nothing to do for jid=#{jid}" }
      delete_state
    end

    # The cursor an enumerator yields with an item is that item's own position,
    # where a resume has to start to run it: `array_enumerator` yields the
    # index and drops that many on resume. So it is recorded before the item
    # runs, as Sidekiq does (job/iterable.rb `@_cursor = cursor`). An interrupt
    # noticed between items then resumes at the first item not yet run, and an
    # item that raises is the one the retry starts with. Recording it after the
    # item instead re-ran the last completed item on every resume.
    def run_iterations(enum, args)
      ran_one = false
      enum.each do |item, item_cursor|
        return CANCELLED if cancelled?

        @cursor = item_cursor
        @current_object = item
        # Cooperative shutdown. `interrupted?` (Wurk::Worker) is true once the
        # owning Processor is stopping — quiet, TERM, or a rolling restart.
        # Without this the loop would run until hard_shutdown raises
        # Wurk::Shutdown, with nothing saved since the last periodic flush.
        # It is asked first: a stopping process wants the job back at the front of
        # its queue, also when the runtime limit is up at the same moment.
        raise Interrupted if interrupted?
        raise Paused if ran_one && over_max_runtime?

        maybe_flush_state
        run_iteration(item, args)
        ran_one = true
      end
      true
    end

    # `max_iteration_runtime`: how long one run may take before it gives its thread
    # back and resumes later. Never before a run's first item: a slow
    # #build_enumerator could use the limit up on its own, and a job interrupted
    # there would resume at the same item for ever.
    def over_max_runtime?
      return false unless @max_runtime

      ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - @run_started_at > @max_runtime
    end

    # Any exit from an iteration saves the cursor of the item in flight, so the
    # retry (or the resume after a hard shutdown, hence Exception) starts there
    # rather than at the last periodic flush. A save that fails too must not
    # replace the job's own error: a Wurk::Shutdown turned into a Redis error
    # would be booked as a retry.
    def run_iteration(item, args)
      around_iteration { each_iteration(item, *args) }
    rescue Interrupted
      raise
    rescue Exception => e # rubocop:disable Lint/RescueException
      begin
        flush_state
      rescue StandardError => flush_error
        report_failed_save(flush_error)
      end
      raise e
    end

    def report_failed_save(error)
      Wurk.configuration.handle_exception(error, { context: 'iterable job state save', jid: jid })
    end

    def finalize_complete
      flush_state(final: true)
      on_stop
      on_complete
      delete_state
    end

    # Cancellation is terminal, not an interruption: the job must NOT be
    # re-pushed, and the state HASH — `cancelled` field included — must go,
    # otherwise the resumed run would trip on its own flag and re-push again
    # every cycle until CANCELLATION_PERIOD expires. Callback order matches
    # upstream Sidekiq, which treats a cancelled run as completed.
    def finalize_cancelled
      on_cancel
      on_stop
      on_complete
      delete_state
    end

    # Without the save the job resumes from its last checkpoint. Raising instead would
    # make the interruption a failure, and a job with `retry: false` would never resume.
    def finalize_interrupted
      begin
        flush_state(final: true)
      rescue RedisClient::Error, ConnectionPool::TimeoutError => e
        report_failed_save(e)
      end
      on_cancel if @cancelled_at
      on_stop
    end

    # --- persistence ----------------------------------------------------

    def load_state
      return unless persistable?

      hash = normalize_hgetall(redis_call('HGETALL', iteration_key))
      return if hash.empty?

      apply_loaded_state(hash)
    end

    def apply_loaded_state(hash)
      @executions   = hash['ex'].to_i               if hash['ex']
      @runtime_acc  = hash['rt'].to_f               if hash['rt']
      @cursor       = ::JSON.parse(hash['c'])       if hash['c']
      @cancelled_at = hash['cancelled'].to_i * 1000 if hash['cancelled']
    end

    def maybe_flush_state
      return unless persistable?

      now_ms = ::Process.clock_gettime(::Process::CLOCK_REALTIME, :millisecond)
      @last_flush_ms ||= now_ms
      return if now_ms - @last_flush_ms < STATE_FLUSH_INTERVAL * 1000

      flush_state
      @last_flush_ms = now_ms
    end

    def flush_state(final: false)
      return unless persistable?

      runtime = @runtime_acc + (::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - @run_started_at)
      @runtime_acc = runtime if final
      ttl = @cancelled_at ? CANCELLATION_PERIOD : STATE_TTL
      redis_pool.with do |conn|
        conn.pipelined do |pipe|
          pipe.call('HSET', iteration_key,
                    'ex', @executions.to_s,
                    'c',  ::JSON.generate(@cursor),
                    'rt', runtime.to_s)
          pipe.call('EXPIRE', iteration_key, ttl)
        end
      end
    end

    def delete_state
      return unless persistable?

      redis_call('DEL', iteration_key)
    end

    def persist_cancellation(timestamp)
      return unless persistable?

      redis_pool.with do |conn|
        conn.pipelined do |pipe|
          pipe.call('HSET', iteration_key, 'cancelled', timestamp)
          pipe.call('EXPIRE', iteration_key, CANCELLATION_PERIOD)
        end
      end
    end

    def poll_remote_cancellation
      return nil unless persistable?

      now_ms = ::Process.clock_gettime(::Process::CLOCK_REALTIME, :millisecond)
      return nil if @last_cancel_poll_ms && now_ms - @last_cancel_poll_ms < STATE_FLUSH_INTERVAL * 1000

      @last_cancel_poll_ms = now_ms
      raw = redis_call('HGET', iteration_key, 'cancelled')
      raw && !raw.to_s.empty? ? raw.to_i : nil
    end

    # --- helpers --------------------------------------------------------

    def persistable?
      !jid.nil? && !jid.to_s.empty?
    end

    def redis_pool
      Wurk.redis_pool
    end

    def redis_call(*args)
      redis_pool.with { |conn| conn.call(*args) }
    end

    # redis-client returns HGETALL as a flat array on some adapters and as
    # a Hash on others. Normalize to a Hash with String keys/values either way.
    def normalize_hgetall(raw)
      case raw
      when Hash  then raw
      when Array then raw.each_slice(2).to_h
      else            {}
      end
    end
  end

  # Sidekiq drop-in: upstream homes the iterable module (and its enumerator
  # classes) under `Sidekiq::Job::Iterable`. Since `Sidekiq::Job == Wurk::Job`,
  # mirror that so `Sidekiq::Job::Iterable::CsvEnumerator` /
  # `…::ActiveRecordEnumerator` resolve for ported code.
  Job::Iterable = IterableJob unless Job.const_defined?(:Iterable, false)
end
