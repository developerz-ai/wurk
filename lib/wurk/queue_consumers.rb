# frozen_string_literal: true

require 'json'
require_relative 'component'
require_relative 'keys'
require_relative 'timer_loop'

module Wurk
  # Who listens to which queue, read from what every process already publishes:
  # the `queues` list in its heartbeat `info`. That list is the union across a
  # process's capsules, so a queue served by one capsule counts. Expired
  # identities have no `info` and are not counted. No new Redis keys.
  module QueueConsumers
    # Each live process's queue list, kept from one read to the next: 500
    # processes on 50 queues are 1.7 MB of `info`, and /metrics and the Queues
    # page ask every few seconds, while `info` is fixed for the life of a process.
    #
    # Redis is still asked about every process on every read, for the length of
    # its `info`: none means the process is gone, another length that it is a
    # different one. So nothing kept here makes a live process look gone or hides
    # a new one. Only a process that took over an identity (a swarm child given
    # the pid of an earlier one) with an `info` of the very same length can be
    # shown with the old queues, for REFRESH seconds at most.
    #
    # One process-wide instance; a read replaces the frozen Hash whole, so
    # concurrent readers need no lock, and the loser of a race only re-reads a
    # few lists.
    class Subscriptions
      Entry = Struct.new(:bytesize, :read_at, :queues)
      REFRESH = 300

      def initialize(clock: -> { ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) })
        @clock = clock
        @known = {}.freeze
      end

      # [replies to the commands the block adds, queue lists aligned with `ids`].
      # A list is nil for a process that is gone. One round trip, and one more for
      # a process kept here that has changed.
      def read(conn, ids, &commands)
        return [[], []] if ids.empty? && commands.nil?

        known = unexpired
        replies = conn.pipelined do |pipe|
          commands&.call(pipe)
          ids.each { |id| pipe.call(known.key?(id) ? 'HSTRLEN' : 'HGET', id, 'info') }
        end
        [replies, lists(conn, ids, replies.pop(ids.size), known)]
      end

      private

      # `known` is what the commands were chosen by, so it decides what an answer
      # means, whatever another thread has read since. Only the processes of the
      # latest read are kept; a read of none says nothing about them.
      def lists(conn, ids, answers, known)
        entries = ids.zip(answers).to_h { |id, answer| [id, entry(conn, id, known[id], answer)] }
        @known = entries.compact.freeze unless ids.empty?
        entries.values.map { |entry| entry&.queues }
      end

      def unexpired
        now = @clock.call
        @known.select { |_, entry| now - entry.read_at < REFRESH }
      end

      # `answer` is the length of `info` when an entry is held, else the `info`.
      def entry(conn, identity, held, answer)
        return held if held&.bytesize == answer

        answer = conn.call('HGET', identity, 'info') if held && answer.positive?
        Entry.new(answer.bytesize, @clock.call, QueueConsumers.subscribed(answer)) if answer.is_a?(String)
      end
    end

    SUBSCRIPTIONS = Subscriptions.new

    module_function

    # `{ queue => live subscribers }`. A quiet process still counts: it is a
    # deliberate pause, not a queue nobody thought to list.
    def counts(conn)
      tally(SUBSCRIPTIONS.read(conn, conn.call('SMEMBERS', Keys::PROCESSES)).last)
    end

    # `lists` as Subscriptions answers them: a nil is a process that is gone.
    def tally(lists)
      lists.each_with_object(Hash.new(0)) do |queues, out|
        queues&.each { |queue| out[queue] += 1 }
      end
    end

    # Interned names: a fleet repeats the same few hundred in every list kept.
    def subscribed(info)
      return [] if info.nil?

      Array(::JSON.parse(info)['queues']).map { |queue| -queue.to_s }.uniq.freeze
    rescue ::JSON::ParserError, ::TypeError
      []
    end

    # Warns about non-empty queues no live process subscribes to: such jobs wait
    # forever with no error, retry or report. Leader only, one tick a minute.
    #
    # A queue is reported only after `grace` seconds unconsumed on every tick. A
    # rolling restart or a deploy that adds a queue passes through that state
    # briefly, and one leader's in-memory clock is enough to ride it out. A
    # leader change restarts the clock, which only delays a warning.
    class Watch
      include Component

      TICK = 60
      GRACE = 300
      THROTTLE = 3600

      attr_reader :config

      def initialize(config, tick: TICK, grace: GRACE, throttle: THROTTLE,
                     clock: -> { ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) })
        @config = config
        @grace = grace
        @throttle = throttle
        @clock = clock
        @timer = TimerLoop.new(tick)
        @unconsumed_since = {}
        @warned_at = {}
        @thread = nil
      end

      def start
        return @thread if @thread

        @timer.reset
        @thread = safe_thread('queue-consumers') { @timer.run { tick } }
      end

      def terminate
        @timer.terminate
        @thread = nil if @thread&.join(TimerLoop::JOIN_TIMEOUT)
      end

      def tick
        return unless leader?

        check
      rescue StandardError => e
        handle_exception(e, { context: 'queue-consumers' })
      end

      # One pass, bypassing the leader gate. Returns the queues warned about.
      def check
        now = @clock.call
        unconsumed = read_unconsumed
        forget_settled(unconsumed, now)
        unconsumed.filter_map do |queue, size|
          @unconsumed_since[queue] ||= now
          next unless warn_due?(queue, now)

          @warned_at[queue] = now
          logger.warn { warning(queue, size) }
          queue
        end
      end

      private

      # Queue names come from data, so neither map may outlive its queue. A
      # warning is remembered for the throttle window even after the queue
      # drains, or a queue that empties and refills would warn every grace
      # period instead of once per throttle.
      def forget_settled(unconsumed, now)
        @unconsumed_since.select! { |queue, _| unconsumed.key?(queue) }
        @warned_at.select! { |queue, at| unconsumed.key?(queue) || now - at < @throttle }
      end

      def warn_due?(queue, now)
        return false if now - @unconsumed_since[queue] < @grace

        at = @warned_at[queue]
        at.nil? || now - at >= @throttle
      end

      def warning(queue, size)
        "Queue #{queue.inspect} has #{size} jobs and no live process subscribes to it, so they will wait " \
          'forever. Add it to the worker\'s queues (or drain it if it is obsolete).'
      end

      def read_unconsumed
        @config.redis(idempotent: true) do |conn|
          counts = QueueConsumers.counts(conn)
          # An empty fleet is a different alarm, and one every monitor already has.
          next {} if counts.empty?

          non_empty(conn, conn.call('SMEMBERS', Keys::QUEUES_SET).reject { |queue| counts.key?(queue) })
        end
      end

      def non_empty(conn, names)
        return {} if names.empty?

        sizes = conn.pipelined { |pipe| names.each { |queue| pipe.call('LLEN', Keys.queue(queue)) } }
        names.zip(sizes).select { |_, size| size.positive? }.to_h
      end
    end
  end
end
