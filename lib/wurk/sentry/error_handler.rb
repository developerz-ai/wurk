# frozen_string_literal: true

require_relative '../configuration'
require_relative 'job_context'
require_relative 'retry_policy'

module Wurk
  module Sentry
    # `config.error_handlers` entry. Reports fetch-loop errors
    # (`context: "Error fetching job"`), shutdown-path errors (`"!shutdown"`),
    # unparseable payloads (`"Invalid JSON"`), the retry machinery's own
    # meta-errors, and job failures (`"Job raised exception"`).
    #
    # A job failure that passed through {Middleware} was reported there if it was
    # the last attempt, and by {DeathHandler} if the job died early. This handler
    # runs after both, so it knows the job is still alive when it reports the
    # attempt `report_after_attempts:` asks for. What reaches it unseen raised
    # outside the middleware (the class failed to load, the reloader or an
    # earlier middleware raised) and gets the terminal-attempt policy here.
    #
    # Handler signature is Sidekiq's: `call(exception, context_hash, config)`.
    class ErrorHandler
      JOB_FAILURE = 'Job raised exception'

      # Thread-local handshake with {Middleware}: the exception it last saw on
      # this thread. Error handlers run synchronously on the processor thread
      # that raised, so the slot is never read across threads.
      SEEN_BY_MIDDLEWARE = :wurk_sentry_seen_by_middleware

      # The scope that exception was raised in: whoever reports it later does so with
      # the tags, contexts and user the job set. Held until this handler has seen the
      # failure, or until the thread's next job when the failure never gets here (a
      # reschedule).
      JOB_SCOPE = :wurk_sentry_job_scope

      def self.seen_by_middleware!(exception, scope = nil)
        Thread.current[SEEN_BY_MIDDLEWARE] = exception
        Thread.current[JOB_SCOPE] = scope
      end

      def self.seen_by_middleware?(exception)
        Thread.current[SEEN_BY_MIDDLEWARE].equal?(exception)
      end

      # The exception this thread last captured, for {DeathHandler}'s dedupe.
      REPORTED_ON_THREAD = :wurk_sentry_reported_on_thread

      def self.reported!(exception)
        Thread.current[REPORTED_ON_THREAD] = exception
      end

      def self.reported?(exception)
        Thread.current[REPORTED_ON_THREAD].equal?(exception)
      end

      def self.forget_thread!
        seen_by_middleware!(nil)
        reported!(nil)
      end

      # Reports a job's failure from outside {Middleware}: in the scope the job
      # left behind, or in one built from the payload when it left none.
      def self.capture_job(exception, job, **options)
        reported!(exception)
        left_behind = Thread.current[JOB_SCOPE] if seen_by_middleware?(exception)
        ::Sentry.with_scope do |scope|
          left_behind ? JobContext.restore(scope, left_behind) : JobContext.apply(scope, job, job['queue'])
          Wurk::Sentry.capturing(exception) { ::Sentry.capture_exception(exception, **options) }
        end
      end

      # Transport blips the pool already retried before re-raising. Wurk's
      # default handler logs these at WARN precisely because they are
      # self-healing, and the fetch loop runs them in a tight `sleep(1)` cycle:
      # on one production Dragonfly backend a single Sentry issue accumulated
      # ~136,000 events from fetch blips while the job pipeline was completely
      # healthy. They stay in the logs; they just stop paging anyone.
      #
      # Deliberately not `RedisClient::Error`: the server answering MISCONF, OOM,
      # READONLY, NOPERM or WRONGPASS is not a blip. It heals only when someone
      # acts, and every write fails until then, so those are reported
      # (rate-limited below).
      DEFAULT_FILTERED_ERROR_CLASSES = [RedisClient::ConnectionError, ConnectionPool::TimeoutError].freeze

      attr_reader :filtered_error_classes

      def initialize(filter_transport_errors: true, filtered_error_classes: nil, report_after_attempts: nil,
                     coalescer: ErrorCoalescer.new)
        @filter_transport_errors = filter_transport_errors
        @default_filter = filtered_error_classes.nil?
        @filtered_error_classes = (filtered_error_classes || DEFAULT_FILTERED_ERROR_CLASSES).to_a.freeze
        @report_after_attempts = report_after_attempts
        @coalescer = coalescer
      end

      def call(exception, context = {}, config = nil)
        return nil unless Wurk::Sentry.enabled?
        return nil if control_flow?(exception)
        # Ahead of the transport filter: that filter quiets the infrastructure
        # loop, and a job that died on a Redis error is still a dead job.
        return capture_job_failure(exception, context, config) if job_failure?(context)
        return nil if filtered?(exception)

        extra = extra_for(context)
        if exception.is_a?(RedisClient::HasCommand)
          suppressed = @coalescer.admit(command_error_key(exception))
          return nil unless suppressed

          extra[:suppressed] = suppressed if suppressed.positive?
        end
        Wurk::Sentry.capturing(exception) do
          ::Sentry.capture_exception(exception, extra: extra, tags: tags_for(context))
        end
        nil
      end

      def filtered?(exception)
        return false unless @filter_transport_errors

        # READONLY and MASTERDOWN subclass ConnectionError, but the server did answer,
        # so the default passes them. A list the host wrote is taken at its word.
        return false if @default_filter && exception.is_a?(RedisClient::HasCommand)

        @filtered_error_classes.any? { |klass| exception.is_a?(klass) }
      end

      private

      # The retry machinery's own signals. Rails.error subscribers can see them
      # now that jobs run inside the reloader.
      def control_flow?(exception)
        exception.is_a?(Wurk::Shutdown) || exception.is_a?(Wurk::JobRetry::Handled)
      end

      # The class alone is too coarse: MISCONF and LOADING share CommandError.
      def command_error_key(exception)
        "#{exception.class}:#{exception.message[/\A\S+/]}"
      end

      def job_failure?(context)
        context.is_a?(::Hash) && context[:context] == JOB_FAILURE && context[:job].is_a?(::Hash)
      end

      def capture_job_failure(exception, context, config)
        report_job(exception, context, config) unless self.class.reported?(exception)
        nil
      ensure
        self.class.seen_by_middleware!(nil)
      end

      def report_job(exception, context, config)
        job = context[:job]
        seen = self.class.seen_by_middleware?(exception)
        died = !seen && RetryPolicy.terminal?(job, nil, config)
        return unless died || RetryPolicy.early?(job, @report_after_attempts)
        return self.class.capture_job(exception, job) if seen

        tags = tags_for(context)
        tags.merge!(JobContext::DIED_TAG) if died
        self.class.capture_job(exception, job, extra: extra_for(context), tags: tags)
      end

      # Same rule as {JobContext}: job arguments never reach Sentry. `jobstr`
      # (the raw payload of an unparseable job) is dropped wholesale — it *is*
      # the args, unparsed.
      def extra_for(context)
        return {} unless context.is_a?(::Hash)

        context.each_with_object({}) do |(key, value), out|
          next if key.to_s == 'jobstr'

          out[key] = value.is_a?(::Hash) ? scrub_args(value) : value
        end
      end

      def scrub_args(hash)
        hash.reject { |key, _| key.to_s == 'args' }
      end

      # Wurk's context labels are a small fixed set, so this is a low-cardinality
      # tag you can facet the issue stream on.
      def tags_for(context)
        label = context[:context] if context.is_a?(::Hash)
        label ? { wurk_context: label } : {}
      end
    end
  end
end
