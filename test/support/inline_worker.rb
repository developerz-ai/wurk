# frozen_string_literal: true

module Wurk
  module Test
    # Runs jobs on the test's own thread through the real Processor, fetcher,
    # server chain and death handlers of the process-wide configuration: what a
    # worker does, minus the process. Promotion goes through the real default
    # scheduler sweep.
    #
    # Call #start_worker after the test has registered its middleware: a capsule
    # copies the server chain when it is built.
    module InlineWorker
      def start_worker(*queues)
        @worker_queues = queues
        @worker_capsule = Wurk::Capsule.new("inline-#{object_id}", Wurk.configuration)
        @worker_capsule.queues = queues
        @worker_capsule.fetcher = Wurk::Fetcher::Reliable.new(@worker_capsule)
        @worker = Wurk::Processor.new(@worker_capsule)
      end

      # Runs what is queued, then whatever that enqueued, until nothing is left.
      def drain(limit: 200)
        limit.times do
          break if @worker_queues.sum { |q| redis('LLEN', "queue:#{q}") }.zero?

          @worker.process_one
        end
        @worker_capsule.fetcher.flush_pending_acks
      end

      # Makes every member of `set` due and runs one sweep over it.
      def promote(set)
        redis('ZRANGE', set, 0, -1).each { |member| redis('ZADD', set, '1', member) }
        Wurk::Scheduled::Enq.new(Wurk.configuration).enqueue_jobs([set])
      end

      def redis(*command) = Wurk.redis { |conn| conn.call(*command) }

      def queued(queue) = redis('LRANGE', "queue:#{queue}", 0, -1).map { |raw| JSON.parse(raw) }

      # What the block reported to the error handlers, as [exception, context].
      def reported_errors
        handlers = Wurk.configuration.error_handlers
        previous = handlers.dup
        reported = []
        handlers.replace([->(error, context, _config) { reported << [error, context] }])
        yield
        reported
      ensure
        handlers.replace(previous)
      end

      def captured_log
        io = StringIO.new
        previous = Wurk.configuration.logger
        Wurk.configuration.logger = ::Logger.new(io)
        yield
        io.string
      ensure
        Wurk.configuration.logger = previous
      end
    end
  end
end
