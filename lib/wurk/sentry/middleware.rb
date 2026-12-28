# frozen_string_literal: true

require_relative '../middleware'
require_relative '../job_retry'
require_relative 'error_handler'
require_relative 'job_context'
require_relative 'retry_policy'

module Wurk
  module Sentry
    # Server middleware: scopes every job for Sentry, and reports the job's
    # terminal failure while that scope is still open.
    #
    # Every other failure is left to whoever knows how it ended: {DeathHandler}
    # when the retry layer killed the job anyway, {ErrorHandler} when it booked a
    # retry. Both get the job's scope from here.
    #
    # The exception is always re-raised: Wurk's retry pipeline, not this
    # middleware, owns the failure.
    class Middleware
      include Wurk::Middleware::ServerMiddleware

      IN_JOB = :wurk_sentry_in_job
      private_constant :IN_JOB

      def call(instance, job, queue, &block)
        return yield unless Wurk::Sentry.enabled?

        thread = Thread.current
        # `perform_inline` inside a job: a new hub here would take the outer
        # job's scope off the thread for good.
        return in_scope(job, queue) { |scope| leave_to_caller(scope, &block) } if thread.thread_variable_get(IN_JOB)

        # The previous job's exception (with its backtrace and anything it
        # references) would otherwise stay pinned in this thread's slots until
        # the next failure here replaced it. Both handshakes are within one job.
        ErrorHandler.forget_thread!
        # Each Processor owns a thread, and Sentry's hub is thread-local.
        # Without this the worker thread starts from an empty hub and the
        # scope set below is invisible to the capture. An inline run is on its
        # caller's thread, whose hub holds the scope of a web request, say.
        ::Sentry.clone_hub_to_current_thread unless inline?(instance)
        begin
          thread.thread_variable_set(IN_JOB, true)
          in_scope(job, queue) { |scope| monitor(scope, instance, job, &block) }
        ensure
          thread.thread_variable_set(IN_JOB, nil)
        end
      end

      private

      def in_scope(job, queue)
        ::Sentry.with_scope do |scope|
          JobContext.apply(scope, job, queue)
          yield scope
        end
      end

      # An inline run is never retried, whatever its `retry:`, so its failure is its
      # caller's to rescue. One that ends the outer job is reported there, as that
      # job's: the SDK takes an exception once, so a report from here would replace it.
      # The scope is for {DeathHandler}, should the limiter kill the inline job.
      def leave_to_caller(scope)
        yield
      rescue Exception => e # rubocop:disable Lint/RescueException
        ErrorHandler.seen_by_middleware!(e, scope.dup)
        raise
      end

      def monitor(scope, instance, job)
        yield
      rescue Wurk::JobRetry::Handled, Wurk::Shutdown, Wurk::Job::Interrupted
        # Handled/Skip: an inner middleware already booked the outcome.
        # Shutdown, Interrupted: the job goes back to its queue and will run
        # again — a deploy is not a failure.
        raise
      rescue Exception => e # rubocop:disable Lint/RescueException
        report(scope, instance, job, e) unless caused_by_shutdown?(e)
        raise
      end

      # Must not raise: the retry layer would book that error in place of the
      # job's own, with its class, its message and its `sidekiq_retry_in` answer.
      def report(scope, instance, job, exception)
        if settled_outside?(exception) || !RetryPolicy.terminal?(job, instance, config)
          return ErrorHandler.seen_by_middleware!(exception, scope.dup)
        end

        ErrorHandler.seen_by_middleware!(exception)
        ErrorHandler.reported!(exception)
        scope.set_tags(JobContext::DIED_TAG) unless inline?(instance)
        Wurk::Sentry.capturing(exception) { ::Sentry.capture_exception(exception) }
      rescue ::StandardError => e
        Wurk.configuration.handle_exception(e, context: 'Error reporting a job failure to Sentry')
      end

      # Run by `perform_inline` and not by a Processor: it has no death handlers, and
      # its caller may rescue what it raised.
      def inline?(instance)
        instance.respond_to?(:_context) && instance._context.nil?
      end

      # The limiter and Expiry are outside this middleware, so the job may still
      # be rescheduled or dropped, whatever its retry options say. If it dies
      # after all, {DeathHandler} hears of it.
      def settled_outside?(exception)
        exception.is_a?(Wurk::Job::DeadlineExceeded) ||
          Wurk::Limiter.config.errors.any? { |klass| exception.is_a?(klass) }
      end

      # Mirrors `JobRetry#exception_caused_by_shutdown?`: user code that
      # rescued `Wurk::Shutdown` and re-raised something else is still a
      # shutdown, not a job failure.
      def caused_by_shutdown?(exception, checked = [])
        cause = exception.cause
        return false unless cause

        checked << exception.object_id
        return false if checked.include?(cause.object_id)

        cause.instance_of?(Wurk::Shutdown) || caused_by_shutdown?(cause, checked)
      end
    end
  end
end
