# frozen_string_literal: true

require_relative 'error_handler'
require_relative 'job_context'

module Wurk
  module Sentry
    # Reports the deaths that never crossed the terminal-attempt path: a
    # poison-pill kill (the reaper kills the job from outside, nothing raised), a
    # `sidekiq_retry_in` block answering `:kill` or `:discard` early, and an
    # over-limit job out of reschedules.
    #
    # A job that died the ordinary way was captured moments ago on this same
    # thread, so that exception is skipped. A kill through the API is someone's
    # decision, not a fault.
    class DeathHandler
      def call(job, exception = nil)
        return unless exception && Wurk::Sentry.enabled?
        return if ErrorHandler.reported?(exception) || api_kill?(exception)

        ErrorHandler.capture_job(exception, job.is_a?(::Hash) ? job : {},
                                 tags: { wurk_context: 'dead', **JobContext::DIED_TAG })
      end

      private

      def api_kill?(exception)
        exception.instance_of?(::RuntimeError) && exception.message == DeadSet::API_KILL_MESSAGE
      end
    end
  end
end
